import Foundation
import Testing

@testable import quill

@MainActor
@Suite("Preferred input guard")
struct PreferredInputGuardTests {
    typealias Device = PreferredInputGuard.InputDevice
    let builtIn = Device(id: 1, name: "MacBook Pro Microphone", isBuiltIn: true)
    let buds = Device(id: 2, name: "Example Buds", isBuiltIn: false)
    let t0 = Date(timeIntervalSince1970: 1_000)

    func target(
        _ preference: PreferredInputGuard.Preference, current: Device?,
        deviceChange: TimeInterval?, defaultChange: TimeInterval?
    ) -> Device? {
        PreferredInputGuard.restoreTarget(
            preference: preference,
            current: current,
            available: [buds, builtIn],
            lastDeviceListChange: deviceChange.map { t0.addingTimeInterval($0) },
            lastDefaultChange: defaultChange.map { t0.addingTimeInterval($0) },
            window: 5
        )
    }

    @Test func reconnectingHeadphonesAreUndone() {
        #expect(target(.builtIn, current: buds, deviceChange: 0, defaultChange: 0.3) == builtIn)
        // macOS may switch the default before it publishes the device list.
        #expect(target(.builtIn, current: buds, deviceChange: 1, defaultChange: 0) == builtIn)
    }

    @Test func manualSwitchIsRespected() {
        #expect(target(.builtIn, current: buds, deviceChange: nil, defaultChange: 0) == nil)
        #expect(target(.builtIn, current: buds, deviceChange: 0, defaultChange: 60) == nil)
    }

    @Test func preferredDefaultNeedsNothing() {
        #expect(target(.builtIn, current: builtIn, deviceChange: 0, defaultChange: 0) == nil)
    }

    @Test func nameMatchingIsCaseInsensitive() {
        #expect(target(.name("example"), current: builtIn, deviceChange: 0, defaultChange: 0) == buds)
        #expect(target(.name("Jabra"), current: buds, deviceChange: 0, defaultChange: 0) == nil)
    }

    @Test func bluetoothHeadsetMicIsAlwaysReplaced() {
        let headset = Device(id: 2, name: "Example Buds", isBuiltIn: false, isBluetooth: true)
        // At launch, or long after the headphones connected.
        for changes in [(nil, nil), (nil, 0), (0, 60)] as [(TimeInterval?, TimeInterval?)] {
            #expect(
                target(.builtIn, current: headset, deviceChange: changes.0, defaultChange: changes.1)
                    == builtIn)
        }
        func replacement(
            _ preference: PreferredInputGuard.Preference?, available: [Device]
        ) -> Device? {
            PreferredInputGuard.headsetReplacement(
                preference: preference, current: headset, available: available)
        }
        #expect(replacement(.builtIn, available: [headset, builtIn]) == builtIn)
        #expect(replacement(.builtIn, available: [headset]) == nil)
        #expect(replacement(.name("Example"), available: [headset, builtIn]) == nil)
        #expect(replacement(nil, available: [headset, builtIn]) == nil)
    }

    @Test func aClosedLidMovesTheMicElsewhere() {
        var shut = builtIn
        shut.isShut = true
        let headset = Device(id: 2, name: "Example Buds", isBuiltIn: false, isBluetooth: true)
        let usb = Device(id: 3, name: "Example USB", isBuiltIn: false)
        let virtual = Device(id: 4, name: "Call App Audio", isBuiltIn: false, isPhysical: false)
        func shutTarget(_ preference: PreferredInputGuard.Preference?, _ available: [Device]) -> Device? {
            PreferredInputGuard.shutReplacement(preference: preference, current: shut, available: available)
        }
        #expect(shutTarget(.builtIn, [shut, virtual, headset, usb]) == usb)
        #expect(shutTarget(.builtIn, [shut, virtual, headset]) == headset)
        #expect(shutTarget(.builtIn, [shut, virtual]) == nil)
        #expect(shutTarget(.name("Buds"), [shut, usb, headset]) == headset)
        #expect(shutTarget(nil, [shut, usb]) == nil)
        #expect(PreferredInputGuard.shutReplacement(preference: .builtIn, current: builtIn, available: [builtIn, usb]) == nil)
        // The headset isn't traded for the silent mic, but is for a working one.
        func headsetTarget(_ available: [Device]) -> Device? {
            PreferredInputGuard.headsetReplacement(preference: .builtIn, current: headset, available: available)
        }
        #expect(headsetTarget([shut, headset]) == nil)
        #expect(headsetTarget([shut, headset, virtual, usb]) == usb)
    }

    @Test func configParsing() {
        #expect(PreferredInputGuard.Preference(config: "built-in") == .builtIn)
        #expect(PreferredInputGuard.Preference(config: " MacBook ") == .name("MacBook"))
        #expect(PreferredInputGuard.Preference(config: "") == nil)
        #expect(PreferredInputGuard.Preference(config: nil) == nil)
    }
}
