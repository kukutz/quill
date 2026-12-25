import Foundation

/// What the user said about the live voices, kept in the session folder
/// so that the final transcript, made anew after the meeting, agrees:
/// who a voice is, or that it isn't who quill took it for. Voices are found
/// again by when they spoke.
struct HandNames: Codable, Equatable, Sendable {
    struct Voice: Codable, Equatable, Sendable {
        var id: Int
        /// The user named this voice or rejected its name.
        var by_hand: Bool
        /// Nil for a voice without a name, by hand: a rejected one.
        var name: String?
        /// [start, end] of its lines, in ms of the session.
        var spans: [[Int]]
    }

    static let fileName = "live-voices.json"

    var voices: [Voice]

    func write(to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: dir.appendingPathComponent(Self.fileName), options: .atomic)
    }

    static func read(from dir: URL) -> HandNames? {
        (try? Data(contentsOf: dir.appendingPathComponent(fileName)))
            .flatMap { try? JSONDecoder().decode(HandNames.self, from: $0) }
    }

    /// One answer for a participant of the final transcript.
    private enum Verdict: Hashable { case named(String), rejected, untouched }

    /// Relabel the participants who spoke, for the better part, while a voice
    /// the user has judged was speaking. Applying it again, after another
    /// correction, works from the participant numbers, so nothing is lost.
    func apply(to transcript: Transcript) -> Transcript {
        guard let diarization = transcript.diarization, voices.contains(where: \.by_hand) else { return transcript }
        var labels: [String: String] = [:]
        for speaker in diarization.speakers {
            var overlap: [Verdict: Int] = [:]
            for segment in transcript.segments where segment.speaker_id == speaker.id {
                for voice in voices {
                    let shared = voice.spans.reduce(0) { sum, span in
                        guard span.count == 2 else { return sum }
                        return sum + max(0, min(segment.end_ms, span[1]) - max(segment.start_ms, span[0]))
                    }
                    let verdict: Verdict = voice.by_hand ? voice.name.map(Verdict.named) ?? .rejected : .untouched
                    overlap[verdict, default: 0] += shared
                }
            }
            let total = overlap.values.reduce(0, +)
            guard let (verdict, shared) = overlap.max(by: { $0.value < $1.value }), shared * 2 > total else { continue }
            switch verdict {
            case .named(let name): labels[speaker.id] = name
            case .rejected: labels[speaker.id] = speaker.id
            case .untouched: break
            }
        }
        guard !labels.isEmpty else { return transcript }
        let old = Dictionary(diarization.speakers.map { ($0.id, $0.label) }, uniquingKeysWith: { a, _ in a })
        return Transcript(
            engine: transcript.engine, model: transcript.model, created_at: transcript.created_at,
            diarization: .init(
                model: diarization.model,
                speakers: diarization.speakers.map { speaker in
                    labels[speaker.id].map { .init(speaker, byHand: $0) } ?? speaker
                }),
            segments: transcript.segments.map { segment in
                // A line given to another call tile isn't this voice's.
                guard let id = segment.speaker_id, let label = labels[id], segment.speaker == old[id] else { return segment }
                return .init(
                    speaker: label, speaker_id: id, speaker_cluster: segment.speaker_cluster,
                    start_ms: segment.start_ms, end_ms: segment.end_ms, text: segment.text)
            })
    }
}
