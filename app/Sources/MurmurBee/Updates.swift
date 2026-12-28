import Foundation
import Observation
import Sparkle

/// The app's one Sparkle updater (feed and public key are in Info.plist). Used by the menu-bar menu, the MurmurBee
/// menu and the Updates page, which shows what the last check found.
@MainActor
@Observable
final class Updates: NSObject, SPUUpdaterDelegate {
    static let shared = Updates()
    static var controller: SPUStandardUpdaterController { shared.controller }

    /// The newer version the last check found, if any (shown on the Updates page and as a dot in the sidebar).
    var available: String?
    var lastChecked: Date?
    @ObservationIgnored private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)

    override private init() {
        super.init()
        lastChecked = controller.updater.lastUpdateCheckDate
    }

    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    static func checkNow() { controller.checkForUpdates(nil) }
    static var automatic: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }
    /// Downloads in the background and installs when MurmurBee next quits.
    static var installAutomatically: Bool {
        get { controller.updater.automaticallyDownloadsUpdates }
        set { controller.updater.automaticallyDownloadsUpdates = newValue }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        available = item.displayVersionString
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        available = nil
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        lastChecked = updater.lastUpdateCheckDate
    }
}

/// What changed in each version, shown on the Updates page. Add the new version's lines with each release.
@MainActor
enum ReleaseNotes {
    static let byVersion: [String: [String]] = [
        "0.1.17": [
            "On a group call, MurmurBee can now put names on the voices by itself, by noticing who the call's window marks as speaking. When it isn't sure, a voice stays \"Speaker 2\" and you can click it to pick a name. Works with Google Meet in English, Slack huddles and WhatsApp, as long as the call's window is open.",
            "Who was speaking when is kept on your Mac with the recording, and deleted with it once the transcript is made.",
            "Your side of WhatsApp calls was missing from the transcript when you used your Mac's own microphone. It's recorded now, and dictating during a call like that works too.",
            "If your microphone picks up nothing on a call, the notes no longer give the other person's words to you.",
            "An AI assistant that joins a call as a guest is no longer listed as one of the people.",
        ],
        "0.1.16": [
            "On a call with one other person, the transcript and notes can now use their name instead of \"Speaker 2\". On a group call, click a speaker's name and pick from the people who were there. Works with Google Meet in English, Slack huddles and WhatsApp, as long as the call's window is open.",
            "To do that, MurmurBee looks at the call's own window while it records and keeps only the names, on your Mac. It skips chat and anything you type, and it needs the Accessibility permission you already gave it.",
            "If your Mac is short of memory when a meeting ends, the standard model writes the notes instead of the bigger one, so they don't take many minutes. MurmurBee tells you when it does that.",
        ],
        "0.1.15": [
            "Connect Claude, Codex or another AI assistant to MurmurBee, and it can read your meetings and dictations to answer questions about them. It runs on your Mac and can only read. Settings shows how, and has a switch to turn it off.",
            "The meeting clock could stop at 0:00 and your side of the call go unrecorded. Recording now carries on when your microphone or speakers misbehave mid-call.",
            "A meeting no longer fails when MurmurBee can't tell the voices apart. You get the transcript, without speaker names.",
            "Pressing the dictation key again straight after letting go could make MurmurBee quit. It doesn't any more.",
            "If your microphone won't start, that dictation fails on its own and the next one works, instead of MurmurBee quitting.",
            "MurmurBee won't open a second copy of itself.",
        ],
        "0.1.14": [
            "Your side of a call could be missing from the transcript. The microphone now records for the whole call.",
            "MurmurBee offers to take notes only on real calls: calling apps like Zoom, Teams and FaceTime, or a meeting open in your browser. Talking to an AI chat or recording a voice note no longer brings up the offer.",
            "Dictation keeps working while meeting notes are being written. The notes wait until you've finished.",
            "Dictating while your personal model trains no longer stops the training.",
            "The offer to take notes is a small card: Start or Not now.",
            "Your words are no longer dropped from the transcript when the other person's line is noisy.",
        ],
        "0.1.13": [
            "Meetings name themselves from what was discussed, once the notes are written. A name you've typed is never changed.",
            "Hover over a meeting's name to see the pencil, then click to rename it.",
            "Move the recording bar anywhere by its grip. Let go near the edge of the screen and it snaps there, and it stays where you put it.",
            "Writing notes leaves less memory in use afterwards.",
            "A meeting's full name now shows above its tabs. Copy, rewrite and delete are icons on the tab row.",
            "Fix a name after dictating and it's added to your dictionary as soon as you click away or send, or after 4 seconds, instead of always waiting.",
        ],
        "0.1.12": [
            "Copy a meeting's whole transcript in one click from the Transcript tab.",
            "Click a speaker's name in the transcript to rename them. The notes pick up the new name too.",
            "Each tab shows only its own actions, and Delete is now a trash icon.",
            "Links in meeting notes show as plain text, so nothing from a call can be opened by a click.",
        ],
        "0.1.11": [
            "Meeting notes, all on your Mac. MurmurBee offers to take notes when a call starts, and no bot joins.",
            "It works out who said what, then writes a summary, action items and decisions. The recording is deleted once the transcript is made.",
            "Anything you type during the call is kept word for word under Your notes.",
        ],
        "0.1.10": [
            "MurmurBee opens when you log in, so it's ready after a restart. Turn it off in Settings, General.",
            "Learning from your edits is always on. It happens on this Mac, like everything else.",
            "You can choose to share anonymous weekly word counts, never your words. Off unless you say yes.",
        ],
        "0.1.9": [
            "Updates has its own page in the sidebar, with what's new in each version.",
            "A short tour after setup: speak a list, go hands-free, move the bar. Find it again in the MurmurBee menu.",
            "Lists spoken as \"Firstly…. Secondly…. And thirdly…\" become numbered lists too.",
            "Install and Relaunch now works even with Settings open.",
        ],
        "0.1.8": [
            "The hands-free hint floats above the flow bar for a moment, then fades.",
        ],
        "0.1.7": [
            "Spoken lists (\"first…, second…, third…\") become numbered lists.",
            "Double fn and double right Option no longer also start Apple Dictation or other apps.",
        ],
    ]
    static var current: [String] { byVersion[Updates.version] ?? [] }
}
