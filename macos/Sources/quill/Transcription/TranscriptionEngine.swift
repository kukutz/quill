import Foundation

/// One recognized word with a track-relative time range. Diarization happens
/// independently from ASR, so word timings are the join key between "what was
/// said" and "who spoke when".
struct TranscriptWord: Sendable, Equatable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
}

/// One timed span of recognized speech from a single track, relative to that
/// track's own start.
struct TranscriptSegment: Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    let words: [TranscriptWord]

    init(
        start: TimeInterval,
        end: TimeInterval,
        text: String,
        words: [TranscriptWord] = []
    ) {
        self.start = start
        self.end = end
        self.text = text
        self.words = words
    }

    /// Group words into readable segments: break on sentence-ending
    /// punctuation, a silence gap, or a hard length cap so a run-on speaker
    /// still wraps.
    static func sentences(_ words: [TranscriptWord]) -> [TranscriptSegment] {
        var out: [TranscriptSegment] = []
        var current: [TranscriptWord] = []

        func flush() {
            guard let first = current.first, let last = current.last else { return }
            out.append(TranscriptSegment(
                start: first.start,
                end: last.end,
                text: current.map(\.text).joined(separator: " "),
                words: current
            ))
            current = []
        }

        for word in words {
            if let last = current.last, word.start - last.end > 1.0 { flush() }
            current.append(word)
            let endsSentence = [".", "?", "!"].contains { word.text.hasSuffix($0) }
            if endsSentence || current.count >= 60 { flush() }
        }
        flush()
        return out
    }
}

/// A speech-to-text engine quill can run locally. Engines are prepared lazily
/// (model download + load) when the transcription queue has work and released
/// when it drains, so quill never idles holding gigabytes of model weights.
protocol TranscriptionEngine: Sendable {
    /// Short engine identifier recorded as transcript.json provenance.
    var name: String { get }
    /// Concrete model identifier recorded as transcript.json provenance.
    var model: String { get }
    func prepare() async throws
    func transcribe(_ audio: URL) async throws -> [TranscriptSegment]
    func release() async
}

/// An engine that can also take 16 kHz mono samples, for the live re-pass.
protocol SampleTranscriptionEngine: TranscriptionEngine {
    /// `wordTimestamps: false` lets an engine skip word timings when they
    /// cost extra; `quiet` drops its log lines.
    func transcribe(
        samples: [Float], label: String, wordTimestamps: Bool, quiet: Bool
    ) async throws -> [TranscriptSegment]
}
