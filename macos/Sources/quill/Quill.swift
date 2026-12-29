import AppKit
import ApplicationServices
import ArgumentParser
import Foundation
import Synchronization

@main
struct Quill: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quill",
        abstract: "Local meeting recorder + transcriber. Records mic and system audio as two tracks, then transcribes on-device.",
        version: AppVersion.text,
        subcommands: [Run.self, Doctor.self, Reprocess.self, Install.self, Voices.self, LiveTest.self, LiveReplay.self, LiveDiarizeTest.self, CallProbeCommand.self, AssistTokenCommand.self, SetupGigaAM.self, Listen.self],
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
        // Start AppKit's event loop from a run-loop callout, not from inside
        // this task. Running `app.run()` inside the main-queue job that hosts
        // the async command starves the main dispatch queue: MainActor tasks,
        // DispatchQueue.main work and signal handlers never run (the live
        // panel stayed empty and SIGINT/SIGTERM were ignored). Suspending this
        // task forever frees the main queue; the runtime's CFRunLoop then
        // performs the block, and NSApplication drains the queue as usual.
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            NSApplication.shared.run()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
    }

    /// Kept alive for the process lifetime (runMain returns before the loop).
    @MainActor private static var controller: AppController?
    @MainActor private static var delegate: RunningCopy.Delegate?
    @MainActor private static var signalSources: [DispatchSourceSignal] = []

    @MainActor
    private func runMain() throws {
        let byIcon = RunningCopy.isOpenedByIcon()
        guard RunningCopy.claim() else {
            FileHandle.standardError.write(Data("quill is already running\n".utf8))
            RunningCopy.askToShow()
            throw ExitCode.success
        }
        // The Finder leaves nowhere to write to.
        if byIcon { freopen(RunningCopy.log, "a", stderr) }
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
                body: failed.joined(separator: "; ") + " — fix it, then start quill again",
                wait: true
            )
            throw ExitCode.success
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let controller = AppController(cliRoot: out)
        Self.controller = controller
        let delegate = RunningCopy.Delegate { controller.showSettings() }
        app.delegate = delegate
        Self.delegate = delegate
        // Otherwise a click would seem to do nothing but add a small feather.
        if byIcon { controller.showSettings() }

        // ^C and `launchctl bootout`/stop (SIGTERM) both close the recording
        // cleanly: an unfinished CAF has no packet table and is unreadable.
        for signo in [SIGINT, SIGTERM] {
            let source = DispatchSource.makeSignalSource(signal: signo, queue: .main)
            source.setEventHandler {
                FileHandle.standardError.write(
                    Data("\nshutting down (\(signo == SIGTERM ? "SIGTERM" : "SIGINT"))\n".utf8))
                MainActor.assumeIsolated { controller.shutdown() }
            }
            source.resume()
            signal(signo, SIG_IGN)
            Self.signalSources.append(source)
        }

        FileHandle.standardError.write(
            Data(
                "quill up · recordings → \(root.path) · ^C to quit\n".utf8
            ))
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

    @Option(help: "Engine for this run: whisper, parakeet or gigaam (default: the config's).")
    var engine: String?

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
        try await TranscriptionCoordinator(engineName: engine).processNow(dir)
        print("✓ transcript regenerated: \(dir.path)")
    }
}

struct SetupGigaAM: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup-gigaam",
        abstract: "Download the GigaAM engine's files (about 1 GB; Russian only, Apple Silicon)."
    )

    @Flag(help: "Also make GigaAM the transcription engine in the config.")
    var use = false

    mutating func run() async throws {
        let installer = GigaAMInstaller()
        let missing = installer.missing
        if missing.isEmpty {
            print("✓ already in \(installer.directory.path)")
        } else {
            for item in missing { print("  \(item.source.absoluteString)") }
            let shown = Mutex(-1)
            try await installer.install { fraction in
                let percent = Int(fraction * 100)
                let isNew = shown.withLock { last in
                    defer { last = max(last, percent) }
                    return percent > last
                }
                if isNew { FileHandle.standardError.write(Data("\r\(percent)%".utf8)) }
            }
            print("\n✓ downloaded and verified: \(installer.directory.path)")
        }
        if use {
            try ConfigFile().chooseEngine("gigaam")
            print("✓ transcription.engine is gigaam in \(Config.path.path)")
        } else {
            print("  to use it: Settings → Transcription, or run with --use")
        }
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

        var service: CallService? {
            if case .automatic(let service) = self { service } else { nil }
        }
    }

    /// `--out`, which overrides the configured folder.
    private let cliRoot: String?
    private var root: URL
    /// The call currently detected, even when it didn't start the recording.
    private var inCall: CallIdentity?
    private var lastDiskCheck = Date.distantPast
    private var freeMB: Double?
    private let menuBar = MenuBarController()
    private let transcription = TranscriptionCoordinator()
    private var session: RecordingSession?
    private var sessionOrigin: RecordingOrigin?
    private var captureStatus = RecordingSession.CaptureStatus.allHealthy
    private var ticker: Timer?
    private var callMonitor: CallActivityMonitor?
    private var feedServer: FeedServer?
    private var inputGuard: PreferredInputGuard?
    private var live: LiveSession?
    private var lastLive: LiveSession?
    private var livePanel: LiveTranscriptPanel?
    private var probe: CallProbe?
    private var roster: CallRoster?
    private var assistPanel: AssistPanel?
    private var assistHotKey: GlobalHotKey?
    private var asking = false
    private var settingsWindow: SettingsWindow?
    private var settingsTimer: Timer?
    /// A changed setting waits for the recording or call to end.
    private var needsConfigure = false
    /// What the live models were last loaded for, and the window built for.
    private var warmed: String?
    private var panelShape = ""

    init(cliRoot: String?) {
        self.cliRoot = cliRoot
        root = Config.resolveRoot(cliOverride: cliRoot)
        menuBar.onToggle = { [weak self] in self?.toggle() }
        menuBar.onOpenFolder = { [weak self] in self?.openFolder() }
        menuBar.onSettings = { [weak self] in self?.showSettings() }
        menuBar.onQuit = { [weak self] in self?.shutdown() }
        menuBar.onToggleLive = { [weak self] in self?.livePanel?.toggle() }
        menuBar.onAsk = { [weak self] in self?.ask(nil) }
        menuBar.update(.idle)
        // Before a call can start a recording of this process.
        let interrupted = SessionRecovery.interrupted(in: root)
        configure()

        BackgroundWork.start { [transcription, root] in
            for dir in interrupted { Self.recover(dir) }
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

    nonisolated private static func recover(_ dir: URL) {
        do {
            guard try SessionRecovery.recover(dir) else { return }
            FileHandle.standardError.write(Data("recovered an interrupted recording · \(dir.path)\n".utf8))
            notifyUser(
                title: tr("quill — recording saved", "quill — запись спасена"),
                body: tr(
                    "quill stopped unexpectedly during \(dir.lastPathComponent). What was recorded before that is kept and will be transcribed.",
                    "Во время записи \(dir.lastPathComponent) quill внезапно остановился. Всё записанное до этого сохранено и будет расшифровано."))
        } catch {
            FileHandle.standardError.write(Data("couldn't recover \(dir.path): \(error)\n".utf8))
        }
    }

    // MARK: Settings

    func showSettings(_ pane: SettingsView.Pane? = nil) {
        let window = settingsWindow ?? SettingsWindow()
        settingsWindow = window
        window.onChange = { [weak self] in self?.settingsChanged() }
        window.show(pane)
    }

    /// Everything read at the time of use (engine, language, names, limits)
    /// needs nothing here. The rest is rebuilt, but not under a recording or
    /// a call: that would restart the call monitor and with it the recording.
    private func settingsChanged() {
        UILanguage.reload()
        showTextSize(Config.liveTextSize())
        menuBar.relabel()
        needsConfigure = true
        settingsTimer?.invalidate()
        // Several switches flipped in a row are one change.
        settingsTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.configureIfIdle() }
        }
    }

    private func configureIfIdle() {
        guard needsConfigure, session == nil, inCall == nil else { return }
        configure()
    }

    /// Set up the parts that live between recordings; again after a change.
    private func configure() {
        needsConfigure = false
        UILanguage.reload()
        root = Config.resolveRoot(cliOverride: cliRoot)
        menuBar.relabel()
        configureLive()
        askPermissions()

        inputGuard?.stop()
        inputGuard = nil
        if let preference = PreferredInputGuard.Preference(config: Config.preferredInput()) {
            let guardian = PreferredInputGuard(preference: preference)
            guardian.start()
            inputGuard = guardian
        }
        configureFeed()
        configureCallMonitor()
    }

    private func configureFeed() {
        guard Config.browserExtensionEnabled() else {
            feedServer?.stop()
            feedServer = nil
            return
        }
        guard feedServer == nil else { return }
        FeedConnections.shared.onAsk = { [weak self] in
            Task { @MainActor in self?.showSettings(.calls) }
        }
        let server = FeedServer()
        feedServer = server
        server.start { problem in
            FileHandle.standardError.write(Data(
                (problem.map { "browser extension: can't listen on port \(FeedServer.port): \($0)\n" }
                    ?? "browser extension: listening on 127.0.0.1:\(FeedServer.port) · \(FeedConnections.shared.list.count) allowed\n").utf8))
        }
    }

    private func configureCallMonitor() {
        callMonitor?.stop()
        callMonitor = nil
        var automaticServices = Set<CallService>()
        if Config.zoomAutoRecordEnabled() { automaticServices.insert(.zoom) }
        if Config.telemostAutoRecordEnabled() { automaticServices.insert(.telemost) }
        if Config.talkAutoRecordEnabled() { automaticServices.insert(.talk) }
        if Config.browserAutoRecordEnabled() {
            automaticServices.formUnion(CallService.inBrowser)
            if Config.browserExtensionEnabled() {
                automaticServices.insert(.fed)
            } else if !AXIsProcessTrusted() {
                FileHandle.standardError.write(Data(
                    "accessibility: not granted · calls in browsers can't be told (System Settings → Privacy & Security → Accessibility)\n".utf8))
            }
        }
        guard !automaticServices.isEmpty else { return }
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

    /// Names from the call app need permissions; ask only when they are on.
    private func askPermissions() {
        guard Config.callNamesEnabled() else { return }
        FileHandle.standardError.write(
            Data(
                (AXIsProcessTrusted()
                    ? "accessibility: granted · Zoom speaker names on\n"
                    : "accessibility: not granted · no Zoom speaker names (System Settings → Privacy & Security → Accessibility)\n").utf8
            ))
        // The green frame around the active speaker is only on screen.
        // Asking adds quill to the list in System Settings.
        guard Config.callNamesFromScreen() else { return }
        let granted = ZoomScreen.permitted || CGRequestScreenCaptureAccess()
        FileHandle.standardError.write(
            Data(
                (granted
                    ? "screen recording: granted · active speaker on\n"
                    : "screen recording: not granted · no active speaker (System Settings → Privacy & Security → Screen & System Audio Recording)\n").utf8
            ))
    }

    private func configureLive() {
        assistHotKey?.unregister()
        assistHotKey = nil
        guard Config.liveEnabled() else {
            livePanel?.hide()
            livePanel = nil
            assistPanel = nil
            lastLive = nil
            warmed = nil
            menuBar.setLiveItems(enabled: false, assistHotkey: nil)
            return
        }
        // A new window only for a new language or set of buttons: the last
        // meeting's text stays in the old one.
        let shape = "\(UILanguage.current)/\(Config.liveSpeakers())/\(Config.assistEnabled())"
        if livePanel == nil || shape != panelShape {
            livePanel?.hide()
            panelShape = shape
            let panel = LiveTranscriptPanel()
            livePanel = panel
            panel.onTextSize = { [weak self] in self?.saveTextSize($0) }
            if Config.liveSpeakers() {
                panel.onNameVoice = { [weak self] id, name, remember in
                    guard let session = self?.live ?? self?.lastLive else { return }
                    Task { [transcription = self?.transcription] in
                        if let note = await session.nameVoice(id: id, name: name, remember: remember) {
                            await MainActor.run { self?.livePanel?.flash(note) }
                        }
                        await transcription?.applyHandNames(to: session.dir)
                    }
                }
            }
            if Config.assistEnabled() {
                panel.onPreset = { [weak self] preset in self?.ask(nil, preset: preset) }
                let answers = AssistPanel()
                answers.onAsk = { [weak self] question in self?.ask(question) }
                answers.onTextSize = { [weak self] in self?.saveTextSize($0) }
                assistPanel = answers
            } else {
                assistPanel = nil
            }
        }
        var hotkeyLabel: String?
        if Config.assistEnabled() {
            let spec = Config.assistHotkey()
            assistHotKey = GlobalHotKey(spec: spec) { [weak self] in self?.ask(nil) }
            if assistHotKey == nil {
                FileHandle.standardError.write(
                    Data("warning: couldn't register assist hotkey \"\(spec)\"\n".utf8))
            }
            hotkeyLabel = spec
        }
        menuBar.setLiveItems(enabled: true, assistHotkey: hotkeyLabel)
        warmLiveModels()
    }

    /// A size chosen in one window holds for both, and for the next meetings.
    private func saveTextSize(_ size: Int) {
        showTextSize(size)
        do {
            try ConfigFile().set("live.text_size", to: size)
        } catch {
            FileHandle.standardError.write(Data("couldn't save the text size: \(error)\n".utf8))
        }
    }

    private func showTextSize(_ size: Int) {
        livePanel?.setTextSize(size)
        assistPanel?.setTextSize(size)
    }

    /// Load the streaming model now and keep it, so the first meeting
    /// doesn't wait for the download/ANE compile (minutes on a fresh
    /// binary) and later ones don't wait for the ~1 min load.
    private func warmLiveModels() {
        let language = LiveTranscriber.promptLanguage(Config.liveLanguage())
        let chunkMs = Config.liveChunkMs()
        let wanted = "\(language ?? "auto")/\(chunkMs)/\(Config.liveSpeakers())/\(Config.liveRefine())/\(Config.transcriptionEngine())"
        guard wanted != warmed else { return }
        warmed = wanted
        FileHandle.standardError.write(
            Data(
                "live transcript enabled · assist \(Config.assistEnabled() ? "on (\(Config.assistModel() ?? "not configured"))" : "off")\n"
                    .utf8))
        Task.detached(priority: .background) {
            let started = Date()
            do {
                _ = try await LiveModelCache.shared.models(language: language, chunkMs: chunkMs)
                FileHandle.standardError.write(
                    Data("live: model warmed in \(Int(Date().timeIntervalSince(started)))s\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("live: model warm-up failed: \(error)\n".utf8))
            }
            // Same for the voice and re-pass models.
            let voices = Date()
            if Config.liveSpeakers() {
                do {
                    try await LiveSpeakers().prepare()
                    FileHandle.standardError.write(
                        Data("live: voice model warmed in \(Int(Date().timeIntervalSince(voices)))s\n".utf8))
                } catch {
                    FileHandle.standardError.write(Data("live: voice model warm-up failed: \(error)\n".utf8))
                }
            }
            if Config.liveRefine() {
                let repass = Date()
                do {
                    let name = try await LiveRefiner.shared.warm()
                    FileHandle.standardError.write(
                        Data("live: \(name) warmed in \(Int(Date().timeIntervalSince(repass)))s\n".utf8))
                } catch {
                    FileHandle.standardError.write(Data("live: re-pass warm-up failed: \(error)\n".utf8))
                }
            }
        }
    }

    /// Stop any live session cleanly (finalizing files) and exit.
    func shutdown() {
        callMonitor?.stop()
        feedServer?.stop()
        inputGuard?.stop()
        stopSession()
        NSApp.terminate(nil)
    }

    // MARK: Live transcript

    private func startLive(dir: URL, roster: CallRoster?) {
        guard Config.liveEnabled() else { return }
        let session = LiveSession(
            dir: dir, language: Config.liveLanguage(), chunkMs: Config.liveChunkMs())
        live = session
        lastLive = session
        livePanel?.clear()
        if Config.liveShowWindow() { livePanel?.show() }
        let panel = livePanel
        Task {
            await session.setRoster(roster)
            await session.setOnChange { lines in
                Task { @MainActor in panel?.update(lines) }
            }
            await session.setOnStatus { status in
                Task { @MainActor in panel?.setStatus(status) }
            }
            await session.start()
        }
    }

    private func stopLive() {
        guard let session = live else { return }
        live = nil
        Task { [transcription] in
            await session.stop()
            // The final transcript of a short recording may be ready already.
            await transcription.applyHandNames(to: session.dir)
        }
    }

    /// Hotkey or menu: summarize the last two minutes, or answer a typed
    /// follow-up. Works during a recording and right after one.
    private func ask(_ question: String?, preset: LiveAssistant.Preset? = nil) {
        guard let panel = assistPanel, !asking else { return }
        guard let session = live ?? lastLive else {
            panel.show(
                answer: tr(
                    "There is no live transcript now: start a recording.",
                    "Сейчас нет живой расшифровки: начните запись."))
            return
        }
        asking = true
        if let preset { panel.showThinking(preset: preset) } else { panel.showThinking(question) }
        Task { [weak self] in
            let (lines, now) = await session.snapshot()
            let text: String
            do {
                text = try await LiveAssistant.fromConfig().ask(lines: lines, now: now, question: question, preset: preset)
            } catch {
                text = tr("That didn't work: \(error)", "Не получилось: \(error)")
            }
            await MainActor.run {
                self?.asking = false
                panel.show(answer: text)
            }
        }
    }

    private func toggle() {
        if session == nil {
            // Started by hand during a call, it is that call's recording: it
            // ends with the call and splits where the next one begins.
            startSession(origin: inCall.map { .automatic($0.service) } ?? .manual)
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
                    title: tr("quill — \(kind.uiLabel) capture lost", "quill — не пишется \(kind.uiLabel)"),
                    body: tr("Recovery failed; the recording will be marked incomplete.", "Восстановить не удалось, запись будет помечена как неполная.")
                )
            }
            newSession.onSystemSilence = { atMs in
                let s = max(0, atMs / 1000)
                notifyUser(
                    title: tr("quill — call audio went silent", "quill — пропал звук собеседников"),
                    body: String(
                        format: tr(
                            "System audio stopped at %d:%02d; capture was restarted. Check that the other side is still recorded.",
                            "Звук системы пропал на %d:%02d, запись звука перезапущена. Проверьте, что собеседники пишутся."), s / 60, s % 60)
                )
            }
            try newSession.start()
            session = newSession
            CallFeed.shared.recording = true
            // Call tiles: who speaks (live voice names) and, in Zoom, when a
            // new meeting starts without the call audio stopping.
            // A call in a browser has names only from the extension.
            let inBrowser = origin.service.map(CallService.inBrowser.contains) ?? false
            if Config.callNamesEnabled(), !inBrowser || Config.browserExtensionEnabled() {
                let roster = CallRoster(service: origin.service, meeting: inCall?.meeting)
                roster.onNewMeeting = { [weak self] in
                    Task { @MainActor in self?.zoomMeetingChanged() }
                }
                roster.start()
                self.roster = roster
            }
            startLive(dir: newSession.dir, roster: Config.liveSpeakers() ? roster : nil)
            if Config.callProbe() {
                probe = CallProbe(file: newSession.dir.appendingPathComponent("call-probe.log"))
                probe?.start()
            }
            sessionOrigin = origin
            captureStatus = .allHealthy
            warnIfLowDisk()
            let source = origin.label.map { " (\($0))" } ?? ""
            FileHandle.standardError.write(Data(
                "● recording\(source) → \(newSession.dir.path)\n".utf8
            ))
        } catch {
            FileHandle.standardError.write(Data("recording start failed: \(error)\n".utf8))
            notifyUser(title: tr("quill — recording failed", "quill — запись не началась"), body: "\(error)")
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
        CallFeed.shared.recording = false
        stopLive()
        roster?.stop()
        // Before the session is queued: the final transcript reads this file.
        if let tiles = roster?.recorded(startedAt: session.startedAt), !tiles.isEmpty {
            do {
                try tiles.write(to: session.dir)
            } catch {
                FileHandle.standardError.write(Data("\(CallTiles.fileName) write failed: \(error)\n".utf8))
            }
        }
        roster = nil
        probe?.stop()
        probe = nil
        sessionOrigin = nil
        captureStatus = .allHealthy
        ticker?.invalidate()
        ticker = nil
        menuBar.update(.idle)
        // After whatever comes next: a split starts the next recording.
        DispatchQueue.main.async { [weak self] in self?.configureIfIdle() }

        // Warn about a gap before the later "transcript ready" notification
        // implies everything went fine. Transcription still runs — recovered
        // and incomplete sessions keep whatever audio they have.
        switch result.status {
        case .complete:
            break
        case .recovered:
            notifyUser(
                title: tr("quill — recording recovered", "quill — запись восстановлена"),
                body: tr("Capture was interrupted and resumed; see meta.json for the gap.", "Запись прерывалась и продолжилась; пропуск указан в meta.json.")
            )
        case .incomplete:
            notifyUser(
                title: tr("quill — recording incomplete", "quill — запись неполная"),
                body: tr("Part of the session was not captured; see meta.json.", "Часть встречи не записана; подробности в meta.json.")
            )
        }
        let dir = session.dir
        BackgroundWork.start { [transcription] in
            await transcription.enqueue(dir)
        }
    }

    private func callStarted(_ call: CallIdentity) {
        inCall = call
        // Pressed record a moment before the call was noticed.
        if let session, sessionOrigin == .manual, Date().timeIntervalSince(session.startedAt) < 60 {
            sessionOrigin = .automatic(call.service)
            FileHandle.standardError.write(Data(
                "\(call.label) call detected · the recording just started follows it\n".utf8
            ))
            return
        }
        guard session == nil else {
            FileHandle.standardError.write(Data(
                "\(call.label) call detected · recording already active; leaving manual state unchanged\n".utf8
            ))
            return
        }
        FileHandle.standardError.write(Data(
            "\(call.label) call detected · starting recording\n".utf8
        ))
        startSession(origin: .automatic(call.service))
    }

    private func callSwitched(from: CallIdentity, to: CallIdentity) {
        inCall = to
        guard case .automatic(let service) = sessionOrigin,
              service == from.service else {
            return
        }
        FileHandle.standardError.write(Data(
            "\(from.label) call changed to \(to.label) · splitting recording session\n".utf8
        ))
        stopSession()
        startSession(origin: .automatic(to.service))
    }

    /// Zoom went straight from one meeting into another: the audio never
    /// paused, but the participants changed.
    private func zoomMeetingChanged() {
        guard case .automatic(.zoom) = sessionOrigin, session != nil else { return }
        FileHandle.standardError.write(Data(
            "Zoom meeting changed (different participants) · splitting recording session\n".utf8
        ))
        stopSession()
        startSession(origin: .automatic(.zoom))
    }

    private func callStopped(_ call: CallIdentity) {
        inCall = nil
        DispatchQueue.main.async { [weak self] in self?.configureIfIdle() }
        guard case .automatic(let service) = sessionOrigin,
              service == call.service else {
            return
        }
        FileHandle.standardError.write(Data(
            "\(call.label) call ended · stopping automatic recording\n".utf8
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
            display = .recovering(track: kind.uiLabel, elapsed: elapsed)
        case .degraded(let kind):
            display = .degraded(track: kind.uiLabel, elapsed: elapsed)
        }
        menuBar.update(display, signalWarning: captureStatus.signalWarning)
    }

    private func showTranscription(_ status: TranscriptionCoordinator.Status) {
        switch status {
        case .idle:
            menuBar.updateTranscription(nil)
        case .transcribing(let name, let queued):
            menuBar.updateTranscription(
                queued > 0 ? tr("transcribing \(name) · \(queued) queued", "расшифровываю \(name) · в очереди \(queued)")
                    : tr("transcribing \(name)", "расшифровываю \(name)")
            )
        case .failed(let name):
            menuBar.updateTranscription(tr("transcription failed · \(name)", "не удалось расшифровать · \(name)"))
        }
    }

    private func tick() {
        refreshMenu()
        checkAutoStop()
    }

    private func checkAutoStop() {
        guard let session else { return }
        if Date().timeIntervalSince(lastDiskCheck) >= 15 {
            lastDiskCheck = Date()
            freeMB = AutoStop.freeMB(at: root)
        }
        let reason = AutoStop.reason(
            manual: sessionOrigin == .manual,
            inCall: inCall != nil,
            elapsedS: Date().timeIntervalSince(session.startedAt),
            quietS: Double(session.quietMs()) / 1000,
            freeMB: freeMB,
            silenceMinutes: Config.autoStopSilenceMinutes(),
            maxHours: Config.autoStopMaxHours(),
            stopBelowMB: Config.diskStopMB()
        )
        guard let reason else { return }
        FileHandle.standardError.write(Data("auto-stop: \(reason.message)\n".utf8))
        stopSession()
        notifyUser(title: tr("quill stopped recording", "quill остановил запись"), body: reason.message)
    }

    /// Called right after a recording starts.
    private func warnIfLowDisk() {
        freeMB = AutoStop.freeMB(at: root)
        lastDiskCheck = Date()
        guard let freeMB, freeMB < Config.diskWarnGB() * 1024 else { return }
        let message = String(
            format: tr(
                "Only %.1f GB free — about %d h of recording. Free up space.",
                "Свободно только %.1f ГБ — примерно %d ч записи. Освободите место."), freeMB / 1024, Int(freeMB / 60))
        FileHandle.standardError.write(Data("low disk: \(message)\n".utf8))
        notifyUser(title: tr("quill — low disk space", "quill — мало места на диске"), body: message)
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
