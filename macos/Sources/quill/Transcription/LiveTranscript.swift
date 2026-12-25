import Foundation

/// One line of the live transcript. Times are seconds since the track started.
struct LiveUtterance: Equatable, Sendable {
    var speaker: String
    var start: Double
    var end: Double
    var text: String
    var isFinal: Bool
    /// Replaced by the Whisper re-pass (or final with no re-pass pending).
    var refined: Bool = false
    /// Remote voice within this meeting ("them" track only).
    var voiceID: Int? = nil
    /// Its label: a voiceprint name or "speaker N".
    var voice: String? = nil
    /// Stable handle for a closed utterance (indices shift when one splits).
    var id: Int = 0

    /// Speaker as written to live.md and the assistant: `me`, `them` or
    /// `them (label)`.
    var who: String { voice.map { "\(speaker) (\($0))" } ?? speaker }
}

/// Turns the streaming model's cumulative text into utterances. The model
/// reports, per track, the whole text since its last reset; an utterance
/// ends after `pause` seconds of audio without new words (or at `maxLength`),
/// and the caller then flushes and resets that track's model.
struct LiveTranscript: Sendable {
    var pause: Double = 1.5
    var maxLength: Double = 45

    private(set) var finals: [LiveUtterance] = []
    private var open: [String: LiveUtterance] = [:]
    private var lastText: [String: String] = [:]
    private var lastGrowth: [String: Double] = [:]
    private var nextID = 1

    /// Record the cumulative text a track reported after audio up to `at`.
    mutating func update(speaker: String, text: String, at: Double) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != lastText[speaker] ?? "" else { return }
        lastText[speaker] = trimmed
        guard !trimmed.isEmpty else { return }
        lastGrowth[speaker] = at
        if var utterance = open[speaker] {
            utterance.text = trimmed
            utterance.end = at
            open[speaker] = utterance
        } else {
            open[speaker] = LiveUtterance(
                speaker: speaker, start: max(0, at - 1.5), end: at, text: trimmed, isFinal: false)
        }
    }

    /// True when the track's open utterance should be closed now.
    func shouldClose(speaker: String, at: Double) -> Bool {
        guard let utterance = open[speaker], let growth = lastGrowth[speaker] else { return false }
        return at - growth >= pause || at - utterance.start >= maxLength
    }

    /// Close the track's utterance with the model's flushed final text.
    /// Returns the closed utterance, if it had any words.
    @discardableResult
    mutating func close(speaker: String, finalText: String, at: Double) -> LiveUtterance? {
        defer {
            open[speaker] = nil
            lastText[speaker] = nil
            lastGrowth[speaker] = nil
        }
        let text = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var utterance = open[speaker] ?? (text.isEmpty ? nil : LiveUtterance(
            speaker: speaker, start: max(0, at - 1.5), end: at, text: text, isFinal: false))
        else { return nil }
        if !text.isEmpty { utterance.text = text }
        guard !utterance.text.isEmpty else { return nil }
        utterance.isFinal = true
        utterance.id = nextID
        nextID += 1
        finals.append(utterance)
        return utterance
    }

    func final(id: Int) -> LiveUtterance? {
        finals.first { $0.id == id }
    }

    /// Swap a closed utterance's draft for the re-pass text.
    mutating func refine(id: Int, text: String?) {
        guard let i = finals.firstIndex(where: { $0.id == id }) else { return }
        if let text { finals[i].text = text }
        finals[i].refined = true
    }

    /// Attach a voice to a closed utterance; when the voice just got a name,
    /// relabel its earlier lines too.
    mutating func setVoice(id: Int, _ voice: LiveVoice?) {
        guard let i = finals.firstIndex(where: { $0.id == id }), let voice else { return }
        finals[i].voiceID = voice.id
        finals[i].voice = voice.label
        if voice.relabels { rename(voice) }
    }

    /// Replace a closed utterance by consecutive parts spoken by different
    /// voices. Returns the new lines (the first keeps the original id).
    @discardableResult
    mutating func split(
        id: Int, into parts: [(start: Double, end: Double, text: String, voice: LiveVoice)]
    ) -> [LiveUtterance] {
        guard let i = finals.firstIndex(where: { $0.id == id }), !parts.isEmpty else { return [] }
        let original = finals[i]
        var lines: [LiveUtterance] = []
        for (n, part) in parts.enumerated() {
            var line = original
            line.start = part.start
            line.end = part.end
            line.text = part.text
            line.refined = true
            line.voiceID = part.voice.id
            line.voice = part.voice.label
            if n > 0 {
                line.id = nextID
                nextID += 1
            }
            lines.append(line)
        }
        finals.replaceSubrange(i...i, with: lines)
        for part in parts where part.voice.relabels { rename(part.voice) }
        return lines
    }

    /// A voice got its name: relabel all its lines.
    mutating func rename(_ voice: LiveVoice) {
        let ids = Set([voice.id] + voice.absorbed)
        for i in finals.indices where finals[i].voiceID.map(ids.contains) == true {
            finals[i].voiceID = voice.id
            finals[i].voice = voice.label
        }
    }

    func isOpen(speaker: String) -> Bool { open[speaker] != nil }

    /// Everything so far in time order, open utterances last-updated included.
    var lines: [LiveUtterance] {
        (finals + open.values).sorted { $0.start < $1.start }
    }

    /// Lines overlapping the last `seconds` before `now`.
    func recent(seconds: Double, now: Double) -> [LiveUtterance] {
        lines.filter { $0.end >= now - seconds }
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds)
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }

    static func render(_ lines: [LiveUtterance]) -> String {
        lines.map { "[\(clock($0.start))] \($0.who): \($0.text)" }.joined(separator: "\n")
    }
}
