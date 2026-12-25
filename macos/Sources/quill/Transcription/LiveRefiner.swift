import Foundation

/// Second pass for the live transcript: when an utterance ends, its audio is
/// re-transcribed with the offline model (GigaAM when it is the configured
/// engine, otherwise Whisper) and replaces the streaming draft. The streaming
/// model sees ~1 s of audio at a time; the offline one sees the whole
/// utterance, so the refined line is close to the final transcript.
/// Load it with `prepare()` when a session starts: the offline queue releases
/// its model between sessions.
actor LiveRefiner {
    static let shared = LiveRefiner()

    private var loading: Task<any SampleTranscriptionEngine, Error>?
    private(set) var durations: [Double] = []

    /// A recording is using the model; warm-up must not release it.
    private var inUse = false

    /// Load and free the model once at daemon start so a fresh binary's
    /// Neural Engine compile (minutes, Whisper only) happens then, not during
    /// a call. Returns the engine's name for the log.
    func warm() async throws -> String {
        let name = try await load().name
        if !inUse { await release() }
        return name
    }

    /// Load (once) and return the engine for a recording.
    func prepare() async throws {
        inUse = true
        _ = try await load()
    }

    /// Concurrent callers share the load.
    private func load() async throws -> any SampleTranscriptionEngine {
        if loading == nil {
            loading = Task {
                if Config.transcriptionEngine() == "gigaam" { return try await GigaAMEngine.preparedOrWhisper() }
                let engine = WhisperEngine()
                try await engine.prepare()
                return engine
            }
        }
        do {
            return try await loading!.value
        } catch {
            loading = nil
            throw error
        }
    }

    /// Free the model after the meeting.
    func release() async {
        inUse = false
        guard let loading else { return }
        self.loading = nil
        if let engine = try? await loading.value { await engine.release() }
    }

    private var tail: Task<Void, Never>?

    struct Refined: Sendable {
        let text: String
        /// Word timings relative to the first sample; empty unless asked for.
        let words: [TranscriptWord]
    }

    /// The offline model's text for the utterance, or nil to keep the draft.
    /// Calls run strictly one at a time, in order: parallel runs only slow
    /// each other down.
    func refine(_ samples: [Float], draft: String, words: Bool = false) async -> Refined? {
        let previous = tail
        let task = Task { () -> Refined? in
            await previous?.value
            return await self.run(samples, draft: draft, words: words)
        }
        tail = Task { _ = await task.value }
        return await task.value
    }

    private func run(_ samples: [Float], draft: String, words: Bool) async -> Refined? {
        guard samples.count >= 8_000 else { return nil }  // < 0.5 s
        guard let engine = try? await load() else { return nil }
        let started = Date()
        let segments = try? await engine.transcribe(
            samples: samples, label: "live", wordTimestamps: words, quiet: true)
        durations.append(Date().timeIntervalSince(started))
        guard let segments else { return nil }
        let text = segments.map(\.text).joined(separator: " ")
        guard let accepted = Self.accept(text, draft: draft) else { return nil }
        return Refined(text: accepted, words: segments.flatMap(\.words))
    }

    /// Stock phrases Whisper is known to produce on near-silence.
    private static let hallucinations = [
        "продолжение следует", "субтитры", "редактор субтитров", "спасибо за просмотр",
        "dimatorzok", "подписывайтесь на канал",
    ]

    /// Keep the offline text unless it looks like a hallucination or lost most
    /// of what the streaming model heard.
    static func accept(_ text: String, draft: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let lowerText = text.lowercased()
        let lowerDraft = draft.lowercased()
        for phrase in hallucinations where lowerText.contains(phrase) && !lowerDraft.contains(phrase) {
            return nil
        }
        let words = text.split(whereSeparator: \.isWhitespace).count
        let draftWords = draft.split(whereSeparator: \.isWhitespace).count
        if draftWords >= 4, words * 3 < draftWords { return nil }
        if words > draftWords * 3 + 10 { return nil }
        return text
    }
}
