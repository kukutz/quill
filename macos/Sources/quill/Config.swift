import Foundation

/// Optional user config at ~/.config/quill/config.json:
///
///     {
///       "recordings_dir": "~/Recordings",
///       "transcription": {
///         "enabled": true, "engine": "whisper", "model": "large-v3-turbo",
///         "language": "pt", "silence_threshold_db": -34
///       },
///       "diarization": {
///         "enabled": false, "identify_speakers": true,
///         "max_speakers": 8, "match_threshold": 0.42,
///         "match_margin": 0.08
///       },
///       "auto_record": {
///         "zoom": true, "telemost": true, "talk": true, "browsers": true, "start_delay_seconds": 3,
///         "stop_delay_seconds": 20
///       },
///       "browser_extension": { "enabled": false },
///       "mic_voice_processing": false,
///       "on_stop": "my-hook"
///     }
///
/// Resolution order for the recordings root: --out flag > config file >
/// ~/Recordings. `on_stop` is a shell command spawned with the session
/// directory as its argument — after the transcript is written, or right
/// after recording when transcription is disabled.
///
/// The Settings window edits the same file (see `ConfigFile`).
/// `QUILL_CONFIG` in the environment points quill at another one.
enum Config {
    /// Task-local so that tests can use a file of their own.
    @TaskLocal static var path: URL = {
        if let other = ProcessInfo.processInfo.environment["QUILL_CONFIG"], !other.isEmpty {
            return URL(fileURLWithPath: (other as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/quill/config.json")
    }()

    static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Recordings", isDirectory: true)

    /// The configured recordings root, or nil if no config file / no key.
    static func recordingsDir() -> URL? {
        guard let dir = load()?["recordings_dir"] as? String, !dir.isEmpty else { return nil }
        return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// Shell command to spawn after each session's transcript is written (or
    /// after recording, if transcription is disabled), or nil.
    static func onStop() -> String? {
        guard let cmd = load()?["on_stop"] as? String, !cmd.isEmpty else { return nil }
        return cmd
    }

    /// Whether finished recordings are transcribed automatically. Default on.
    static func transcriptionEnabled() -> Bool {
        transcription()?["enabled"] as? Bool ?? true
    }

    /// Configured engine name: "whisper" (default), "parakeet" (faster, less
    /// accurate) or "gigaam" (Russian only, its files are set up separately).
    /// The coordinator warns and falls back to whisper for anything else.
    static func transcriptionEngine() -> String {
        transcription()?["engine"] as? String ?? "whisper"
    }

    /// Language of quill's own menus, windows and assistant answers: "en"
    /// (default) or "ru". Not the language of the meetings.
    static func uiLanguage() -> UILanguage {
        (load()?["ui_language"] as? String).flatMap(UILanguage.init(rawValue:)) ?? .en
    }

    /// Configured model for the engine, or nil when unset — each engine
    /// applies its own default, so the value is interpreted in the context of
    /// `transcription.engine`.
    /// The values are in `SpeechModel`; whisper also takes the address of any
    /// model converted for WhisperKit (see `WhisperSource`). Engines warn and
    /// fall back for anything they don't recognize.
    static func transcriptionModel() -> String? {
        guard let model = transcription()?["model"] as? String, !model.isEmpty else { return nil }
        return model
    }

    /// BCP-47-ish language code forced on engines that need one ("pt", "en",
    /// "es"). Only whisper reads it — parakeet v3 detects the language itself.
    /// Unset means whisper detects, which reads only the first window: a
    /// meeting that opens in another language can mislabel the whole
    /// transcript, so set this when you know the language.
    static func transcriptionLanguage() -> String? {
        guard let lang = transcription()?["language"] as? String, !lang.isEmpty else { return nil }
        return lang
    }

    /// RMS level which Whisper treats as possible voice, in dBFS. Whisper's
    /// own no-speech probability can be confidently wrong on silence, so the
    /// engine also checks the actual waveform. A lower value keeps quieter
    /// speech; a higher value suppresses more background noise. -34 dBFS is
    /// WhisperKit's EnergyVAD default. Clamp extreme config values so a typo
    /// cannot silently disable every transcript.
    static func whisperSilenceThresholdDB() -> Float {
        let configured = (transcription()?["silence_threshold_db"] as? NSNumber)?.floatValue
            ?? -34
        return min(max(configured, -80), -10)
    }

    private static func transcription() -> [String: Any]? {
        load()?["transcription"] as? [String: Any]
    }

    /// Split the system-audio track into stable participant clusters. Opt-in:
    /// first use downloads the FluidAudio offline diarization models and adds
    /// a second inference pass after ASR.
    static func diarizationEnabled() -> Bool {
        diarization()?["enabled"] as? Bool ?? false
    }

    /// Match diarized clusters against the local, user-labelled voiceprint
    /// library. Unknown or ambiguous voices keep their participant_N label.
    static func speakerIdentificationEnabled() -> Bool {
        diarization()?["identify_speakers"] as? Bool ?? true
    }

    /// Defensive cap for accidental over-clustering. The offline pipeline can
    /// infer the count itself; this only bounds the search space.
    static func diarizationMaxSpeakers() -> Int {
        let value = (diarization()?["max_speakers"] as? NSNumber)?.intValue ?? 8
        return min(max(value, 2), 20)
    }

    /// Maximum cosine distance accepted as a known voice. This is deliberately
    /// stricter than FluidAudio's within-recording clustering threshold: a
    /// false name is worse than an honest participant_N.
    static func voiceMatchThreshold() -> Float {
        let value = (diarization()?["match_threshold"] as? NSNumber)?.floatValue ?? 0.42
        return min(max(value, 0.05), 1.0)
    }

    /// Required separation between the best and second-best voice profiles.
    /// It prevents two similar voices from being assigned on a weak nearest
    /// neighbour win.
    static func voiceMatchMargin() -> Float {
        let value = (diarization()?["match_margin"] as? NSNumber)?.floatValue ?? 0.08
        return min(max(value, 0), 0.5)
    }

    private static func diarization() -> [String: Any]? {
        load()?["diarization"] as? [String: Any]
    }

    /// Start and stop recordings from Zoom's Core Audio activity. Opt-in:
    /// merely launching Zoom is not a call, so the monitor waits for Zoom to
    /// begin audio IO before it changes recording state.
    static func zoomAutoRecordEnabled() -> Bool {
        autoRecord()?["zoom"] as? Bool ?? false
    }

    /// Start and stop recordings from the native Yandex Telemost desktop app's
    /// Core Audio activity.
    static func telemostAutoRecordEnabled() -> Bool {
        autoRecord()?["telemost"] as? Bool ?? false
    }

    /// The same for the Kontur Talk desktop app (`kontur.talk`).
    static func talkAutoRecordEnabled() -> Bool {
        autoRecord()?["talk"] as? Bool ?? false
    }

    /// The same for Google Meet, Zoom and Telemost in a browser tab. Telling a
    /// meeting from another page needs the Accessibility permission.
    static func browserAutoRecordEnabled() -> Bool {
        autoRecord()?["browsers"] as? Bool ?? false
    }

    /// Listen on this Mac for a browser extension that tells of calls and of
    /// who speaks in them (`browser/PROTOCOL.md`). Only programs allowed in
    /// Settings are heard.
    static func browserExtensionEnabled() -> Bool {
        (load()?["browser_extension"] as? [String: Any])?["enabled"] as? Bool ?? false
    }

    /// Continuous meeting-app audio required before starting. A small
    /// debounce keeps notification sounds and device reconfiguration from
    /// creating sessions, and confirms a new Zoom helper before a split.
    static func autoRecordStartDelay() -> TimeInterval {
        seconds(autoRecord()?["start_delay_seconds"], fallback: 3, range: 0...60)
    }

    /// How long a meeting app may lose audio IO before an automatic recording
    /// stops. This absorbs device switches and short reconnects in a live call.
    static func autoRecordStopDelay() -> TimeInterval {
        seconds(autoRecord()?["stop_delay_seconds"], fallback: 20, range: 1...300)
    }

    private static func autoRecord() -> [String: Any]? {
        load()?["auto_record"] as? [String: Any]
    }

    private static func seconds(
        _ value: Any?,
        fallback: TimeInterval,
        range: ClosedRange<TimeInterval>
    ) -> TimeInterval {
        let parsed = (value as? NSNumber)?.doubleValue ?? fallback
        return min(max(parsed, range.lowerBound), range.upperBound)
    }

    /// Apple voice processing (acoustic echo cancellation) on the mic, so
    /// speaker playback doesn't bleed into the mic track and get transcribed
    /// as "me". Default off — the live voice unit ducks all other playback,
    /// and on headphones there's no echo to cancel anyway. Set true when
    /// recording meetings through the speakers.
    static func micVoiceProcessing() -> Bool {
        load()?["mic_voice_processing"] as? Bool ?? false
    }

    // MARK: Live transcript and assistant

    private static func live() -> [String: Any]? { load()?["live"] as? [String: Any] }
    private static func assist() -> [String: Any]? { live()?["assist"] as? [String: Any] }

    /// Stream both tracks through a low-latency model while recording and
    /// show the text in a floating window and `live.md`. Default off.
    static func liveEnabled() -> Bool { live()?["enabled"] as? Bool ?? false }

    /// Live model language; defaults to `transcription.language`.
    static func liveLanguage() -> String? { liveLanguageOverride() ?? transcriptionLanguage() }

    static func liveLanguageOverride() -> String? {
        (live()?["language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Streaming chunk: 560, 1120 (default) or 2240 ms. Smaller is faster
    /// but punctuates less.
    static func liveChunkMs() -> Int {
        let value = live()?["chunk_ms"] as? Int ?? 1120
        return [560, 1120, 2240].contains(value) ? value : 1120
    }

    static let liveTextSizes = 10...32
    static let liveTextSizeDefault = 13

    /// Size of the text in the live window and in the assistant's answers.
    static func liveTextSize() -> Int {
        let size = (live()?["text_size"] as? NSNumber)?.intValue ?? liveTextSizeDefault
        return min(max(size, liveTextSizes.lowerBound), liveTextSizes.upperBound)
    }

    /// Open the live window automatically when a recording starts.
    static func liveShowWindow() -> Bool { live()?["show_window"] as? Bool ?? true }

    /// Re-transcribe each finished live utterance with the offline model
    /// (GigaAM when it is the engine, otherwise Whisper). Default on.
    static func liveRefine() -> Bool {
        (load()?["live"] as? [String: Any])?["refine"] as? Bool ?? true
    }

    /// Label remote voices in the live window ("speaker N" or a
    /// voiceprint name). Default on; local only.
    static func liveSpeakers() -> Bool {
        (load()?["live"] as? [String: Any])?["speakers"] as? Bool ?? true
    }

    /// Whether "remember this voice" is ticked at first when naming a voice
    /// in the live window. Default off: voiceprints are biometric data.
    static func liveRememberVoices() -> Bool { live()?["remember_voices"] as? Bool ?? false }

    // MARK: Names from the call app

    private static func callNames() -> [String: Any]? { load()?["call_names"] as? [String: Any] }

    /// Read who is speaking from Zoom's or Telemost's window, to name voices
    /// and to split back-to-back Zoom meetings. Default off: it needs the
    /// Accessibility permission and saves the names of the other people.
    static func callNamesEnabled() -> Bool { callNames()?["enabled"] as? Bool ?? false }

    /// Your display names in Zoom and Telemost, to tell your own tile from the
    /// others'. `call_names.my_name` is one name or a list. Default: the macOS
    /// account's full name and login (Zoom shows a login when you join signed out).
    static func callMyNames() -> [String] {
        myNames(callNames()?["my_name"], defaults: [NSFullUserName(), NSUserName()])
    }

    static func myNames(_ value: Any?, defaults: [String]) -> [String] {
        ((value as? String).map { [$0] } ?? value as? [String] ?? defaults).filter { !$0.isEmpty }
    }

    /// Find the active speaker by the green frame on screen (needs the
    /// Screen Recording permission; pictures never leave memory). On when
    /// `call_names` is: Telemost and current Zoom tell the speaker no other way.
    static func callNamesFromScreen() -> Bool {
        callNamesEnabled() && callNamesScreenWanted()
    }

    static func callNamesScreenWanted() -> Bool { callNames()?["screen"] as? Bool ?? true }

    /// Developer probe: log the call app's accessibility tree to
    /// call-probe.log in each session folder. Off by default.
    static func callProbe() -> Bool {
        (load()?["live"] as? [String: Any])?["call_probe"] as? Bool ?? false
    }

    /// Hotkey assistant: sends the live transcript to an LLM on request.
    /// Off by default — unlike everything else in quill, it leaves the Mac.
    static func assistEnabled() -> Bool { liveEnabled() && assistWanted() }

    static func assistWanted() -> Bool { assist()?["enabled"] as? Bool ?? false }

    /// OpenAI-compatible chat-completions URL. No default: where a meeting's
    /// text may be sent is the user's decision.
    static func assistEndpoint() -> URL? {
        guard let url = URL(string: assistEndpointText()),
            url.scheme == "https" || url.scheme == "http", url.host() != nil
        else { return nil }
        return url
    }

    static func assistEndpointText() -> String { assist()?["endpoint"] as? String ?? "" }

    static func assistModel() -> String? {
        (assist()?["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Authorization scheme for the stored token: "Bearer" (default) or
    /// whatever the server expects.
    static func assistAuthScheme() -> String { assist()?["auth_scheme"] as? String ?? "Bearer" }

    /// Global hotkey, e.g. "ctrl+alt+space".
    static func assistHotkey() -> String { assist()?["hotkey"] as? String ?? "ctrl+alt+space" }

    /// How the user is addressed in meetings, so the assistant can spot
    /// requests to them.
    static func assistMyNames() -> [String] {
        (assist()?["my_names"] as? [String]) ?? []
    }

    /// Microphone to keep as the macOS default input when a connecting device
    /// (typically Bluetooth headphones) takes it over: `"built-in"` or a
    /// device-name substring. Unset means quill never changes the default.
    static func preferredInput() -> String? {
        load()?["preferred_input"] as? String
    }

    /// Stop a manual recording after this many minutes with no audible
    /// sound and no call. 0 (default) disables.
    static func autoStopSilenceMinutes() -> Double {
        number(load()?["auto_stop"], "silence_minutes") ?? 0
    }

    /// Stop a manual recording after this many hours regardless. 0 (default)
    /// disables.
    static func autoStopMaxHours() -> Double {
        number(load()?["auto_stop"], "max_hours") ?? 0
    }

    /// Warn when a recording starts with less free space than this (GB), and
    /// stop cleanly below `diskStopMB`. Defaults 2 GB / 500 MB.
    static func diskWarnGB() -> Double { number(load()?["disk"], "warn_gb") ?? 2 }
    static func diskStopMB() -> Double { number(load()?["disk"], "stop_mb") ?? 500 }

    private static func number(_ section: Any?, _ key: String) -> Double? {
        guard let dict = section as? [String: Any], let value = dict[key] as? NSNumber else { return nil }
        return max(0, value.doubleValue)
    }

    /// Parse the config file. A malformed config is reported on stderr rather
    /// than silently ignored — recordings landing in an unexpected place is
    /// worse than a warning.
    private static func load() -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        guard
            let data = try? Data(contentsOf: path),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            FileHandle.standardError.write(
                Data(
                    "warning: \(path.path) is not valid JSON — ignoring config\n".utf8
                ))
            return nil
        }
        return json
    }

    /// Resolve the recordings root from an optional CLI override.
    static func resolveRoot(cliOverride: String?) -> URL {
        if let cliOverride {
            return URL(
                fileURLWithPath: (cliOverride as NSString).expandingTildeInPath,
                isDirectory: true
            )
        }
        return recordingsDir() ?? defaultRoot
    }
}
