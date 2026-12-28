#if DEBUG
import AppKit
import ApplicationServices

/// Checks the names read from a call's window, on made-up labels and a made-up window of MurmurBee's own (never
/// another app's):  MurmurBee --people-test
@MainActor
enum CallPeopleTest {
    /// Runs the naming on a recorded call: `<dir>/speaking.json` (who was marked when) and `<dir>/words.json`
    /// ([{w, s, e, spk}]). Prints how many words of each voice went to which name:  MurmurBee --name-voices <dir> <you>
    static func replay(_ dir: URL, you: String) -> Never {
        struct Word: Decodable { var w: String, s: Double, e: Double, spk: String }
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("words.json")),
              let words = try? JSONDecoder().decode([Word].self, from: data) else { print("no words.json"); exit(1) }
        let before = words.map { MeetingWord(w: $0.w, s: $0.s, e: $0.e, spk: $0.spk) }
        let after = MeetingTranscript.nameVoices(before, marks: CallMark.load(from: dir), you: you)
        var counts: [String: Int] = [:]
        for (b, a) in zip(before, after) { counts["\(b.spk) -> \(a.spk)", default: 0] += 1 }
        for (k, n) in counts.sorted(by: { $0.key < $1.key }) { print("  \(k) (\(n) words)") }
        exit(0)
    }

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
        check("Claude as a guest isn't a person", !CallPeople.isPerson("Claude (Acme Homes)", you: you))
        check("people called Claude are", CallPeople.isPerson("Claude Martin", you: you) && CallPeople.isPerson("Claude", you: you)
              && CallPeople.isPerson("Claude (Guest)", you: you) && CallPeople.isPerson("Claude Martin (Acme)", you: you))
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

        // Naming each voice on a group call from who the window marked as speaking.
        func say(_ spk: String, _ from: Int, _ to: Int) -> [MeetingWord] {
            (from..<to).map { MeetingWord(w: "w\($0)", s: Double($0), e: Double($0) + 0.9, spk: spk) }
        }
        func marks(_ name: String, _ from: Int, _ to: Int) -> [CallMark] {
            stride(from: from, to: to, by: 2).map { CallMark(t: Double($0) + 0.5 + MeetingTranscript.markLag, name: name) }
        }
        func voices(_ words: [MeetingWord], _ m: [CallMark]) -> [String] {
            var out: [String] = []
            for w in MeetingTranscript.nameVoices(words, marks: m, you: "Kai") where !out.contains(w.spk) { out.append(w.spk) }
            return out
        }
        let talk = say("Kai", 0, 20) + say("Speaker 2", 20, 40) + say("Speaker 3", 40, 60)
        let seen = marks("", 0, 20) + marks("Dana", 20, 40) + marks("Sam", 40, 60)
        check("each voice gets its person", voices(talk, seen) == ["Kai", "Dana", "Sam"])
        check("nothing seen: left alone", voices(talk, []) == ["Kai", "Speaker 2", "Speaker 3"])
        check("too few sightings: left alone", voices(talk, marks("Dana", 20, 28)) == ["Kai", "Speaker 2", "Speaker 3"])
        check("a voice split between two people: left alone",
              voices(talk, marks("Dana", 20, 32) + marks("Sam", 32, 40) + marks("Sam", 40, 60)) == ["Kai", "Speaker 2", "Sam"])
        check("a voice that is mostly you: left alone", voices(talk, marks("", 20, 40)) == ["Kai", "Speaker 2", "Speaker 3"])
        check("one person heard as two voices: both theirs", voices(talk, marks("Dana", 20, 60)) == ["Kai", "Dana"])
        check("your lines are never renamed", voices(talk, marks("Dana", 0, 40)) == ["Kai", "Dana", "Speaker 3"])
        let over = say("Kai", 0, 20) + say("Speaker 2", 0, 20)
        check("sightings while two people talk don't count", voices(over, marks("Dana", 0, 20)) == ["Kai", "Speaker 2"])

        // The notes prompt when your mic picked up nothing.
        let yours = MeetingPrompt.notes(you: "Kai", vocab: [], typed: "", transcript: call)
        let notYours = MeetingPrompt.notes(you: "Kai", vocab: [], typed: "", transcript: "[00:01] Speaker 2: Hello.")
        check("notes prompt: your lines are yours", yours.contains("Kai's lines are labelled Kai") && !yours.contains("picked up nothing"))
        check("notes prompt: no lines of yours, none are yours", notYours.contains("none of the lines are Kai's")
              && !notYours.contains("Kai's lines are labelled Kai"))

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
        // The marks: Slack puts one inside the person's cell, Meet on the tile around the name.
        let talking = "p-huddle_peer_tile__overlay--active_speaker"
        let cell = SpeakerProbeTest.part("View Robin Hale's profile", "", in: huddle)
        _ = SpeakerProbeTest.part("", talking, in: cell)
        let meetTile = SpeakerProbeTest.part("", "x kssMZb", in: root)
        _ = SpeakerProbeTest.part("Jo Abbott", "", in: meetTile, role: .staticText)
        let unknownTile = SpeakerProbeTest.part("", "kssMZb", in: root)
        _ = SpeakerProbeTest.part("Not Seen Before", "", in: unknownTile, role: .staticText)
        let pair = SpeakerProbeTest.part("", "tiles", in: root)
        _ = SpeakerProbeTest.part("", talking, in: pair)
        _ = SpeakerProbeTest.part("More options for First One", "", in: pair, role: .button)
        _ = SpeakerProbeTest.part("More options for Second One", "", in: pair, role: .button)
        _ = SpeakerProbeTest.part("\u{200E}Nana is speaking", "CallUI_ParticipantAudioCell", in: root)
        let chatMark = SpeakerProbeTest.part("More options for Chat Person", "", in: chat)
        _ = SpeakerProbeTest.part("", talking, in: chatMark)
        window.orderFrontRegardless()

        func look(_ scope: CallWindow.Scope, seconds: Double = 5) -> CallPeople.Look {
            CallPeople.read(AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier), scope: scope,
                            known: ["Jo Abbott"], deadline: Date().addingTimeInterval(seconds))
        }
        func read(_ scope: CallWindow.Scope) -> Set<String> { look(scope).names }
        let all = read(.all)
        check("who is speaking: Slack, Meet and WhatsApp marks", look(.all).speaking == ["Robin Hale", "Jo Abbott", "Nana"])
        check("who is speaking, in the huddle only", look(.callParts).speaking.contains("Robin Hale"))
        check("a look that ran out of time names no speaker", look(.all, seconds: -1).speaking.isEmpty)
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
