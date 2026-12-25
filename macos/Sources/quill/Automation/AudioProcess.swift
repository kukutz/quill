import CoreAudio
import Foundation

/// A process Core Audio knows, and whether it has a microphone or an output
/// open right now. Reading this opens no audio and needs no permission.
struct AudioProcess: Equatable, Sendable {
    let bundleID: String
    let pid: pid_t
    let input: Bool
    let output: Bool

    static func all() -> [AudioProcess] {
        processObjectIDs().compactMap { object in
            guard
                let bundleID = stringProperty(kAudioProcessPropertyBundleID, on: object),
                let pid = pidProperty(on: object)
            else { return nil }
            return AudioProcess(
                bundleID: bundleID,
                pid: pid,
                input: uint32Property(kAudioProcessPropertyIsRunningInput, on: object) != 0,
                output: uint32Property(kAudioProcessPropertyIsRunningOutput, on: object) != 0
            )
        }
    }

    private static func processObjectIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var byteCount: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            system,
            &address,
            0,
            nil,
            &byteCount
        ) == noErr else {
            return []
        }

        let count = Int(byteCount) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }
        var objects = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        let status = objects.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(
                system,
                &address,
                0,
                nil,
                &byteCount,
                buffer.baseAddress!
            )
        }
        guard status == noErr else { return [] }
        return objects
    }

    private static func stringProperty(
        _ selector: AudioObjectPropertySelector,
        on object: AudioObjectID
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(
            object,
            &address,
            0,
            nil,
            &size,
            &value
        )
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func pidProperty(on object: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(
            object,
            &address,
            0,
            nil,
            &size,
            &value
        ) == noErr, value > 0 else {
            return nil
        }
        return value
    }

    private static func uint32Property(
        _ selector: AudioObjectPropertySelector,
        on object: AudioObjectID
    ) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(
            object,
            &address,
            0,
            nil,
            &size,
            &value
        ) == noErr else {
            return 0
        }
        return value
    }
}
