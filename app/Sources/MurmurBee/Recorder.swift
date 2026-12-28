@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Synchronization

/// Captures the default microphone as 16 kHz mono Float samples into a growing buffer.
/// The engine only runs while a dictation is in progress, so the mic indicator is off otherwise.
final class Recorder: Sendable {
    static let sampleRate = 16_000.0
    static let maxSeconds = 600.0  // hard cap: no runaway recordings

    /// Shared with the audio thread by reference.
    private final class Buffer: Sendable {
        let samples = Mutex<[Float]>([])
        let level = Atomic<Float>(0)
    }

    private let engine = Mutex(AVAudioEngine())
    private let buffer = Buffer()

    var count: Int { buffer.samples.withLock { $0.count } }
    var currentLevel: Float { buffer.level.load(ordering: .relaxed) }

    func snapshot(from start: Int, to end: Int) -> [Float] {
        buffer.samples.withLock { s in Array(s[max(0, start)..<min(end, s.count)]) }
    }

    /// `device` nil = system default input.
    func start(device: AudioDeviceID? = nil) throws {
        buffer.samples.withLock { $0.removeAll(keepingCapacity: true) }
        try engine.withLock { engine in
            do {
                try ObjCException.catching { try run(engine, device: device) }
            } catch let error as NSError where error.domain == ObjCException.domain {
                // AVAudioEngine raised (a format that no longer matches the device, a tap left on the bus). Uncaught,
                // that ends the app or leaves it half set up; this dictation fails and the next one gets a new engine.
                NSLog("MurmurBee: microphone failed to start: \(error.localizedDescription)")
                _ = try? ObjCException.catching { engine.inputNode.removeTap(onBus: 0); engine.stop() }
                engine = AVAudioEngine()
                throw error
            }
        }
    }

    private func run(_ engine: AVAudioEngine, device: AudioDeviceID?) throws {
        let input = engine.inputNode
        if var id = device ?? AudioDevices.systemDefaultInput(), let unit = input.audioUnit {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {  // no usable input right now; a tap would raise
            throw NSError(domain: "Recorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "No microphone format"])
        }
        let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate, channels: 1, interleaved: false)!
        // Mixed to one channel first (MicMix), as the converter alone drops all but the first channel, or gives
        // silence when told to mix unnamed ones.
        let mixed = inFormat.channelCount > 2 && inFormat.commonFormat == .pcmFormatFloat32 && !inFormat.isInterleaved
            ? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFormat.sampleRate, channels: 1, interleaved: false)!
            : inFormat
        guard let converter = AVAudioConverter(from: mixed, to: outFormat) else {
            throw NSError(domain: "Recorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio converter"])
        }
        let ratio = Self.sampleRate / inFormat.sampleRate
        input.removeTap(onBus: 0)  // installing a second one raises
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [buf = self.buffer] buffer, _ in
            let buffer = MicMix.mono(buffer)
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var fed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, let ch = out.floatChannelData?[0] else { return }
            let chunk = Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
            var sum: Float = 0
            for x in chunk { sum += x * x }
            buf.level.store(sqrt(sum / Float(max(chunk.count, 1))), ordering: .relaxed)
            buf.samples.withLock { s in
                if Double(s.count) < Self.maxSeconds * Self.sampleRate { s.append(contentsOf: chunk) }
            }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
    }

    func stop() {
        engine.withLock { engine in
            _ = try? ObjCException.catching { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        }
        buffer.level.store(0, ordering: .relaxed)
    }
}
