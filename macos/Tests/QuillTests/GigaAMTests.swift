import Foundation
import Testing
@testable import quill

@Suite("GigaAM engine")
struct GigaAMTests {
    @Test func tokensJoinIntoTimedWords() {
        let words = GigaAMModel.words([
            ("\u{2581}При", 0), ("вет", 5), (",", 6), ("\u{2581}мир", 20), (".", 30),
        ])
        #expect(words.map(\.text) == ["Привет,", "мир."])
        #expect(abs(words[0].end - 0.28) < 1e-9)
        #expect(abs(words[1].start - 0.8) < 1e-9)
    }

    @Test func wordsGroupBySentenceAndPause() {
        func word(_ start: Double, _ text: String) -> TranscriptWord { .init(start: start, end: start + 0.2, text: text) }
        let segments = TranscriptSegment.sentences([
            word(0, "Да."), word(0.3, "Потом"), word(0.6, "обсудим"), word(3, "ладно"),
        ])
        #expect(segments.map(\.text) == ["Да.", "Потом обсудим", "ладно"])
        #expect(segments[1].words.count == 2)
    }

    @Test func brokenVocabularyIsRejected() {
        #expect(throws: OnnxRuntime.Failure.self) { try GigaAMModel.vocabulary("<unk> 0\n<blk> 1") }
    }

    @Test func melPeakFollowsTheTone() {
        let tone = (0..<16_000).map { Float(sin(2 * .pi * 1000 * Double($0) / 16_000)) }
        let (values, frames) = LogMel().features(tone[...])
        #expect(frames == 99)
        let bands = (0..<LogMel.bands).map { values[$0 * frames + 50] }
        // 1000 Hz is 1000 mel; band centres are 2840/65 mel apart.
        #expect(bands.firstIndex(of: bands.max()!) == 22)
        #expect(LogMel().features(tone[..<100]).frames == 0)
    }

    /// Probabilities for (seconds, speech?) runs.
    private func track(_ runs: [(Double, Bool)]) -> ([Float], Int) {
        let probabilities = runs.flatMap { [Float](repeating: $0.1 ? 0.9 : 0.1, count: Int($0.0 * 31.25)) }
        return (probabilities, probabilities.count * SpeechDetector.frame)
    }

    @Test func closePhrasesShareAWindowAndFarOnesDoNot() {
        let (near, nearCount) = track([(1, false), (3, true), (1, false), (3, true), (1, false)])
        #expect(SpeechWindows.speech(near, count: nearCount).count == 2)
        #expect(SpeechWindows.windows(probabilities: near, count: nearCount).count == 1)
        let (far, farCount) = track([(1, false), (3, true), (4, false), (3, true), (1, false)])
        #expect(SpeechWindows.windows(probabilities: far, count: farCount).count == 2)
    }

    @Test func longSpeechIsCutAtItsLastPause() {
        let (runs, count) = track([(10, true), (0.3, false), (30, true)])
        let windows = SpeechWindows.windows(probabilities: runs, count: count)
        #expect(windows.allSatisfy { $0.count <= 18 * 16_000 })
        #expect(abs(Double(windows[0].upperBound) / 16_000 - 10.1) < 0.2)
        #expect(windows.last?.upperBound == count)
        for (a, b) in zip(windows, windows.dropFirst()) { #expect(a.upperBound <= b.lowerBound) }
    }

    @Test func silenceAndClicksGiveNoWindows() {
        let (runs, count) = track([(5, false), (0.1, true), (5, false)])
        #expect(SpeechWindows.windows(probabilities: runs, count: count).isEmpty)
        #expect(SpeechWindows.windows(probabilities: [], count: 0).isEmpty)
    }
}
