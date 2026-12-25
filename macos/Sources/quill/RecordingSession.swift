import Foundation

/// One meeting recording: a timestamped folder holding two independent tracks
/// (mic = you, system = them) plus a meta.json written on stop, or by
/// `SessionRecovery` after a crash. Tracks
/// are separate on purpose — whisper does better on clean single-source audio,
/// and two tracks give free two-party diarization.
///
/// The session owns lifecycle policy (rca-006): each track has a health state
/// machine fed by recorder events and a one-second watchdog. A stalled track
/// is restarted into a new numbered segment on the current audio route; prior
/// segments are never reopened or modified. All offsets share one monotonic
/// session clock, and the final metadata says whether each track ran
/// `complete`, `recovered`, or `incomplete` — a recovered session is usable
/// but never represented as uninterrupted.
@MainActor
final class RecordingSession {
    /// Externally visible capture health, published whenever it changes.
    struct CaptureStatus: Equatable {
        enum Display: Equatable {
            case healthy
            case recovering(TrackKind)
            case degraded(TrackKind)
        }

        var display: Display
        var didRecover: Bool
        var signalWarning: Bool

        static let allHealthy = CaptureStatus(display: .healthy, didRecover: false, signalWarning: false)
    }

    /// What stop() hands back so the app can warn before transcription.
    struct StopResult {
        let dir: URL
        let status: TrackStatus
    }

    let dir: URL
    let startedAt = Date()

    /// Fired on the main actor when the visible capture status changes.
    var onStatus: ((CaptureStatus) -> Void)?
    /// Fired once per degradation episode — never once per watchdog tick.
    var onDegraded: ((TrackKind) -> Void)?
    /// Fired once when the system track goes exact-zero mid-call while the
    /// mic still carries signal (upstream #81); argument is session ms.
    var onSystemSilence: ((Int) -> Void)?

    /// System track that carried real audio, then exact zeros for this long
    /// while the mic kept delivering signal: the call app's output stopped
    /// reaching the tap (seen when a screen recording starts). Callbacks keep
    /// arriving, so the stall watchdog never fires.
    nonisolated static let systemSilenceRebuildMs = 30_000
    private var systemCarriedSignal = false
    private var systemSilenceHandled = false
    /// Session time of the newest audible buffer on any track.
    private var lastAudibleMs = 0

    /// Per-track lifecycle: the recorder, its health machine, and the
    /// segments recorded so far. Reference type so tick can mutate in place.
    private final class TrackState {
        let recorder: any TrackRecorder
        var machine: TrackHealthMachine?
        var segments: [SessionMeta.Segment] = []
        var warnings: [String] = []
        var segmentIndex = 1
        var pendingRestart: (dueMs: Int, attempt: Int)?
        var lastBufferEndMs: Int?

        init(recorder: any TrackRecorder) {
            self.recorder = recorder
        }
    }

    private let clock = SessionClock.started()
    private let policy: CapturePolicy
    private let nowMs: () -> Int
    private let tracks: [TrackState]
    private var watchdog: Timer?
    private var live = false
    private var lastPublished = CaptureStatus.allHealthy
    private var journal: SessionJournal?

    private static let folderFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy.MM.dd-HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Create the session folder under `root` (yyyy.MM.dd-HHmm, suffixed on
    /// collision) without starting capture yet. Recorders, policy, and the
    /// time source are injectable so orchestration tests can run with fakes,
    /// short thresholds, and a manual clock.
    init(
        root: URL,
        recorders: [any TrackRecorder]? = nil,
        policy: CapturePolicy = .production,
        nowMs: (() -> Int)? = nil
    ) throws {
        let base = Self.folderFormat.string(from: startedAt)
        var candidate = root.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent("\(base)-\(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        dir = candidate

        self.policy = policy
        // System first: its TCC prompt and tap construction are the likelier
        // startup failures, and the mic is cheaper to roll back.
        self.tracks = (recorders ?? [SystemAudioRecorder(), MicRecorder()]).map(TrackState.init)
        let clock = self.clock
        self.nowMs = nowMs ?? { clock.nowMs() }
    }

    /// Start all tracks with the all-or-nothing rule: a startup failure tears
    /// down whatever already started so we never run half a session silently.
    /// Once live, one track's failure no longer stops the other — it enters
    /// recovery independently. The watchdog starts after all recorders are up.
    func start() throws {
        var started: [TrackState] = []
        for track in tracks {
            do {
                try startSegment(track)
                started.append(track)
            } catch {
                for rollback in started {
                    _ = rollback.recorder.stop()
                }
                throw error
            }
        }
        live = true
        startWatchdog()
    }

    /// Stop every track, derive final statuses, and atomically write typed v2
    /// metadata. Watchdog and pending retries are invalidated first so a
    /// delayed retry can never start a recorder after the session ends.
    func stop() -> StopResult {
        guard live else { return StopResult(dir: dir, status: .incomplete) }
        live = false
        watchdog?.invalidate()
        watchdog = nil

        let stopMs = nowMs()
        var trackMetas: [SessionMeta.Track] = []
        var worst = TrackStatus.complete
        for track in tracks {
            track.pendingRestart = nil
            track.machine?.stopped()
            let finalTelemetry = track.recorder.telemetry()
            record(track.recorder.stop(), into: track)
            let status =
                track.machine?.finalize(
                    stopMs: stopMs,
                    telemetry: finalTelemetry,
                    sessionLastBufferEndMs: track.lastBufferEndMs
                ) ?? .incomplete
            if status.severity > worst.severity { worst = status }
            trackMetas.append(
                SessionMeta.Track(
                    kind: track.recorder.kind,
                    speaker: track.recorder.kind.speaker,
                    status: status,
                    segments: track.segments,
                    interruptions: track.machine?.interruptions ?? [],
                    warnings: (track.machine?.warnings ?? []) + track.warnings
                ))
        }
        trackMetas.sort { $0.kind == .mic && $1.kind != .mic }
        for t in trackMetas.indices {
            for s in trackMetas[t].segments.indices {
                trackMetas[t].segments[s].file = SegmentArchive.finish(trackMetas[t].segments[s].file, in: dir)
            }
        }

        let ended = Date()
        let iso = ISO8601DateFormatter()
        let meta = SessionMeta(
            schema_version: 2,
            started: iso.string(from: startedAt),
            ended: iso.string(from: ended),
            duration_seconds: Int(ended.timeIntervalSince(startedAt)),
            status: worst,
            tracks: trackMetas
        )
        do {
            try meta.write(to: dir)
            SessionJournal.remove(from: dir)
        } catch {
            FileHandle.standardError.write(Data("meta.json write failed: \(error)\n".utf8))
        }
        return StopResult(dir: dir, status: worst)
    }

    /// One watchdog pass. Internal so orchestration tests can drive time
    /// manually; the production timer calls this once per second.
    func tick() {
        guard live else { return }
        let now = nowMs()
        for track in tracks {
            if let pending = track.pendingRestart, now >= pending.dueMs {
                track.pendingRestart = nil
                performRestart(track)
            }
            guard track.machine != nil else { continue }
            let telemetry = track.recorder.telemetry()
            if let audible = telemetry.lastAudibleMs { lastAudibleMs = max(lastAudibleMs, audible) }
            if let command = track.machine!.tick(nowMs: now, telemetry: telemetry) {
                execute(command, on: track)
            }
        }
        checkSystemSilence(nowMs: now)
        updateJournal()
        publishStatus()
    }

    /// Note a new segment on disk once its first sound has arrived.
    private func updateJournal() {
        let iso = ISO8601DateFormatter()
        let current = SessionJournal(
            pid: getpid(), started: iso.string(from: startedAt),
            tracks: tracks.map { track in
                let kind = track.recorder.kind
                var segments = track.segments.map {
                    SessionJournal.Segment(file: $0.file, start_offset_ms: $0.start_offset_ms)
                }
                let open = kind.segmentFile(index: track.segmentIndex)
                if let first = track.recorder.telemetry().firstWriteMs, segments.last?.file != open {
                    segments.append(.init(file: open, start_offset_ms: first))
                }
                return .init(kind: kind, segments: segments)
            })
        guard current != journal else { return }
        do {
            try current.write(to: dir)
            journal = current
        } catch {
            FileHandle.standardError.write(Data("\(SessionJournal.fileName) write failed: \(error)\n".utf8))
        }
    }

    /// How long both tracks have been below the audible level.
    func quietMs() -> Int { nowMs() - lastAudibleMs }

    /// Pure decision for the mid-call system silence check.
    nonisolated static func systemWentSilent(
        system: TelemetrySnapshot, mic: TelemetrySnapshot?, carriedSignal: Bool, thresholdMs: Int
    ) -> Bool {
        guard carriedSignal, system.zeroRunMs >= thresholdMs, let mic else { return false }
        // A live microphone is never exact zero; a hardware-muted one is.
        return mic.framesWritten > 0 && mic.zeroRunMs == 0
    }

    /// Rebuild the system tap once on a fresh segment, keep what was already
    /// written, record a warning, and tell the user. If the rebuilt tap is
    /// silent too, the ordinary silence warning stays on in the menu.
    private func checkSystemSilence(nowMs now: Int) {
        guard !systemSilenceHandled, let system = trackState(for: .system),
            system.machine != nil, system.pendingRestart == nil
        else { return }
        let telemetry = system.recorder.telemetry()
        if telemetry.framesWritten > 0, telemetry.zeroRunMs == 0 { systemCarriedSignal = true }
        guard
            Self.systemWentSilent(
                system: telemetry,
                mic: trackState(for: .mic)?.recorder.telemetry(),
                carriedSignal: systemCarriedSignal,
                thresholdMs: Self.systemSilenceRebuildMs
            )
        else { return }
        systemSilenceHandled = true
        FileHandle.standardError.write(
            Data("system audio went silent mid-call — rebuilding the tap\n".utf8))
        record(system.recorder.stop(), into: system)
        system.segmentIndex += 1
        system.machine?.segmentRotated(
            atMs: now,
            warning: "system audio went exact-zero while the mic had signal — tap rebuilt"
        )
        do {
            try startSegment(system)
        } catch {
            system.machine?.fault(atMs: nowMs())
        }
        onSystemSilence?(now - Self.systemSilenceRebuildMs)
    }

    // MARK: -

    private func startWatchdog() {
        // Explicitly .common: the default run-loop mode stops firing while
        // the user holds the menu open, which would blind the watchdog.
        let timer = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { [weak self] in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    /// Start the track's next numbered segment and (on first start) its
    /// health machine.
    private func startSegment(_ track: TrackState) throws {
        let kind = track.recorder.kind
        let name = kind.segmentFile(index: track.segmentIndex)
        let url = dir.appendingPathComponent(SegmentArchive.recordingName(for: name))
        try track.recorder.start(url: url, clock: clock) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handle(event, on: kind)
            }
        }
        if track.machine == nil {
            track.machine = TrackHealthMachine(kind: kind, policy: policy, startMs: nowMs())
        }
    }

    private func trackState(for kind: TrackKind) -> TrackState? {
        tracks.first { $0.recorder.kind == kind }
    }

    private func handle(_ event: RecorderEvent, on kind: TrackKind) {
        guard live, let track = trackState(for: kind), track.machine != nil else { return }
        switch event {
        case .routeChanged:
            track.machine!.routeEvent(atMs: nowMs())
        case .transportStopped, .writeFailed:
            track.machine!.fault(atMs: nowMs())
        case .voiceProcessingSilent:
            rotateAfterVoiceFallback(track)
        }
        publishStatus()
    }

    /// The voice-processing graph proved silent: keep the zero-only startup
    /// segment on disk with a warning and continue raw capture in the next
    /// numbered segment. A fallback rotation is a warning, not an
    /// interruption episode.
    private func rotateAfterVoiceFallback(_ track: TrackState) {
        record(track.recorder.stop(), into: track)
        track.segmentIndex += 1
        track.machine?.segmentRotated(
            atMs: nowMs(),
            warning: "voice processing delivered silence — capture restarted raw"
        )
        do {
            try startSegment(track)
        } catch {
            FileHandle.standardError.write(
                Data(
                    "\(track.recorder.kind.label) raw fallback failed: \(error)\n".utf8
                ))
            track.machine?.fault(atMs: nowMs())
        }
    }

    private func execute(_ command: TrackHealthMachine.Command, on track: TrackState) {
        switch command {
        case .restart(_, let delayMs):
            if delayMs <= 0 {
                performRestart(track)
            } else {
                track.pendingRestart = (dueMs: nowMs() + delayMs, attempt: 0)
            }
        case .declareDegraded:
            FileHandle.standardError.write(
                Data(
                    "\(track.recorder.kind.label) capture lost — recovery exhausted\n".utf8
                ))
            onDegraded?(track.recorder.kind)
        }
    }

    /// One serialized recovery step: close the current segment (preserving
    /// whatever it captured), then rebuild the recorder on the current route
    /// into the next numbered file.
    private func performRestart(_ track: TrackState) {
        guard live else { return }
        record(track.recorder.stop(), into: track)
        track.segmentIndex += 1
        let now = nowMs()
        do {
            try startSegment(track)
            track.machine?.restartSucceeded(atMs: now)
        } catch {
            if let command = track.machine?.restartFailed(atMs: nowMs(), error: "\(error)") {
                execute(command, on: track)
            }
        }
    }

    /// Append a finished segment to the track's metadata record. A segment
    /// that never wrote a buffer stays on disk but earns no metadata entry —
    /// there is nothing to transcribe or align.
    private func record(_ stats: SegmentStats?, into track: TrackState) {
        guard let stats else { return }
        if let end = stats.lastBufferEndMs {
            track.lastBufferEndMs = max(track.lastBufferEndMs ?? 0, end)
        }
        guard let first = stats.firstWriteMs, stats.framesWritten > 0 else { return }
        track.segments.append(
            SessionMeta.Segment(
                file: SegmentArchive.finalName(for: stats.file),
                start_offset_ms: first,
                end_offset_ms: stats.lastBufferEndMs ?? first,
                frames_written: stats.framesWritten,
                sample_rate_hz: stats.sampleRateHz,
                channels: stats.channels
            ))
    }

    private func captureStatus() -> CaptureStatus {
        var display = CaptureStatus.Display.healthy
        for track in tracks {
            guard let machine = track.machine else { continue }
            switch machine.state {
            case .degraded:
                display = .degraded(machine.kind)
            case .recovering, .suspect:
                if case .degraded = display { break }
                display = .recovering(machine.kind)
            case .starting, .healthy, .stopped:
                break
            }
        }
        return CaptureStatus(
            display: display,
            didRecover: tracks.contains { $0.machine?.didRecover == true },
            signalWarning: tracks.contains { $0.machine?.signalWarningActive == true }
        )
    }

    private func publishStatus() {
        let status = captureStatus()
        guard status != lastPublished else { return }
        lastPublished = status
        onStatus?(status)
    }
}
