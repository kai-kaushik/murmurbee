#if DEBUG
import AppKit
import ApplicationServices

/// A made-up call window, read the way the probe reads a real one: people whose labels say when they speak, plus the
/// things it must not write down (a chat panel, a typed field, a long message).
@MainActor
enum SpeakerProbeTest {
    final class Part: NSView {
        var label = "", name = "", what = NSAccessibility.Role.group
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { what }
        override func accessibilityLabel() -> String? { label }
        override func accessibilityIdentifier() -> String { name }
    }

    static func part(_ label: String, _ id: String, in parent: NSView, role: NSAccessibility.Role = .group) -> Part {
        let p = Part(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        (p.label, p.name, p.what) = (label, id, role)
        parent.addSubview(p)
        return p
    }

    static func run(to url: URL) -> Never {
        var failed = 0
        func check(_ name: String, _ ok: Bool) { print(ok ? "ok  " : "FAIL", name); if !ok { failed += 1 } }

        // Which windows and pages it may read.
        check("Zoom meeting window is read", SpeakerProbe.scope(window: "Zoom Meeting", family: "us.zoom.xos") == .all)
        check("Slack huddle window is read", SpeakerProbe.scope(window: "Huddle: Robin", family: "com.tinyspeck.slackmacgap") == .all)
        check("Slack main window only in part", SpeakerProbe.scope(window: "general - Slack", family: "com.tinyspeck.slackmacgap") == .callParts)
        check("Meet page is read", SpeakerProbe.scope(host: "meet.google.com") == .all)
        check("Teams page only in part", SpeakerProbe.scope(host: "teams.microsoft.com") == .callParts)
        check("other pages aren't read", SpeakerProbe.scope(host: "mail.google.com") == .none && SpeakerProbe.scope(host: "notzoom.us") == .none && SpeakerProbe.scope(host: "") == .none)
        check("Chrome helper is a browser", SpeakerProbe.target(for: ["com.google.Chrome.helper"]) == .init(family: "com.google.Chrome", browser: true))
        check("FaceTime's service maps to FaceTime", SpeakerProbe.target(for: ["com.apple.avconferenced"])?.family == "com.apple.FaceTime")
        check("other mic users aren't calls", SpeakerProbe.target(for: ["com.example.recorder"]) == nil)

        // Reading a window.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()  // accessibility isn't served until then
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Zoom Meeting"
        let root = Part(frame: window.contentLayoutRect)
        window.contentView = root
        let robin = part("Robin", "participant-1", in: root)
        _ = part("Dana", "participant-2", in: root)
        let chat = part("Chat messages", "panel", in: root)
        _ = part("secret plan", "m1", in: chat)
        _ = part(String(repeating: "long ", count: 30), "note", in: root)
        let field = part("Search", "field", in: root, role: .textField)
        field.setAccessibilityValue("typed secret")

        func read(_ scope: SpeakerProbe.Scope) -> [SpeakerProbe.Node] {
            var w = SpeakerProbe.Walk(deadline: Date().addingTimeInterval(5))
            w.read(AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier), path: "w", scope: scope)
            return Array(w.nodes.values)
        }
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let all = read(.all), labels = all.map(\.label)
        print("     \(all.count) parts: \(labels.filter { !$0.isEmpty }.sorted())")
        check("finds the people", labels.contains("Robin") && labels.contains("Dana"))
        check("leaves out the chat panel", !labels.contains("secret plan") && !labels.contains("Chat messages"))
        check("leaves out what was typed", !labels.contains("typed secret"))
        check("leaves out long text", labels.contains("(149 characters)") && !labels.contains { $0.hasPrefix("long") })
        let parts = read(.callParts).map(\.label)
        check("in part: people only", parts.contains("Robin") && !parts.contains("Search"))

        // The file: only changes after the first look, private to you.
        // (The app itself isn't a target, so this writes looks by hand through a target that matches this process.)
        // A process reading its own window is answered on the thread that asks, so this one asks on the main thread.
        let probe = SpeakerProbe(queue: .main)
        probe.start(to: url, meeting: 0)
        let me = SpeakerProbe.Target(family: Bundle.main.bundleIdentifier ?? "?", browser: false)
        for i in 0..<12 {
            let speaking = i % 4 >= 2
            robin.label = speaking ? "Robin, speaking" : "Robin"
            probe.tick(elapsed: Double(i), call: speaking, mic: !speaking, target: me)
            RunLoop.main.run(until: Date().addingTimeInterval(1))
        }
        probe.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let looks = text.split(separator: "\n").filter { $0.contains("\"e\":\"look\"") }
        check("wrote a line a look (\(looks.count) of 12)", looks.count >= 8)
        check("only the changes after the first", looks.filter { $0.contains("\"full\"") }.count <= 2)
        check("caught the speaking label", text.contains("Robin, speaking"))
        check("nothing private in the file", !text.contains("secret"))
        let mode = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
        check("file readable by you only", mode == 0o600)
        print(failed == 0 ? "all passed" : "\(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
#endif
