import Foundation
import Testing

@testable import quill

/// Unit vector along `axis`, nudged towards `toward` by `mix`.
private func voice(_ axis: Int, toward: Int? = nil, mix: Float = 0) -> [Float] {
    var v = [Float](repeating: 0, count: 256)
    v[axis] = 1 - mix
    if let toward { v[toward] = mix }
    return VoiceMatcher.normalize(v)
}

/// Unit vector in the plane of axes 0 and 1 at `degrees` from axis 0.
private func angle(_ degrees: Double) -> [Float] {
    var v = [Float](repeating: 0, count: 256)
    v[0] = Float(cos(degrees * .pi / 180))
    v[1] = Float(sin(degrees * .pi / 180))
    return v
}

@Suite("Live speakers")
struct LiveSpeakersTests {
    @Test func sameVoiceJoinsAndNewVoiceIsNumbered() {
        var c = VoiceClusters()
        let a1 = c.assign(voice(0), seconds: 5) { _ in nil }
        let a2 = c.assign(voice(0, toward: 1, mix: 0.2), seconds: 5) { _ in nil }
        let b = c.assign(voice(1), seconds: 5) { _ in nil }
        #expect(a1?.label == LiveSpeakers.numbered(1))
        #expect(a2?.id == a1?.id)
        #expect(b?.label == LiveSpeakers.numbered(2))
        #expect(c.count == 2)
    }

    @Test func shortUtteranceCannotFoundAVoice() {
        var c = VoiceClusters()
        #expect(c.assign(voice(0), seconds: 1.5) { _ in nil } == nil)
        let a = c.assign(voice(0), seconds: 5) { _ in nil }
        // A short, different-sounding utterance joins the nearest voice only if close enough.
        #expect(c.assign(voice(1), seconds: 1.5) { _ in nil } == nil)
        #expect(c.assign(voice(0, toward: 1, mix: 0.4), seconds: 1.5) { _ in nil }?.id == a?.id)
        #expect(c.count == 1)
    }

    @Test func twoMatchingUtterancesNameTheVoice() {
        var c = VoiceClusters()
        let lookup: ([Float]) -> String? = { $0[0] > 0.9 ? "Иван" : nil }
        let first = c.assign(voice(0), seconds: 5, match: lookup)
        #expect(first?.label == LiveSpeakers.numbered(1))
        #expect(first?.named == false)
        let second = c.assign(voice(0), seconds: 5, match: lookup)
        #expect(second?.label == "Иван")
        #expect(second?.named == true)
        #expect(c.assign(voice(0), seconds: 5, match: lookup)?.named == false)
    }

    @Test func conflictingVotesKeepTheNumber() {
        var c = VoiceClusters()
        var names = ["Иван", "Пётр"].makeIterator()
        c.centroidVotesAfter = 99
        _ = c.assign(voice(0), seconds: 5) { _ in names.next() }
        let v = c.assign(voice(0), seconds: 5) { _ in names.next() }
        #expect(v?.label == LiveSpeakers.numbered(1))
    }

    @Test func voicesThatDriftTogetherMerge() {
        var c = VoiceClusters()
        c.threshold = 0.3
        let a = c.assign(angle(0), seconds: 5) { _ in nil }
        let b = c.assign(angle(50), seconds: 5) { _ in nil }  // distance 0.36: a second voice
        #expect(a?.id != b?.id)
        // An utterance nearer to b pulls b's centre within reach of a: one person after all.
        let joined = c.assign(angle(30), seconds: 5) { _ in nil }
        #expect(joined?.id == b?.id)
        #expect(joined?.absorbed == [a!.id])
        #expect(joined?.label == LiveSpeakers.numbered(1))
        #expect(c.count == 1)
    }

    @Test func changeOfVoiceSplitsTheUtterance() {
        let windows = VoiceRuns.windows(seconds: 12)
        #expect(windows.count == 11)
        // Windows starting before 6 s hear A, later ones B.
        let embeddings = windows.map { $0.lowerBound < 5.5 ? voice(0) : voice(1) }
        let runs = VoiceRuns.split(windows: windows, embeddings: embeddings, seconds: 12)
        #expect(runs.count == 2)
        #expect(runs.first?.lowerBound == 0)
        #expect(runs.last?.upperBound == 12)
        #expect(abs((runs.first?.upperBound ?? 0) - 6.5) <= 1)
    }

    @Test func oneOddWindowIsNotAChange() {
        let windows = VoiceRuns.windows(seconds: 10)
        let embeddings = windows.enumerated().map { $0.offset == 4 ? voice(1) : voice(0) }
        #expect(VoiceRuns.split(windows: windows, embeddings: embeddings, seconds: 10).count == 1)
    }

    @Test func runsAreNeverShorterThanTheMinimum() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let seconds = Double.random(in: 4...45, using: &generator)
            let windows = VoiceRuns.windows(seconds: seconds)
            let embeddings = windows.map { _ in voice(Int.random(in: 0..<3, using: &generator)) }
            let runs = VoiceRuns.split(windows: windows, embeddings: embeddings, seconds: seconds)
            #expect(runs.first?.lowerBound == 0)
            #expect(runs.last?.upperBound == seconds)
            #expect(runs.allSatisfy { $0.upperBound - $0.lowerBound >= VoiceRuns.minRun })
        }
    }

    @Test func wordsAreGroupedByVoiceRun() {
        let a = LiveVoice(id: 0, label: LiveSpeakers.numbered(1))
        let b = LiveVoice(id: 1, label: "Иван")
        let runs = [VoiceRun(start: 0, end: 4, voice: a), VoiceRun(start: 4, end: 9, voice: b)]
        let words = [
            TranscriptWord(start: 3.0, end: 3.5, text: "Готово"),
            TranscriptWord(start: 3.5, end: 3.9, text: "."),
            TranscriptWord(start: 6.2, end: 6.6, text: "А"),
            TranscriptWord(start: 6.6, end: 7.0, text: "сроки"),
            TranscriptWord(start: 7.0, end: 7.1, text: "?"),
        ]
        // Voice audio starts 2 s into the buffer; the buffer starts at 100 s.
        let parts = LiveSession.parts(runs: runs, voiceOffset: 2, bufferStart: 100, words: words)
        #expect(parts.map(\.text) == ["Готово.", "А сроки?"])
        #expect(parts.map(\.voice.label) == [LiveSpeakers.numbered(1), "Иван"])
        #expect(parts.first?.start == 103)
        #expect(parts.last?.end == 107.1)
        #expect(LiveSession.parts(runs: [runs[0]], voiceOffset: 0, bufferStart: 0, words: words).isEmpty)
    }

    @Test func splitAndRenameKeepIdsStable() {
        var t = LiveTranscript()
        t.update(speaker: "them", text: "раз два", at: 5)
        t.close(speaker: "them", finalText: "раз два", at: 7)
        t.update(speaker: "them", text: "три", at: 9)
        t.close(speaker: "them", finalText: "три", at: 11)
        let firstID = t.finals[0].id
        let secondID = t.finals[1].id
        let a = LiveVoice(id: 0, label: LiveSpeakers.numbered(1))
        let b = LiveVoice(id: 1, label: LiveSpeakers.numbered(2))
        t.split(id: firstID, into: [(3.5, 4.2, "раз", a), (4.2, 5, "два", b)])
        #expect(t.finals.map(\.text) == ["раз", "два", "три"])
        #expect(t.finals[0].id == firstID)
        #expect(Set(t.finals.map(\.id)).count == 3)
        t.setVoice(id: secondID, LiveVoice(id: 0, label: LiveSpeakers.numbered(1)))
        #expect(t.final(id: secondID)?.voice == LiveSpeakers.numbered(1))
        // Voice 1 turns out to be voice 0, now named: every line follows.
        t.rename(LiveVoice(id: 0, label: "Иван", named: true, absorbed: [1]))
        #expect(t.finals.map(\.voice) == ["Иван", "Иван", "Иван"])
        #expect(LiveTranscript.render(t.finals).contains("them (Иван): два"))
    }

    @Test func namingByHandSticksAndCanBeCleared() {
        var c = VoiceClusters()
        let lookup: ([Float]) -> String? = { $0[0] > 0.9 ? "Иван" : nil }
        let v = c.assign(voice(0), seconds: 5) { _ in nil }!
        let named = c.name(v.id, as: "  Вера ")
        #expect(named?.label == "Вера")
        #expect(named?.named == true)
        // Voiceprints don't override a name given by hand.
        #expect(c.assign(voice(0), seconds: 5, match: lookup)?.label == "Вера")
        #expect(c.assign(voice(0), seconds: 5, match: lookup)?.label == "Вера")
        #expect(c.name(v.id, as: "")?.label == LiveSpeakers.numbered(1))
        #expect(c.assign(voice(0), seconds: 5, match: lookup)?.label == LiveSpeakers.numbered(1))
        #expect(c.name(42, as: "кто-то") == nil)
    }

    @Test func exemplarLeavesOutStrayUtterances() {
        var c = VoiceClusters()
        let v = c.assign(voice(0), seconds: 4) { _ in nil }!
        for _ in 0..<7 { _ = c.assign(angle(5), seconds: 4) { _ in nil } }
        // Joins the voice (distance 0.4 < 0.5) but is the least like it: left out.
        _ = c.assign(angle(53), seconds: 30) { _ in nil }
        let exemplar = c.exemplar(v.id)
        #expect(exemplar?.seconds == 28)
        #expect((exemplar?.embedding.first ?? 0) > 0.99)
        #expect(c.exemplar(7) == nil)
    }

    @Test func rememberNeedsEnoughSpeechThenSavesToTheLibrary() async throws {
        // The store locks down its folder, so give it one of its own.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("quill-voices-\(UUID().uuidString)")
        let url = folder.appendingPathComponent("voiceprints.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = VoiceProfileStore(url: url)

        var c = VoiceClusters()
        let v = c.assign(voice(0), seconds: 8) { _ in nil }!
        let short = LiveSpeakers(clusters: c)
        #expect(await short.remember(v.id, as: "Вера", store: store) == .tooLittle(seconds: 8))
        #expect(try store.load().profiles.isEmpty)

        _ = c.assign(voice(0), seconds: 15) { _ in nil }
        let enough = LiveSpeakers(clusters: c)
        #expect(await enough.remember(v.id, as: "Вера", store: store) == .saved(seconds: 23))
        #expect(await enough.remember(v.id, as: "вера", store: store) == .saved(seconds: 23))
        let profiles = try store.load().profiles
        #expect(profiles.count == 1)
        #expect(profiles.first?.embeddings.count == 2)
    }
}
