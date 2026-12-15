// Experiment M15 (docs/MEETING-EXPERIMENTS.md): what a call's window tells Accessibility about who is on the call and
// who is speaking. While a meeting records, it looks at the call's window about once a second and writes what it saw
// to speaker-probe/<meeting>.jsonl on this Mac. scripts/meetings/speaker_probe.py reads the result.
//
// Never in a release: compiled only into debug builds and ./build_probe.sh, which sets SPEAKER_PROBE. It reads other
// apps' windows with MurmurBee's Accessibility permission, so nothing outside the app may be able to start it: it has
// no command-line mode that reads another app, and only runs during a recording you started.
#if DEBUG || SPEAKER_PROBE
import AppKit
import ApplicationServices

final class SpeakerProbe: @unchecked Sendable {
    typealias Target = CallWindow.Target
    typealias Scope = CallWindow.Scope

    /// One thing in the window. Only what could identify a person or show that they're speaking.
    struct Node: Equatable {
        var role = "", label = "", id = "", classes = "", size = ""
        var isBare: Bool { label.isEmpty && id.isEmpty && classes.isEmpty && (role == "AXGroup" || role == "AXUnknown" || role.isEmpty) }
        var json: [String] { [role, label, id, classes, size] }
    }

    static let maxLabel = 60, maxNodes = 4000, maxSeconds = 1.5, maxFile = 30_000_000
    static var directory: URL { Store.directory.appendingPathComponent("speaker-probe") }
    static func file(_ meeting: Int64) -> URL { directory.appendingPathComponent("\(meeting).jsonl") }

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var busy = false            // under lock: a look is running, or it's too soon for another

    // Only touched on `queue`.
    private var out: FileHandle?
    private var written = 0
    private var last: [String: Node] = [:]
    private var thin = 0                // looks in a row that found almost nothing
    private var switchedOn: [(app: AXUIElement, attribute: String)] = []
    private var tried: Set<pid_t> = []

    init(queue: DispatchQueue = DispatchQueue(label: "com.murmurbee.speaker-probe", qos: .utility)) { self.queue = queue }

    // MARK: From the meeting controller

    func start(to url: URL, meeting: Int64) {
        queue.async { [self] in
            close()
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            // Others' names: readable by you only.
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            out = try? FileHandle(forWritingTo: url)
            (written, last, thin, tried) = (0, [:], 0, [])
            write(["e": "start", "meeting": meeting, "trusted": AXIsProcessTrusted(),
                   "macos": ProcessInfo.processInfo.operatingSystemVersionString])
        }
    }

    /// `elapsed` is seconds into the recording, the same clock as the transcript. `call` and `mic` say whether that
    /// channel had sound in the last second.
    func tick(elapsed: Double, call: Bool, mic: Bool, target: Target?) {
        lock.lock()
        let skip = busy
        if !skip { busy = true }
        lock.unlock()
        guard !skip else { return }
        queue.async { [self] in
            let took = look(elapsed: elapsed, call: call, mic: mic, target: target)
            // Never busy more than a third of the time.
            queue.asyncAfter(deadline: .now() + took * 2) { [self] in
                lock.lock(); busy = false; lock.unlock()
            }
        }
    }

    func stop() { queue.async { [self] in close() } }

    /// Waits for what has been asked for so far, so quitting doesn't lose the end of the file.
    func drain() { queue.sync {} }

    private func close() {
        for s in switchedOn { AXUIElementSetAttributeValue(s.app, s.attribute as CFString, kCFBooleanFalse) }
        switchedOn = []
        if out != nil { write(["e": "stop"]) }
        try? out?.close()
        out = nil
    }

    private func write(_ event: [String: Any]) {
        guard let out, written < Self.maxFile,
              let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else { return }
        try? out.write(contentsOf: data + Data("\n".utf8))
        written += data.count + 1
    }

    // MARK: One look

    private func look(elapsed: Double, call: Bool, mic: Bool, target: Target?) -> Double {
        guard out != nil else { return 0 }
        let began = Date()
        var event: [String: Any] = ["e": "look", "t": (elapsed * 10).rounded() / 10, "call": call ? 1 : 0, "mic": mic ? 1 : 0]
        guard let target else {
            event["app"] = ""
            write(event)
            return 0
        }
        var walk = Walk(deadline: began.addingTimeInterval(Self.maxSeconds))
        var windows: [[String: Any]] = []
        var apps: [(pid: pid_t, ax: AXUIElement)] = []
        for app in NSWorkspace.shared.runningApplications {
            let bundle = app.bundleIdentifier ?? ""
            guard bundle.hasPrefix(target.family), !bundle.lowercased().contains("helper") else { continue }
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.5)
            apps.append((app.processIdentifier, ax))
            for (i, window) in CallWindow.elements(ax, kAXWindowsAttribute).enumerated() {
                let title = CallWindow.string(window, kAXTitleAttribute)
                let key = "\(app.processIdentifier)w\(i)"
                if target.browser {
                    // Only a page on a calling service is read; every other tab and the browser itself are left alone.
                    for (j, page) in CallWindow.webAreas(window, deadline: walk.deadline).enumerated() {
                        let host = CallWindow.host(page)
                        let scope = CallWindow.scope(host: host)
                        guard scope != .none else { continue }
                        windows.append(["k": "\(key)p\(j)", "scope": scope.rawValue, "host": host, "title": String(title.prefix(Self.maxLabel))])
                        walk.read(page, path: "\(key)p\(j)", scope: scope)
                    }
                } else {
                    let scope = CallWindow.scope(window: title, family: target.family)
                    guard scope != .none else { continue }
                    windows.append(["k": key, "scope": scope.rawValue, "title": String(title.prefix(Self.maxLabel))])
                    walk.read(window, path: key, scope: scope)
                }
            }
        }
        let took = Date().timeIntervalSince(began)
        event["app"] = target.family
        event["ms"] = Int(took * 1000)
        event["visited"] = walk.visited
        event["cut"] = walk.ranOut ? 1 : 0
        event["windows"] = windows
        if !walk.skipped.isEmpty { event["skipped"] = walk.skipped }
        // What changed since the last look, or everything when that's shorter.
        let changed = walk.nodes.filter { last[$0.key] != $0.value }
        let gone = last.keys.filter { walk.nodes[$0] == nil }
        if last.isEmpty || changed.count + gone.count > walk.nodes.count {
            event["full"] = walk.nodes.mapValues(\.json)
        } else {
            if !changed.isEmpty { event["set"] = changed.mapValues(\.json) }
            if !gone.isEmpty { event["del"] = gone.sorted() }
        }
        last = walk.nodes
        write(event)
        wake(apps, found: walk.nodes.count, at: elapsed)
        return took
    }

    /// Chrome and Electron apps build their page's accessibility tree only when asked to. If there is nothing to read
    /// for five looks, ask, and note that it had to be asked: shipping that would mean doing it on every call.
    /// Undone when the recording stops.
    private func wake(_ apps: [(pid: pid_t, ax: AXUIElement)], found: Int, at elapsed: Double) {
        thin = found < 15 ? thin + 1 : 0
        guard thin >= 5 else { return }
        for app in apps where !tried.contains(app.pid) {
            tried.insert(app.pid)
            for attribute in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
                if (CallWindow.copy(app.ax, attribute) as? Bool) == true { continue }  // already on, so not ours to turn off
                let r = AXUIElementSetAttributeValue(app.ax, attribute as CFString, kCFBooleanTrue)
                write(["e": "wake", "t": elapsed, "attribute": attribute, "result": r.rawValue])
                if r == .success { switchedOn.append((app.ax, attribute)) }
            }
        }
        thin = 0
    }

    // MARK: What may be read

    static func target(for bundles: [String]) -> Target? { CallWindow.target(for: bundles) }
    static func scope(window title: String, family: String) -> Scope { CallWindow.scope(window: title, family: family) }
    static func scope(host: String) -> Scope { CallWindow.scope(host: host) }

    // MARK: Walking a window

    struct Walk {
        let deadline: Date
        var nodes: [String: Node] = [:]
        var visited = 0
        var ranOut = false
        var skipped: [String: Int] = [:]  // private panels left out, by the word that gave them away

        mutating func read(_ e: AXUIElement, path: String, scope: Scope) {
            step(e, path: path, depth: 0, reading: scope == .all, partsOnly: scope == .callParts)
        }

        private mutating func step(_ e: AXUIElement, path: String, depth: Int, reading: Bool, partsOnly: Bool) {
            guard depth < 70 else { return }
            guard visited < SpeakerProbe.maxNodes, Date() < deadline else { ranOut = true; return }
            visited += 1
            let (node, children, named) = SpeakerProbe.describe(e)
            // A web page's own id and classes decide, not its words: a message that says "call me" isn't the call.
            let hints = (node.id + " " + node.classes + " " + named).lowercased()
            if depth > 0, let word = CallWindow.privateWords.first(where: hints.contains) { skipped[word, default: 0] += 1; return }
            let reading = reading || (partsOnly && CallWindow.callWords.contains(where: hints.contains))
            if reading, !node.isBare { nodes[path] = node }
            for (i, child) in children.enumerated() {
                step(child, path: "\(path).\(i)", depth: depth + 1, reading: reading, partsOnly: partsOnly)
            }
        }
    }

    private static let wanted = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXIdentifierAttribute,
                                 "AXDOMIdentifier", "AXDOMClassList", kAXSizeAttribute, kAXChildrenAttribute] as [String]

    /// The node, what's inside it, and its label when that names a container (a list called "Chat messages").
    static func describe(_ e: AXUIElement) -> (Node, [AXUIElement], String) {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, wanted as CFArray, AXCopyMultipleAttributeOptions(), &values) == .success,
              let v = values as? [AnyObject], v.count == wanted.count else { return (Node(), [], "") }
        func text(_ i: Int) -> String { (v[i] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        var n = Node()
        n.role = text(0)
        // What's typed in a field is never read, only what the field is called.
        let typed = ["AXTextField", "AXTextArea", "AXComboBox", "AXSecureTextField"].contains(n.role)
        let label = [text(1), text(2), typed ? "" : text(3)].first { !$0.isEmpty } ?? ""
        // A name or a button is short; anything longer is something somebody wrote.
        n.label = label.count <= maxLabel ? label : "(\(label.count) characters)"
        n.id = [text(5), text(4)].first { !$0.isEmpty } ?? ""
        n.classes = (v[6] as? [String] ?? []).joined(separator: " ")
        if !n.label.isEmpty, CFGetTypeID(v[7]) == AXValueGetTypeID() {
            var size = CGSize.zero
            // To the nearest 40 points: enough to see a speaker's tile grow, without noting every nudge.
            if AXValueGetValue(v[7] as! AXValue, .cgSize, &size), size.width.isFinite, size.height.isFinite {
                n.size = "\(Int((size.width / 40).rounded()) * 40)x\(Int((size.height / 40).rounded()) * 40)"
            }
        }
        let children = v[8] as? [AXUIElement] ?? []
        let container = !children.isEmpty && n.role != "AXButton" && n.role != "AXWindow" && n.role != "AXWebArea"
        return (n, children, container ? n.label : "")
    }

}
#endif
