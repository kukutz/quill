import CoreAudio
import Foundation

enum CallService: String, Hashable, Sendable {
    case zoom = "Zoom"
    case telemost = "Telemost"
    case talk = "Kontur Talk"
    case meetWeb = "Google Meet (browser)"
    case zoomWeb = "Zoom (browser)"
    case telemostWeb = "Telemost (browser)"
    /// Whatever a browser extension reports.
    case fed = "Browser extension"

    /// Found by quill itself in a browser's window.
    static let inBrowser: Set<CallService> = [.meetWeb, .zoomWeb, .telemostWeb]
}

/// A meeting identity derived from the audio process carrying the call. Zoom
/// normally replaces its meeting-host helper between calls, so the PID gives
/// us a boundary even when the old and new calls are closer together than the
/// normal stop debounce. Telemost is also keyed by its audio process PID.
struct CallIdentity: Equatable, Sendable {
    let service: CallService
    let processID: pid_t
    /// The meeting's code, for a call in a browser, whose process stays the
    /// same from call to call. Never logged or saved.
    var meeting: String?
    /// What the extension calls the service.
    var site: String?

    /// For the log.
    var label: String { site.map { "\($0) (extension)" } ?? service.rawValue }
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
    private nonisolated static let zoomBundlePriorities: [String: Int] = [
        "us.zoom.CptHost": 0,
        "us.zoom.zCCIMeetingHost": 1,
        "us.zoom.ZoomHybridConf": 2,
        "us.zoom.ZoomPhone": 3,
        "us.zoom.xos": 10,
    ]
    private nonisolated static let telemostBundleIDs: Set<String> = [
        "ru.yandex.desktop.telemost",
    ]
    private nonisolated static let talkBundleID = "kontur.talk"

    private let enabledServices: Set<CallService>
    private var gate: CallActivityGate
    private var browserCalls = BrowserCallTracker()
    private let browserPages = BrowserPages()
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
        let processes = AudioProcess.all()
        // A call in an app goes before one in a browser.
        let call = Self.activeCall(among: processes, in: enabledServices, current: gate.activeCall)
            ?? CallFeed.follow(
                active: gate.activeCall, fed: enabledServices.contains(.fed) ? CallFeed.shared.calls() : [],
                seen: browserCall(among: processes))
        let now = ProcessInfo.processInfo.systemUptime
        switch gate.observe(call: call, at: now) {
        case .started(let call):
            onCallStarted?(call)
        case .switched(let from, let to):
            onCallSwitched?(from, to)
        case .stopped(let call):
            browserCalls.forget()
            onCallStopped?(call)
        case nil:
            break
        }
    }

    /// Browsers are read only while one of them has the microphone.
    private func browserCall(among processes: [AudioProcess]) -> CallIdentity? {
        guard !enabledServices.isDisjoint(with: CallService.inBrowser) else { return nil }
        var holding: [String: pid_t] = [:]
        for process in processes where process.input {
            if let browser = Browser.of(bundleID: process.bundleID) { holding[browser] = process.pid }
        }
        if holding.isEmpty { browserPages.rest() } else { browserPages.refresh(holding.keys.sorted()) }
        return browserCalls.observe(holding: holding, pages: holding.isEmpty ? [:] : browserPages.latest)
    }

    /// The call going on among `processes`, if any. `current` is the call
    /// already followed.
    nonisolated static func activeCall(
        among processes: [AudioProcess], in enabledServices: Set<CallService>, current: CallIdentity? = nil
    ) -> CallIdentity? {
        var candidates = processes.compactMap { process -> Candidate? in
            guard process.input || process.output else { return nil }
            if enabledServices.contains(.zoom),
               let priority = zoomBundlePriorities[process.bundleID] {
                return Candidate(
                    identity: CallIdentity(service: .zoom, processID: process.pid),
                    priority: priority
                )
            }
            if enabledServices.contains(.telemost), telemostBundleIDs.contains(process.bundleID) {
                return Candidate(
                    identity: CallIdentity(service: .telemost, processID: process.pid),
                    priority: 0
                )
            }
            return nil
        }
        if enabledServices.contains(.talk), let call = talkCall(among: processes, current: current) {
            candidates.append(Candidate(identity: call, priority: 20))
        }

        // Prefer the per-meeting helper, then the newest process when two
        // helpers overlap briefly during a call handoff.
        return candidates.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.identity.processID > $1.identity.processID
        }.first?.identity
    }

    /// Kontur Talk opens the microphone and the sound together, in its main
    /// process and a helper. Only both start a call, so that a notification or
    /// a microphone check doesn't; either keeps it going. Known by the main
    /// process, because which of the two has the microphone can change.
    private nonisolated static func talkCall(among processes: [AudioProcess], current: CallIdentity?) -> CallIdentity? {
        let talk = processes.filter { $0.bundleID == talkBundleID || $0.bundleID.hasPrefix(talkBundleID + ".") }
        let (input, output) = (talk.contains(where: \.input), talk.contains(where: \.output))
        guard current?.service == .talk ? input || output : input && output,
            let pid = talk.first(where: { $0.bundleID == talkBundleID })?.pid ?? talk.map(\.pid).min()
        else { return nil }
        return CallIdentity(service: .talk, processID: pid)
    }
}
