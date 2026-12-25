import Foundation
import Testing

@testable import quill

@Suite("Speech models")
struct SpeechModelTests {
    @Test func missingModelKeepsTheDefault() {
        #expect(WhisperEngine.resolveModel(nil)?.listed?.value == "large-v3-turbo")
        #expect(SpeechModel.listed(engine: "parakeet", value: nil)?.value == "v3")
        #expect(SpeechModel.listed(engine: "gigaam", value: nil) == SpeechModel.gigaAM)
    }

    /// Values, folders and names in transcripts that existing configs and
    /// recordings rely on.
    @Test func documentedValuesKeepTheirMeaning() {
        for (value, folder) in [
            ("large-v3-turbo", "openai_whisper-large-v3-v20240930_turbo"),
            ("large-v3", "openai_whisper-large-v3"), ("large-v2", "openai_whisper-large-v2"),
        ] {
            let model = WhisperEngine.resolveModel(value)
            #expect(model?.source == WhisperSource(repo: "argmaxinc/whisperkit-coreml", folder: folder))
            #expect(model?.provenance == "whisper-\(value)")
        }
        #expect(WhisperEngine.resolveModel("v3") == nil)
        #expect(WhisperEngine.resolveModel("turbo") == nil)
        #expect(ParakeetEngine(model: SpeechModel.parakeet[0]).model == "parakeet-tdt-0.6b-v3-coreml")
    }

    @Test func everyListedModelIsDistinctAndUsable() {
        #expect(Set(SpeechModel.all.map(\.id)).count == SpeechModel.all.count)
        for model in SpeechModel.all where model.engine != "gigaam" {
            #expect(SpeechModel.accepts(engine: model.engine, value: model.value))
        }
        #expect(Set(SpeechModel.whisper.map(\.folder)).count == SpeechModel.whisper.count)
        #expect(Set(SpeechModel.parakeet.map { "\($0.parakeetVersion)" }).count == SpeechModel.parakeet.count)
        #expect(SpeechModel.all.filter { $0.recommendedFor != nil }.map(\.engine) == ["whisper", "gigaam", "parakeet"])
    }

    @Test func aModelOfOnesOwnGoesByItsAddress() {
        #expect(WhisperSource(address: "openai_whisper-small.en") == .init(repo: WhisperSource.mainRepo, folder: "openai_whisper-small.en"))
        let mine = WhisperSource(repo: "someone/their-models", folder: "whisper-fine-tuned")
        #expect(WhisperSource(address: "someone/their-models/whisper-fine-tuned") == mine)
        #expect(WhisperSource(address: " https://huggingface.co/someone/their-models/tree/main/whisper-fine-tuned ") == mine)
        #expect(mine.directory.path.hasSuffix("quill/models/models/someone/their-models/whisper-fine-tuned"))
        #expect(WhisperEngine.resolveModel("someone/their-models/whisper-fine-tuned")?.provenance == "someone/their-models/whisper-fine-tuned")
        #expect(WhisperSource(address: "~/models/mine")?.folder == NSHomeDirectory() + "/models/mine")
        // The path of a local model stays out of transcripts.
        #expect(WhisperEngine.resolveModel("/Volumes/x/mine")?.provenance == "local/mine")
        for bad in ["", "whisper*", "a/b", "a/../whisper", "a/b/c/d", "https://example.com/a/b", "a b/c/d"] {
            #expect(WhisperSource(address: bad) == nil, "\(bad)")
        }
    }

    @Test func aLocalModelNeedsAllItsParts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quill-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for part in ["MelSpectrogram.mlmodelc", "AudioEncoder.mlpackage"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(part), withIntermediateDirectories: true)
        }
        let source = try #require(WhisperSource(address: dir.path))
        #expect(source.missingParts == ["TextDecoder"])
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("TextDecoder.mlmodelc"), withIntermediateDirectories: true)
        #expect(source.missingParts.isEmpty)
    }
}
