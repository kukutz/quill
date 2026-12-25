import AVFoundation
import FluidAudio
import Foundation

/// Parakeet TDT 0.6B via FluidAudio's Core ML port. Models download once into
/// FluidAudio's managed cache (~500 MB); after that, transcription runs
/// entirely on-device at roughly 20 seconds per hour of audio on Apple
/// Silicon.
///
/// Versions, selected with `transcription.model`: v3 is multilingual (25
/// European languages) and detects the spoken language itself, v2 is
/// English-only with marginally higher recall on English, and the rest of
/// `SpeechModel.parakeet` are other teams' post-trainings of v3.
actor ParakeetEngine: TranscriptionEngine {
    enum EngineError: Error, CustomStringConvertible {
        case notPrepared
        case unreadableAudio(URL, Error?)

        var description: String {
            switch self {
            case .notPrepared: return "parakeet engine used before prepare()"
            case .unreadableAudio(let url, let e):
                return "unreadable or empty audio \(url.lastPathComponent)"
                    + (e.map { ": \($0)" } ?? "")
            }
        }
    }

    /// The configured model version, warning and falling back rather than
    /// silently transcribing with one the user didn't ask for. Shared with
    /// `quill doctor` so the cache check can't drift from what we download.
    static func configuredModel() -> SpeechModel {
        let configured = Config.transcriptionModel()
        if let model = SpeechModel.listed(engine: "parakeet", value: configured) { return model }
        FileHandle.standardError.write(Data(
            "warning: unknown parakeet model \"\(configured ?? "")\" — using v3\n".utf8
        ))
        return SpeechModel.parakeet[0]
    }

    nonisolated let name = "parakeet"
    nonisolated let model: String
    private let version: AsrModelVersion

    private var manager: AsrManager?

    init(model: SpeechModel = ParakeetEngine.configuredModel()) {
        version = model.parakeetVersion
        self.model =
            switch model.value {
            case "v2", "v3": "parakeet-tdt-0.6b-\(model.value)-coreml"
            case "bark3": "bark-3.0-coreml"
            default: "parakeet-\(model.value)-coreml"
            }
    }

    func prepare() async throws {
        guard manager == nil else { return }
        let models = try await AsrModels.downloadAndLoad(version: version)
        let manager = AsrManager()
        try await manager.loadModels(models)
        self.manager = manager
    }

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        guard let manager else { throw EngineError.notPrepared }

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

        var state = try TdtDecoderState()
        let result = try await manager.transcribe(audio, decoderState: &state)

        let words = buildWordTimings(from: result.tokenTimings ?? [])
        guard !words.isEmpty else {
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty
                ? []
                : [TranscriptSegment(start: 0, end: result.duration, text: text)]
        }
        return TranscriptSegment.sentences(
            words.map { TranscriptWord(start: $0.startTime, end: $0.endTime, text: $0.word) })
    }

    func release() async {
        if let manager { await manager.cleanup() }
        manager = nil
    }
}
