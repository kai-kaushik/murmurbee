@preconcurrency import AVFoundation
import AppKit
import AudioToolbox
import CoreAudio

/// Records a call into two 16 kHz mono files in `dir`: mic.wav (you) and call.wav (everything the Mac plays, through
/// a Core Audio process tap, which is everyone else). Both are written against one clock, with silence filling any
/// gap, so they stay aligned to the sample even if a device changes mid-call.
final class MeetingRecorder: @unchecked Sendable {
    static let rate = 16_000.0

    /// One channel's file. Written from its audio thread, read by the once-a-second status check.
    final class Track: @unchecked Sendable {
        private let lock = NSLock()
        private var file: AVAudioFile?
        private var converter: AVAudioConverter?
        private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        private let start: Double
        private var frames: Int64 = 0
        private var lastSound: Date?
        private var lastWrite: Date?
        private var mixed = 0

        init(_ url: URL, start: Double) throws {
            self.start = start
            file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
        }

        func write(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            guard let file, buffer.frameLength > 0 else { return }
            lastWrite = Date()
            let mono = MicMix.mono(buffer)
            mixed = mono === buffer ? 0 : Int(buffer.format.channelCount)
            let buffer = mono
            if converter?.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: format)
                converter?.downmix = true
            }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * rate / buffer.format.sampleRate) + 32
            guard let converter, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
            var fed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, out.frameLength > 0, let samples = out.floatChannelData?[0] else { return }
            if hostTime != 0 {
                let due = Int64((AVAudioTime.seconds(forHostTime: hostTime) - start) * rate)
                if due - frames > Int64(rate / 10) { pad(file, Int(due - frames)) }
            }
            try? file.write(from: out)
            frames += Int64(out.frameLength)
            // Sound means a level speech would have (above -50 dBFS), not just any non-zero sample: some apps keep
            // playing near-silence, which would otherwise look like a call that never ends.
            var sum: Float = 0
            for i in 0..<Int(out.frameLength) { sum += samples[i] * samples[i] }
            if (sum / Float(out.frameLength)).squareRoot() > 0.003 { lastSound = Date() }
        }

        private func pad(_ file: AVAudioFile, _ count: Int) {
            guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)) else { return }
            var left = count
            while left > 0 {
                silence.frameLength = AVAudioFrameCount(min(left, Int(rate)))
                memset(silence.floatChannelData![0], 0, Int(silence.frameLength) * MemoryLayout<Float>.size)
                try? file.write(from: silence)
                left -= Int(silence.frameLength)
                frames += Int64(silence.frameLength)
            }
        }

        var heard: Date? { lock.lock(); defer { lock.unlock() }; return lastSound }
        /// When audio last arrived at all, silent or not: a channel that stops arriving has lost its device.
        var written: Date? { lock.lock(); defer { lock.unlock() }; return lastWrite }
        /// How many unnamed channels were last mixed into one by MicMix; 0 when the input needed no mixing.
        var mixedFrom: Int { lock.lock(); defer { lock.unlock() }; return mixed }
        /// Closing the file finalises its WAV header.
        func close() { lock.lock(); file = nil; lock.unlock() }
    }

    /// All device work (starting, restarting and stopping both channels, and the once-a-second check) runs on this
    /// queue, never on the main thread, so a device that hangs or an AVAudioEngine call that raises can only hold up
    /// its own channel, never the meeting clock or the Stop button. The properties below `shared` belong to it.
    private let work = DispatchQueue(label: "murmurbee.recorder", qos: .userInitiated)

    /// What other threads read, under `lock`.
    private struct Shared {
        var mic: Track?, call: Track?
        var micRestarts = 0, callRestarts = 0
        var checkQueued = false
        var busy: (what: String, since: Date, warned: Bool)?
        var notes = 0
    }
    private let lock = NSLock()
    private var shared = Shared()
    private func with<T>(_ change: (inout Shared) -> T) -> T { lock.lock(); defer { lock.unlock() }; return change(&shared) }
    private let log: @Sendable (String) -> Void

    private var engine: AVAudioEngine?
    private var micDevice: AudioDeviceID?
    private var observer: NSObjectProtocol?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var output = AudioObjectID(kAudioObjectUnknown)
    private var tapRate = 0.0, tapChannels: UInt32 = 0
    private var micChecked = Date(), callChecked = Date()
    private var pinMic = true
    private var micRestartTimes: [Date] = []
    private var mixedNoted = 0
#if DEBUG
    private var raiseOnNextRestart = false
#endif

    /// `log` gets one line per thing the devices did (restarts and why, anything slow or failed), for meetings.log.
    init(log: @escaping @Sendable (String) -> Void = { MeetingPipeline.log("recording: " + $0) }) {
        self.log = log
    }

    /// When the call audio last had sound in it; nil until it first does. macOS gives silence, not an error,
    /// when System Audio Recording isn't allowed, so this is also how a missing permission shows up.
    var callHeard: Date? { with { $0.call }?.heard }
    /// When the mic last picked up sound at speaking level.
    var micHeard: Date? { with { $0.mic }?.heard }
    /// How often each channel had to be started again during this recording (for the meeting log).
    var micRestarts: Int { with { $0.micRestarts } }
    var callRestarts: Int { with { $0.callRestarts } }

    /// `device` nil = system default input. Returns once the mic is running (the call audio is optional).
    func start(in dir: URL, device: AudioDeviceID?) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let t0 = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let call = try Track(dir.appendingPathComponent("call.wav"), start: t0)
        let mic = try Track(dir.appendingPathComponent("mic.wav"), start: t0)
        try await onWork("starting") { [self] in
            with { $0 = Shared(mic: mic, call: call) }
            micDevice = device
            micChecked = Date(); callChecked = Date()
            pinMic = true; micRestartTimes = []; mixedNoted = 0
            try startMic()
            do { try startCall() } catch { note("call audio unavailable: \(error.localizedDescription)") }  // the mic alone still gives notes
        }
    }

    private func onWork(_ what: String, _ body: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            work.async { [self] in done.resume(with: Result { try timed(what, body) }) }
        }
    }

    /// Runs device work, noting it if it took more than a second.
    private func timed<T>(_ what: String, _ body: () throws -> T) rethrows -> T {
        let began = Date()
        with { $0.busy = (what, began, false) }
        defer {
            with { $0.busy = nil }
            let took = Date().timeIntervalSince(began)
            if took > 1 { note(String(format: "%@ took %.1f s", what, took)) }
        }
        return try body()
    }

    /// At most 40 lines a recording, so a device that keeps failing can't fill the log.
    private func note(_ line: String) {
        guard with({ $0.notes += 1; return $0.notes <= 40 }) else { return }
        NSLog("MurmurBee: \(line)")
        log(line)
    }

    /// One engine for the whole recording. A new engine per restart starts on the system's default route and has to
    /// be moved to the wanted device again, and moving it is itself a configuration change, which stops the engine
    /// and asks for another restart: on 2 Dec that went round 891 times in a 4.5-minute recording and the mic file
    /// stayed empty. (A fresh engine is only made after one raised an exception, as it may be left half set up.)
    private func startMic() throws {
        let engine = AVAudioEngine()
        self.engine = engine
        // Plugging in a headset or changing the default input stops the engine; pick the mic up again.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: nil) { [weak self] _ in
            guard let self else { return }
            work.async { self.timed("restarting the mic") { self.restartMic("device changed") } }
        }
        try runMic(engine)
    }

    /// Starts, or starts again, the engine it is given. The device is only set when the engine isn't on it already,
    /// and never for the system default, which the engine follows by itself.
    private func runMic(_ engine: AVAudioEngine) throws {
        let track = with { $0.mic }
        var keepTap = false
#if DEBUG
        keepTap = raiseOnNextRestart  // a second tap on the bus raises, as on 10 Dec
        raiseOnNextRestart = false
#endif
        try ObjCException.catching {
            let input = engine.inputNode
            if !keepTap { input.removeTap(onBus: 0) }
            engine.stop()
            if pinMic, var want = micDevice, want != AudioDevices.systemDefaultInput(), let unit = input.audioUnit {
                var current = AudioDeviceID(0)
                var size = UInt32(MemoryLayout<AudioDeviceID>.size)
                AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &current, &size)
                if current != want {
                    AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                         &want, UInt32(MemoryLayout<AudioDeviceID>.size))
                }
            }
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {  // no usable input right now; a tap would raise
                throw NSError(domain: "MeetingRecorder", code: -2, userInfo: [NSLocalizedDescriptionKey: "no microphone format"])
            }
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, time in
                track?.write(buffer, hostTime: time.isHostTimeValid ? time.hostTime : 0)
            }
            engine.prepare()
            try engine.start()
        }
    }

    private func stopMic() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let engine { _ = try? ObjCException.catching { engine.inputNode.removeTap(onBus: 0); engine.stop() } }
        engine = nil
    }

    /// After a device change, or when `check` sees no audio arriving. Never more than 5 times in 10 s: if a chosen
    /// device keeps upsetting the engine it is given up for the system default, which is better than no mic.
    private func restartMic(_ reason: String) {
        guard with({ $0.mic }) != nil else { return }
        let now = Date()
        micChecked = now
        micRestartTimes = micRestartTimes.filter { now.timeIntervalSince($0) < 10 } + [now]
        if micRestartTimes.count > 5 {
            guard pinMic, micDevice != nil else { return }  // `check` tries again in a few seconds
            note("the chosen microphone keeps restarting; using the default input")
            pinMic = false
            micRestartTimes = []
            stopMic()
        }
        let n = with { $0.micRestarts += 1; return $0.micRestarts }
        note("mic restarted (\(reason)), \(n) so far")
        do {
            if let engine { try runMic(engine) } else { try startMic() }
        } catch {
            note("microphone lost: \(error.localizedDescription)")
            if (error as NSError).domain == ObjCException.domain { stopMic() }  // a fresh engine next time
        }
    }

    private static func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else {
            throw NSError(domain: "MeetingRecorder", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "\(what) failed: \(status)"])
        }
    }

    private static func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) throws -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value), "read property \(selector)")
        return value
    }

    private static func defaultOutput() throws -> AudioObjectID {
        try property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, AudioObjectID(0))
    }

    private func startCall() throws {
        // Every process's output. MurmurBee's own chimes are in there too, but they're short and aren't speech.
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try Self.check(AudioHardwareCreateProcessTap(description, &tapID), "create process tap")

        var asbd = try Self.property(tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        guard let format = AVAudioFormat(streamDescription: &asbd) else { throw NSError(domain: "MeetingRecorder", code: -1) }
        tapRate = asbd.mSampleRate
        tapChannels = asbd.mChannelsPerFrame

        output = try Self.defaultOutput()
        let outputUID = try Self.property(output, kAudioDevicePropertyDeviceUID, "" as CFString) as String
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MurmurBee call tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        try Self.check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "create aggregate device")

        let track = with { $0.call }
        let queue = DispatchQueue(label: "murmurbee.call-tap", qos: .userInteractive)
        try Self.check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { _, input, inputTime, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
            track?.write(buffer, hostTime: inputTime.pointee.mHostTime)
        }, "create IO proc")
        try Self.check(AudioDeviceStart(aggregateID, procID), "start call tap")
    }

    private func stopCall() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    /// Once a second while recording, from the main thread; the check itself runs on `work`. If the last one hasn't
    /// finished, this one is skipped, and a check stuck for over 10 s is noted once.
    func followOutput() {
        let (queued, stuck) = with { s -> (Bool, String?) in
            let queued = s.checkQueued
            s.checkQueued = true
            guard let busy = s.busy, !busy.warned, Date().timeIntervalSince(busy.since) > 10 else { return (queued, nil) }
            s.busy?.warned = true
            return (queued, busy.what)
        }
        if let stuck { note("\(stuck) has not come back after 10 s") }
        guard !queued else { return }
        work.async { [self] in
            timed("checking the devices") { check() }
            with { $0.checkQueued = false }
        }
    }

    /// The tap follows one output device, so a change (headphones, a monitor unplugged) needs a new one, and so does
    /// the same device changing its format (a Bluetooth headset going in or out of call mode), or the tap's audio
    /// would be read at the wrong rate. A channel whose audio has stopped arriving for 3 s is started again too:
    /// without that, one failed restart left the rest of the call without it.
    private func check() {
        let now = Date()
        let (mic, call) = with { ($0.mic, $0.call) }
        if let mic, now.timeIntervalSince(max(mic.written ?? .distantPast, micChecked)) > 3 { restartMic("no audio for 3 s") }
        // Worth knowing afterwards: in this mode your voice may come in much quieter (M17).
        if let n = mic?.mixedFrom, n != mixedNoted {
            mixedNoted = n
            note(n > 0 ? "mic is \(n) unnamed channels (a calling app's voice processing), mixed into one" : "mic back to normal")
        }
        guard let call else { return }
        var reason: String?
        if let current = try? Self.defaultOutput(), current != output {
            reason = "output device changed"
        } else if tapID != kAudioObjectUnknown,
                  let asbd = try? Self.property(tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription()),
                  asbd.mSampleRate != tapRate || asbd.mChannelsPerFrame != tapChannels {
            reason = "output format changed"
        } else if now.timeIntervalSince(max(call.written ?? .distantPast, callChecked)) > 3 {
            reason = "no audio for 3 s"
        }
        guard let reason else { return }
        callChecked = now
        let n = with { $0.callRestarts += 1; return $0.callRestarts }
        note("call audio restarted (\(reason)), \(n) so far")
        stopCall()
        do { try startCall() } catch { note("call audio lost: \(error.localizedDescription)") }
    }

    /// Closes both files at once, which finalises them whatever the devices are doing, then lets the devices go.
    func stop() {
        let (mic, call) = with { s in
            defer { s.mic = nil; s.call = nil }
            return (s.mic, s.call)
        }
        mic?.close()
        call?.close()
        work.async { [self] in timed("stopping") { stopMic(); stopCall() } }
    }

#if DEBUG
    /// For --recorder-fault-test: the next mic restart leaves the old tap on the bus, so AVAudioEngine raises.
    func raiseOnRestartForTest() {
        work.async { [self] in
            raiseOnNextRestart = true
            timed("restarting the mic") { restartMic("test") }
        }
    }
#endif
}

/// Who else is using a microphone right now, which is how a call shows up whatever app or website it's in.
enum CallDetector {
    struct App: Equatable, Sendable {
        let bundle: String
        let name: String
    }

    /// Mic users that aren't calls: Apple's own services, dictation apps (a long dictation isn't a meeting) and other
    /// note-takers (Granola listening is Granola taking notes, not a call in Granola). Matched as prefixes, because
    /// the process holding the mic is often a helper ("com.granola.app.helper").
    private static let appleCalls = ["com.apple.FaceTime", "com.apple.avconferenced", "com.apple.WebKit", "com.apple.Safari"]
    private static let notCalls = ["com.electron.wispr-flow", "com.superduper.superwhisper", "com.goodsnooze.MacWhisper",
                                   "com.granola.app"]

    // MARK: Is it a call?

    /// Apps whose use of the mic is a call. Matched as bundle-id prefixes.
    static let callApps = [
        "us.zoom.xos", "com.microsoft.teams", "com.tinyspeck.slackmacgap", "com.apple.FaceTime", "com.apple.avconferenced",
        "com.cisco.webexmeetingsapp", "Cisco-Systems.Spark", "com.webex.meetingmanager", "com.hnc.Discord",
        "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "org.whispersystems.signal-desktop", "com.skype.skype",
        "com.logmein.GoToMeeting", "com.logmein.goto", "com.ringcentral.glip", "com.bluejeansnet.Blue", "app.tuple.app",
        "co.around.Around", "com.pop.pop.app",
    ]

    /// Browsers: (prefix of the process holding the mic, prefix of the app whose windows to read).
    static let browsers = [
        ("com.google.Chrome", "com.google.Chrome"), ("com.apple.WebKit", "com.apple.Safari"),
        ("com.apple.Safari", "com.apple.Safari"), ("company.thebrowser.", "company.thebrowser."),
        ("com.microsoft.edgemac", "com.microsoft.edgemac"), ("com.brave.Browser", "com.brave.Browser"),
        ("org.mozilla.firefox", "org.mozilla.firefox"), ("com.vivaldi.Vivaldi", "com.vivaldi.Vivaldi"),
        ("com.operasoftware.Opera", "com.operasoftware.Opera"), ("ai.perplexity.comet", "ai.perplexity.comet"),
        ("com.openai.atlas", "com.openai.atlas"), ("app.zen-browser.zen", "app.zen-browser.zen"),
        ("org.chromium.Chromium", "org.chromium.Chromium"),
    ]

    /// The mic user as a call to offer notes on, or nil when it isn't one. A calling app always is. A browser only
    /// when one of its tabs is a meeting, because a browser's mic is as often an AI voice chat or a voice recorder;
    /// the call is then named after the service ("Google Meet"). Anything else using the mic isn't a call.
    /// Reading tab titles needs Accessibility; without it a browser is offered as before.
    static func asCall(_ app: App) -> App? {
        if let family = browsers.first(where: { app.bundle.hasPrefix($0.0) })?.1 {
            guard AXIsProcessTrusted() else { return app }
            guard let service = pages.service(in: family) else { return nil }
            return App(bundle: app.bundle, name: service)
        }
        return callApps.contains(where: app.bundle.hasPrefix) ? app : nil
    }

    /// The meeting service a window or tab title belongs to, if any.
    static func meetingService(title: String) -> String? {
        let t = title.lowercased()
        if t.hasPrefix("meet -") || t.hasPrefix("meet –") || t.hasPrefix("meet —") || t.hasPrefix("google meet") { return "Google Meet" }
        if t.contains("microsoft teams") { return "Microsoft Teams" }
        if t.contains("zoom"), t.contains("meeting") || t.contains("webinar") || t.hasPrefix("zoom") { return "Zoom" }
        if t.contains("webex") { return "Webex" }
        if t.contains("whereby") { return "Whereby" }
        if t.contains("jitsi meet") { return "Jitsi" }
        if t.contains("huddle"), t.contains("slack") { return "Slack" }
        if t.contains("gotomeeting") || t.contains("goto meeting") { return "GoTo" }
        if t.contains("bluejeans") { return "BlueJeans" }
        if t.contains("ringcentral") { return "RingCentral" }
        return nil
    }

    /// Window titles (each window's front tab) and tab titles of the running apps whose bundle id starts with
    /// `family`, through Accessibility. A tab is a radio button in the tab strip (Chrome, Safari, Edge, Brave); page
    /// content is never read.
    static func titles(in family: String) -> (windows: [String], tabs: [String]) {
        var windows: [String] = [], tabs: [String] = []
        func attr<T>(_ e: AXUIElement, _ name: String) -> T? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v as? T : nil
        }
        func walk(_ e: AXUIElement, _ depth: Int, _ budget: inout Int) {
            guard depth <= 8, budget > 0 else { return }
            budget -= 1
            let role: String = attr(e, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" { return }
            if role == "AXRadioButton" || role == "AXTab" || (attr(e, kAXSubroleAttribute) as String?) == "AXTabButton" {
                if let t: String = attr(e, kAXTitleAttribute) ?? attr(e, kAXDescriptionAttribute), !t.isEmpty { tabs.append(t) }
                return
            }
            for child in (attr(e, kAXChildrenAttribute) as [AXUIElement]?) ?? [] { walk(child, depth + 1, &budget) }
        }
        for app in NSWorkspace.shared.runningApplications
        where (app.bundleIdentifier ?? "").hasPrefix(family) && !(app.bundleIdentifier ?? "").lowercased().contains("helper") {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.5)
            for window in (attr(ax, kAXWindowsAttribute) as [AXUIElement]?) ?? [] {
                if let t: String = attr(window, kAXTitleAttribute), !t.isEmpty { windows.append(t) }
                var budget = 600
                walk(window, 0, &budget)
            }
        }
        return (windows, tabs)
    }

    /// Chrome and its relatives say in a tab's accessible name when the tab is using the mic or camera
    /// ("… - Microphone recording", "… - Camera and microphone recording").
    static func isRecording(tab title: String) -> Bool {
        title.range(of: #" - [A-Za-z ]*recording\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The meeting a browser is in, if any. When the browser marks which tabs are using the mic, only those count:
    /// a Meet tab left open in the background doesn't make an AI voice chat in another tab a call. Otherwise it
    /// goes by the tab in front of each window.
    static func meeting(in family: String) -> String? {
        let (windows, tabs) = titles(in: family)
        let recording = tabs.filter(isRecording(tab:))
        return (recording.isEmpty ? windows : recording).lazy.compactMap(meetingService).first
    }

    /// The last look at each browser's tabs, refreshed off the main thread: walking a browser's windows can take a
    /// moment, and this is asked once a second while a browser holds the mic.
    private final class Pages: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String: (service: String?, at: Date)] = [:]
        private var looking: Set<String> = []

        func service(in family: String) -> String? {
            lock.lock()
            defer { lock.unlock() }
            let last = seen[family]
            if last.map({ Date().timeIntervalSince($0.at) > 3 }) ?? true, !looking.contains(family) {
                looking.insert(family)
                DispatchQueue.global(qos: .utility).async {
                    let service = CallDetector.meeting(in: family)
                    self.lock.lock()
                    self.seen[family] = (service, Date())
                    self.looking.remove(family)
                    self.lock.unlock()
                }
            }
            // A look older than 10 s says nothing about now (the mic was let go and taken again since).
            guard let last, Date().timeIntervalSince(last.at) < 10 else { return nil }
            return last.service
        }
    }
    private static let pages = Pages()

    static func appsUsingMicrophone() -> [App] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        return ids.compactMap { id -> App? in
            var running: UInt32 = 0
            guard read(id, kAudioProcessPropertyIsRunningInput, &running), running != 0 else { return nil }
            var pid: pid_t = 0
            guard read(id, kAudioProcessPropertyPID, &pid), pid != me else { return nil }
            var value: Unmanaged<CFString>?
            let bundle = read(id, kAudioProcessPropertyBundleID, &value) ? (value?.takeRetainedValue() as String? ?? "") : ""
            if bundle.hasPrefix("com.apple."), !appleCalls.contains(where: bundle.hasPrefix) { return nil }
            if notCalls.contains(where: bundle.hasPrefix) { return nil }
            return App(bundle: bundle, name: name(pid: pid, bundle: bundle))
        }
    }

    private static func read<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr
    }

    /// The app you'd recognise, not the process holding the mic. Browsers and Electron apps capture through a helper
    /// that lives inside the app ("Google Chrome.app/…/Google Chrome Helper (Aperitif).app"), so the name comes from
    /// the outermost .app on the process's path, and failing that from the app its bundle id belongs to.
    private static func name(pid: pid_t, bundle: String) -> String {
        if bundle.hasPrefix("com.apple.WebKit") { return "Safari" }
        if bundle == "com.apple.avconferenced" { return "FaceTime" }
        if bundle == "us.zoom.xos" { return "Zoom" }
        var buffer = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0, let name = appName(path: String(cString: buffer)) { return name }
        if let url = NSRunningApplication(processIdentifier: pid)?.bundleURL, let name = appName(path: url.path) { return name }
        var id = bundle
        while !id.isEmpty {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id), let name = appName(path: url.path) {
                return name
            }
            guard let dot = id.lastIndex(of: ".") else { break }
            id = String(id[..<dot])
        }
        return ""
    }

    /// "Google Chrome" for any path inside Google Chrome.app, however deep. nil when the path isn't inside an app.
    static func appName(path: String) -> String? {
        let parts = path.components(separatedBy: "/")
        guard let i = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        let name = String(parts[i].dropLast(4)).components(separatedBy: " Helper")[0]
        return name.isEmpty ? nil : name
    }
}
