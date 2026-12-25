import Foundation
import Testing

@testable import quill

@Suite("Call tiles in the final transcript")
struct CallTilesTests {
    private func tiles(_ marks: [(Double, String?)], own: String? = "Me", end: Double = 100) -> CallTiles {
        CallTiles(
            own: own, end_ms: Int(end * 1000),
            marks: marks.map { .init(at_ms: Int($0.0 * 1000) + 500, tile: $0.1) })
    }

    private func turn(_ cluster: String, _ start: Double, _ end: Double) -> SpeakerTurn {
        SpeakerTurn(clusterID: cluster, start: start, end: end)
    }

    private func attribute(
        _ turns: [SpeakerTurn], _ tiles: CallTiles, matches: [String: VoiceMatch] = [:], offset: Double = 0,
        spans: [(Double, Double)]? = nil
    ) -> SpeakerAttributionResult {
        let segments = (spans ?? turns.map { ($0.start, $0.end) }).map {
            TranscriptSegment(start: $0.0, end: $0.1, text: "x", words: [])
        }
        return TileNames.apply(
            SpeakerAttribution.attribute(segments, turns: turns, matches: matches),
            turns: turns, tiles: tiles, offset: offset)
    }

    @Test func voicesTakeTheirTilesNames() {
        let result = attribute(
            [turn("a", 0, 10), turn("b", 10, 20)], tiles([(0, "Ann"), (10, "Bob"), (20, nil)]))
        #expect(result.segments.map(\.speaker) == ["Ann", "Bob"])
        #expect(result.segments.map(\.speakerID) == ["participant_1", "participant_2"])
        #expect(result.speakers.map(\.tile) == ["Ann", "Bob"])
    }

    @Test func roomVoicesAreNumberedByHowMuchTheySpoke() {
        let result = attribute([turn("a", 0, 5), turn("b", 5, 25)], tiles([(0, "Room")]))
        #expect(result.segments.map(\.speaker) == ["Room · 2", "Room"])
    }

    @Test func voiceprintNameWinsOverTheRoom() {
        let match = VoiceMatch(profileID: "p", name: "Maria", distance: 0.1, margin: 0.5)
        let result = attribute(
            [turn("a", 0, 10), turn("b", 10, 20)], tiles([(0, "Room")]), matches: ["a": match])
        #expect(result.segments.map(\.speaker) == ["Maria", "Room"])
        #expect(result.speakers.first?.tile == "Room")
    }

    @Test func anAccountsNameWinsOverAResemblingVoiceprint() {
        func speakers(_ tile: String, _ name: String, _ distance: Float) -> SpeakerAttributionResult {
            attribute(
                [turn("a", 0, 10)], tiles([(0, tile)]),
                matches: ["a": VoiceMatch(profileID: "p", name: name, distance: distance, margin: 0.1)])
        }
        // A stranger resembling a known voice.
        let wrong = speakers("Аркадий Кирсанов", "Евгений Базаров", 0.375)
        #expect(wrong.segments.map(\.speaker) == ["Аркадий Кирсанов"])
        #expect(wrong.segments[0].match == nil)
        #expect(wrong.speakers[0].match == nil)
        // The owner, a certain match, and a room keep the voiceprint's name.
        #expect(speakers("Pavel Chichikov", "Павел Чичиков", 0.25).segments[0].speaker == "Павел Чичиков")
        #expect(speakers("Аркадий Кирсанов", "Евгений Базаров", 0.1).segments[0].speaker == "Евгений Базаров")
        #expect(speakers("LAB 3.Walnut", "Татьяна Ларина", 0.375).segments[0].speaker == "Татьяна Ларина")
    }

    @Test func mergedVoiceIsSplitByTile() {
        // One cluster holds Ann and, briefly, Bob; Bob has no voice of his own.
        let result = attribute(
            [turn("a", 0, 24)], tiles([(0, "Ann"), (20, "Bob"), (24, nil)]),
            spans: [(0, 10), (10, 20), (20, 24), (20, 21)])
        #expect(result.segments.map(\.speaker) == ["Ann", "Ann", "Bob", "Ann"])
        #expect(result.segments[2].speakerID == nil)
    }

    @Test func ownTileAndSilenceNameNobody() {
        let result = attribute([turn("a", 0, 10), turn("b", 10, 20)], tiles([(0, "Me"), (10, nil)]))
        #expect(result.segments.map(\.speaker) == ["participant_1", "participant_2"])
    }

    @Test func laterFileIsShiftedOntoTheSessionClock() {
        let t = tiles([(0, "Ann"), (50, "Bob")])
        #expect(attribute([turn("a", 0, 10)], t, offset: 50).segments.map(\.speaker) == ["Bob"])
        let plain = TranscriptionCoordinator.byTile(
            [TranscriptSegment(start: 0, end: 5, text: "x", words: [])], tiles: t, offsetMs: 50_000)
        #expect(plain.map(\.speaker) == ["Bob"])
    }

    @Test func survivesTheFileAndKeepsTheWholeMeeting() throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var timeline = SpeakerTimeline()
        for i in 0..<120 { timeline.record(i % 2 == 0 ? "Ann" : "Bob", at: start.addingTimeInterval(Double(i) * 60)) }
        let saved = CallTiles(
            history: timeline.history, own: nil, startedAt: start, endedAt: start.addingTimeInterval(7200))
        #expect(saved.marks.count == 120)
        #expect(saved.clear(from: 10, to: 20, share: 0.8) == "Ann")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try saved.write(to: dir)
        #expect(CallTiles.read(from: dir) == saved)
        #expect(CallTiles(own: "Me", end_ms: 1, marks: [.init(at_ms: 0, tile: "Me")]).isEmpty)
    }
}
