import AVFoundation
import Foundation
import WhisperKit

/// Whisper via WhisperKit's Core ML ports. The default large-v3-turbo is
/// roughly 20x slower than parakeet — about six minutes for a one-hour meeting
/// on Apple Silicon, against twenty seconds — and noticeably more accurate,
/// especially on non-English speech and technical vocabulary. The other models
/// are in `SpeechModel`; any one converted for WhisperKit works by address.
actor WhisperEngine: SampleTranscriptionEngine {
    /// A model the config can name, and how a transcript refers to it.
    struct Model: Equatable, Sendable {
        let source: WhisperSource
        let provenance: String
        /// Set when it is one of the models Settings lists.
        var listed: SpeechModel?

        var missingParts: [String] { source.missingParts }
        var title: String { listed?.title ?? provenance }
    }

    enum EngineError: Error, CustomStringConvertible {
        case notPrepared
        case unreadableAudio(URL, Error?)
        case incompleteModel(URL, [String])

        var description: String {
            switch self {
            case .notPrepared: return "whisper engine used before prepare()"
            case .unreadableAudio(let url, let e):
                return "unreadable or empty audio \(url.lastPathComponent)"
                    + (e.map { ": \($0)" } ?? "")
            case .incompleteModel(let folder, let missing):
                return "\(folder.path) is not a WhisperKit model: no \(missing.joined(separator: ", "))"
            }
        }
    }

    /// Where the weights live. WhisperKit defaults its download base to
    /// ~/Documents, which is wrong twice over for a menu-bar daemon: iCloud
    /// Drive replicates that folder and evicts files to dataless stubs, and
    /// Core ML's mmap of an evicted weight file then blocks forever; and it's
    /// TCC-protected, so a LaunchAgent with no UI can't prompt its way in.
    /// Application Support is neither, and is tidy to uninstall.
    static let modelStore = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/quill/models", isDirectory: true)

    /// Resolve the shared `transcription.model` key in Whisper's namespace.
    /// Nil keeps existing installs on turbo; invalid values warn rather than
    /// silently downloading an unexpected multi-gigabyte model.
    static func configuredModel() -> Model {
        let configured = Config.transcriptionModel()
        guard let model = resolveModel(configured) else {
            FileHandle.standardError.write(Data(
                "warning: unknown whisper model \"\(configured ?? "")\" — using large-v3-turbo\n".utf8
            ))
            return listed(SpeechModel.whisper[0])
        }
        return model
    }

    /// Pure resolver kept separate so the accepted config contract is easy to
    /// test without reading or mutating the user's real config file: a listed
    /// model's value, or the address of any other one.
    static func resolveModel(_ configured: String?) -> Model? {
        if let model = SpeechModel.listed(engine: "whisper", value: configured) { return listed(model) }
        guard let configured, let source = WhisperSource(address: configured) else { return nil }
        // Transcripts get shared: name a model of one's own, not its path.
        let name = source.repo == nil ? URL(fileURLWithPath: source.folder).lastPathComponent : source.folder
        let owner = source.repo.map { $0 == WhisperSource.mainRepo ? "" : "\($0)/" } ?? "local/"
        return Model(source: source, provenance: owner + name)
    }

    private static func listed(_ model: SpeechModel) -> Model {
        Model(
            source: WhisperSource(repo: WhisperSource.mainRepo, folder: model.folder),
            provenance: "whisper-\(model.value)", listed: model)
    }

    nonisolated let name = "whisper"
    nonisolated let model: String

    private let selectedModel: Model

    /// `WhisperKit` is a plain non-Sendable class, so Swift 6 refuses to pass
    /// an actor-isolated instance to its own nonisolated methods. Boxing it
    /// takes it out of the actor's region; the actor remains the real
    /// serialization point, since nothing outside these methods ever touches
    /// the pipeline and they run one at a time.
    private struct Pipeline: @unchecked Sendable {
        let kit: WhisperKit
    }

    private var pipeline: Pipeline?

    init(model: Model = WhisperEngine.configuredModel()) {
        selectedModel = model
        self.model = model.provenance
    }

    func prepare() async throws {
        guard pipeline == nil else { return }
        let source = selectedModel.source
        if source.repo == nil, !source.missingParts.isEmpty {
            throw EngineError.incompleteModel(source.directory, source.missingParts)
        }
        let config = WhisperKitConfig(
            model: source.repo == nil ? nil : source.folder,
            downloadBase: Self.modelStore,
            modelRepo: source.repo,
            modelFolder: source.repo == nil ? source.folder : nil,
            verbose: false,
            prewarm: true,
            load: true
        )
        pipeline = Pipeline(kit: try await WhisperKit(config))
    }

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        guard let pipeline else { throw EngineError.notPrepared }

        // A track with no frames (recorder died before its first buffer)
        // makes AVFoundation raise an ObjC exception deep inside the
        // resampler — uncatchable from Swift, so it takes the whole daemon
        // down. Check readability up front instead.
        do {
            let probe = try AVAudioFile(forReading: audio)
            guard probe.length > 0 else { throw EngineError.unreadableAudio(audio, nil) }
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.unreadableAudio(audio, error)
        }

        // Whisper's `noSpeechProb` is not a reliable silence detector. The
        // large-v3-turbo model reports 0.0 (absolute confidence that speech is
        // present) for some completely silent inputs, then emits stock phrases
        // such as "Продолжение следует...". Load the normalized 16 kHz
        // samples ourselves and run WhisperKit's energy VAD independently.
        // Passing the same array to transcribe avoids decoding the file twice.
        let samples: [Float]
        do {
            samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: audio.path)
        } catch {
            throw EngineError.unreadableAudio(audio, error)
        }

        return try await transcribe(
            samples: samples, label: audio.lastPathComponent, wordTimestamps: true, quiet: false)
    }

    /// Transcribe 16 kHz mono samples with the same silence guard as files.
    /// `wordTimestamps: false` is faster and enough for the live re-pass.
    func transcribe(
        samples: [Float], label: String, wordTimestamps: Bool, quiet: Bool
    ) async throws -> [TranscriptSegment] {
        guard let pipeline else { throw EngineError.notPrepared }
        let detector = EnergyVAD(energyThreshold: Self.silenceThreshold())
        let voiceActivity = detector.voiceActivity(in: samples)
        guard voiceActivity.contains(true) else {
            if !quiet { Self.log("whisper: skipped silent track \(label)") }
            return []
        }

        var options = Self.decodingOptions()
        options.wordTimestamps = wordTimestamps
        let results = try await pipeline.kit.transcribe(
            audioArray: samples,
            decodeOptions: options
        )

        let rawSegments = results.flatMap(\.segments)
        let keptSegments = rawSegments.filter {
            Self.hasVoice(
                from: TimeInterval($0.start),
                to: TimeInterval($0.end),
                in: voiceActivity,
                frameDuration: TimeInterval(detector.frameLengthSamples)
                    / TimeInterval(detector.sampleRate)
            )
        }
        let dropped = rawSegments.count - keptSegments.count
        if dropped > 0, !quiet {
            Self.log("whisper: dropped \(dropped) silent segment(s) from " + label)
        }

        return keptSegments
            .map {
                TranscriptSegment(
                    start: TimeInterval($0.start),
                    end: TimeInterval($0.end),
                    text: Self.clean($0.text),
                    words: ($0.words ?? []).compactMap { word in
                        let text = Self.clean(word.word)
                        guard !text.isEmpty else { return nil }
                        return TranscriptWord(
                            start: TimeInterval(word.start),
                            end: TimeInterval(word.end),
                            text: text
                        )
                    }
                )
            }
            .filter { !$0.text.isEmpty }
    }

    func release() async {
        await pipeline?.kit.unloadModels()
        pipeline = nil
    }

    /// Note what is deliberately absent: `chunkingStrategy` stays nil, so
    /// Whisper's own sequential seek loop walks long audio and segment
    /// timestamps stay coherent past the 30s window. The obvious-looking
    /// `.vad` truncates a 30s clip to its first ~20s, and with a language
    /// forced returns zero segments — both silently, which is the dangerous
    /// kind of wrong for a meeting you can't re-record (digimata/quill#5).
    ///
    /// Language: forcing beats detecting, because detection reads only the
    /// first window — a meeting that opens with a minute of English small
    /// talk mislabels the whole transcript. Detection is the fallback when
    /// `transcription.language` isn't set, since Whisper needs *some*
    /// language and guessing "en" would be worse.
    private static func decodingOptions() -> DecodingOptions {
        guard let language = Config.transcriptionLanguage() else {
            return DecodingOptions(
                detectLanguage: true,
                skipSpecialTokens: true,
                wordTimestamps: true
            )
        }
        return DecodingOptions(
            language: language,
            usePrefillPrompt: true,
            skipSpecialTokens: true,
            wordTimestamps: true
        )
    }

    /// Convert the user-facing dBFS threshold to the linear RMS value expected
    /// by EnergyVAD: amplitude = 10^(dB / 20).
    private static func silenceThreshold() -> Float {
        Float(pow(10, Double(Config.whisperSilenceThresholdDB()) / 20))
    }

    /// Require credible voice energy inside each decoded segment. A single
    /// click must not validate thirty seconds of hallucinated text, while a
    /// short real utterance should survive: at least 5% active frames, capped
    /// at one second and floored at one 100 ms VAD frame.
    private static func hasVoice(
        from start: TimeInterval,
        to end: TimeInterval,
        in activity: [Bool],
        frameDuration: TimeInterval
    ) -> Bool {
        guard !activity.isEmpty, frameDuration > 0, end > start else { return false }

        let lower = max(0, Int(floor(start / frameDuration)))
        let upper = min(activity.count, Int(ceil(end / frameDuration)))
        guard lower < upper else { return false }

        let frameCount = upper - lower
        let required = min(10, max(1, Int(ceil(Double(frameCount) * 0.05))))
        var active = 0
        for index in lower..<upper where activity[index] {
            active += 1
            if active >= required { return true }
        }
        return false
    }

    /// `skipSpecialTokens` is the primary fix for leaked control tokens. Keep
    /// a defensive cleanup too, so a future WhisperKit regression cannot put
    /// `<|startoftranscript|>` and timestamp tokens into markdown again.
    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"<\|[^>]+\|>"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
    }
}
