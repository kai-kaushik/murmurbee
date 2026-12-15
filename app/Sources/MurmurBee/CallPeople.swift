// Who else is on a call, read from the call's own window while a meeting records, so the transcript can say who
// spoke instead of "Speaker 2". Experiment M15 (docs/MEETING-EXPERIMENTS.md) found where each app writes the
// people on a call: Google Meet on each tile's buttons ("More options for Dana Cruz"), Slack huddles on each
// person's cell ("View Dana Cruz's profile"), WhatsApp in a participant cell with a fixed id. Only those are taken.
// Nothing else in the window is kept, and nothing is read outside the call (see CallWindow).
import AppKit
import ApplicationServices

/// Which windows a call is in, and which parts of them may be read. Shared with the M15 speaker probe.
enum CallWindow {
    /// The app a call is in, as far as its windows go.
    struct Target: Equatable, Sendable {
        var family: String   // prefix of the bundle id whose windows to read
        var browser: Bool
    }

    /// How much of a window to read. Chat apps keep messages in the same window as a call, so there only the parts
    /// that look like the call are read.
    enum Scope: String { case all, callParts, none }

    /// Which windows belong to the call in the app using the mic, nil when it isn't an app calls happen in.
    static func target(for bundles: [String]) -> Target? {
        for bundle in bundles {
            if let family = CallDetector.browsers.first(where: { bundle.hasPrefix($0.0) })?.1 { return Target(family: family, browser: true) }
            if bundle == "com.apple.avconferenced" { return Target(family: "com.apple.FaceTime", browser: false) }
            if let family = CallDetector.callApps.first(where: bundle.hasPrefix) { return Target(family: family, browser: false) }
        }
        return nil
    }

    static func scope(window title: String, family: String) -> Scope {
        let t = title.lowercased()
        if family.hasPrefix("us.zoom") {
            return t.isEmpty || ["meeting", "webinar", "participants"].contains(where: t.contains) ? .all : .callParts
        }
        if family.hasPrefix("com.apple.FaceTime") { return .all }
        if t.contains("huddle") || t.hasPrefix("meeting") || t.hasPrefix("call ") { return .all }
        return .callParts
    }

    static func scope(host: String) -> Scope {
        func on(_ domains: String...) -> Bool { domains.contains { host == $0 || host.hasSuffix("." + $0) } }
        if on("meet.google.com", "zoom.us", "webex.com", "whereby.com", "meet.jit.si") { return .all }
        if on("app.slack.com", "teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft", "discord.com") { return .callParts }
        return .none
    }

    static let callWords = ["huddle", "participant", "roster", "speaking", "speaker", "voice", "calling", "call-", "call_", "meeting", "stage", "tile"]
    /// Panels that hold what people wrote, not who they are. Nothing inside is read.
    static let privateWords = ["chat", "message", "compose", "caption", "transcript"]

    /// The windows of the target app, with how much of each may be read. In a browser, only pages on a calling
    /// service; every other tab and the browser itself are left alone.
    static func windows(_ target: Target, deadline: Date) -> [(element: AXUIElement, scope: Scope, pid: pid_t, app: AXUIElement)] {
        var out: [(AXUIElement, Scope, pid_t, AXUIElement)] = []
        for app in NSWorkspace.shared.runningApplications {
            let bundle = app.bundleIdentifier ?? ""
            guard bundle.hasPrefix(target.family), !bundle.lowercased().contains("helper") else { continue }
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.5)
            for window in elements(ax, kAXWindowsAttribute) {
                if target.browser {
                    for page in webAreas(window, deadline: deadline) {
                        let s = scope(host: host(page))
                        if s != .none { out.append((page, s, app.processIdentifier, ax)) }
                    }
                } else {
                    let s = scope(window: string(window, kAXTitleAttribute), family: target.family)
                    if s != .none { out.append((window, s, app.processIdentifier, ax)) }
                }
            }
        }
        return out
    }

    static func copy(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    static func string(_ e: AXUIElement, _ name: String) -> String { copy(e, name) as? String ?? "" }
    static func elements(_ e: AXUIElement, _ name: String) -> [AXUIElement] { copy(e, name) as? [AXUIElement] ?? [] }

    static func host(_ page: AXUIElement) -> String {
        let v = copy(page, "AXURL")
        return ((v as? URL) ?? (v as? String).flatMap(URL.init(string:)))?.host()?.lowercased() ?? ""
    }

    /// The pages showing in a browser window. Doesn't look inside one, so a page that isn't a call is never read.
    static func webAreas(_ window: AXUIElement, deadline: Date) -> [AXUIElement] {
        var found: [AXUIElement] = [], budget = 600
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard depth <= 14, budget > 0, Date() < deadline else { return }
            budget -= 1
            if string(e, kAXRoleAttribute) == "AXWebArea" { found.append(e); return }
            for child in elements(e, kAXChildrenAttribute) { walk(child, depth + 1) }
        }
        walk(window, 0)
        return found
    }
}

/// Collects the other people on the call during a recording: a look at the call's window every few seconds, on its
/// own queue, and at the end the names seen in enough of the looks that could read the window.
final class CallPeople: @unchecked Sendable {
    static let every = 5, maxSeconds = 1.0, maxNodes = 4000

    private let queue = DispatchQueue(label: "com.murmurbee.call-people", qos: .utility)
    private let lock = NSLock()
    private var busy = false, ticks = 0  // under lock

    // Only touched on `queue`.
    private var counts: [String: Int] = [:]
    private var readable = 0, thin = 0
    private var switchedOn: [(app: AXUIElement, attribute: String)] = []
    private var tried: Set<pid_t> = []

    func start() {
        lock.lock(); (busy, ticks) = (false, 0); lock.unlock()
        queue.async { [self] in (counts, readable, thin, tried, known) = ([:], 0, 0, [], []) }
    }

    /// Once a second while recording, with the app holding the mic.
    func tick(target: CallWindow.Target?) {
        lock.lock()
        ticks += 1
        let go = target != nil && !busy && ticks % Self.every == 0
        if go { busy = true }
        lock.unlock()
        guard go, let target else { return }
        queue.async { [self] in
            let began = Date()
            look(target)
            // Never busy more than a third of the time, however slow the app is to answer.
            queue.asyncAfter(deadline: .now() + Date().timeIntervalSince(began) * 2) { [self] in
                lock.lock(); busy = false; lock.unlock()
            }
        }
    }

    /// The people seen, most often first, once the recording has stopped.
    func finish() async -> [String] {
        await withCheckedContinuation { done in
            queue.async { [self] in
                undoWake()
                done.resume(returning: Self.choose(counts, readable: readable))
            }
        }
    }

    /// On quit: puts the call app back as it was, without waiting for anything else.
    func cancel() { queue.sync { undoWake() } }

    /// The call's pages or windows from the last look that found any. Finding a Meet page means walking Chrome's
    /// windows, and on calls 18 and 19 (M15) that alone took the whole look, so not one name was read; the page is
    /// kept, and checked to still be a call page, instead of searched for each time.
    /// Only for a browser: an app's own windows are quick to list, and a huddle window that opens later must be seen.
    private var known: [(element: AXUIElement, scope: CallWindow.Scope, pid: pid_t, app: AXUIElement)] = []
    private var knownFamily = ""

    private func look(_ target: CallWindow.Target) {
        if knownFamily != target.family { (known, knownFamily) = ([], target.family) }
        known = known.filter { CallWindow.scope(host: CallWindow.host($0.element)) == $0.scope }  // still a call page
        let windows = target.browser && !known.isEmpty ? known : CallWindow.windows(target, deadline: Date().addingTimeInterval(2))
        if target.browser { known = windows }
        // Reading gets its own time, however long finding the windows took.
        let deadline = Date().addingTimeInterval(Self.maxSeconds)
        var found = Set<String>(), visited = 0
        for w in windows {
            Self.people(in: w.element, scope: w.scope, deadline: deadline, found: &found, visited: &visited)
        }
        if !found.isEmpty {
            readable += 1
            let you = PostEdit.userNames
            for name in found where Self.isPerson(name, you: you) { counts[name, default: 0] += 1 }
        }
        wake(windows.map { ($0.pid, $0.app) }, visited: visited)
    }

    /// Slack and other Electron apps build their window's accessibility tree only when asked to. If a look finds
    /// almost nothing three times in a row, ask once per app, and put it back when the recording stops. (Chrome
    /// refuses, and doesn't need it: M15.)
    private func wake(_ apps: [(pid: pid_t, ax: AXUIElement)], visited: Int) {
        thin = visited < 15 ? thin + 1 : 0
        guard thin >= 3 else { return }
        thin = 0
        for app in apps where !tried.contains(app.pid) {
            tried.insert(app.pid)
            for attribute in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
                if (CallWindow.copy(app.ax, attribute) as? Bool) == true { continue }  // already on, so not ours to turn off
                if AXUIElementSetAttributeValue(app.ax, attribute as CFString, kCFBooleanTrue) == .success {
                    switchedOn.append((app.ax, attribute))
                }
            }
        }
    }

    private func undoWake() {
        for s in switchedOn { AXUIElementSetAttributeValue(s.app, s.attribute as CFString, kCFBooleanFalse) }
        switchedOn = []
    }

    // MARK: Reading a window

    private static let wanted = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                                 kAXIdentifierAttribute, "AXDOMIdentifier", "AXDOMClassList", kAXChildrenAttribute] as [String]

    /// The names in one window or page, skipping chat, captions and anything typed.
    static func people(in root: AXUIElement, scope: CallWindow.Scope, deadline: Date, found: inout Set<String>, visited: inout Int) {
        func step(_ e: AXUIElement, depth: Int, reading: Bool) {
            guard depth < 70, visited < maxNodes, Date() < deadline else { return }
            visited += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, wanted as CFArray, AXCopyMultipleAttributeOptions(), &values) == .success,
                  let v = values as? [AnyObject], v.count == wanted.count else { return }
            func text(_ i: Int) -> String { (v[i] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            let role = text(0)
            // What's typed in a field is never read, only what the field is called.
            let typed = ["AXTextField", "AXTextArea", "AXComboBox", "AXSecureTextField"].contains(role)
            let label = [text(1), text(2), typed ? "" : text(3)].first { !$0.isEmpty } ?? ""
            let id = [text(5), text(4)].first { !$0.isEmpty } ?? ""
            let classes = (v[6] as? [String] ?? []).joined(separator: " ")
            let children = v[7] as? [AXUIElement] ?? []
            // A web page's own id and classes decide, not its words: a message that says "call me" isn't the call.
            let container = !children.isEmpty && role != "AXButton" && role != "AXWindow" && role != "AXWebArea"
            let hints = (id + " " + classes + " " + (container ? label : "")).lowercased()
            if depth > 0, CallWindow.privateWords.contains(where: hints.contains) { return }
            let reading = reading || (scope == .callParts && CallWindow.callWords.contains(where: hints.contains))
            if reading, let name = person(label: label, id: id) { found.insert(name) }
            for child in children { step(child, depth: depth + 1, reading: reading) }
        }
        step(root, depth: 0, reading: scope == .all)
    }

    private static let patterns = [#"^More options for (.+)$"#, #"^Pin (.+) to your main screen$"#,  // Google Meet
                                   #"^View (.+?)['’]s profile$"#]                                     // Slack huddle
        .map { try! NSRegularExpression(pattern: $0) }

    /// The person a label names, if it's one of the labels the call apps put people's names in.
    static func person(label: String, id: String) -> String? {
        let l = label.components(separatedBy: CharacterSet(charactersIn: "\u{200E}\u{200F}")).joined()
            .trimmingCharacters(in: .whitespaces)
        guard !l.isEmpty, l.count <= 80 else { return nil }
        var name: String?
        if id == "CallUI_ParticipantAudioCell" {  // WhatsApp
            name = l.replacingOccurrences(of: #"\s+is speaking$"#, with: "", options: .regularExpression)
        } else {
            for p in patterns {
                if let m = p.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)), let r = Range(m.range(at: 1), in: l) {
                    name = String(l[r]); break
                }
            }
        }
        // Without the characters a transcript line uses to mark its speaker.
        guard let n = name?.components(separatedBy: CharacterSet(charactersIn: ":[]").union(.newlines)).joined()
            .trimmingCharacters(in: .whitespaces), (1...60).contains(n.count) else { return nil }
        return n
    }

    /// Whole words only, so Abbott and Potter are still people.
    private static let notPeople = try! NSRegularExpression(
        pattern: #"\b(notetaker|note taker|notes|bot|recorder|assistant|fireflies|otter|fathom|tl;dv|presentation|profile|screen)\b|\.ai\b|['’]s "#,
        options: .caseInsensitive)

    /// Somebody else on the call: not you, not a note-taking bot, not a shared screen.
    static func isPerson(_ name: String, you: [String]) -> Bool {
        let n = name.lowercased()
        if notPeople.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil { return false }
        if n == "you" || n.hasSuffix("(you)") { return false }
        let first = n.split(separator: " ").first.map(String.init) ?? n
        return !you.contains { $0.lowercased() == n || $0.lowercased() == first }
    }

    /// The names seen in at least a quarter of the looks that could read the window (and twice at least), so someone
    /// who joined for a moment, or a label that flickered, isn't counted.
    static func choose(_ counts: [String: Int], readable: Int) -> [String] {
        let least = max(2, readable / 4)
        return counts.filter { $0.value >= least }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
    }
}
