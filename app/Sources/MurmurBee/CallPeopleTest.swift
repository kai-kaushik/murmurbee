#if DEBUG
import AppKit
import ApplicationServices

/// Checks the names read from a call's window, on made-up labels and a made-up window of MurmurBee's own (never
/// another app's):  MurmurBee --people-test
@MainActor
enum CallPeopleTest {
    static func run() -> Never {
        var failed = 0
        func check(_ name: String, _ ok: Bool) { print(ok ? "ok  " : "FAIL", name); if !ok { failed += 1 } }
        let you = ["Kai Kaushik", "Kai"]

        // Which labels name a person.
        check("Meet tile menu", CallPeople.person(label: "More options for Dana Cruz", id: "") == "Dana Cruz")
        check("Meet pin button", CallPeople.person(label: "Pin Dana Cruz to your main screen", id: "") == "Dana Cruz")
        check("Slack huddle cell", CallPeople.person(label: "View Sam Lee’s profile", id: "huddle-grid-gridcell") == "Sam Lee")
        check("WhatsApp cell", CallPeople.person(label: "\u{200E}Nana", id: "CallUI_ParticipantAudioCell") == "Nana")
        check("WhatsApp cell while speaking", CallPeople.person(label: "\u{200E}Nana is speaking", id: "CallUI_ParticipantAudioCell") == "Nana")
        check("other labels aren't names", CallPeople.person(label: "Dana Cruz", id: "") == nil
              && CallPeople.person(label: "Turn on microphone", id: "") == nil
              && CallPeople.person(label: "Nana", id: "") == nil)
        check("a speaker mark can't get into a name", CallPeople.person(label: "More options for [Dana]: Cruz", id: "") == "Dana Cruz")

        // Which names are somebody else on the call.
        check("you aren't someone else", !CallPeople.isPerson("Kai Kaushik", you: you) && !CallPeople.isPerson("Kai", you: you))
        check("note-taking bots aren't people", !CallPeople.isPerson("Fireflies.ai Notetaker Kai", you: you)
              && !CallPeople.isPerson("Otter.ai", you: you) && !CallPeople.isPerson("Read.ai meeting notes", you: you)
              && !CallPeople.isPerson("Meeting Bot", you: you))
        check("a shared screen isn't a person", !CallPeople.isPerson("Robin Hale's presentation", you: you))
        check("two Slack rows run together aren't a person",
              !CallPeople.isPerson(CallPeople.person(label: "View Kai Kaushik's profile View Jordan Blake's profile", id: "") ?? "x's y", you: you))
        check("Abbott and Potter are people", CallPeople.isPerson("Jo Abbott", you: you) && CallPeople.isPerson("Harry Potter", you: you))
        check("someone else is", CallPeople.isPerson("Dana Cruz", you: you) && CallPeople.isPerson("Nana", you: you))

        // Who counts: seen in a quarter of the readable looks, twice at least.
        check("a brief visitor isn't counted", CallPeople.choose(["Dana": 40, "Sam": 9], readable: 40) == ["Dana"])
        check("most often first", CallPeople.choose(["Sam": 20, "Dana": 40], readable: 40) == ["Dana", "Sam"])
        check("one sighting isn't enough", CallPeople.choose(["Dana": 1], readable: 1) == [])

        // Naming the other speaker.
        let call = "[00:01] Kai: Hi there.\n[00:03] Speaker 2: Hello. Speaker 2: is a phrase here.\n[00:09] Kai: Good."
        check("one other voice and one name: named", MeetingTranscript.nameTheOther(call, you: "Kai", people: ["Dana Cruz"])
              == "[00:01] Kai: Hi there.\n[00:03] Dana Cruz: Hello. Speaker 2: is a phrase here.\n[00:09] Kai: Good.")
        check("two names: left alone", MeetingTranscript.nameTheOther(call, you: "Kai", people: ["Dana", "Sam"]) == nil)
        check("no names: left alone", MeetingTranscript.nameTheOther(call, you: "Kai", people: []) == nil)
        let group = call + "\n[00:12] Speaker 3: Me too."
        check("two other voices: left alone", MeetingTranscript.nameTheOther(group, you: "Kai", people: ["Dana"]) == nil)
        check("in person (no you): left alone", MeetingTranscript.nameTheOther(call, you: "", people: ["Dana"]) == nil)
        let renamed = call.replacingOccurrences(of: "Speaker 2:", with: "Sam:")
        check("someone you already named: left alone", MeetingTranscript.nameTheOther(renamed, you: "Kai", people: ["Dana"]) == nil)
        check("speakers in order", MeetingTranscript.speakers(in: group) == ["Kai", "Speaker 2", "Speaker 3"])

        // Reading a window: only the call, never chat or what's typed.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()  // accessibility isn't served until then
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        let root = SpeakerProbeTest.Part(frame: window.contentLayoutRect)
        window.contentView = root
        let tile = SpeakerProbeTest.part("", "participant-tile", in: root)
        _ = SpeakerProbeTest.part("More options for Dana Cruz", "", in: tile, role: .button)
        _ = SpeakerProbeTest.part("More options for Kai Kaushik", "", in: root, role: .button)
        let chat = SpeakerProbeTest.part("Chat messages", "chat-panel", in: root)
        _ = SpeakerProbeTest.part("More options for Secret Person", "", in: chat, role: .button)
        let field = SpeakerProbeTest.part("Search", "field", in: root, role: .textField)
        field.setAccessibilityValue("More options for Typed Person")
        let elsewhere = SpeakerProbeTest.part("Sidebar", "sidebar", in: root)
        _ = SpeakerProbeTest.part("View Outside Person's profile", "", in: elsewhere)
        let huddle = SpeakerProbeTest.part("", "p-huddle_grid", in: root)
        _ = SpeakerProbeTest.part("View Sam Lee's profile", "", in: huddle)
        window.orderFrontRegardless()

        func read(_ scope: CallWindow.Scope) -> Set<String> {
            var found = Set<String>(), visited = 0
            CallPeople.people(in: AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier), scope: scope,
                              deadline: Date().addingTimeInterval(5), found: &found, visited: &visited)
            return found
        }
        let all = read(.all)
        check("the window can be read (Accessibility allowed for this binary)", !all.isEmpty)
        check("whole window: the people", all.isSuperset(of: ["Dana Cruz", "Kai Kaushik", "Sam Lee"]))
        check("never inside a chat panel", !all.contains("Secret Person"))
        check("never what's typed in a field", !all.contains("Typed Person"))
        let parts = read(.callParts)
        check("call parts only: the huddle, not the sidebar", parts.contains("Sam Lee") && !parts.contains("Outside Person"))

        print(failed == 0 ? "PASS" : "FAILED \(failed)")
        exit(failed == 0 ? 0 : 1)
    }
}
#endif
