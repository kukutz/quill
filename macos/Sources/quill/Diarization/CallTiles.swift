import Foundation

/// Who the call app showed as speaking during one recording, saved next to
/// the audio as `call-tiles.json` so the final transcript can carry the names
/// too. Times are milliseconds on the session clock, like `meta.json`.
struct CallTiles: Codable, Equatable, Sendable {
    struct Mark: Codable, Equatable, Sendable {
        var at_ms: Int
        /// The one tile marked from here on; nil for none or several.
        var tile: String?
    }

    static let fileName = "call-tiles.json"

    /// The user's own tile; never credited with remote speech.
    var own: String?
    var end_ms: Int
    var marks: [Mark]

    init(own: String?, end_ms: Int, marks: [Mark]) {
        self.own = own
        self.end_ms = end_ms
        self.marks = marks
    }

    init(history: [(at: Date, tile: String?)], own: String?, startedAt: Date, endedAt: Date) {
        self.init(
            own: own, end_ms: Int(endedAt.timeIntervalSince(startedAt) * 1000),
            marks: history.map { Mark(at_ms: Int($0.at.timeIntervalSince(startedAt) * 1000), tile: $0.tile) })
    }

    /// Nothing to write without a single named tile.
    var isEmpty: Bool { !marks.contains { $0.tile != nil && $0.tile != own } }

    func write(to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let url = dir.appendingPathComponent(Self.fileName)
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    static func read(from dir: URL) -> CallTiles? {
        (try? Data(contentsOf: dir.appendingPathComponent(fileName)))
            .flatMap { try? JSONDecoder().decode(CallTiles.self, from: $0) }
    }

    /// Seconds each remote tile was marked within `from..<to` (seconds on the
    /// session clock), allowing for the mark's lag behind the voice.
    func seconds(from: TimeInterval, to: TimeInterval, lag: TimeInterval = 0.5) -> [String: Double] {
        let from = from + lag
        let to = to + lag
        guard to > from else { return [:] }
        var result: [String: Double] = [:]
        for (i, mark) in marks.enumerated() {
            guard let tile = mark.tile, tile != own else { continue }
            let end = i + 1 < marks.count ? marks[i + 1].at_ms : end_ms
            let overlap = min(Double(end) / 1000, to) - max(Double(mark.at_ms) / 1000, from)
            if overlap > 0 { result[tile, default: 0] += overlap }
        }
        return result
    }

    /// The tile marked for at least `share` of the stretch.
    func clear(from: TimeInterval, to: TimeInterval, share: Double) -> String? {
        guard to > from, let best = seconds(from: from, to: to).max(by: { $0.value < $1.value }),
            best.value / (to - from) >= share
        else { return nil }
        return best.key
    }
}

/// What a tile's name says about who is behind it.
enum TilePerson {
    /// Whether the tile is somebody's own account rather than a meeting room
    /// or a device: two or more words, letters only ("Наташа Ростова", not
    /// "LAB 3.Walnut").
    static func isPersonal(_ tile: String) -> Bool {
        let words = self.words(tile)
        let rooms: Set<String> = ["room", "meeting", "zoom", "office", "peregovorka", "peregovornaa", "komnata"]
        return words.count >= 2 && !tile.contains(where: \.isNumber) && !tile.contains("#")
            && rooms.isDisjoint(with: words)
    }

    /// Whether two names are one person's across alphabets and word order
    /// ("Павел Чичиков" and "Pavel Chichikov").
    static func same(_ a: String, _ b: String) -> Bool {
        let (a, b) = (words(a), words(b))
        guard !a.isEmpty, a.count == b.count else { return false }
        func close(_ x: [String], _ y: [String]) -> Bool {
            zip(x, y).allSatisfy {
                Double(SpeakerFrame.edits(Array($0), Array($1))) <= 0.34 * Double(max($0.count, $1.count))
            }
        }
        return close(a, b) || close(a, b.reversed())
    }

    /// Lower-case Latin words.
    private static func words(_ name: String) -> [String] {
        (name.applyingTransform(.toLatin, reverse: false) ?? name)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .split { !$0.isLetter && $0 != "'" && $0 != "ʹ" }
            .map { $0.filter(\.isLetter) }.filter { !$0.isEmpty }
    }

    /// Whether the tile's own name should replace a voiceprint's guess for
    /// the voice heard most from it.
    static func outranks(_ tile: String, voiceprint name: String) -> Bool {
        isPersonal(tile) && !same(tile, name)
    }
}

/// Names diarized voices after the call tiles they were heard from.
///
/// A voiceprint name stays in a room, which holds several people. On
/// somebody's own account the main voice is that person's, so the account's
/// name replaces a voiceprint match unless the match is `certain`.
/// A voice without one takes the tile it mostly spoke from; further voices of
/// the same tile become "Room · 2". Where the diarizer merged two people, an
/// utterance clearly spoken from another tile goes to that tile.
enum TileNames {
    /// How long, and how much of its marked time, a voice must be heard from
    /// one tile to be named after it.
    static let voiceSeconds = 4.0
    static let voiceShare = 0.6
    /// The same for moving one utterance away from its voice's tile.
    static let utteranceSeconds = 2.0
    static let utteranceShare = 0.8
    /// Voiceprint distance up to which a match beats a personal account.
    /// A voice named by hand usually sits at 0.05-0.15; a stranger can come
    /// within the ordinary match threshold.
    static let certain: Float = 0.2

    /// `offset`: where the audio file starts on the session clock, seconds.
    static func apply(
        _ result: SpeakerAttributionResult, turns: [SpeakerTurn], tiles: CallTiles, offset: TimeInterval
    ) -> SpeakerAttributionResult {
        var heard: [String: [String: Double]] = [:]
        for turn in turns {
            heard[turn.clusterID, default: [:]].merge(
                tiles.seconds(from: turn.start + offset, to: turn.end + offset), uniquingKeysWith: +)
        }
        let home = heard.compactMapValues { marked -> (tile: String, seconds: Double)? in
            let total = marked.values.reduce(0, +)
            guard let best = marked.max(by: { $0.value < $1.value }),
                best.value >= voiceSeconds, best.value / total >= voiceShare
            else { return nil }
            return (best.key, best.value)
        }

        // A stranger's voice can resemble a saved one: whoever speaks most
        // from a personal account is its owner.
        var mistaken: Set<String> = []
        for (tile, voices) in Dictionary(
            grouping: result.speakers.filter { home[$0.clusterID] != nil }, by: { home[$0.clusterID]!.tile })
        {
            let loudest = voices.max { home[$0.clusterID]!.seconds < home[$1.clusterID]!.seconds }
            if let loudest, let match = loudest.match, match.distance > certain,
                TilePerson.outranks(tile, voiceprint: match.name)
            {
                mistaken.insert(loudest.clusterID)
            }
        }

        // The voice heard most from a tile carries its plain name.
        var labels: [String: String] = [:]
        var main: [String: AttributedSpeaker] = [:]
        let anonymous = result.speakers.filter { ($0.match == nil || mistaken.contains($0.clusterID)) && home[$0.clusterID] != nil }
        for (tile, voices) in Dictionary(grouping: anonymous, by: { home[$0.clusterID]!.tile }) {
            let ranked = voices.sorted {
                let a = home[$0.clusterID]!.seconds
                let b = home[$1.clusterID]!.seconds
                return a == b ? $0.clusterID < $1.clusterID : a > b
            }
            for (i, voice) in ranked.enumerated() {
                labels[voice.clusterID] = i == 0 ? tile : "\(tile) · \(i + 1)"
            }
            main[tile] = ranked[0]
        }

        let speakers = result.speakers.map {
            AttributedSpeaker(
                clusterID: $0.clusterID, speakerID: $0.speakerID, label: labels[$0.clusterID] ?? $0.label,
                match: mistaken.contains($0.clusterID) ? nil : $0.match, tile: home[$0.clusterID]?.tile)
        }
        let segments = result.segments.map { segment in
            let voiceTile = segment.clusterID.flatMap { home[$0]?.tile }
            if segment.match == nil || voiceTile != nil,
                segment.end - segment.start >= utteranceSeconds,
                let tile = tiles.clear(
                    from: segment.start + offset, to: segment.end + offset, share: utteranceShare),
                tile != voiceTile
            {
                return segment.relabelled(
                    tile, speakerID: main[tile]?.speakerID, clusterID: main[tile]?.clusterID, match: nil)
            }
            guard let id = segment.clusterID, let label = labels[id] else { return segment }
            return segment.relabelled(
                label, speakerID: segment.speakerID, clusterID: id,
                match: mistaken.contains(id) ? nil : segment.match)
        }
        return SpeakerAttributionResult(segments: segments, speakers: speakers)
    }
}

extension AttributedTranscriptSegment {
    fileprivate func relabelled(
        _ speaker: String, speakerID: String?, clusterID: String?, match: VoiceMatch?
    ) -> AttributedTranscriptSegment {
        AttributedTranscriptSegment(
            speaker: speaker, speakerID: speakerID, clusterID: clusterID, match: match,
            start: start, end: end, text: text)
    }
}
