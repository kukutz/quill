import ArgumentParser
import FluidAudio
import Foundation

/// Developer check for live speaker separation: stream a session's system
/// track through a streaming diarizer at capture cadence and compare its
/// speaker slots with the offline transcript's speakers.
struct LiveDiarizeTest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "live-diarize-test",
        abstract: "Stream a session's system track through the live diarizer and compare with transcript.json.",
        shouldDisplay: false
    )

    @Argument(help: "Session directory with system.caf and transcript.json.")
    var session: String

    @Option(help: "LS-EEND variant: ami, callhome, dihard2, dihard3.")
    var variant: String = "dihard3"

    @Option(help: "Step in ms: 100…500.")
    var stepMs: Int = 100

    @Option(help: "Only stream the first N seconds.")
    var seconds: Int = 600

    @Option(help: "Minimum offline segment length (s) for the utterance check.")
    var minSegment: Double = 1.5

    @Option(help: "Shortest utterance (s) that may found a new voice cluster.")
    var spawnMin: Double = 0

    @Flag(help: "Per-utterance voice embeddings + online clustering instead of a streaming diarizer.")
    var embed = false

    @Option(help: "With --embed: replace a voiceprint with a reference speaker's clean speech, as SPEAKER=NAME.")
    var saveVoice: String?

    mutating func run() async throws {
        let dir = URL(fileURLWithPath: (session as NSString).expandingTildeInPath)
        if embed { return try await runEmbed(dir: dir) }
        let all = try LiveTranscriber.samples(of: dir.appendingPathComponent("system.caf"))
        let samples = Array(all.prefix(seconds * 16_000))
        let t0 = Date()
        let feed: (ArraySlice<Float>) throws -> Void
        let finish: () throws -> Void
        let timeline: DiarizerTimeline
        let frameS: Double
        let label: String
        if variant.hasPrefix("sortformer") {
            let configs: [String: SortformerConfig] = [
                "sortformer": .default, "sortformer-fast2": .fastV2, "sortformer-fast21": .fastV2_1,
                "sortformer-balanced2": .balancedV2, "sortformer-balanced21": .balancedV2_1,
                "sortformer-high2": .highContextV2, "sortformer-high21": .highContextV2_1,
                "sortformer-efficient21": .efficientV2_1,
            ]
            guard let config = configs[variant] else { throw ValidationError("unknown variant \(variant)") }
            let models = try await SortformerModels.loadFromHuggingFace(config: config)
            let diarizer = SortformerDiarizer(config: config)
            diarizer.initialize(models: models)
            feed = { try diarizer.addAudio($0, sourceSampleRate: 16_000); _ = try diarizer.process() }
            finish = { _ = try diarizer.finalizeSession() }
            timeline = diarizer.timeline
            frameS = Double(config.frameDurationSeconds)
            label = variant
        } else {
            let names: [String: LSEENDVariant] = ["ami": .ami, "callhome": .callhome, "dihard2": .dihard2, "dihard3": .dihard3]
            guard let chosen = names[variant] else { throw ValidationError("unknown variant \(variant)") }
            guard let step = LSEENDStepSize(rawValue: max(1, min(5, stepMs / 100))) else { throw ValidationError("bad step") }
            let diarizer = try await LSEENDDiarizer(variant: chosen, stepSize: step)
            feed = { try diarizer.addAudio($0, sourceSampleRate: 16_000); _ = try diarizer.process() }
            finish = { try diarizer.finalizeSession() }
            timeline = diarizer.timeline
            frameS = 1 / (diarizer.modelFrameHz ?? 10)
            label = "\(chosen.name) step \(step.rawValue * 100)ms"
        }
        let loadS = Date().timeIntervalSince(t0)

        let block = 1_600
        var offset = 0
        var calls = 0
        var worst = 0.0
        let started = Date()
        while offset < samples.count {
            let slice = samples[offset..<min(offset + block, samples.count)]
            let c0 = Date()
            try feed(slice)
            worst = max(worst, Date().timeIntervalSince(c0))
            calls += 1
            offset += block
        }
        try finish()
        let runS = Date().timeIntervalSince(started)
        let audioS = Double(samples.count) / 16_000
        print(
            String(
                format: "%@ · load %.1fs · %.0fs audio in %.1fs (RTF %.3f) · %d calls, worst %.0fms · %d frames",
                label, loadS, audioS, runS, runS / audioS, calls, worst * 1000,
                timeline.numFrames))
        for (slot, speaker) in timeline.speakers.sorted(by: { $0.key < $1.key }) where speaker.hasSegments {
            print(String(format: "  slot %d: %.0fs in %d segments", slot, speaker.speechDuration, speaker.segmentCount))
        }

        // Frame → dominant active slot.
        let slots = timeline.speakerCapacity
        let frames = timeline.numFrames
        var live = [Int](repeating: -1, count: frames)
        for f in 0..<frames {
            var best = -1
            var bestP: Float = 0.5
            for s in 0..<slots {
                let p = timeline.probability(speaker: s, frame: f)
                if p > bestP { bestP = p; best = s }
            }
            live[f] = best
        }

        let data = try Data(contentsOf: dir.appendingPathComponent("transcript.json"))
        let reference = try JSONDecoder().decode(Transcript.self, from: data).segments
            .filter { $0.speaker != "me" && $0.start_ms < seconds * 1000 }

        // Contingency matrix: offline speaker × live slot, in frames.
        var matrix: [String: [Int: Int]] = [:]
        var covered = 0
        var total = 0
        for seg in reference {
            let a = Int(Double(seg.start_ms) / 1000 / frameS)
            let b = min(frames, Int(Double(seg.end_ms) / 1000 / frameS))
            guard a < b else { continue }
            for f in a..<b {
                total += 1
                if live[f] >= 0 { covered += 1; matrix[seg.speaker, default: [:]][live[f], default: 0] += 1 }
            }
        }
        print(String(format: "offline 'them' speech covered by a live slot: %.0f%%", 100 * Double(covered) / Double(max(1, total))))
        var slotTotals: [Int: Int] = [:]
        for row in matrix.values { for (s, n) in row { slotTotals[s, default: 0] += n } }
        print("offline speaker → live slots (seconds):")
        for (spk, row) in matrix.sorted(by: { $0.value.values.reduce(0, +) > $1.value.values.reduce(0, +) }) {
            let cells = row.sorted { $0.value > $1.value }.prefix(4)
                .map { String(format: "%d:%.0f", $0.key, Double($0.value) * frameS) }.joined(separator: " ")
            print("  \(spk): \(cells)")
        }
        // Purity of each slot: share of its frames from its majority speaker.
        var pure = 0
        for s in slotTotals.keys {
            pure += matrix.values.map { $0[s] ?? 0 }.max() ?? 0
        }
        print(String(format: "slot purity: %.0f%%", 100 * Double(pure) / Double(max(1, covered))))

        // One-to-one mapping (greedy by overlap): how much speech lands on its speaker's own slot.
        var cells: [(String, Int, Int)] = []
        for (spk, row) in matrix { for (slot, n) in row { cells.append((spk, slot, n)) } }
        var main: [String: Int] = [:]
        var usedSlots = Set<Int>()
        var mapped = 0
        for (spk, slot, n) in cells.sorted(by: { $0.2 > $1.2 }) where main[spk] == nil && !usedSlots.contains(slot) {
            main[spk] = slot
            usedSlots.insert(slot)
            mapped += n
        }
        print(String(format: "speech on its speaker's own slot (1:1 mapping): %.0f%%", 100 * Double(mapped) / Double(max(1, covered))))
        var ok = 0
        var n = 0
        for seg in reference where Double(seg.end_ms - seg.start_ms) / 1000 >= minSegment {
            let a = Int(Double(seg.start_ms) / 1000 / frameS)
            let b = min(frames, Int(Double(seg.end_ms) / 1000 / frameS))
            guard a < b else { continue }
            var counts: [Int: Int] = [:]
            for f in a..<b where live[f] >= 0 { counts[live[f], default: 0] += 1 }
            guard let dom = counts.max(by: { $0.value < $1.value })?.key else { continue }
            n += 1
            if dom == main[seg.speaker] { ok += 1 }
        }
        print(String(format: "segments ≥%.1fs labelled with their speaker's slot (1:1): %d/%d (%.0f%%)", minSegment, ok, n, 100 * Double(ok) / Double(max(1, n))))
    }

    private struct Segment: Decodable { let start_ms: Int; let end_ms: Int; let speaker: String }
    private struct Transcript: Decodable { let segments: [Segment] }

    /// Embed each offline "them" segment (a stand-in for a live utterance) and
    /// cluster online, the way the live window would, then compare with the
    /// offline labels.
    private func runEmbed(dir: URL) async throws {
        let all = try LiveTranscriber.samples(of: dir.appendingPathComponent("system.caf"))
        let samples = Array(all.prefix(seconds * 16_000))
        let data = try Data(contentsOf: dir.appendingPathComponent("transcript.json"))
        let reference = try JSONDecoder().decode(Transcript.self, from: data).segments
            .filter {
                $0.speaker != "me" && $0.end_ms <= seconds * 1000
                    && Double($0.end_ms - $0.start_ms) / 1000 >= minSegment
            }
        var config = OfflineDiarizerConfig()
        config.clustering.maxSpeakers = 12
        let manager = OfflineDiarizerManager(config: config)
        let t0 = Date()
        try await manager.prepareModels()
        let loadS = Date().timeIntervalSince(t0)
        let source = ArrayAudioSampleSource(samples: samples)
        var embeddings: [[Float]] = []
        var times: [Double] = []
        for seg in reference {
            let c0 = Date()
            let span = (Double(seg.start_ms) / 1000)..<(Double(seg.end_ms) / 1000)
            let e = try await manager.embedSpans(audioSource: source, spans: [span])
            times.append(Date().timeIntervalSince(c0))
            embeddings.append(VoiceMatcher.normalize(e[0]))
        }
        times.sort()
        print(
            String(
                format: "embeddings: load %.1fs · %d utterances · median %.0fms · p95 %.0fms",
                loadS, times.count, 1000 * times[times.count / 2], 1000 * times[min(times.count - 1, times.count * 95 / 100)]))

        let library = (try? VoiceProfileStore().load()) ?? VoiceLibrary()
        let named = Set(library.profiles.map(\.name))

        // How far apart the reference speakers are for the model, and whose
        // voiceprint each one resembles.
        var bySpeaker: [String: [[Float]]] = [:]
        for (seg, e) in zip(reference, embeddings) { bySpeaker[seg.speaker, default: []].append(e) }
        let speakers = bySpeaker.keys.sorted()
        let centroid = Dictionary(uniqueKeysWithValues: bySpeaker.map { key, list in
            (key, VoiceMatcher.normalize(list.dropFirst().reduce(list[0]) { zip($0, $1).map { $0 + $1 } }))
        })
        print("speaker centroids (cosine distance; spread = mean distance of its utterances to its centroid):")
        for a in speakers {
            let spread = bySpeaker[a]!.map { VoiceMatcher.cosineDistance($0, centroid[a]!) }.reduce(0, +) / Float(bySpeaker[a]!.count)
            let others = speakers.filter { $0 != a }.map { String(format: "%@ %.2f", $0, VoiceMatcher.cosineDistance(centroid[a]!, centroid[$0]!)) }
            let m = VoiceMatcher.match(
                embedding: centroid[a]!, in: library, threshold: Config.voiceMatchThreshold(), margin: Config.voiceMatchMargin())
            print(String(format: "  %@: %d utt, spread %.2f · ", a, bySpeaker[a]!.count, spread) + others.joined(separator: " · ")
                + " · voiceprint " + (m?.name ?? "none"))
        }
        var hits = 0
        var right = 0
        var refNamed = 0
        var falseNames = 0
        for (seg, e) in zip(reference, embeddings) {
            let m = VoiceMatcher.match(
                embedding: e, in: library, threshold: Config.voiceMatchThreshold(), margin: Config.voiceMatchMargin())
            let refIsName = named.contains(seg.speaker) || library.profiles.contains { $0.id == seg.speaker }
            if refIsName { refNamed += 1 }
            if let m {
                hits += 1
                if m.name == seg.speaker || m.profileID == seg.speaker { right += 1 } else { falseNames += 1 }
            }
        }
        print("voiceprints: \(library.profiles.count) profiles · utterances matched \(hits)/\(reference.count) · agree with offline name \(right) · differ \(falseNames) · offline-named utterances \(refNamed)")

        if let saveVoice, let eq = saveVoice.firstIndex(of: "=") {
            let speaker = String(saveVoice[..<eq])
            let name = String(saveVoice[saveVoice.index(after: eq)...])
            var clusters = VoiceClusters()
            var id: Int?
            for (seg, e) in zip(reference, embeddings) where seg.speaker == speaker {
                let d = Double(seg.end_ms - seg.start_ms) / 1000
                // One voice: every utterance joins it.
                clusters.farthest = 2
                clusters.threshold = 2
                id = clusters.assign(e, seconds: d) { _ in nil }?.id ?? id
            }
            guard let id, let exemplar = clusters.exemplar(id), exemplar.seconds > 0 else {
                print("no clean speech for \(speaker)")
                return
            }
            let store = VoiceProfileStore()
            _ = try store.remove(name)
            _ = try store.add(name: name, embeddings: [exemplar.embedding])
            print(String(format: "saved %@ from %@: %.0fs of clean speech", name, speaker, exemplar.seconds))
            return
        }

        // The live window's own clustering, without and with call-tile hints
        // (the reference speaker standing in for the tile).
        for hinted in [false, true] {
            var clusters = VoiceClusters()
            var rows: [String: [String: Double]] = [:]
            var labels: [Int: String] = [:]
            var heard: [(speaker: String, id: Int?, seconds: Double)] = []
            for (seg, e) in zip(reference, embeddings) {
                let d = Double(seg.end_ms - seg.start_ms) / 1000
                let v = clusters.assign(e, seconds: d, tile: hinted ? seg.speaker : nil) {
                    VoiceMatcher.match(
                        embedding: $0, in: library, threshold: Config.voiceMatchThreshold(), margin: Config.voiceMatchMargin())?.name
                }
                if let v {
                    labels[v.id] = v.label
                    for a in v.absorbed { labels[a] = v.label }
                }
                heard.append((seg.speaker, v?.id, d))
                rows[seg.speaker, default: [:]][v.map { "#\($0.id)" } ?? "none", default: 0] += d
            }
            // Final label of each utterance's voice, as the window shows after relabelling.
            var byLabel: [String: [String: Double]] = [:]
            for h in heard { byLabel[h.speaker, default: [:]][h.id.flatMap { labels[$0] } ?? "—", default: 0] += h.seconds }
            print("VoiceClusters\(hinted ? " with tile hints" : ""): \(clusters.count) voices · final labels:")
            for (spk, row) in byLabel.sorted(by: { $0.key < $1.key }) {
                print("  \(spk) → " + row.sorted { $0.value > $1.value }.prefix(5).map { String(format: "%@ %.0fs", $0.key, $0.value) }.joined(separator: " · "))
            }
            for (spk, row) in rows.sorted(by: { $0.key < $1.key }) {
                print("  \(spk): " + row.sorted { $0.value > $1.value }.map { String(format: "%@ %.0fs", $0.key, $0.value) }.joined(separator: " · "))
            }
        }

        for tau in [0.5, 0.55, 0.6, 0.65, 0.7] as [Float] {
            var centroids: [[Float]] = []
            var counts: [Int] = []
            var assigned: [Int] = []
            for (seg, e) in zip(reference, embeddings) {
                let segS = Double(seg.end_ms - seg.start_ms) / 1000
                let scored = centroids.enumerated().map { ($0.offset, VoiceMatcher.cosineDistance(e, $0.element)) }
                if let best = scored.min(by: { $0.1 < $1.1 }), best.1 <= tau {
                    let i = best.0
                    let n = Float(counts[i])
                    centroids[i] = VoiceMatcher.normalize(zip(centroids[i], e).map { ($0 * n + $1) / (n + 1) })
                    counts[i] += 1
                    assigned.append(i)
                } else if segS < spawnMin, let best = scored.min(by: { $0.1 < $1.1 }) {
                    assigned.append(best.0)  // too short to found a new voice: nearest one
                } else {
                    centroids.append(e)
                    counts.append(1)
                    assigned.append(centroids.count - 1)
                }
            }
            // 1:1 greedy mapping, weighted by utterance seconds.
            var matrix: [String: [Int: Double]] = [:]
            var total = 0.0
            for (seg, c) in zip(reference, assigned) {
                let d = Double(seg.end_ms - seg.start_ms) / 1000
                matrix[seg.speaker, default: [:]][c, default: 0] += d
                total += d
            }
            var cells: [(String, Int, Double)] = []
            for (spk, row) in matrix { for (c, d) in row { cells.append((spk, c, d)) } }
            var used = Set<Int>()
            var done = Set<String>()
            var mapped = 0.0
            for (spk, c, d) in cells.sorted(by: { $0.2 > $1.2 }) where !done.contains(spk) && !used.contains(c) {
                done.insert(spk); used.insert(c); mapped += d
            }
            // Name clusters by matching their centroid once they have ≥3 utterances.
            var clusterName: [Int: String] = [:]
            for (i, c) in centroids.enumerated() where counts[i] >= 3 {
                if let m = VoiceMatcher.match(
                    embedding: c, in: library, threshold: Config.voiceMatchThreshold(), margin: Config.voiceMatchMargin())
                { clusterName[i] = m.name }
            }
            var namedS = 0.0
            var namedRight = 0.0
            for (seg, c) in zip(reference, assigned) {
                guard let name = clusterName[c] else { continue }
                let d = Double(seg.end_ms - seg.start_ms) / 1000
                namedS += d
                if name == seg.speaker || library.profiles.contains(where: { $0.id == seg.speaker && $0.name == name }) { namedRight += d }
            }
            print(String(format: "    cluster names: %d clusters named · %.0fs of %.0fs speech named · %.0fs agree with offline", clusterName.count, namedS, total, namedRight))
            print(
                String(
                    format: "online clustering τ=%.2f: %d clusters for %d offline speakers · speech on own cluster (1:1) %.0f%%",
                    tau, centroids.count, matrix.count, 100 * mapped / max(total, 1)))
        }
    }
}
