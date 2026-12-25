@preconcurrency import AVFoundation
import FluidAudio
import Foundation

/// Low-latency, cache-aware streaming ASR for one audio track, used for the
/// live transcript while a meeting is still running. The final transcript
/// is still produced after stop by the configured offline engine; this one
/// trades accuracy for seeing words within a second or two.
///
/// Wraps FluidAudio's Nemotron multilingual streaming model (~40 languages,
/// Neural Engine). Feed it buffers in any format; it resamples to 16 kHz mono.
actor LiveTranscriber {
    static let modelName = "nemotron-streaming-multilingual-0.6b"

    private let manager: StreamingNemotronMultilingualAsrManager
    private let converter = AudioConverter()
    private(set) var samplesFed = 0

    private init(manager: StreamingNemotronMultilingualAsrManager) {
        self.manager = manager
    }

    typealias Models = SharedNemotronMultilingualModels

    /// Download (once) and load the model weights. `language` is a
    /// FLEURS-style code such as "ru-RU", or nil for the model's detection;
    /// it picks the latin or multilingual build.
    static func loadModels(language: String?, chunkMs: Int) async throws -> Models {
        try await StreamingNemotronMultilingualAsrManager.downloadAndPreloadShared(
            languageCode: language ?? "auto", chunkMs: chunkMs)
    }

    /// One transcriber per track; tracks share the loaded weights.
    static func make(models: Models, language: String?) async throws -> LiveTranscriber {
        let manager = StreamingNemotronMultilingualAsrManager()
        try await manager.loadFromShared(models)
        await manager.setLanguage(language)
        return LiveTranscriber(manager: manager)
    }

    static func make(language: String?, chunkMs: Int) async throws -> LiveTranscriber {
        try await make(models: loadModels(language: language, chunkMs: chunkMs), language: language)
    }

    /// Flush the current utterance and start the next one from a clean
    /// decoder state. Long unbroken streams lose punctuation (FluidAudio
    /// #687); resetting at pauses also keeps the cumulative text short.
    func finishUtterance() async throws -> String {
        let text = try await manager.finish()
        await manager.reset()
        return text
    }

    /// Map a config language ("ru", "en", "pt") to the model's prompt code.
    static func promptLanguage(_ code: String?) -> String? {
        guard let code = code?.lowercased(), !code.isEmpty else { return nil }
        if code.contains("-") { return code }
        let regions = [
            "ru": "ru-RU", "en": "en-US", "pt": "pt-BR", "es": "es-ES", "de": "de-DE",
            "fr": "fr-FR", "it": "it-IT", "uk": "uk-UA", "ja": "ja-JP", "zh": "zh-CN",
        ]
        return regions[code]
    }

    /// Feed 16 kHz mono samples; returns the cumulative transcript so far.
    func feed(samples: [Float]) async throws -> String {
        samplesFed += samples.count
        // `process` always returns "" — the running text lives in the
        // decoder's accumulated tokens.
        _ = try await manager.process(samples: samples)
        return await manager.getPartialTranscript()
    }

    /// Capture buffer → 16 kHz mono samples.
    func resample(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        try converter.resampleBuffer(buffer)
    }

    /// Feed a capture buffer in its native format.
    func feed(buffer: AVAudioPCMBuffer) async throws -> String {
        try await feed(samples: converter.resampleBuffer(buffer))
    }

    func finish() async throws -> String {
        try await manager.finish()
    }

    /// Resample a whole file to 16 kHz mono (for offline evaluation).
    static func samples(of url: URL) throws -> [Float] {
        try AudioConverter().resampleAudioFile(url)
    }
}

/// Keeps the streaming model loaded for the daemon's lifetime (~0.6 GB of
/// RAM) so a meeting's live transcript starts at once instead of after a
/// 1-minute load — or a multi-minute ANE compile on a fresh binary. Concurrent
/// callers (start-up warm-up and the first session) share one load.
actor LiveModelCache {
    static let shared = LiveModelCache()

    private struct Loaded: @unchecked Sendable { let models: LiveTranscriber.Models }
    private var key: String?
    private var loading: Task<Loaded, Error>?
    private(set) var isReady = false

    func models(language: String?, chunkMs: Int) async throws -> LiveTranscriber.Models {
        let wanted = "\(language ?? "auto")/\(chunkMs)"
        if key != wanted || loading == nil {
            key = wanted
            isReady = false
            loading = Task { Loaded(models: try await LiveTranscriber.loadModels(language: language, chunkMs: chunkMs)) }
        }
        let task = loading!
        do {
            let loaded = try await task.value
            if key == wanted { isReady = true }
            return loaded.models
        } catch {
            if key == wanted { loading = nil }  // let the next session retry
            throw error
        }
    }
}

