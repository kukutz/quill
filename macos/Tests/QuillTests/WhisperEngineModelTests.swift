import Testing
@testable import quill

@Suite("Whisper model selection")
struct WhisperEngineModelTests {
    @Test func missingModelKeepsTurboDefault() {
        #expect(WhisperEngine.resolveModel(nil) == .largeV3Turbo)
    }

    @Test func documentedConfigValuesResolve() {
        #expect(WhisperEngine.resolveModel("large-v3-turbo") == .largeV3Turbo)
        #expect(WhisperEngine.resolveModel("large-v3") == .largeV3)
        #expect(WhisperEngine.resolveModel("large-v2") == .largeV2)
        #expect(WhisperEngine.resolveModel("v3") == nil)
        #expect(WhisperEngine.resolveModel("turbo") == nil)
    }

    @Test func modelIdentifiersAndProvenanceStayPaired() {
        let expected: [(WhisperEngine.Model, String, String)] = [
            (
                .largeV3Turbo,
                "openai_whisper-large-v3-v20240930_turbo",
                "whisper-large-v3-turbo"
            ),
            (.largeV3, "openai_whisper-large-v3", "whisper-large-v3"),
            (.largeV2, "openai_whisper-large-v2", "whisper-large-v2"),
        ]

        for (model, whisperKitIdentifier, provenance) in expected {
            #expect(model.whisperKitIdentifier == whisperKitIdentifier)
            #expect(model.provenance == provenance)
        }
    }
}
