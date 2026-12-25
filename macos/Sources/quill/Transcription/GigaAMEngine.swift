import AVFoundation
import Foundation

/// GigaAM v4 E2E RNN-T through ONNX Runtime: the most accurate engine for
/// Russian in this fork's local benchmark, with punctuation and case, no
/// text on silence, and about 1.5 minutes per hour of meeting. Russian only:
/// for calls in another language pick whisper.
actor GigaAMEngine: SampleTranscriptionEngine {
    enum EngineError: Error, CustomStringConvertible {
        case missingFiles([String])
        case unreadableAudio(URL, Error?)

        var description: String {
            switch self {
            case .missingFiles(let names):
                return "GigaAM files missing in \(GigaAM.directory.path): \(names.joined(separator: ", "))"
            case .unreadableAudio(let url, let e):
                return "unreadable or empty audio \(url.lastPathComponent)" + (e.map { ": \($0)" } ?? "")
            }
        }
    }

    nonisolated let name = "gigaam"
    nonisolated let model = "gigaam-v4-e2e-rnnt"
    private var ready = false

    /// The engine, or Whisper when GigaAM can't load: a meeting must get a
    /// transcript even if someone cleaned the models folder.
    static func preparedOrWhisper() async throws -> any SampleTranscriptionEngine {
        let engine = GigaAMEngine()
        do {
            try await engine.prepare()
            return engine
        } catch {
            FileHandle.standardError.write(Data("gigaam: \(error) — using whisper\n".utf8))
            let whisper = WhisperEngine()
            try await whisper.prepare()
            return whisper
        }
    }

    func prepare() async throws {
        guard !ready else { return }
        try await GigaAM.shared.acquire()
        ready = true
    }

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        // An empty track raises an uncatchable ObjC exception in the
        // resampler, so check it first (as the other engines do).
        let samples: [Float]
        do {
            guard try AVAudioFile(forReading: audio).length > 0 else { throw EngineError.unreadableAudio(audio, nil) }
            samples = try LiveTranscriber.samples(of: audio)
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.unreadableAudio(audio, error)
        }
        return try await transcribe(samples: samples, label: audio.lastPathComponent, wordTimestamps: true, quiet: false)
    }

    func transcribe(
        samples: [Float], label: String, wordTimestamps: Bool, quiet: Bool
    ) async throws -> [TranscriptSegment] {
        var words: [TranscriptWord] = []
        // One call per window: a live utterance gets its turn between the
        // windows of a long recording.
        for window in try await GigaAM.shared.windows(in: samples) {
            let offset = Double(window.lowerBound) / Double(GigaAMModel.sampleRate)
            words += try await GigaAM.shared.recognize(samples, window).map {
                TranscriptWord(start: $0.start + offset, end: $0.end + offset, text: $0.text)
            }
        }
        return TranscriptSegment.sentences(words)
    }

    func release() async {
        guard ready else { return }
        ready = false
        await GigaAM.shared.release()
    }
}

/// The loaded model (~1 GB), shared by the final transcription and the live
/// re-pass, and freed when neither needs it.
actor GigaAM {
    static let shared = GigaAM()

    static let directory = WhisperEngine.modelStore.appendingPathComponent("gigaam-v4", isDirectory: true)
    private static let library = "libonnxruntime.1.32.0.dylib"
    private static let detector = "silero_vad_v6.onnx"
    static let files = [
        library, detector, "v4_rnnt_encoder.onnx", "v4_rnnt_e2e_decoder.onnx", "v4_rnnt_e2e_joint.onnx",
        "v4_rnnt_e2e_vocab.txt",
    ]

    static func missingFiles() -> [String] {
        files.filter { !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    private var runtime: OnnxRuntime?
    private var loaded: (detector: SpeechDetector, model: GigaAMModel)?
    private var users = 0

    func acquire() throws {
        if loaded == nil {
            let missing = Self.missingFiles()
            guard missing.isEmpty else { throw GigaAMEngine.EngineError.missingFiles(missing) }
            let runtime = try self.runtime ?? OnnxRuntime(library: Self.directory.appendingPathComponent(Self.library))
            self.runtime = runtime
            loaded = (
                try SpeechDetector(runtime, model: Self.directory.appendingPathComponent(Self.detector)),
                try GigaAMModel(runtime, directory: Self.directory)
            )
        }
        users += 1
    }

    func release() {
        users -= 1
        if users == 0 { loaded = nil }
    }

    func windows(in samples: [Float]) throws -> [Range<Int>] {
        guard let loaded else { throw OnnxRuntime.Failure.call("GigaAM used before prepare()") }
        return SpeechWindows.windows(probabilities: try loaded.detector.probabilities(samples), count: samples.count)
    }

    func recognize(_ samples: [Float], _ window: Range<Int>) throws -> [TranscriptWord] {
        guard let loaded else { throw OnnxRuntime.Failure.call("GigaAM used before prepare()") }
        return try loaded.model.recognize(samples[window])
    }
}
