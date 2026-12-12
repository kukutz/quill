import CoreAudio
import Foundation

enum CallService: String, Hashable, Sendable {
    case zoom = "Zoom"
    case telemost = "Telemost"
}

/// A meeting identity derived from the audio process carrying the call. Zoom
/// normally replaces its meeting-host helper between calls, so the PID gives
/// us a boundary even when the old and new calls are closer together than the
/// normal stop debounce. Telemost is also keyed by its audio process PID.
struct CallIdentity: Equatable, Sendable {
    let service: CallService
    let processID: pid_t
}

/// Debounces a noisy optional call identity into call-boundary transitions.
/// Kept independent of Core Audio so its timing behavior is deterministic in
/// tests and manual recording policy stays in AppController.
struct CallActivityGate {
    enum Transition: Equatable {
        case started(CallIdentity)
        case switched(from: CallIdentity, to: CallIdentity)
        case stopped(CallIdentity)
    }

    let startDelay: TimeInterval
    let stopDelay: TimeInterval

    private(set) var activeCall: CallIdentity?
    private var candidateCall: CallIdentity?
    private var candidateSince: TimeInterval?
    private var inactiveSince: TimeInterval?

    init(startDelay: TimeInterval, stopDelay: TimeInterval) {
        self.startDelay = max(0, startDelay)
        self.stopDelay = max(0, stopDelay)
    }

    mutating func observe(call: CallIdentity?, at now: TimeInterval) -> Transition? {
        guard let call else {
            candidateCall = nil
            candidateSince = nil

            guard let activeCall else {
                inactiveSince = nil
                return nil
            }
            if inactiveSince == nil { inactiveSince = now }
            guard now - (inactiveSince ?? now) >= stopDelay else { return nil }

            inactiveSince = nil
            self.activeCall = nil
            return .stopped(activeCall)
        }

        inactiveSince = nil
        if call == activeCall {
            candidateCall = nil
            candidateSince = nil
            return nil
        }

        if candidateCall != call {
            candidateCall = call
            candidateSince = now
        }
        guard now - (candidateSince ?? now) >= startDelay else { return nil }

        candidateCall = nil
        candidateSince = nil
        if let previous = activeCall {
            activeCall = call
            return .switched(from: previous, to: call)
        }
        activeCall = call
        return .started(call)
    }
}

/// Watches supported meeting apps' Core Audio process objects. These apps can
/// remain open between meetings, so launch/window state is not a call signal;
/// active input/output IO is. Polling once per second is intentionally simple
/// and cheap while also noticing Zoom's meeting-host process replacement.
@MainActor
final class CallActivityMonitor {
    var onCallStarted: ((CallIdentity) -> Void)?
    var onCallSwitched: ((CallIdentity, CallIdentity) -> Void)?
    var onCallStopped: ((CallIdentity) -> Void)?

    private struct Candidate {
        let identity: CallIdentity
        let priority: Int
    }

    /// Lower priority values identify Zoom's per-meeting helper processes.
    /// The long-lived main app is only a fallback when no helper is visible.
    private static let zoomBundlePriorities: [String: Int] = [
        "us.zoom.CptHost": 0,
        "us.zoom.zCCIMeetingHost": 1,
        "us.zoom.ZoomHybridConf": 2,
        "us.zoom.ZoomPhone": 3,
        "us.zoom.xos": 10,
    ]
    private static let telemostBundleIDs: Set<String> = [
        "ru.yandex.desktop.telemost",
    ]

    private let enabledServices: Set<CallService>
    private var gate: CallActivityGate
    private var timer: Timer?

    init(
        enabledServices: Set<CallService>,
        startDelay: TimeInterval,
        stopDelay: TimeInterval
    ) {
        self.enabledServices = enabledServices
        gate = CallActivityGate(startDelay: startDelay, stopDelay: stopDelay)
    }

    func start() {
        guard timer == nil else { return }
        poll()
        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 0.2
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        let call = Self.activeCall(in: enabledServices)
        let now = ProcessInfo.processInfo.systemUptime
        switch gate.observe(call: call, at: now) {
        case .started(let call):
            onCallStarted?(call)
        case .switched(let from, let to):
            onCallSwitched?(from, to)
        case .stopped(let call):
            onCallStopped?(call)
        case nil:
            break
        }
    }

    private static func activeCall(in enabledServices: Set<CallService>) -> CallIdentity? {
        let candidates = processObjectIDs().compactMap { object -> Candidate? in
            guard
                let bundleID = stringProperty(kAudioProcessPropertyBundleID, on: object),
                let processID = pidProperty(on: object)
            else {
                return nil
            }
            let input = uint32Property(kAudioProcessPropertyIsRunningInput, on: object) != 0
            let output = uint32Property(kAudioProcessPropertyIsRunningOutput, on: object) != 0
            guard input || output else { return nil }

            if enabledServices.contains(.zoom),
               let priority = zoomBundlePriorities[bundleID] {
                return Candidate(
                    identity: CallIdentity(service: .zoom, processID: processID),
                    priority: priority
                )
            }
            if enabledServices.contains(.telemost), telemostBundleIDs.contains(bundleID) {
                return Candidate(
                    identity: CallIdentity(service: .telemost, processID: processID),
                    priority: 0
                )
            }
            return nil
        }

        // Prefer the per-meeting helper, then the newest process when two
        // helpers overlap briefly during a call handoff.
        return candidates.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.identity.processID > $1.identity.processID
        }.first?.identity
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
