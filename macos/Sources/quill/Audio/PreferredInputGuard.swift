import CoreAudio
import Foundation

/// Keeps a preferred microphone as the macOS default input when a device
/// connecting takes it over on its own.
///
/// Bluetooth headphones (AirPods and the like) make macOS switch the default
/// input to their headset mic every time they reconnect. That switch drops the
/// headphones into the low-quality hands-free profile and tears the mic route
/// out from under a running recording. With `preferred_input` set, quill puts
/// the preferred mic back when the default input changes within a few seconds
/// of the device list changing, and replaces a Bluetooth headset mic whenever
/// it finds one as the default, at launch included. A switch the user makes in
/// System Settings to any other mic is left alone.
@MainActor
final class PreferredInputGuard {
    /// How the user names the device in config: `"built-in"` means the Mac's
    /// own microphone; anything else is a case-insensitive name substring.
    enum Preference: Equatable {
        case builtIn
        case name(String)

        init?(config value: String?) {
            guard let raw = value?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
                return nil
            }
            switch raw.lowercased() {
            case "built-in", "builtin", "internal": self = .builtIn
            default: self = .name(raw)
            }
        }

        func matches(_ device: InputDevice) -> Bool {
            switch self {
            case .builtIn: return device.isBuiltIn
            case .name(let name): return device.name.localizedCaseInsensitiveContains(name)
            }
        }
    }

    struct InputDevice: Equatable {
        let id: AudioDeviceID
        let name: String
        let isBuiltIn: Bool
        var isBluetooth = false
    }

    /// What to use instead of the current default when that is a Bluetooth
    /// headset mic: opening one forces the headphones out of stereo playback
    /// into the hands-free profile, so the user hears the call break up.
    /// Nil when the default is fine as it is.
    nonisolated static func headsetReplacement(
        preference: Preference?, current: InputDevice?, available: [InputDevice]
    ) -> InputDevice? {
        guard let preference, let current, current.isBluetooth, !preference.matches(current)
        else { return nil }
        return available.first { preference.matches($0) && !$0.isBluetooth }
    }

    /// Replace a headset default right now and wait until macOS has switched.
    /// The recorder calls this before it touches the input: headphones that
    /// connect just before a recording would beat the listeners. (Pointing an
    /// engine at another device instead raises an exception when its tap's
    /// format differs, and still wakes the headset.)
    nonisolated static func replaceHeadsetNow() {
        guard
            let target = headsetReplacement(
                preference: Preference(config: Config.preferredInput()),
                current: defaultInput(), available: inputDevices())
        else { return }
        makeDefault(target)
        let deadline = Date().addingTimeInterval(1)
        while defaultInput()?.id != target.id, Date() < deadline { usleep(20_000) }
    }

    nonisolated private static func makeDefault(_ target: InputDevice) {
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = target.id
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &id)
        let message =
            status == noErr
            ? "input guard: default input switched to \(target.name)\n"
            : "warning: input guard couldn't switch to \(target.name) (OSStatus \(status))\n"
        FileHandle.standardError.write(Data(message.utf8))
    }

    /// The decision, separated from Core Audio so it can be tested: always
    /// replace a Bluetooth headset mic; otherwise restore only when the current default isn't preferred, a preferred device is
    /// present, and the default changed close in time to a device-list change.
    static func restoreTarget(
        preference: Preference,
        current: InputDevice?,
        available: [InputDevice],
        lastDeviceListChange: Date?,
        lastDefaultChange: Date?,
        window: TimeInterval
    ) -> InputDevice? {
        if let replacement = headsetReplacement(
            preference: preference, current: current, available: available)
        {
            return replacement
        }
        guard let lastDeviceListChange, let lastDefaultChange else { return nil }
        guard abs(lastDefaultChange.timeIntervalSince(lastDeviceListChange)) <= window else {
            return nil
        }
        if let current, preference.matches(current) { return nil }
        return available.first(where: preference.matches)
    }

    private let preference: Preference
    private let window: TimeInterval = 5
    private var lastDeviceListChange: Date?
    private var lastDefaultChange: Date?
    private var pending: DispatchWorkItem?
    private var listeners: [(AudioObjectPropertySelector, AudioObjectPropertyListenerBlock)] = []

    init(preference: Preference) {
        self.preference = preference
    }

    func start() {
        listen(kAudioHardwarePropertyDevices) { $0.lastDeviceListChange = Date() }
        listen(kAudioHardwarePropertyDefaultInputDevice) { $0.lastDefaultChange = Date() }
        let current = Self.defaultInput().map { "\($0.name)" } ?? "none"
        FileHandle.standardError.write(
            Data("input guard: preferring \(preference) · current default \(current)\n".utf8))
        check()
    }

    func stop() {
        for (selector, block) in listeners {
            var address = Self.address(selector)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        }
        listeners = []
        pending?.cancel()
    }

    private func listen(
        _ selector: AudioObjectPropertySelector,
        mark: @escaping @MainActor (PreferredInputGuard) -> Void
    ) {
        var address = Self.address(selector)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                mark(self)
                self.scheduleCheck()
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        if status == noErr {
            listeners.append((selector, block))
        } else {
            FileHandle.standardError.write(
                Data("warning: input guard listener failed (OSStatus \(status))\n".utf8))
        }
    }

    /// Device arrival and the default switch come as a burst of
    /// notifications; act once, after it settles.
    private func scheduleCheck() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.check() }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    private func check() {
        guard
            let target = Self.restoreTarget(
                preference: preference,
                current: Self.defaultInput(),
                available: Self.inputDevices(),
                lastDeviceListChange: lastDeviceListChange,
                lastDefaultChange: lastDefaultChange,
                window: window
            )
        else { return }
        // One restore per burst: a later burst needs a fresh device change.
        lastDefaultChange = nil
        Self.makeDefault(target)
    }

    // MARK: - Core Audio queries

    nonisolated private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    nonisolated static func defaultInput() -> InputDevice? {
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        guard status == noErr, id != kAudioObjectUnknown else { return nil }
        return device(id)
    }

    nonisolated static func inputDevices() -> [InputDevice] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard
            AudioObjectGetPropertyDataSize(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids.filter(hasInput).compactMap(device)
    }

    nonisolated private static func device(_ id: AudioDeviceID) -> InputDevice? {
        var nameAddress = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &size, &name) == noErr,
            let cfName = name?.takeRetainedValue()
        else { return nil }

        var transportAddress = address(kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &transportAddress, 0, nil, &size, &transport)
        return InputDevice(
            id: id, name: cfName as String,
            isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn,
            isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE)
    }

    nonisolated private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }
}
