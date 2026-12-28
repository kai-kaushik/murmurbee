@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import MLX
import MLXLLM
import MLXLMCommon

/// After the call, everything on this Mac: speech recognition on both channels, who said what, then the notes.
/// It uses its own models rather than the ones dictation keeps loaded, so you can still dictate while it runs.
enum MeetingPipeline {
    struct Transcript: Sendable {
        var text = ""
        var you: String?
        var vocab: [String] = []
        var micWords = 0, micKept = 0, micEchoes = 0, micQuiet = 0, callWords = 0, speakers = 0
        /// Share of each channel's seconds with sound at speaking level; nil when it wasn't measured.
        var micSound: Double?, callSound: Double?
        /// How many voices the call's window put a name to (counts only), if it showed who was speaking.
        var named = ""

        /// Counts only, never what was said: enough to tell afterwards whether a thin transcript came from a silent
        /// channel, from the recogniser, or from the filter that removes the speakers' sound from your mic.
        var summary: String {
            func pct(_ x: Double?) -> String { x.map { "\(Int(($0 * 100).rounded()))%" } ?? "?" }
            return "mic \(micWords) words, kept \(micKept) (echo \(micEchoes), under the call \(micQuiet)), sound \(pct(micSound)); "
                + "call \(callWords) words, \(speakers) speakers, sound \(pct(callSound))" + named
        }
    }

    /// Share of a channel's seconds that had sound at speaking level (above -50 dBFS, as the recorder uses).
    static func soundShare(_ audio: [Float]) -> Double {
        let second = Int(MeetingRecorder.rate)
        guard audio.count >= second else { return 0 }
        var loud = 0, total = 0
        for start in stride(from: 0, to: audio.count - second + 1, by: second) {
            var sum: Float = 0
            for x in audio[start..<start + second] { sum += x * x }
            if (sum / Float(second)).squareRoot() > 0.003 { loud += 1 }
            total += 1
        }
        return Double(loud) / Double(total)
    }

    /// A small local log of meetings (counts, no content), next to training.log.
    static func log(_ line: String) {
        let url = ModelStore.directory.deletingLastPathComponent().appendingPathComponent("meetings.log")
        let entry = ISO8601DateFormatter().string(from: Date()) + " " + line + "\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(entry.utf8)); try? h.close()
        } else {
            try? Data(entry.utf8).write(to: url)
        }
    }

    /// Reads mic.wav and call.wav from `dir`. `status` gets short progress lines.
    static func transcribe(dir: URL, status: @escaping @Sendable (String) -> Void) async throws -> Transcript {
        let micURL = dir.appendingPathComponent("mic.wav"), callURL = dir.appendingPathComponent("call.wav")
        status("Transcribing…")
        let modelDir = try await AsrModels.download(version: .ultra)
        try SpeechModelPin.verify(modelDir)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(try await AsrModels.load(from: modelDir, version: .ultra))
        let mic = try await words(in: micURL, asr: asr)
        let call = try await words(in: callURL, asr: asr)
        await asr.cleanup()
        guard !mic.isEmpty || !call.isEmpty else { return Transcript() }

        status("Working out who said what…")
        let diarizer = OfflineDiarizerManager(config: .default)
        try await diarizer.prepareModels()
        try SpeechModelPin.verify(OfflineDiarizerModels.defaultModelsDirectory().appendingPathComponent("speaker-diarization"),
                                  pins: SpeechModelPin.diarizerSHA256)

        var out = Transcript(micWords: mic.count, callWords: call.count)
        var spoken: [MeetingWord]
        if call.isEmpty {
            // Nothing played through the Mac: an in-person meeting, so the mic holds everyone and no voice is "you".
            let labelled = MeetingTranscript.label(MeetingTranscript.attribute(mic, await segments(micURL, diarizer)), from: 1)
            out.speakers = Set(labelled.map(\.spk)).count
            out.micKept = mic.count
            spoken = labelled
        } else {
            let others = MeetingTranscript.label(MeetingTranscript.attribute(call, await segments(callURL, diarizer)), from: 2)
            let converter = AudioConverter()
            let micAudio = try converter.resampleAudioFile(micURL), callAudio = try converter.resampleAudioFile(callURL)
            let filtered = MeetingTranscript.keepMicWords(mic, call: call, micAudio: micAudio, callAudio: callAudio)
            let kept = filtered.kept
            let you = PostEdit.userNames.last ?? "You"
            out.you = you
            out.micKept = kept.count
            out.micEchoes = filtered.echoes
            out.micQuiet = filtered.quiet
            out.micSound = soundShare(micAudio)
            out.callSound = soundShare(callAudio)
            out.speakers = Set(others.map(\.spk)).count
            spoken = (kept.map { w in var w = w; w.spk = you; return w } + others).sorted { $0.s < $1.s }
        }
        let marks = CallMark.load(from: dir)
        if !marks.isEmpty {
            let unnamed = { (ws: [MeetingWord]) in Set(ws.map(\.spk).filter { $0.hasPrefix("Speaker ") }).count }
            let before = unnamed(spoken)
            spoken = MeetingTranscript.nameVoices(spoken, marks: marks, you: out.you)
            out.named = "; \(before - unnamed(spoken)) of \(before) voices named from \(marks.count) sightings"
        }
        let terms = Vocabulary.dictionary().filter { !$0.contains("@") }
        out.vocab = MeetingTranscript.select(spoken.map(\.w).joined(separator: " "), terms: terms)
        if let you = out.you, !out.vocab.contains(you) { out.vocab.append(you) }
        out.text = MeetingTranscript.turns(MeetingTranscript.snap(spoken, terms: out.vocab))
        return out
    }

    private static func words(in url: URL, asr: AsrManager) async throws -> [MeetingWord] {
        // A channel that never got any audio (no call tap) is an empty file, which isn't an error here.
        guard let file = try? AVAudioFile(forReading: url), file.length > Int64(MeetingRecorder.rate / 4) else { return [] }
        var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        let result = try await asr.transcribe(url, decoderState: &state)
        return buildWordTimings(from: result.tokenTimings ?? []).map { MeetingWord(w: $0.word, s: $0.startTime, e: $0.endTime) }
    }

    /// Who spoke when. If the diarizer fails (on 10 Dec it said "No speech detected" for a 77-minute call that had
    /// plenty, and the whole meeting was lost), the words are kept under one speaker instead: a transcript without
    /// names beats none.
    private static func segments(_ url: URL, _ diarizer: OfflineDiarizerManager) async -> [(Double, Double, String)] {
        do {
            return try await diarizer.process(url).segments
                .map { (Double($0.startTimeSeconds), Double($0.endTimeSeconds), $0.speakerId) }
                .sorted { $0.0 < $1.0 }
        } catch {
            log("speaker detection failed on \(url.lastPathComponent), so one speaker for all of it: \(error.localizedDescription)")
            return []
        }
    }

    /// Loads the notes model, writes the notes and a short name for the meeting, and lets the model go again, so its
    /// memory is only in use for this. One pass, greedy, thinking off, as in M05–M09. M06b's prompt writes more than
    /// M05's did, and its action items and decisions come last, so 1,200 tokens cut them off on longer meetings (M10).
    /// The name is a second, short pass over the notes' summary, so the notes prompt measured in M05–M10 is unchanged.
    static func writeNotes(prompt: String, model: URL) async throws -> (notes: String, title: String) {
        let out = try await notesAndTitle(prompt: prompt, model: model)
        Memory.clearCache()  // here, once the model has been released, or its weights would stay behind in MLX's cache
        return out
    }

    /// Its own function so the model is released when it returns, before the cache is cleared.
    private static func notesAndTitle(prompt: String, model: URL) async throws -> (notes: String, title: String) {
        let container = try await PersonalTrainer.loadContainer(model)
        let notes = try await generate(prompt: prompt, container: container, maxTokens: 2400)
        let title = (try? await generate(prompt: MeetingPrompt.title(notes: notes), container: container, maxTokens: 30))
            .map(MeetingPrompt.cleanTitle) ?? ""
        return (notes, title)
    }

    private static func generate(prompt: String, container: ModelContainer, maxTokens: Int) async throws -> String {
        let input = try await container.prepare(input: UserInput(chat: [.user(prompt)],
                                                                 additionalContext: ["enable_thinking": false]))
        // Dictation comes first. MLX runs one thing at a time, and a dictation's clean-up waited 19 s behind these
        // notes (2 Dec), so the notes stop between pieces of the prompt and between words while you dictate.
        var parameters = GenerateParameters(maxTokens: maxTokens, temperature: 0)
        parameters.prefill.progress = { _, _ in Dictation.wait() }
        let settled = parameters
        let stream = try await container.perform(nonSendable: input) { context, input in
            try MLXLMCommon.generate(input: input, parameters: settled, context: context,
                                     components: GenerationComponents(logitProcessorFactory: { YieldToDictation() }))
        }
        var out = ""
        for await event in stream {
            if let chunk = event.chunk { out += chunk }
            if Cleaner.isLooping(out) { break }
        }
        if let end = out.range(of: "</think>") { out = String(out[end.upperBound...]) }
        // Characters split across tokens can come out as U+FFFD (seen once with Gemma), and some models indent with
        // non-breaking spaces, which Markdown lists don't recognise.
        out = out.replacingOccurrences(of: "\u{FFFD}", with: "").replacingOccurrences(of: "\u{00A0}", with: " ")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Set while you're dictating, so slower work on the same GPU (writing meeting notes) can stand aside.
enum Dictation {
    static let active = Flag()

    /// Blocks while a dictation is in progress. A dictation is capped at 10 minutes, so this never waits longer.
    static func wait() {
        let start = Date()
        while active.get(), Date().timeIntervalSince(start) < Recorder.maxSeconds + 30 { Thread.sleep(forTimeInterval: 0.05) }
    }
}

/// Changes nothing about what the model writes: it is only a place to pause between words.
private struct YieldToDictation: LogitProcessor {
    mutating func prompt(_ prompt: MLXArray) {}
    func process(logits: MLXArray) -> MLXArray { Dictation.wait(); return logits }
    mutating func didSample(token: MLXArray) {}
}

