import AVFoundation
import AppKit
import FluidAudio
import MLX
import ObjCTry
import os

final class TimeBox: @unchecked Sendable {
    private var start: Date?
    private let lock = NSLock()
    func startIfNeeded() -> Date { lock.lock(); defer { lock.unlock() }; if start == nil { start = Date() }; return start! }
}

// The personal-training helper the app launches (see PersonalTrainer): MurmurBee --train-personal <name> [--resume]
// Prints "P …" progress lines, then "R …" (result) or "E …" (error). Exit 2 = GPU fault, resumable.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--train-personal" {
    setvbuf(stdout, nil, _IOLBF, 0)
    signal(SIGUSR1, SIG_IGN); signal(SIGUSR2, SIG_IGN)
    let pauseSource = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .global())
    // @Sendable: these run on a background queue, so they must not inherit top-level code's main-actor isolation
    // (Swift 6 traps when a main-actor closure runs off the main thread, which killed training whenever you dictated).
    pauseSource.setEventHandler { @Sendable in PersonalTrainer.pause.set(true) }
    pauseSource.resume()
    let resumeSource = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .global())
    resumeSource.setEventHandler { @Sendable in PersonalTrainer.pause.set(false) }
    resumeSource.resume()
    print("P ready")  // the app sends pause/resume signals only after this, so none arrive before the handlers exist
    let user = CommandLine.arguments[2], resume = CommandLine.arguments.contains("--resume")
    Task {
        do {
            let o = try await PersonalTrainer.run(store: Store(), user: user, resume: resume) { p in
                switch p {
                case .preparing: print("P prep")
                case .checkingCurrent(let d, let t): print("P cur \(d) \(t)")
                case .training(let s, let n, let l): print("P train \(s) \(n) \(l.map { String($0) } ?? "")")
                case .checkingNew(let d, let t): print("P new \(d) \(t)")
                default: break
                }
            }
            print("R \(o.installed ? 1 : 0) \(o.currentWER) \(o.newWER) \(o.examples) \(o.heldOut) \(o.minutes)")
            exit(0)
        } catch let e as PersonalTrainer.TrainError {
            if case .gpu = e { print("E gpu \(e.localizedDescription)"); exit(2) }
            print("E error \(e.localizedDescription)"); exit(1)
        } catch {
            print("E error \(error.localizedDescription)"); exit(1)
        }
    }
    RunLoop.main.run()
}

// A short personal-training run that installs nothing:  MurmurBee --train-test <steps> <held-out>
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--train-test" {
    let steps = Int(CommandLine.arguments[2]) ?? 30, held = Int(CommandLine.arguments[3]) ?? 10
    Task {
        let t0 = Date()
        let trainStart = TimeBox()
        do {
            let o = try await PersonalTrainer.run(store: Store(), user: "Kai Kaushik", steps: steps, heldLimit: held,
                                                  install: false) { p in
                if case .training(let s, let n, let l) = p {
                    let start = trainStart.startIfNeeded()
                    print(String(format: "step %d/%d loss %.3f  (%.2f s/step)", s, n, l ?? -1,
                                 Date().timeIntervalSince(start) / Double(s)))
                }
            }
            print(String(format: "examples %d, held out %d, current WER %.3f, new WER %.3f, %.1f min total",
                         o.examples, o.heldOut, o.currentWER, o.newWER, Date().timeIntervalSince(t0) / 60))
        } catch { print("failed:", error.localizedDescription) }
        exit(0)
    }
    RunLoop.main.run()
}

// Read-only MCP server for assistants the user connects (Claude, Codex, …):  MurmurBee --mcp
// Reads only MurmurBee's own history (no mic, audio or Accessibility), so it belongs in release builds.
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--mcp" {
    MCPServer.run()
}

#if DEBUG
// Developer test modes, left out of release builds. The two below use the microphone and Accessibility, so in a
// release build any program could run them to borrow MurmurBee's permissions; they must stay debug-only.

// Records both channels for a few seconds, as a meeting would, and reports whether audio arrived (no speech
// recognition, nothing kept):  MurmurBee --record-test <dir> <seconds> [microphone UID]
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--record-test" {
    let a = CommandLine.arguments
    let dir = URL(fileURLWithPath: a[2]), seconds = Double(a[3]) ?? 8
    let recorder = MeetingRecorder()
    var lines: [String] = []
    do {
        let device = a.count > 4 ? AudioDevices.inputs().first(where: { $0.uid == a[4] })?.id : nil
        try startForTest(recorder, in: dir, device: device)
        let ticks = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in recorder.followOutput() }
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        ticks.invalidate()
        recorder.stop()
        for name in ["mic", "call"] {
            let url = dir.appendingPathComponent("\(name).wav")
            let frames = (try? AVAudioFile(forReading: url))?.length ?? 0
            lines.append(String(format: "%@ %.1f s of audio for %.0f s recorded", name, Double(frames) / MeetingRecorder.rate, seconds))
            if name == "mic" { try? FileManager.default.moveItem(at: url, to: dir.appendingPathComponent("mic.kept.wav")) }
            try? FileManager.default.removeItem(at: url)
        }
        lines.append("mic restarted \(recorder.micRestarts) times, call audio \(recorder.callRestarts)")
        let kept = dir.appendingPathComponent("mic.kept.wav")
        if let audio = try? AudioConverter().resampleAudioFile(kept) {
            let second = Int(MeetingRecorder.rate)
            let zero = stride(from: 0, to: max(0, audio.count - second + 1), by: second).map { s in audio[s..<s + second].contains { $0 != 0 } ? "." : "0" }
            lines.append(String(format: "mic: sound in %.0f%% of seconds; each second, 0 = exact silence: %@", MeetingPipeline.soundShare(audio) * 100, zero.joined()))
        }
        try? FileManager.default.removeItem(at: kept)
    } catch { lines.append("failed: \(error.localizedDescription)") }
    try? lines.joined(separator: "\n").write(to: dir.appendingPathComponent("record-test.txt"), atomically: true, encoding: .utf8)
    exit(0)
}

// M17: does another app's voice processing silence the mic for everyone else? (Both WhatsApp calls, 14 and 22, had a
// silent mic.) --mic-levels prints the loudest sample each second from a plain tap on the default mic; --vpio-hold
// holds the mic with voice processing on, as calling apps do. Run the second during the first. Nothing is kept.
//   MurmurBee --mic-levels <seconds>      MurmurBee --vpio-hold <seconds>
if CommandLine.arguments.count >= 3, ["--mic-levels", "--vpio-hold"].contains(CommandLine.arguments[1]) {
    let seconds = Double(CommandLine.arguments[2]) ?? 10, vpio = CommandLine.arguments[1] == "--vpio-hold"
    let engine = AVAudioEngine()
    let peak = OSAllocatedUnfairLock(initialState: Float(0))
    let chans = OSAllocatedUnfairLock(initialState: [Float]()), mixed = OSAllocatedUnfairLock(initialState: Float(0))
    let fixed = OSAllocatedUnfairLock(initialState: Float(0)), dictated = OSAllocatedUnfairLock(initialState: Float(0))
    do {
        if vpio {
            try engine.inputNode.setVoiceProcessingEnabled(true)
            // So a sound played to measure the mic isn't turned down by this process.
            engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let format = engine.inputNode.outputFormat(forBus: 0)
        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: MeetingRecorder.rate, channels: 1, interleaved: false)!
        let converter = AVAudioConverter(from: format, to: mono)!
        converter.downmix = true  // as MeetingRecorder.Track did before M17
        let dictationLike = AVAudioConverter(from: format, to: mono)!  // as Recorder (dictation) did before M17
        print("layout:", format.channelLayout.map { String($0.layoutTag) } ?? "none")
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { @Sendable buffer, _ in
            guard let data = buffer.floatChannelData else { return }
            var each = [Float](repeating: 0, count: Int(buffer.format.channelCount))
            for c in each.indices { for i in 0..<Int(buffer.frameLength) { each[c] = max(each[c], abs(data[c][i])) } }
            let top = each.max() ?? 0, perChannel = each
            peak.withLock { $0 = max($0, top) }
            chans.withLock { v in v = v.count == perChannel.count ? zip(v, perChannel).map { max($0, $1) } : perChannel }
            guard let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 4096) else { return }
            var fed = false
            converter.convert(to: out, error: nil) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buffer
            }
            var m: Float = 0
            if let o = out.floatChannelData?[0] { for i in 0..<Int(out.frameLength) { m = max(m, abs(o[i])) } }
            let own = MicMix.mono(buffer)
            var r: Float = 0
            if let o = own.floatChannelData?[0] { for i in 0..<Int(own.frameLength) { r = max(r, abs(o[i])) } }
            let plainOut = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 4096)!
            var fed2 = false
            dictationLike.convert(to: plainOut, error: nil) { _, status in
                if fed2 { status.pointee = .noDataNow; return nil }
                fed2 = true; status.pointee = .haveData; return buffer
            }
            var d: Float = 0
            if let o = plainOut.floatChannelData?[0] { for i in 0..<Int(plainOut.frameLength) { d = max(d, abs(o[i])) } }
            let (mm, rr, dd) = (m, r, d)
            mixed.withLock { $0 = max($0, mm) }
            fixed.withLock { $0 = max($0, rr) }
            dictated.withLock { $0 = max($0, dd) }
        }
        try engine.start()
        print(vpio ? "vpio on, \(format)" : "plain tap, \(format)")
    } catch { print("failed: \(error)"); exit(1) }
    let start = Date()
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
        let p = peak.withLock { v -> Float in defer { v = 0 }; return v }
        let db = { (x: Float) in String(format: "%.0f", 20 * log10(max(x, 1e-7))) }
        let c = chans.withLock { v -> [Float] in defer { v = [] }; return v }
        let m = mixed.withLock { v -> Float in defer { v = 0 }; return v }
        let f = fixed.withLock { v -> Float in defer { v = 0 }; return v }
        let dd = dictated.withLock { v -> Float in defer { v = 0 }; return v }
        print(String(format: "%@ %4.0f s  peak %6.1f dBFS", vpio ? "vpio " : "plain", Date().timeIntervalSince(start),
                     20 * log10(max(p, 1e-7))), " channels", c.map(db).joined(separator: " "), " converter downmix", db(m), " mixed by MicMix", db(f), " old dictation", db(dd))
        fflush(stdout)
    }
    RunLoop.main.run(until: start.addingTimeInterval(seconds))
    engine.stop()
    exit(0)
}

// Dictation's recorder for a few seconds: how many samples, and how many were exactly zero. Nothing is kept.
//   MurmurBee --dictation-levels <seconds>
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--dictation-levels" {
    let recorder = Recorder()
    do { try recorder.start() } catch { print("failed: \(error)"); exit(1) }
    RunLoop.main.run(until: Date().addingTimeInterval(Double(CommandLine.arguments[2]) ?? 3))
    let samples = recorder.snapshot(from: 0, to: recorder.count)
    recorder.stop()
    let zero = samples.filter { $0 == 0 }.count, peak = samples.map(abs).max() ?? 0
    print(String(format: "dictation: %.1f s, %d%% exact zeros, peak %.1f dBFS", Double(samples.count) / Recorder.sampleRate,
                 samples.isEmpty ? 100 : zero * 100 / samples.count, 20 * log10(max(peak, 1e-7))))
    exit(0)
}

/// MeetingRecorder.start is async; the test modes wait for it on the main run loop.
func startForTest(_ recorder: MeetingRecorder, in dir: URL, device: AudioDeviceID?) throws {
    let started = OSAllocatedUnfairLock<Result<Void, Error>?>(initialState: nil)
    Task {
        do { try await recorder.start(in: dir, device: device); started.withLock { $0 = .success(()) } }
        catch { started.withLock { $0 = .failure(error) } }
    }
    while started.withLock({ $0 }) == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    try started.withLock { $0 }!.get()
}

// What 10 Dec's frozen meeting clock was, done on purpose: an Objective-C exception raised in the once-a-second
// Timer, and one raised by AVAudioEngine during a mic restart. Records 12 s and reports whether the Timer kept
// firing and the mic kept recording afterwards (nothing kept):  MurmurBee --recorder-fault-test <dir>
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--recorder-fault-test" {
    let dir = URL(fileURLWithPath: CommandLine.arguments[2])
    let notes = OSAllocatedUnfairLock(initialState: [String]())
    let recorder = MeetingRecorder(log: { line in notes.withLock { $0.append(line) } })
    final class Seen: @unchecked Sendable { var fires = 0, caught: [String] = [] }  // main thread only
    let seen = Seen()
    var lines: [String] = []
    do {
        try startForTest(recorder, in: dir, device: nil)
        let ticks = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            seen.fires += 1
            let problem = MBTry {
                recorder.followOutput()
                if seen.fires == 2 { NSException(name: .genericException, reason: "test exception in the Timer", userInfo: nil).raise() }
                if seen.fires == 4 { recorder.raiseOnRestartForTest() }
            }
            if let problem { seen.caught.append("caught in the Timer: \(problem)") }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(12))
        ticks.invalidate()
        recorder.stop()
        lines += seen.caught
        lines.append("Timer fired \(seen.fires) times in 12 s")
        for name in ["mic", "call"] {
            let url = dir.appendingPathComponent("\(name).wav")
            let frames = (try? AVAudioFile(forReading: url))?.length ?? 0
            lines.append(String(format: "%@ %.1f s of audio for 12 s recorded", name, Double(frames) / MeetingRecorder.rate))
            try? FileManager.default.removeItem(at: url)
        }
        lines.append("mic restarted \(recorder.micRestarts) times, call audio \(recorder.callRestarts)")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))  // the recorder's own lines from stopping
        lines += notes.withLock { $0 }.map { "recorder: " + $0 }
    } catch { lines.append("failed: \(error.localizedDescription)") }
    try? lines.joined(separator: "\n").write(to: dir.appendingPathComponent("fault-test.txt"), atomically: true, encoding: .utf8)
    exit(0)
}

// What the call detector sees right now, written to a file:  MurmurBee --call-check <file> [titles]
// "titles" also lists the browser titles it read (to work out why a meeting wasn't recognised).
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--call-check" {
    var lines = ["accessibility \(AXIsProcessTrusted() ? "allowed" : "not allowed")"]
    for app in CallDetector.appsUsingMicrophone() {
        _ = CallDetector.asCall(app)  // starts the look at a browser's tabs
        Thread.sleep(forTimeInterval: 2)
        lines.append("mic in use by \(app.bundle) (\(app.name)): \(CallDetector.asCall(app).map { "a call, \($0.name)" } ?? "not a call")")
    }
    for family in ["com.google.Chrome", "com.apple.Safari", "company.thebrowser.", "com.microsoft.edgemac", "com.brave.Browser"] {
        let (windows, tabs) = CallDetector.titles(in: family)
        guard !windows.isEmpty || !tabs.isEmpty else { continue }
        let recording = tabs.filter(CallDetector.isRecording(tab:))
        lines.append("\(family): \(windows.count) windows, \(tabs.count) tabs, \(recording.count) using the mic or camera; meeting: \(CallDetector.meeting(in: family) ?? "none")")
        if CommandLine.arguments.count > 3 { lines += (windows.map { "  window: " + $0 } + recording.map { "  recording: " + $0 }).map { String($0.prefix(90)) } }
    }
    try? lines.joined(separator: "\n").write(toFile: CommandLine.arguments[2], atomically: true, encoding: .utf8)
    exit(0)
}

// Imports Wispr Flow's history into a scratch database twice (to check nothing is added twice); never touches the
// real history or dictionary:  MurmurBee --import-wispr-test <scratch.sqlite>
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--import-wispr-test" {
    let store = Store(path: CommandLine.arguments[2])
    Task {
        print("found:", WisprImport.scan().map { "\($0.dictations) dictations, \($0.words) words" } ?? "none")
        let t = Date()
        let a = try await WisprImport.run(into: store, writeDictionary: false) { _, _ in }
        print(String(format: "first run: %d dictations, %d words, %.1fs", a.dictations, a.words, Date().timeIntervalSince(t)))
        let b = try await WisprImport.run(into: store, writeDictionary: false) { _, _ in }
        print("second run: \(b.dictations) new dictations")
        for h in await store.history(limit: 3) { print("-", h.date, h.app, "|", h.text.prefix(70)) }
        exit(0)
    }
    RunLoop.main.run()
}

// Prints the weekly totals report for a history database without sending it:  MurmurBee --totals-check <history.sqlite>
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--totals-check" {
    let store = Store(path: CommandLine.arguments[2])
    Task { @MainActor in
        let u = await store.usage(since: Date().addingTimeInterval(-7 * 24 * 3600))
        print("first dictation:", u.first.map { "\($0)" } ?? "none")
        let props = WeeklyTotals.properties(u)
        for k in props.keys.sorted() { print(" ", k, "=", props[k]!) }
        exit(0)
    }
    RunLoop.main.run()
}

// Installs a cleanup model package the way first run does:  MurmurBee --fetch-model <url> <sha256> [name]
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--fetch-model" {
    let a = CommandLine.arguments
    let remote = ModelStore.Remote(name: a.count > 4 ? a[4] : ModelStore.general.name, url: URL(string: a[2])!,
                                   sha256: a[3])
    Task {
        do {
            let dir = try await ModelStore.download(remote) { p in print(String(format: "%.0f%%", p * 100)) }
            print("installed \(dir.path), rank \(ModelStore.rank(of: dir)); best now \(ModelStore.best()?.lastPathComponent ?? "none")")
            exit(0)
        } catch { print("failed: \(error.localizedDescription)"); exit(1) }
    }
    RunLoop.main.run()
}

// Headless check of both engines inside the real bundle:  MurmurBee --selftest <file.wav>
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--selftest" {
    let url = URL(fileURLWithPath: CommandLine.arguments[2])
    let transcriber = Transcriber(), cleaner = Cleaner()
    Task {
        do {
            var t = Date()
            try await transcriber.load()
            print(String(format: "parakeet loaded %.1fs", Date().timeIntervalSince(t)))
            t = Date()
            guard let dir = AppController.modelDir else { print("No cleanup model installed in \(ModelStore.directory.path)"); exit(1) }
            try await cleaner.load(from: dir)
            print(String(format: "cleaner loaded %.1fs", Date().timeIntervalSince(t)))
            let samples = try AudioConverter().resampleAudioFile(url)
            t = Date()
            let raw = try await transcriber.transcribe(samples)
            print(String(format: "asr %.0f ms: %@", Date().timeIntervalSince(t) * 1000, raw))
            t = Date()
            let (clean, path) = await cleaner.clean(raw, appName: "Claude", appType: "AI assistant prompt")
            print(String(format: "clean %.0f ms [%@]: %@", Date().timeIntervalSince(t) * 1000, path.rawValue, clean))
            exit(0)
        } catch {
            print("selftest failed: \(error)")
            exit(1)
        }
    }
    RunLoop.main.run()
}

// Runs the cleanup path on text exactly as the app does (model + tail repair + post-edits):
//   MurmurBee --clean-text <appName> <appType> <vocab;separated> <raw text>
if CommandLine.arguments.count >= 6, CommandLine.arguments[1] == "--clean-text" {
    let a = CommandLine.arguments
    let cleaner = Cleaner()
    Task {
        guard let dir = AppController.modelDir else { print("No cleanup model installed in \(ModelStore.directory.path)"); exit(1) }
        try await cleaner.load(from: dir)
        let vocab = a[4].split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) } + PostEdit.userNames
        let (out, path) = await cleaner.clean(a[5], appName: a[2], appType: a[3], vocab: vocab)
        let final = PostEdit.fixSignoff(PostEdit.snapNames(out, vocab: vocab), appType: a[3])
        print("[\(path.rawValue)] \(final)")
        exit(0)
    }
    RunLoop.main.run()
}

// Feeds a file through a recorder track as a device would, in 4,096-frame buffers starting `offset` seconds in, so
// format conversion and alignment can be checked without a call:  MurmurBee --track-test <in.wav> <out.wav> <offset>
if CommandLine.arguments.count >= 5, CommandLine.arguments[1] == "--track-test" {
    let a = CommandLine.arguments
    do {
        let source = try AVAudioFile(forReading: URL(fileURLWithPath: a[2]))
        let t0 = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let track = try MeetingRecorder.Track(URL(fileURLWithPath: a[3]), start: t0)
        var at = t0 + (Double(a[4]) ?? 0)
        let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 4096)!
        while source.framePosition < source.length {
            try source.read(into: buffer, frameCount: 4096)
            track.write(buffer, hostTime: AVAudioTime.hostTime(forSeconds: at))
            at += Double(buffer.frameLength) / source.processingFormat.sampleRate
        }
        track.close()
        let out = try AVAudioFile(forReading: URL(fileURLWithPath: a[3]))
        print(String(format: "in %.2fs at %.0f Hz, %d ch; out %.2fs at %.0f Hz, heard: %@", Double(source.length) / source.fileFormat.sampleRate,
                     source.fileFormat.sampleRate, source.fileFormat.channelCount, Double(out.length) / out.fileFormat.sampleRate,
                     out.fileFormat.sampleRate, track.heard == nil ? "no" : "yes"))
        exit(0)
    } catch { print("failed: \(error)"); exit(1) }
}

// Downloads a model package in parts into a folder of your choosing, as first use of meetings does:
//   MurmurBee --fetch-parts <base url> <sha256> <parts> <folder>
if CommandLine.arguments.count >= 6, CommandLine.arguments[1] == "--fetch-parts" {
    let a = CommandLine.arguments
    let remote = ModelStore.Remote(name: "fetch-test", url: URL(string: a[2])!, sha256: a[3], parts: Int(a[4]) ?? 1)
    Task {
        do {
            let dir = try await ModelStore.download(remote, into: URL(fileURLWithPath: a[5])) { _ in }
            print("installed \(dir.path)")
            exit(0)
        } catch { print("failed: \(error.localizedDescription)"); exit(1) }
    }
    RunLoop.main.run()
}

// Runs a recording through the whole meeting pipeline, as the app does after a call:
//   MurmurBee --meeting-test <dir with mic.wav and call.wav> <notes model dir> [typed notes file]
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--meeting-test" {
    let a = CommandLine.arguments
    Task {
        do {
            var t = Date()
            let r = try await MeetingPipeline.transcribe(dir: URL(fileURLWithPath: a[2])) { print($0) }
            print(String(format: "transcript %.1fs: mic %d words, %d kept, call %d words, %d speakers, you %@, vocab %d",
                         Date().timeIntervalSince(t), r.micWords, r.micKept, r.callWords, r.speakers, r.you ?? "-", r.vocab.count))
            print(r.summary)
            let typed = a.count > 4 ? (try String(contentsOfFile: a[4], encoding: .utf8)) : ""
            try r.text.write(toFile: a[2] + "/app-transcript.txt", atomically: true, encoding: .utf8)
            t = Date()
            let (notes, title) = try await MeetingPipeline.writeNotes(prompt: MeetingPrompt.notes(you: r.you, vocab: r.vocab, typed: typed, transcript: r.text),
                                                             model: URL(fileURLWithPath: a[3]))
            try notes.write(toFile: a[2] + "/app-notes.md", atomically: true, encoding: .utf8)
            print(String(format: "notes %.1fs, %d words", Date().timeIntervalSince(t), notes.split(whereSeparator: \.isWhitespace).count))
            print("title: \(title)")
            exit(0)
        } catch { print("failed: \(error)"); exit(1) }
    }
    RunLoop.main.run()
}

// Downloads the small files of the accurate notes model the way the app downloads all of them (Hugging Face, pinned
// commit, hash per file), into a folder of your choosing:  MurmurBee --fetch-pinned-test <folder>
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--fetch-pinned-test" {
    let full = ModelStore.accurateNotes
    let small = ModelStore.PinnedRepo(name: "pinned-test", repo: full.repo, revision: full.revision,
                                      files: full.files.filter { $0.value.1 < 50_000_000 })
    Task {
        do {
            let dir = try await ModelStore.download(small, into: URL(fileURLWithPath: CommandLine.arguments[2])) { _ in }
            print("installed \(small.files.count) files in \(dir.path)")
            var bad = small
            bad = ModelStore.PinnedRepo(name: "pinned-bad", repo: full.repo, revision: full.revision,
                                        files: ["config.json": (String(repeating: "0", count: 64), 12180)])
            do { _ = try await ModelStore.download(bad, into: URL(fileURLWithPath: CommandLine.arguments[2])) { _ in }; print("bad hash accepted") }
            catch { print("bad hash refused: \(error.localizedDescription)") }
            exit(0)
        } catch { print("failed: \(error.localizedDescription)"); exit(1) }
    }
    RunLoop.main.run()
}

#if DEBUG
// Checks the names read from a call's window, on a made-up window of our own (never another app's):
//   MurmurBee --people-test
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--people-test" {
    CallPeopleTest.run()
}
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--name-voices" {
    CallPeopleTest.replay(URL(fileURLWithPath: CommandLine.arguments[2]), you: CommandLine.arguments[3])
}
#endif

// Checks the speaker probe on a made-up call window of our own (never another app's):  MurmurBee --probe-test <out.jsonl>
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--probe-test" {
    SpeakerProbeTest.run(to: URL(fileURLWithPath: CommandLine.arguments[2]))
}

// Letting go of the key and pressing it again before anything else has run, which crashed on 9 Dec (the second
// dictation started on a mic the first hadn't let go of). Uses the mic for about 2 s; keeps nothing:
//   MurmurBee --repress-test
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--repress-test" {
    Task { @MainActor in
        let recorder = Recorder(), transcriber = Transcriber(), cleaner = Cleaner()
        @MainActor func session() -> Session {
            Session(recorder: recorder, transcriber: transcriber, cleaner: cleaner, context: ContextSnapshot(), cleanupOn: false)
        }
        do {
            let first = session()
            try first.start()
            try await Task.sleep(for: .milliseconds(1000))
            let result = first.finish()  // key up
            let second = session()
            try second.start()           // key down, before anything else has had a turn
            print("second dictation started")
            let r = await result.value
            let atFirst = recorder.count
            try await Task.sleep(for: .milliseconds(700))
            let kept = r.durationS > 0.6, going = recorder.count > atFirst
            print(kept ? "ok  " : "FAIL", String(format: "first dictation kept its audio (%.2f s)", r.durationS))
            print(going ? "ok  " : "FAIL", "second dictation is still recording")
            second.cancel()
            exit(kept && going ? 0 : 1)
        } catch {
            print("FAIL couldn't use the microphone:", error)
            exit(2)
        }
    }
    RunLoop.main.run()
}

// Checks the rules for stopping by itself on a few made-up moments:  MurmurBee --autostop-check
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--autostop-check" {
    let cases: [(String, AutoStop.State, Bool)] = [
        ("mid-call, both talking", .init(elapsed: 600, sawCallApp: true, sinceCallApp: 1, sinceCallSound: 2, sinceMicSound: 1), false),
        ("mid-call, long pause", .init(elapsed: 600, sawCallApp: true, sinceCallApp: 1, sinceCallSound: 60, sinceMicSound: 60), false),
        ("call app gone, others quiet 16 s", .init(elapsed: 600, sawCallApp: true, sinceCallApp: 16, sinceCallSound: 16, sinceMicSound: 3), true),
        ("call app gone, music still playing", .init(elapsed: 600, sawCallApp: true, sinceCallApp: 40, sinceCallSound: 0, sinceMicSound: 30), false),
        ("call app gone for 2 min, music playing", .init(elapsed: 600, sawCallApp: true, sinceCallApp: 120, sinceCallSound: 0, sinceMicSound: 30), true),
        ("app still holds mic, 3 min of silence", .init(elapsed: 900, sawCallApp: true, sinceCallApp: 0, sinceCallSound: 200, sinceMicSound: 190), true),
        ("in person, you presenting", .init(elapsed: 900, sawCallApp: false, sinceCallApp: 900, sinceCallSound: 900, sinceMicSound: 2), false),
        ("in person, room empty 3 min", .init(elapsed: 900, sawCallApp: false, sinceCallApp: 900, sinceCallSound: 900, sinceMicSound: 185), true),
    ]
    var ok = true
    for (name, state, stops) in cases {
        let r = AutoStop.reason(state)
        ok = ok && (r != nil) == stops
        print((r != nil) == stops ? "ok  " : "FAIL", name, "->", r ?? "keeps recording")
    }
    exit(ok ? 0 : 1)
}

// Writes notes for a transcript file, without any audio:
//   MurmurBee --notes-test <transcript> <notes model dir> <out> [typed notes file] [your name] [spellings, ;-separated]
if CommandLine.arguments.count >= 5, CommandLine.arguments[1] == "--notes-test" {
    let a = CommandLine.arguments
    Task {
        do {
            let t = Date()
            let typed = a.count > 5 && !a[5].isEmpty ? (try String(contentsOfFile: a[5], encoding: .utf8)) : ""
            let you = a.count > 6 ? a[6] : nil
            let vocab = a.count > 7 ? a[7].components(separatedBy: "; ") : []
            let prompt = MeetingPrompt.notes(you: you, vocab: vocab, typed: typed, transcript: try String(contentsOfFile: a[2], encoding: .utf8))
            // MB_DICTATE="5,20": behave as if a dictation ran from second 5 to second 20, to check the notes wait.
            if let span = ProcessInfo.processInfo.environment["MB_DICTATE"]?.split(separator: ",").compactMap({ Double($0) }), span.count == 2 {
                DispatchQueue.global().asyncAfter(deadline: .now() + span[0]) { Dictation.active.set(true); print(String(format: "%.1fs dictating", Date().timeIntervalSince(t))) }
                DispatchQueue.global().asyncAfter(deadline: .now() + span[1]) { Dictation.active.set(false); print(String(format: "%.1fs done dictating", Date().timeIntervalSince(t))) }
            }
            let (notes, title) = try await MeetingPipeline.writeNotes(prompt: prompt, model: URL(fileURLWithPath: a[3]))
            try notes.write(toFile: a[4], atomically: true, encoding: .utf8)
            print(String(format: "notes %.1fs, %d words, memory left in use %.2f GB", Date().timeIntervalSince(t),
                         notes.split(whereSeparator: \.isWhitespace).count,
                         Double(Memory.activeMemory + Memory.cacheMemory) / 1e9))
            print("title: \(title)")
            exit(0)
        } catch { print("failed: \(error)"); exit(1) }
    }
    RunLoop.main.run()
}

// Prints a fixed prompt v3 so it can be diffed against scripts/prompt_v3.py (train/serve parity):
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--prompt-check" {
    let ctx = PromptContext(user: "Sam Rivera", locale: "en-GB", tz: "UTC+00:00", time: "Sun 25 Oct 2026 10:30",
                            url: "mail.google.com/mail", selected: "old text", after: " and the rest")
    print(PromptV3.userMessage(appName: "Gmail", appType: "email", raw: " hello mr vickas ",
                               vocab: ["Priyanka", "Sam Rivera"], before: "Hi,\n\n", ctx: ctx), terminator: "")
    exit(0)
}

// Checks edit learning on saved files:  MurmurBee --learn-check <inserted> <after> <later>
if CommandLine.arguments.count >= 5, CommandLine.arguments[1] == "--learn-check" {
    let read = { (p: String) in (try? String(contentsOfFile: p, encoding: .utf8)) ?? "" }
    let (ins, after, later) = (read(CommandLine.arguments[2]), read(CommandLine.arguments[3]), read(CommandLine.arguments[4]))
    let span = EditLearner.editedSpan(inserted: ins, after: after, later: later)
    print("span found:", span != nil)
    print("learned:", EditLearner.learnedTerms(inserted: ins, edited: span ?? "", known: []))
    exit(0)
}

// Replays scripted edits through the edit learner and prints when each word is learned (nothing saved):
//   MurmurBee --watch-check <script.tsv>   lines: <seconds>\t<caret or ->\t<field text>; the first line is the paste
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--watch-check" {
    let lines = ((try? String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)) ?? "")
        .split(separator: "\n").map { $0.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init) }
    let steps = lines.compactMap { l -> (Double, Int?, String)? in
        guard l.count == 3, let t = Double(l[0]) else { return nil }
        return (t, Int(l[1]), l[2])
    }
    Task { @MainActor in
        guard let first = steps.first else { print("empty script"); exit(1) }
        let t0 = Date()
        let read = { @MainActor () -> (text: String?, caret: Int?) in
            let t = Date().timeIntervalSince(t0)
            let s = steps.last { $0.0 <= t } ?? first
            return (s.2, s.1)
        }
        let r = await EditLearner.watch(read: read, inserted: first.2, after: first.2) { terms in
            print(String(format: "%.2fs learned %@", Date().timeIntervalSince(t0), terms.description))
        }
        print(String(format: "%.2fs done, edited: %@", Date().timeIntervalSince(t0), r?.span ?? "(unchanged)"))
        exit(0)
    }
    RunLoop.main.run()
}

// How browser titles are read by the call detector:  MurmurBee --titles-check
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--titles-check" {
    for t in ["Meet - abc-defg-hij - Camera and microphone recording", "Meet – abc-defg-hij", "Google Meet - Inactive tab - 204 MB freed up",
              "ChatGPT - Microphone recording", "Claude - Microphone recording - Memory usage - 300 MB", "Weekly sync | Microsoft Teams - Camera or microphone recording",
              "Zoom Meeting - Audio playing", "Launch Meeting - Zoom", "How to zoom in on a Mac - Google Search", "Recording studio tips - YouTube - Audio playing",
              "Voice Recorder - Microphone recording", "Meeting notes - Google Docs"] {
        print("\(CallDetector.isRecording(tab: t) ? "mic " : "    ") \((CallDetector.meetingService(title: t) ?? "-").padding(toLength: 16, withPad: " ", startingAt: 0)) \(t)")
    }
    exit(0)
}

// Checks the MCP server against a made-up history:  MurmurBee --mcp-check
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--mcp-check" {
    exit(MCPCheck.run() ? 0 : 1)
}

// Renders the windows to PNGs for review:  MurmurBee --snapshot <dir>
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--snapshot" {
    MainActor.assumeIsolated { Snapshots.render(to: URL(fileURLWithPath: CommandLine.arguments[2])) }
    exit(0)
}

#endif

// One MurmurBee at a time. Two copies (say a debug build and the installed app, or a copy still in Downloads) would
// both offer to take notes, both record, and both write to the same history. If one is already running, bring it
// forward and leave. The training helper is the same executable but never becomes a regular app, so it doesn't count.
if let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
    .first(where: { $0.processIdentifier != getpid() && $0.activationPolicy == .regular }) {
    other.activate()
    exit(0)
}

// A regular app (Dock icon, main window) that also lives in the menu bar and keeps running when its window closes.
let app = MurmurBeeApplication.shared
app.setActivationPolicy(.regular)
let controller = AppController()
app.delegate = controller
app.run()
