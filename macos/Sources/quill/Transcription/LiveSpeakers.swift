import FluidAudio
import Foundation

/// A label for one live utterance on the "them" track.
struct LiveVoice: Equatable, Sendable {
    /// Cluster within this meeting; stable for the session.
    let id: Int
    let label: String
    /// Set when this utterance gave the cluster a name: earlier lines of the
    /// same voice should be relabelled.
    var named: Bool = false
    /// Voices found to be this one and folded into it: relabel their lines.
    var absorbed: [Int] = []

    /// Earlier lines need relabelling.
    var relabels: Bool { named || !absorbed.isEmpty }
}

/// Online voice clustering for the live window, one per meeting. Each
/// finished utterance's embedding joins the nearest voice within
/// `threshold` or, if long enough to be trusted, founds a new one. A voice is
/// named from the local voiceprint library when its centroid (after a few
/// utterances) or two of its utterances match a profile; otherwise it is
/// "speaker N" in order of appearance.
///
/// When the call app says which tile is speaking (Zoom), an utterance only
/// joins voices heard from that tile, voices of different tiles never merge,
/// and a voice without a voiceprint name takes its tile's name ("Room · 2"
/// for a second voice from the same room). On somebody's own account the
/// main voice takes the account's name even when a voiceprint resembles it.
///
/// Measured on recorded meetings against the offline diarization: 68–88% of
/// remote speech lands on its speaker's own voice, versus 24–54% for the
/// streaming diarizers (LS-EEND, Sortformer) at capture cadence.
struct VoiceClusters: Sendable {
    var threshold: Float = 0.5
    /// Within one call tile the same voice spreads wider (measured: 0.33–0.39
    /// mean distance to its centre), and a different person is rarer.
    var tileThreshold: Float = 0.65
    /// Short utterances can't found a voice; they join the nearest one if
    /// it's at least this close.
    var farthest: Float = 0.8
    var foundSeconds: Double = 3
    var centroidVotesAfter = 3

    private struct Voice: Sendable {
        var centroid: [Float]
        var count: Int
        var number: Int
        var name: String?
        var votes: [String: Int] = [:]
        var merged = false
        /// Named (or un-named) by hand: voiceprints don't override it.
        var manual = false
        /// Each utterance's embedding and length, for saving a voiceprint.
        var heard: [(embedding: [Float], seconds: Double)] = []
        /// Seconds heard from each call tile.
        var tiles: [String: Double] = [:]
        /// The label last handed out, to notice when it changes.
        var shown: String?

        /// The tile this voice speaks from, once that's clear.
        var tile: String? {
            let total = tiles.values.reduce(0, +)
            guard let (tile, seconds) = tiles.max(by: { $0.value < $1.value }),
                seconds >= 4, seconds / total >= 0.6
            else { return nil }
            return tile
        }
    }

    /// Utterances farther than this from their voice's centre are left out
    /// of a saved voiceprint: they may be someone else.
    var exemplarDistance: Float = 0.4

    private var voices: [Voice] = []
    private var numbered = 0

    var count: Int { voices.filter { !$0.merged }.count }

    /// The user said who this voice is (nil or blank: back to the number).
    /// Returns the voice to relabel, or nil for an unknown or merged id.
    mutating func name(_ id: Int, as rawName: String?) -> LiveVoice? {
        guard voices.indices.contains(id), !voices[id].merged else { return nil }
        let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines)
        voices[id].name = name?.isEmpty == false ? name : nil
        voices[id].manual = true
        let label = label(id)
        voices[id].shown = label
        return LiveVoice(id: id, label: label, named: true)
    }

    /// What the user said about each voice still standing: by hand or not, and
    /// the name if there is one.
    var judged: [(id: Int, byHand: Bool, name: String?)] {
        voices.indices.filter { !voices[$0].merged }.map { ($0, voices[$0].manual, voices[$0].name) }
    }

    /// Hand-given or voiceprint name, else the tile's name, else a number.
    private func label(_ id: Int) -> String {
        if let name = voices[id].name { return name }
        if !voices[id].manual, let tile = voices[id].tile {
            let sameTile = voices.indices.filter {
                !voices[$0].merged && voices[$0].name == nil && voices[$0].tile == tile
            }
            let rank = (sameTile.firstIndex(of: id) ?? 0) + 1
            return rank == 1 ? tile : "\(tile) · \(rank)"
        }
        return LiveSpeakers.numbered(voices[id].number)
    }

    /// One person speaks from one tile: a voiceprint name already worn by a
    /// voice of another tile isn't given to this one.
    private func free(_ name: String, for id: Int) -> Bool {
        guard let tile = voices[id].tile else { return true }
        return !voices.indices.contains {
            $0 != id && !voices[$0].merged && voices[$0].name == name
                && voices[$0].tile != nil && voices[$0].tile != tile
        }
    }

    /// The main voice of somebody's own account is that person, whatever
    /// voiceprint it resembles.
    private func belongsToAccount(_ id: Int, notNamed name: String) -> Bool {
        guard !voices[id].manual, let tile = voices[id].tile, TilePerson.outranks(tile, voiceprint: name)
        else { return false }
        let own = voices[id].tiles[tile] ?? 0
        return !voices.indices.contains {
            $0 != id && !voices[$0].merged && voices[$0].tile == tile && (voices[$0].tiles[tile] ?? 0) > own
        }
    }

    /// Voices that may hold speech from `tile`: its own and those not yet tied to one.
    private func fits(_ i: Int, _ tile: String?) -> Bool {
        guard let tile, let own = voices[i].tile else { return true }
        return own == tile
    }

    /// The voice's clean speech for a voiceprint: the length-weighted mean of
    /// its utterances nearest the centre (the closest 70%, none farther than
    /// `exemplarDistance`), and how many seconds that covers.
    func exemplar(_ id: Int) -> (embedding: [Float], seconds: Double)? {
        guard voices.indices.contains(id), !voices[id].merged else { return nil }
        let centre = voices[id].centroid
        let ranked = voices[id].heard
            .map { ($0, VoiceMatcher.cosineDistance($0.embedding, centre)) }
            .sorted { $0.1 < $1.1 }
        let keep = Int((Double(ranked.count) * 0.7).rounded(.up))
        let clean = ranked.prefix(keep).filter { $0.1 <= exemplarDistance }.map(\.0)
        let seconds = clean.reduce(0) { $0 + $1.seconds }
        guard seconds > 0 else { return ([], 0) }
        var sum = [Float](repeating: 0, count: centre.count)
        for item in clean {
            for k in sum.indices { sum[k] += item.embedding[k] * Float(item.seconds) }
        }
        return (VoiceMatcher.normalize(sum), seconds)
    }

    /// Assign an utterance. `match` looks an embedding up in the voiceprint
    /// library (nil when unknown or ambiguous).
    mutating func assign(
        _ embedding: [Float], seconds: Double, tile: String? = nil, match: ([Float]) -> String?
    ) -> LiveVoice? {
        let e = VoiceMatcher.normalize(embedding)
        guard e.count == 256, e.allSatisfy(\.isFinite) else { return nil }
        let nearest = voices.indices.filter { !voices[$0].merged && fits($0, tile) }
            .map { ($0, VoiceMatcher.cosineDistance(e, voices[$0].centroid)) }
            .min { $0.1 < $1.1 }
        let index: Int
        if let (i, d) = nearest, d <= (tile != nil && voices[i].tile == tile ? tileThreshold : threshold) {
            let n = Float(voices[i].count)
            voices[i].centroid = VoiceMatcher.normalize(zip(voices[i].centroid, e).map { ($0 * n + $1) / (n + 1) })
            voices[i].count += 1
            index = i
        } else if seconds >= foundSeconds
            // A tile nobody speaks from yet is a new person even when brief.
            || (tile != nil && seconds >= 1 && !voices.contains { !$0.merged && $0.tile == tile })
        {
            numbered += 1
            voices.append(Voice(centroid: e, count: 1, number: numbered))
            index = voices.count - 1
        } else if let (i, d) = nearest, d <= farthest {
            index = i
        } else {
            return nil
        }
        voices[index].heard.append((e, seconds))
        if let tile { voices[index].tiles[tile, default: 0] += seconds }

        // A voiceprint may have named the voice before its tile was clear.
        if let name = voices[index].name, belongsToAccount(index, notNamed: name) { voices[index].name = nil }

        // Two voices that drifted together are one person.
        var absorbed: [Int] = []
        for j in voices.indices where j != index && !voices[j].merged
            && VoiceMatcher.cosineDistance(voices[index].centroid, voices[j].centroid)
                <= (voices[index].tile != nil && voices[index].tile == voices[j].tile ? tileThreshold : threshold)
            && (voices[index].name == nil || voices[j].name == nil || voices[index].name == voices[j].name)
            && (voices[index].tile == nil || voices[j].tile == nil || voices[index].tile == voices[j].tile)
        {
            let a = Float(voices[index].count)
            let b = Float(voices[j].count)
            voices[index].centroid = VoiceMatcher.normalize(
                zip(voices[index].centroid, voices[j].centroid).map { ($0 * a + $1 * b) / (a + b) })
            voices[index].count += voices[j].count
            voices[index].number = min(voices[index].number, voices[j].number)
            voices[index].name = voices[index].name ?? voices[j].name
            voices[index].manual = voices[index].manual || voices[j].manual
            voices[index].votes.merge(voices[j].votes, uniquingKeysWith: +)
            voices[index].heard += voices[j].heard
            voices[index].tiles.merge(voices[j].tiles, uniquingKeysWith: +)
            voices[j].merged = true
            absorbed.append(j)
        }

        var named = false
        if voices[index].name == nil, !voices[index].manual {
            if let name = match(e) { voices[index].votes[name, default: 0] += 1 }
            let votes = voices[index].votes
            if let centroidName = voices[index].count >= centroidVotesAfter ? match(voices[index].centroid) : nil,
                free(centroidName, for: index), !belongsToAccount(index, notNamed: centroidName)
            {
                voices[index].name = centroidName
            } else if votes.count == 1, let (name, n) = votes.first, n >= 2, free(name, for: index),
                !belongsToAccount(index, notNamed: name)
            {
                voices[index].name = name
            }
            named = voices[index].name != nil
        }
        let label = label(index)
        if let shown = voices[index].shown, shown != label { named = true }
        voices[index].shown = label
        return LiveVoice(id: index, label: label, named: named, absorbed: absorbed)
    }
}

/// A stretch of one utterance spoken by one voice.
struct VoiceRun: Equatable, Sendable {
    let start: Double
    let end: Double
    let voice: LiveVoice
}

/// Speaker-change detection inside one utterance: 2 s windows every 1 s;
/// a change is two windows in a row farther than `threshold` from the
/// current run's mean voice.
enum VoiceRuns {
    static let window = 2.0
    static let hop = 1.0
    static let threshold: Float = 0.6
    /// Runs shorter than this merge into a neighbour.
    static let minRun = 2.0

    static func windows(seconds: Double) -> [Range<Double>] {
        stride(from: 0, through: seconds - window, by: hop).map { $0..<min(seconds, $0 + window) }
    }

    static func split(windows: [Range<Double>], embeddings: [[Float]], seconds: Double) -> [Range<Double>] {
        guard windows.count == embeddings.count, var centroid = embeddings.first else { return [0..<seconds] }
        var count: Float = 1
        var cuts: [Double] = []
        var i = 1
        while i < embeddings.count {
            let far = VoiceMatcher.cosineDistance(embeddings[i], centroid) > threshold
            if far, i + 1 < embeddings.count,
                VoiceMatcher.cosineDistance(embeddings[i + 1], centroid) > threshold
            {
                // Window i is the first to hear the new voice; it starts within window i's span.
                cuts.append(windows[i].lowerBound + hop / 2 + window / 4)
                centroid = VoiceMatcher.normalize(zip(embeddings[i], embeddings[i + 1]).map { ($0 + $1) / 2 })
                count = 2
                i += 2
                continue
            }
            if !far {
                centroid = VoiceMatcher.normalize(zip(centroid, embeddings[i]).map { ($0 * count + $1) / (count + 1) })
                count += 1
            }
            i += 1
        }
        var bounds = [0.0] + cuts + [seconds]
        // Merge runs that are too short into the previous one (or the next, for the first).
        var j = 1
        while j < bounds.count, bounds.count > 2 {
            if bounds[j] - bounds[j - 1] < minRun {
                bounds.remove(at: j == bounds.count - 1 ? j - 1 : j)
            } else {
                j += 1
            }
        }
        return zip(bounds, bounds.dropFirst()).map { $0..<$1 }
    }
}

/// The voice embedding model, loaded once per process and kept: loading it
/// again for every call can queue behind a Neural Engine compile for minutes.
/// Calls are serialized here, so meetings that overlap at a stop share it.
actor LiveVoiceModel {
    static let shared = LiveVoiceModel()

    /// FluidAudio's manager isn't Sendable; this actor is its sole owner.
    private struct Manager: @unchecked Sendable {
        let value: OfflineDiarizerManager
    }

    private var loading: Task<Manager, Error>?

    func prepare() async throws {
        if loading == nil {
            loading = Task {
                var config = OfflineDiarizerConfig()
                config.clustering.maxSpeakers = Config.diarizationMaxSpeakers()
                let manager = OfflineDiarizerManager(config: config)
                try await manager.prepareModels()
                return Manager(value: manager)
            }
        }
        do {
            _ = try await loading!.value
        } catch {
            loading = nil
            throw error
        }
    }

    func embed(_ samples: [Float], spans: [Range<Double>]) async throws -> [[Float]] {
        guard let loading else { throw CancellationError() }
        let manager = try await loading.value
        return try await manager.value.embedSpans(
            audioSource: ArrayAudioSampleSource(samples: samples), spans: spans)
    }
}

/// The meeting's voice clusters; embeddings come from `LiveVoiceModel`.
actor LiveSpeakers {
    private var ready = false
    private var library = VoiceLibrary()
    private var clusters: VoiceClusters

    init(clusters: VoiceClusters = VoiceClusters()) {
        self.clusters = clusters
    }
    private(set) var durations: [Double] = []

    /// Shortest audio worth embedding.
    static let minSeconds = 1.0

    func prepare() async throws {
        if Config.speakerIdentificationEnabled() {
            library = (try? VoiceProfileStore().load()) ?? VoiceLibrary()
        }
        try await LiveVoiceModel.shared.prepare()
        ready = true
    }

    /// Label 16 kHz audio of one utterance. A long utterance is scanned in
    /// short windows first; where the voice changes without a pause it comes
    /// back as several runs (times in seconds from the first sample). Empty
    /// when too short or unclear.
    /// `tile` says which call tile spoke a span (seconds from the first sample).
    func identify(
        _ samples: [Float], tile: @Sendable (Range<Double>) -> String? = { _ in nil }
    ) async -> [VoiceRun] {
        let seconds = Double(samples.count) / 16_000
        guard seconds >= Self.minSeconds, ready else { return [] }
        let started = Date()
        defer { durations.append(Date().timeIntervalSince(started)) }
        let model = LiveVoiceModel.shared
        var spans: [Range<Double>] = [0..<seconds]
        if seconds >= 2 * VoiceRuns.window {
            let windows = VoiceRuns.windows(seconds: seconds)
            if let embeddings = try? await model.embed(samples, spans: windows) {
                spans = VoiceRuns.split(
                    windows: windows, embeddings: embeddings.map(VoiceMatcher.normalize), seconds: seconds)
            }
        }
        guard let embeddings = try? await model.embed(samples, spans: spans) else { return [] }
        let library = library
        let threshold = Config.voiceMatchThreshold()
        let margin = Config.voiceMatchMargin()
        var runs: [VoiceRun] = []
        for (span, embedding) in zip(spans, embeddings) {
            let voice = clusters.assign(embedding, seconds: span.upperBound - span.lowerBound, tile: tile(span)) {
                VoiceMatcher.match(embedding: $0, in: library, threshold: threshold, margin: margin)?.name
            }
            guard let voice else { continue }
            if let last = runs.last, last.voice.id == voice.id {
                runs[runs.count - 1] = VoiceRun(
                    start: last.start, end: span.upperBound,
                    voice: LiveVoice(
                        id: voice.id, label: voice.label, named: last.voice.named || voice.named,
                        absorbed: last.voice.absorbed + voice.absorbed))
            } else {
                runs.append(VoiceRun(start: span.lowerBound, end: span.upperBound, voice: voice))
            }
        }
        return runs
    }

    func name(_ id: Int, as name: String?) -> LiveVoice? {
        clusters.name(id, as: name)
    }

    var judged: [(id: Int, byHand: Bool, name: String?)] { clusters.judged }

    enum Remembered: Equatable, Sendable {
        case saved(seconds: Double)
        case tooLittle(seconds: Double)
        case failed(String)
    }

    /// "speaker N", for a voice nobody has named.
    static func numbered(_ number: Int) -> String { "\(numberedPrefix)\(number)" }
    static var numberedPrefix: String { tr("speaker ", "собеседник ") }

    /// Clean speech needed before a voice may be saved for future meetings.
    static let rememberSeconds = 20.0

    /// Save the voice under `name` in the voiceprint library (added to an
    /// existing profile of that name), so later meetings and the offline
    /// transcript recognise it.
    func remember(_ id: Int, as name: String, store: VoiceProfileStore = VoiceProfileStore()) -> Remembered {
        guard let exemplar = clusters.exemplar(id) else { return .failed("voice not found") }
        guard exemplar.seconds >= Self.rememberSeconds else { return .tooLittle(seconds: exemplar.seconds) }
        do {
            try store.add(name: name, embeddings: [exemplar.embedding])
            library = (try? store.load()) ?? library
            return .saved(seconds: exemplar.seconds)
        } catch {
            return .failed("\(error)")
        }
    }

    /// Stop embedding for this meeting; the shared model stays loaded.
    func release() {
        ready = false
    }
}
