import Foundation

/// Silero VAD v6 and the windowing GigaAM was measured with: pauses are cut
/// out, neighbouring phrases stay together, no window exceeds 18 s. Short
/// fragments cost the end-to-end model words and punctuation.
final class SpeechDetector {
    /// Samples per probability.
    static let frame = 512
    private static let context = 64

    private let session: OnnxSession

    init(_ runtime: OnnxRuntime, model: URL) throws {
        session = try OnnxSession(runtime, model: model, threads: 1)
    }

    /// Speech probability of every 32 ms; the last frame is zero-padded.
    func probabilities(_ samples: [Float]) throws -> [Float] {
        let count = samples.count / Self.frame + 1
        let width = Self.context + Self.frame
        var h = OnnxTensor.floats([Float](repeating: 0, count: 128), [1, 1, 128])
        var c = h
        var out: [Float] = []
        out.reserveCapacity(count)
        // Batches only bound memory; the model's state carries over.
        for first in stride(from: 0, to: count, by: 4096) {
            let rows = min(4096, count - first)
            var batch = [Float](repeating: 0, count: rows * width)
            for row in 0..<rows {
                // Each row starts with the 64 samples before its frame.
                let origin = (first + row) * Self.frame - Self.context
                let from = max(0, origin)
                let to = min(samples.count, origin + width)
                guard from < to else { continue }
                batch.replaceSubrange(
                    row * width + from - origin..<row * width + to - origin, with: samples[from..<to])
            }
            let result = try session.run(
                [("input", .floats(batch, [rows, width])), ("h", h), ("c", c)], outputs: Self.outputs)
            out += result[0].floats
            (h, c) = (result[1], result[2])
        }
        return out
    }

    private static let outputs = ["speech_probs", "hn", "cn"]
}

enum SpeechWindows {
    private static let rate = GigaAMModel.sampleRate
    private static let maximum = 18 * rate
    private static let padding = rate * 190 / 1000
    private static let minimumSpeech = rate / 4
    private static let minimumSilence = rate / 2
    /// Phrases closer than this share a window.
    private static let bridge = rate * 3 / 2

    /// Windows to recognize, in samples.
    static func windows(probabilities: [Float], count: Int) -> [Range<Int>] {
        var out: [Range<Int>] = []
        for span in speech(probabilities, count: count) {
            if let last = out.last, span.upperBound - last.lowerBound <= maximum,
                span.lowerBound - last.upperBound <= bridge
            {
                out[out.count - 1] = last.lowerBound..<span.upperBound
            } else {
                out.append(span)
            }
        }
        return out
    }

    /// Silero's own segmentation: speech starts at 0.5 and ends after half a
    /// second below 0.35; a longer run than fits a window is cut at its last
    /// 0.1 s pause, or right there when it has none.
    static func speech(_ probabilities: [Float], count: Int) -> [Range<Int>] {
        let limit = maximum - SpeechDetector.frame - 2 * padding
        let shortPause = rate * 98 / 1000
        var spans: [(start: Int, end: Int)] = []
        var start: Int?
        var silence: Int?  // where the current pause began
        var cut: (end: Int, next: Int?)?  // last usable pause and the speech after it

        for (index, probability) in probabilities.enumerated() {
            let at = index * SpeechDetector.frame
            if probability >= 0.5 {
                if silence != nil {
                    silence = nil
                    if let pause = cut, pause.next == nil { cut = (pause.end, at) }
                }
                if start == nil {
                    start = at
                    continue
                }
            }
            guard let began = start else { continue }
            if at - began > limit {
                spans.append((began, cut?.end ?? at))
                start = cut?.next
                let resumed = start != nil
                (silence, cut) = (nil, nil)
                if !resumed { continue }
            }
            if probability < 0.35, let began = start {
                let pause = silence ?? at
                silence = pause
                if at - pause > shortPause { cut = (pause, nil) }
                if at - pause >= minimumSilence {
                    if pause - began > minimumSpeech { spans.append((began, pause)) }
                    (start, silence, cut) = (nil, nil, nil)
                }
            }
        }
        if let start, count - start > minimumSpeech { spans.append((start, count)) }

        // Pad both sides, sharing pauses too short for two pads.
        for index in spans.indices {
            if index == 0 { spans[0].start = max(0, spans[0].start - padding) }
            guard index + 1 < spans.count else {
                spans[index].end = min(count, spans[index].end + padding)
                break
            }
            let gap = spans[index + 1].start - spans[index].end
            let pad = gap < 2 * padding ? gap / 2 : padding
            spans[index].end = min(count, spans[index].end + pad)
            spans[index + 1].start = max(0, spans[index + 1].start - pad)
        }
        return spans.filter { $0.start < $0.end }.map { $0.start..<$0.end }
    }
}
