import CoreAudio
import Foundation

/// Captures the user's selected default input around Quill's short Core Audio
/// setup operations. Creating an aggregate device or VoiceProcessingIO can
/// make macOS change the global default route; Quill restores only a change
/// that happened during that setup window and never touches later user edits.
struct DefaultInputDeviceSnapshot {
    private let device: AudioDeviceID?

    init() {
        device = Self.current()
    }

    func restoreIfChanged(context: String) {
        guard
            let device,
            device != kAudioObjectUnknown,
            let current = Self.current(),
            current != device
        else {
            return
        }

        var address = Self.address
        var selected = device
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &selected
        )
        if status == noErr {
            FileHandle.standardError.write(Data(
                "audio: restored user's default input after \(context)\n".utf8
            ))
        } else {
            FileHandle.standardError.write(Data(
                "warning: couldn't restore default input after \(context) (OSStatus \(status))\n".utf8
            ))
        }
    }

    private static var address: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func current() -> AudioDeviceID? {
        var address = address
        var value = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &value
        )
        return status == noErr ? value : nil
    }
}
