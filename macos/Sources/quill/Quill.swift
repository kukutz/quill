import AppKit
import ArgumentParser
import Foundation

@main
struct Quill: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quill",
        abstract: "Local meeting recorder + transcriber. Records mic and system audio as two tracks, then transcribes on-device.",
        subcommands: [Run.self, Doctor.self, Reprocess.self, Install.self, Voices.self],
        defaultSubcommand: Run.self
    )
}

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run the menu-bar daemon (default)."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    mutating func run() async throws {
        // The async root command may invoke subcommands from a cooperative
        // executor. Hop explicitly to the main actor before touching AppKit;
        // `assumeIsolated` traps when a LaunchAgent starts us off-main.
        try await runMain()
    }

    @MainActor
    private func runMain() throws {
        let root = Config.resolveRoot(cliOverride: out)

        // Non-blocking: permissions prompt on first recording, so warnings at
        // startup are informational, not fatal.
        let checks = DoctorReport.run(recordingsRoot: root)
        if !DoctorReport.allOK(checks) {
            // Every failing check (microphone denied, recordings folder
            // unusable) needs the user to act; retrying can't fix it. Exit 0 so
            // the LaunchAgent's KeepAlive{SuccessfulExit:false} doesn't
            // relaunch quill into the same failure forever (upstream #60).
            FileHandle.standardError.write(Data("startup checks failed:\n".utf8))
            DoctorReport.print(checks)
            let failed = checks.compactMap { check -> String? in
                if case .fail(let why) = check.status { return "\(check.name): \(why)" }
                return nil
            }
            notifyUser(
                title: "quill can't start",
                body: failed.joined(separator: "; ") + " — fix it, then run quill install --launch-at-login",
                wait: true
            )
            throw ExitCode.success
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let controller = AppController(root: root)

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler {
            FileHandle.standardError.write(Data("\nshutting down\n".utf8))
            MainActor.assumeIsolated { controller.shutdown() }
        }
        sigint.resume()
        signal(SIGINT, SIG_IGN)

        FileHandle.standardError.write(
            Data(
                "quill up · recordings → \(root.path) · ^C to quit\n".utf8
            ))
        app.run()
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check microphone, system audio, and recordings folder."
    )

    func run() throws {
        let checks = DoctorReport.run(recordingsRoot: Config.resolveRoot(cliOverride: nil))
        DoctorReport.print(checks)
        if !DoctorReport.allOK(checks) {
            throw ExitCode(1)
        }
    }
}

struct Reprocess: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Regenerate a finished session transcript with the current config."
    )

    @Argument(help: "Session directory containing meta.json and recorded audio.")
    var session: String

    mutating func run() async throws {
        let dir = URL(
            fileURLWithPath: (session as NSString).expandingTildeInPath,
            isDirectory: true
        )
        guard FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("meta.json").path
        ) else {
            throw ValidationError("meta.json not found in \(dir.path)")
        }
        guard Config.transcriptionEnabled() else {
            throw ValidationError("transcription is disabled in \(Config.path.path)")
        }
        try await TranscriptionCoordinator().processNow(dir)
        print("✓ transcript regenerated: \(dir.path)")
    }
}

/// Owns the menu bar, the current recording session, and the elapsed-time
/// ticker. All state transitions happen on the main actor.
@MainActor
final class AppController {
    private enum RecordingOrigin: Equatable {
        case manual
        case automatic(CallService)

        var label: String? {
            switch self {
            case .manual: nil
            case .automatic(let service): "\(service.rawValue) auto"
            }
        }
    }

    private let root: URL
    private let menuBar = MenuBarController()
    private let transcription = TranscriptionCoordinator()
    private var session: RecordingSession?
    private var sessionOrigin: RecordingOrigin?
    private var captureStatus = RecordingSession.CaptureStatus.allHealthy
    private var ticker: Timer?
    private var callMonitor: CallActivityMonitor?
    private var inputGuard: PreferredInputGuard?

    init(root: URL) {
        self.root = root
        menuBar.onToggle = { [weak self] in self?.toggle() }
        menuBar.onOpenFolder = { [weak self] in self?.openFolder() }
        menuBar.onQuit = { [weak self] in self?.shutdown() }
        menuBar.update(.idle)

        if let preference = PreferredInputGuard.Preference(config: Config.preferredInput()) {
            let guardian = PreferredInputGuard(preference: preference)
            guardian.start()
            inputGuard = guardian
        }

        var automaticServices = Set<CallService>()
        if Config.zoomAutoRecordEnabled() { automaticServices.insert(.zoom) }
        if Config.telemostAutoRecordEnabled() { automaticServices.insert(.telemost) }
        if !automaticServices.isEmpty {
            let monitor = CallActivityMonitor(
                enabledServices: automaticServices,
                startDelay: Config.autoRecordStartDelay(),
                stopDelay: Config.autoRecordStopDelay()
            )
            monitor.onCallStarted = { [weak self] call in self?.callStarted(call) }
            monitor.onCallSwitched = { [weak self] from, to in
                self?.callSwitched(from: from, to: to)
            }
            monitor.onCallStopped = { [weak self] call in self?.callStopped(call) }
            callMonitor = monitor
            monitor.start()
            let names = automaticServices.map(\.rawValue).sorted().joined(separator: ", ")
            FileHandle.standardError.write(Data(
                "auto-record enabled for \(names) · start after \(Config.autoRecordStartDelay())s · stop after \(Config.autoRecordStopDelay())s\n".utf8
            ))
        }

        BackgroundWork.start { [transcription, root] in
            await transcription.setStatusHandler { status in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.showTranscription(status)
                    }
                }
            }
            await transcription.resumePending(root: root)
        }
    }

    /// Stop any live session cleanly (finalizing files) and exit.
    func shutdown() {
        callMonitor?.stop()
        inputGuard?.stop()
        stopSession()
        NSApp.terminate(nil)
    }

    private func toggle() {
        if session == nil {
            startSession(origin: .manual)
        } else {
            stopSession()
        }
    }

    private func startSession(origin: RecordingOrigin) {
        guard session == nil else { return }
        do {
            let newSession = try RecordingSession(root: root)
            newSession.onStatus = { [weak self] status in
                self?.captureStatus = status
                self?.refreshMenu()
            }
            newSession.onDegraded = { kind in
                // The session fires this once per degradation episode, so the
                // user gets one notification, not one per watchdog tick.
                notifyUser(
                    title: "quill — \(kind.label) capture lost",
                    body: "Recovery failed; the recording will be marked incomplete."
                )
            }
            newSession.onSystemSilence = { atMs in
                let s = max(0, atMs / 1000)
                notifyUser(
                    title: "quill — call audio went silent",
                    body: String(format: "System audio stopped at %d:%02d; capture was restarted. Check that the other side is still recorded.", s / 60, s % 60)
                )
            }
            try newSession.start()
            session = newSession
            sessionOrigin = origin
            captureStatus = .allHealthy
            let source = origin.label.map { " (\($0))" } ?? ""
            FileHandle.standardError.write(Data(
                "● recording\(source) → \(newSession.dir.path)\n".utf8
            ))
        } catch {
            FileHandle.standardError.write(Data("recording start failed: \(error)\n".utf8))
            notifyUser(title: "quill — recording failed", body: "\(error)")
            return
        }

        refreshMenu()
        // Explicitly .common so the elapsed counter and menu state keep
        // updating while the menu is open (event-tracking run-loop mode).
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopSession() {
        guard let session else { return }
        let result = session.stop()
        let elapsed = Self.format(Date().timeIntervalSince(session.startedAt))
        FileHandle.standardError.write(
            Data(
                "○ stopped · \(elapsed) · \(result.status.rawValue) · \(session.dir.path)\n".utf8
            ))
        self.session = nil
        sessionOrigin = nil
        captureStatus = .allHealthy
        ticker?.invalidate()
        ticker = nil
        menuBar.update(.idle)

        // Warn about a gap before the later "transcript ready" notification
        // implies everything went fine. Transcription still runs — recovered
        // and incomplete sessions keep whatever audio they have.
        switch result.status {
        case .complete:
            break
        case .recovered:
            notifyUser(
                title: "quill — recording recovered",
                body: "Capture was interrupted and resumed; see meta.json for the gap."
            )
        case .incomplete:
            notifyUser(
                title: "quill — recording incomplete",
                body: "Part of the session was not captured; see meta.json."
            )
        }
        let dir = session.dir
        BackgroundWork.start { [transcription] in
            await transcription.enqueue(dir)
        }
    }

    private func callStarted(_ call: CallIdentity) {
        guard session == nil else {
            FileHandle.standardError.write(Data(
                "\(call.service.rawValue) call detected · recording already active; leaving manual state unchanged\n".utf8
            ))
            return
        }
        FileHandle.standardError.write(Data(
            "\(call.service.rawValue) call detected · starting recording\n".utf8
        ))
        startSession(origin: .automatic(call.service))
    }

    private func callSwitched(from: CallIdentity, to: CallIdentity) {
        guard case .automatic(let service) = sessionOrigin,
              service == from.service else {
            return
        }
        FileHandle.standardError.write(Data(
            "\(from.service.rawValue) call changed to \(to.service.rawValue) · splitting recording session\n".utf8
        ))
        stopSession()
        startSession(origin: .automatic(to.service))
    }

    private func callStopped(_ call: CallIdentity) {
        guard case .automatic(let service) = sessionOrigin,
              service == call.service else {
            return
        }
        FileHandle.standardError.write(Data(
            "\(call.service.rawValue) call ended · stopping automatic recording\n".utf8
        ))
        stopSession()
    }

    /// Rebuild the menu presentation from capture status plus elapsed time.
    private func refreshMenu() {
        guard let session else { return }
        let elapsed = Self.format(Date().timeIntervalSince(session.startedAt))
        let display: MenuBarController.Display
        switch captureStatus.display {
        case .healthy:
            display = .recording(elapsed: elapsed)
        case .recovering(let kind):
            display = .recovering(track: kind.label, elapsed: elapsed)
        case .degraded(let kind):
            display = .degraded(track: kind.label, elapsed: elapsed)
        }
        menuBar.update(display, signalWarning: captureStatus.signalWarning)
    }

    private func showTranscription(_ status: TranscriptionCoordinator.Status) {
        switch status {
        case .idle:
            menuBar.updateTranscription(nil)
        case .transcribing(let name, let queued):
            menuBar.updateTranscription(
                queued > 0 ? "transcribing \(name) · \(queued) queued" : "transcribing \(name)"
            )
        case .failed(let name):
            menuBar.updateTranscription("transcription failed · \(name)")
        }
    }

    private func tick() {
        refreshMenu()
    }

    private func openFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    private static func format(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
