import Foundation
import Testing

@testable import quill

@MainActor
@Suite("Preferred input guard")
struct PreferredInputGuardTests {
    typealias Device = PreferredInputGuard.InputDevice
    let builtIn = Device(id: 1, name: "MacBook Pro Microphone", isBuiltIn: true)
    let crusher = Device(id: 2, name: "Crusher ANC 2", isBuiltIn: false)
    let t0 = Date(timeIntervalSince1970: 1_000)

    func target(
        _ preference: PreferredInputGuard.Preference, current: Device?,
        deviceChange: TimeInterval?, defaultChange: TimeInterval?
    ) -> Device? {
        PreferredInputGuard.restoreTarget(
            preference: preference,
            current: current,
            available: [crusher, builtIn],
            lastDeviceListChange: deviceChange.map { t0.addingTimeInterval($0) },
            lastDefaultChange: defaultChange.map { t0.addingTimeInterval($0) },
            window: 5
        )
    }

    @Test func reconnectingHeadphonesAreUndone() {
        #expect(target(.builtIn, current: crusher, deviceChange: 0, defaultChange: 0.3) == builtIn)
        // macOS may switch the default before it publishes the device list.
        #expect(target(.builtIn, current: crusher, deviceChange: 1, defaultChange: 0) == builtIn)
    }

    @Test func manualSwitchIsRespected() {
        #expect(target(.builtIn, current: crusher, deviceChange: nil, defaultChange: 0) == nil)
        #expect(target(.builtIn, current: crusher, deviceChange: 0, defaultChange: 60) == nil)
    }

    @Test func preferredDefaultNeedsNothing() {
        #expect(target(.builtIn, current: builtIn, deviceChange: 0, defaultChange: 0) == nil)
    }

    @Test func nameMatchingIsCaseInsensitive() {
        #expect(target(.name("crusher"), current: builtIn, deviceChange: 0, defaultChange: 0) == crusher)
        #expect(target(.name("Jabra"), current: crusher, deviceChange: 0, defaultChange: 0) == nil)
    }

    @Test func configParsing() {
        #expect(PreferredInputGuard.Preference(config: "built-in") == .builtIn)
        #expect(PreferredInputGuard.Preference(config: " MacBook ") == .name("MacBook"))
        #expect(PreferredInputGuard.Preference(config: "") == nil)
        #expect(PreferredInputGuard.Preference(config: nil) == nil)
    }
}
