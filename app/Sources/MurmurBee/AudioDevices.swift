import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Input devices via CoreAudio, and the PRD's rule: prefer the built-in mic over a Bluetooth headset,
/// because a headset mic drops the audio to low-quality call mode.
enum AudioDevices {
    struct Device: Identifiable, Hashable {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let transport: UInt32
        var isBluetooth: Bool {
            transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        }
        var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
    }

    static func inputs() -> [Device] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr
        else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids.compactMap { id in
            guard hasInput(id) else { return nil }
            return Device(id: id, uid: string(id, kAudioDevicePropertyDeviceUID) ?? "",
                          name: string(id, kAudioObjectPropertyName) ?? "Microphone",
                          transport: uint(id, kAudioDevicePropertyTransportType) ?? 0)
        }
    }

    static func systemDefaultInput() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let ok = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return ok == noErr && id != 0 ? id : nil
    }

    /// The device to record from for a setting value ("auto", "default" or a device UID). nil = system default.
    static func resolve(_ setting: String) -> AudioDeviceID? {
        let all = inputs()
        switch setting {
        case "default":
            return nil
        case "auto":
            guard let def = systemDefaultInput(), let d = all.first(where: { $0.id == def }), d.isBluetooth
            else { return nil }
            return all.first(where: \.isBuiltIn)?.id
        default:
            return all.first(where: { $0.uid == setting })?.id
        }
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                              mScope: kAudioObjectPropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    private static func uint(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr ? v : nil
    }
}

/// Mixing a mic's channels down to one, for meetings and dictation alike.
enum MicMix {
    /// Several channels averaged into one, before the rate is changed. AVAudioConverter's own downmix gives exact
    /// zeros for channels without a named layout, and that is what the built-in mic becomes while a calling app
    /// uses voice processing: three unnamed channels, all with your voice in them. Both WhatsApp calls (14 and 22)
    /// lost everything you said that way (M17). Only those are mixed here: stereo, and anything that isn't plain
    /// float channels, is left to the converter as before, so the levels the meeting filters were tuned on don't move.
    static func mono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        let n = Int(buffer.format.channelCount), frames = Int(buffer.frameLength)
        let family = (buffer.format.channelLayout?.layoutTag ?? kAudioChannelLayoutTag_Unknown) >> 16
        let unnamed = family == kAudioChannelLayoutTag_DiscreteInOrder >> 16 || family == kAudioChannelLayoutTag_Unknown >> 16
        guard n > 2 || (n == 2 && unnamed && buffer.format.channelLayout != nil), buffer.format.commonFormat == .pcmFormatFloat32, !buffer.format.isInterleaved,
              let input = buffer.floatChannelData,
              let one = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate,
                                      channels: 1, interleaved: false),
              let out = AVAudioPCMBuffer(pcmFormat: one, frameCapacity: buffer.frameLength),
              let mixed = out.floatChannelData?[0] else { return buffer }
        out.frameLength = buffer.frameLength
        let scale = 1 / Float(n)
        for i in 0..<frames {
            var sum: Float = 0
            for c in 0..<n { sum += input[c][i] }
            mixed[i] = sum * scale
        }
        return out
    }
}
