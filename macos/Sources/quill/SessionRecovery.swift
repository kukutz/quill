import Darwin
import Foundation

/// What `recording.json` holds while a session is being recorded: enough to
/// write its `meta.json` if quill never gets to. It goes once `meta.json`
/// is there.
struct SessionJournal: Codable, Equatable, Sendable {
    struct Segment: Codable, Equatable, Sendable {
        /// The name the segment gets in the end ("mic.caf").
        var file: String
        var start_offset_ms: Int
    }

    struct Track: Codable, Equatable, Sendable {
        var kind: TrackKind
        var segments: [Segment]
    }

    static let fileName = "recording.json"

    /// The process that records; its files are nobody else's to touch.
    var pid: Int32
    var started: String
    var tracks: [Track]

    func write(to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: dir.appendingPathComponent(Self.fileName), options: .atomic)
    }

    static func read(from dir: URL) -> SessionJournal? {
        (try? Data(contentsOf: dir.appendingPathComponent(fileName)))
            .flatMap { try? JSONDecoder().decode(SessionJournal.self, from: $0) }
    }

    static func remove(from dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(fileName))
    }
}

/// Finishes recordings cut off by a crash, a kill or a power loss.
enum SessionRecovery {
    static let warning = "quill stopped unexpectedly; the recording ends there"

    /// Sessions with a journal whose recorder is gone. Call it before this
    /// process starts a recording of its own.
    static func interrupted(in root: URL, isRecording: (Int32) -> Bool = isAnotherQuill) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return
            entries
            .filter { dir in SessionJournal.read(from: dir).map { !isRecording($0.pid) } ?? false }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Write the metadata the session never got. Returns false when there was
    /// nothing to save or the session had been finished after all.
    @discardableResult
    static func recover(_ dir: URL) throws -> Bool {
        guard let journal = SessionJournal.read(from: dir) else { return false }
        let done = dir.appendingPathComponent("meta.json")
        guard !FileManager.default.fileExists(atPath: done.path) else {
            SessionJournal.remove(from: dir)
            return false
        }
        var tracks: [SessionMeta.Track] = []
        for track in journal.tracks {
            let segments = track.segments.compactMap { segment -> SessionMeta.Segment? in
                let file = SegmentArchive.finish(segment.file, in: dir)
                let audio = SegmentArchive.frames(of: dir.appendingPathComponent(file))
                guard audio.count > 0, audio.sampleRate > 0 else { return nil }
                return SessionMeta.Segment(
                    file: file, start_offset_ms: segment.start_offset_ms,
                    end_offset_ms: segment.start_offset_ms + Int(Double(audio.count) / audio.sampleRate * 1000),
                    frames_written: audio.count, sample_rate_hz: Int(audio.sampleRate), channels: audio.channels)
            }
            tracks.append(
                SessionMeta.Track(
                    kind: track.kind, speaker: track.kind.speaker, status: .incomplete, segments: segments,
                    interruptions: [], warnings: [warning]))
        }
        let endMs = tracks.flatMap(\.segments).map(\.end_offset_ms).max() ?? 0
        guard endMs > 0 else {
            SessionJournal.remove(from: dir)
            return false
        }
        let iso = ISO8601DateFormatter()
        let ended = iso.date(from: journal.started).map { iso.string(from: $0.addingTimeInterval(Double(endMs) / 1000)) }
        try SessionMeta(
            schema_version: 2, started: journal.started, ended: ended ?? journal.started,
            duration_seconds: endMs / 1000, status: .incomplete, tracks: tracks
        ).write(to: dir)
        SessionJournal.remove(from: dir)
        return true
    }

    /// The process is alive, is quill and isn't this one (which, just
    /// launched, records nothing yet: the number was reused).
    static func isAnotherQuill(_ pid: Int32) -> Bool {
        guard pid > 0, pid != getpid() else { return false }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        let name = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return (name as NSString).lastPathComponent == "quill"
    }
}
