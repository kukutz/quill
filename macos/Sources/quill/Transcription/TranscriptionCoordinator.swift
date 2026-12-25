import Foundation

/// Post-recording pipeline: a serial queue of session folders to transcribe.
/// mic.caf → "me", system.caf → "them"; each track's segments are shifted by
/// its start offset, merged by timestamp, and written as transcript.json
/// (canonical) plus transcript.md (readable). The filesystem is the queue —
/// `resumePending()` rescans at launch, so a crash or quit mid-transcription
/// just retries on next run. Failures append to the session's transcribe.log
/// and never block later jobs.
actor TranscriptionCoordinator {
    enum Status: Sendable {
        case idle
        case transcribing(session: String, queued: Int)
        case failed(session: String)
    }

    /// Overrides the configured engine (`quill reprocess --engine`).
    private let engineName: String?

    init(engineName: String? = nil) {
        self.engineName = engineName
    }

    private var queue: [URL] = []
    private var draining = false
    private var engine: TranscriptionEngine?
    private var diarizer: SpeakerDiarizer?
    private var lastFailure: String?
    private var statusHandler: (@Sendable (Status) -> Void)?

    func setStatusHandler(_ handler: @escaping @Sendable (Status) -> Void) {
        statusHandler = handler
    }

    /// Queue a finished session. With transcription disabled in config, the
    /// on_stop hook still fires — it just gets an untranscribed folder.
    func enqueue(_ sessionDir: URL) {
        guard Config.transcriptionEnabled() else {
            runHook(for: sessionDir)
            return
        }
        queue.append(sessionDir)
        drainIfIdle()
    }

    /// Scan the recordings root for sessions that finished (meta.json exists)
    /// but were never transcribed. Folder names sort chronologically, so
    /// oldest-first is a name sort.
    func resumePending(root: URL) {
        guard Config.transcriptionEnabled() else { return }
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil
            )
        else { return }

        let fm = FileManager.default
        let pending =
            entries
            .filter {
                fm.fileExists(atPath: $0.appendingPathComponent("meta.json").path)
                    && !fm.fileExists(atPath: $0.appendingPathComponent("transcript.json").path)
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for dir in pending where !queue.contains(dir) {
            queue.append(dir)
        }
        if !pending.isEmpty {
            FileHandle.standardError.write(
                Data(
                    "resuming \(pending.count) untranscribed session(s)\n".utf8
                ))
        }
        drainIfIdle()
    }

    /// Regenerate one completed session from the CLI. This intentionally does
    /// not invoke `on_stop`: reprocessing derived files must not duplicate an
    /// upload, filing action, or downstream automation.
    func processNow(_ sessionDir: URL) async throws {
        do {
            try await transcribe(sessionDir)
            await releaseModels()
        } catch {
            await releaseModels()
            throw error
        }
    }

    // MARK: -

    private func drainIfIdle() {
        guard !draining, !queue.isEmpty else { return }
        draining = true
        lastFailure = nil
        Task { await drain() }
    }

    private func drain() async {
        while !queue.isEmpty {
            let dir = queue.removeFirst()
            publish(.transcribing(session: dir.lastPathComponent, queued: queue.count))
            do {
                try await transcribe(dir)
                notifyUser(title: tr("quill — transcript ready", "quill — расшифровка готова"), body: dir.lastPathComponent)
                runHook(for: dir)
            } catch {
                log(dir, "transcription failed: \(error)")
                lastFailure = dir.lastPathComponent
                notifyUser(
                    title: tr("quill — transcription failed", "quill — не удалось расшифровать"),
                    body: "\(dir.lastPathComponent) — " + tr("see transcribe.log", "см. transcribe.log")
                )
            }
        }
        await releaseModels()
        publish(lastFailure.map { .failed(session: $0) } ?? .idle)
        draining = false
        // An enqueue that landed between the loop exiting and the release
        // finishing would otherwise sit until the next enqueue.
        drainIfIdle()
    }

    private func releaseModels() async {
        await engine?.release()
        engine = nil
        // SpeakerDiarizer owns the Core ML model stack. Dropping it after the
        // queue drains keeps quill's idle memory footprint small.
        diarizer = nil
    }

    private func transcribe(_ dir: URL) async throws {
        // Both metadata schemas normalize to ordered (file, speaker, offset)
        // inputs — one per segment under v2, one per track under v1. Each
        // segment transcribes independently and shifts onto the session
        // clock, so timing gaps around a capture recovery stay visible.
        let (inputs, captureStatus) = try SessionMeta.readInputs(from: dir)
        let engine = try await preparedEngine()
        let tiles = CallTiles.read(from: dir)

        var merged: [Transcript.Segment] = []
        var diarization: Transcript.Diarization?
        var participantsSoFar = 0
        var diarizedSegments = 0
        for input in inputs {
            let audio = dir.appendingPathComponent(input.file)
            guard FileManager.default.fileExists(atPath: audio.path) else {
                log(dir, "skipping missing segment \(input.file)")
                continue
            }
            log(dir, "transcribing \(input.file) (\(engine.name))")
            // One bad segment (empty, truncated) shouldn't cost us the rest —
            // log it and keep going.
            let segments: [TranscriptSegment]
            do {
                segments = try await engine.transcribe(audio)
            } catch {
                log(dir, "skipping \(input.file): \(error)")
                continue
            }
            let attributed: [AttributedTranscriptSegment]
            if input.speaker == "them", Config.diarizationEnabled(), !segments.isEmpty {
                do {
                    var result = try await diarize(
                        segments, audio: audio, sessionDir: dir, tiles: tiles, offsetMs: input.offsetMs)
                    // A capture recovery splits the system track into several
                    // files, each clustered on its own. Cluster N of a later
                    // file is not known to be the same voice as cluster N of
                    // an earlier one, so anonymous labels keep counting up;
                    // voiceprint names stay stable across files.
                    if diarizedSegments > 0 {
                        result = Self.renumbered(
                            result, after: participantsSoFar, file: diarizedSegments + 1)
                    }
                    diarizedSegments += 1
                    if let info = result.info {
                        participantsSoFar += info.speakers.count
                        diarization = Transcript.Diarization(
                            model: info.model,
                            speakers: (diarization?.speakers ?? []) + info.speakers
                        )
                    }
                    attributed = result.segments
                } catch {
                    // Diarization enriches a transcript; it must never be able
                    // to destroy one. Preserve the old `them` output on any
                    // model, audio, or voice-library failure.
                    log(dir, "diarization failed — keeping them: \(error)")
                    attributed = Self.byTile(segments, tiles: tiles, offsetMs: input.offsetMs)
                }
            } else {
                attributed = Self.unattributed(segments, speaker: input.speaker)
            }
            merged += Transcript.shifted(attributed, offsetMs: input.offsetMs)
        }
        merged.sort { $0.start_ms < $1.start_ms }

        var transcript = Transcript(
            engine: engine.name,
            model: engine.model,
            created_at: ISO8601DateFormatter().string(from: Date()),
            diarization: diarization,
            segments: merged
        )
        // Read last: the user may have named voices in the meantime.
        if let names = HandNames.read(from: dir) { transcript = names.apply(to: transcript) }
        try transcript.write(to: dir, captureStatus: captureStatus)
        log(dir, "done — \(merged.count) segments")
    }

    /// Bring a finished transcript in line with names given after it was made.
    /// Without one there is nothing to do: `transcribe` reads them itself.
    func applyHandNames(to dir: URL) {
        guard let names = HandNames.read(from: dir),
            let data = try? Data(contentsOf: dir.appendingPathComponent("transcript.json")),
            let transcript = try? JSONDecoder().decode(Transcript.self, from: data)
        else { return }
        let corrected = names.apply(to: transcript)
        guard corrected.segments != transcript.segments || corrected.diarization != transcript.diarization else { return }
        do {
            let status = (try? SessionMeta.readInputs(from: dir))?.captureStatus
            try corrected.write(to: dir, captureStatus: status)
            log(dir, "names given in the live window applied")
        } catch {
            log(dir, "couldn't apply names given in the live window: \(error)")
        }
    }

    private func preparedEngine() async throws -> TranscriptionEngine {
        if let engine { return engine }
        let engine: TranscriptionEngine
        switch engineName ?? Config.transcriptionEngine() {
        case "parakeet":
            engine = ParakeetEngine()
        case "whisper":
            engine = WhisperEngine()
        case "gigaam":
            engine = try await GigaAMEngine.preparedOrWhisper()
        case let other:
            FileHandle.standardError.write(
                Data(
                    "warning: unknown transcription engine \"\(other)\" — using whisper\n".utf8
                ))
            engine = WhisperEngine()
        }
        try await engine.prepare()
        self.engine = engine
        return engine
    }

    private func diarize(
        _ segments: [TranscriptSegment],
        audio: URL,
        sessionDir: URL,
        tiles: CallTiles?,
        offsetMs: Int
    ) async throws -> (segments: [AttributedTranscriptSegment], info: Transcript.Diarization?) {
        let diarizer: SpeakerDiarizer
        if let current = self.diarizer {
            diarizer = current
        } else {
            let created = SpeakerDiarizer()
            self.diarizer = created
            diarizer = created
        }

        log(sessionDir, "diarizing \(audio.lastPathComponent) (\(SpeakerDiarizer.modelName))")
        let snapshot = try await diarizer.process(audio)
        guard !snapshot.turns.isEmpty else {
            log(sessionDir, "diarization found no speaker turns — keeping them")
            return (Self.byTile(segments, tiles: tiles, offsetMs: offsetMs), nil)
        }

        var matches: [String: VoiceMatch] = [:]
        if Config.speakerIdentificationEnabled() {
            do {
                let library = try VoiceProfileStore().load()
                for (cluster, embedding) in snapshot.embeddings {
                    matches[cluster] = VoiceMatcher.match(
                        embedding: embedding,
                        in: library,
                        threshold: Config.voiceMatchThreshold(),
                        margin: Config.voiceMatchMargin()
                    )
                }
            } catch {
                // A corrupt optional library should not disable anonymous
                // participant diarization.
                log(sessionDir, "voice identification skipped: \(error)")
            }
        }

        var result = SpeakerAttribution.attribute(
            segments,
            turns: snapshot.turns,
            matches: matches
        )
        if let tiles {
            result = TileNames.apply(
                result, turns: snapshot.turns, tiles: tiles, offset: Double(offsetMs) / 1000)
        }
        let speakers = result.speakers.map(Transcript.Diarization.Speaker.init)
        let identified = speakers.filter { $0.profile_id != nil }.count
        log(
            sessionDir,
            "diarization done — \(speakers.count) participant(s), \(identified) identified, \(speakers.filter { $0.call_tile != nil }.count) from call tiles"
        )
        return (
            result.segments,
            Transcript.Diarization(model: SpeakerDiarizer.modelName, speakers: speakers)
        )
    }

    /// Give a later file's anonymous participants numbers after `offset` and
    /// file-scoped cluster IDs, so they can't be mistaken for an earlier
    /// file's participants. Names from voiceprint matches are kept as-is.
    static func renumbered(
        _ result: (segments: [AttributedTranscriptSegment], info: Transcript.Diarization?),
        after offset: Int,
        file: Int
    ) -> (segments: [AttributedTranscriptSegment], info: Transcript.Diarization?) {
        func id(_ old: String) -> String {
            guard old.hasPrefix("participant_"), let n = Int(old.dropFirst("participant_".count))
            else { return old }
            return "participant_\(n + offset)"
        }
        func cluster(_ old: String) -> String { "file\(file)/\(old)" }
        let segments = result.segments.map {
            AttributedTranscriptSegment(
                speaker: $0.speaker == $0.speakerID ? id($0.speaker) : $0.speaker,
                speakerID: $0.speakerID.map(id),
                clusterID: $0.clusterID.map(cluster),
                match: $0.match,
                start: $0.start,
                end: $0.end,
                text: $0.text
            )
        }
        let info = result.info.map { info in
            Transcript.Diarization(
                model: info.model,
                speakers: info.speakers.map {
                    .init(
                        $0, id: id($0.id), cluster_id: cluster($0.cluster_id),
                        label: $0.label == $0.id ? id($0.id) : $0.label)
                }
            )
        }
        return (segments, info)
    }

    /// Without diarized voices, only utterances clearly spoken from one call
    /// tile get a name; the rest stay `them`.
    static func byTile(
        _ segments: [TranscriptSegment], tiles: CallTiles?, offsetMs: Int
    ) -> [AttributedTranscriptSegment] {
        let plain = unattributed(segments, speaker: "them")
        guard let tiles else { return plain }
        return TileNames.apply(
            SpeakerAttributionResult(segments: plain, speakers: []),
            turns: [], tiles: tiles, offset: Double(offsetMs) / 1000
        ).segments
    }

    private static func unattributed(
        _ segments: [TranscriptSegment],
        speaker: String
    ) -> [AttributedTranscriptSegment] {
        segments.map {
            AttributedTranscriptSegment(
                speaker: speaker,
                speakerID: nil,
                clusterID: nil,
                match: nil,
                start: $0.start,
                end: $0.end,
                text: $0.text
            )
        }
    }

    /// Fires the configured on_stop shell command with the session directory
    /// as its sole argument, after the transcript exists (or immediately after
    /// recording when transcription is disabled).
    private func runHook(for dir: URL) {
        guard let cmd = Config.onStop() else { return }
        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", "\(cmd) \"$0\"", dir.path]
        do {
            try task.run()
        } catch {
            log(dir, "on_stop hook failed to launch: \(error)")
        }
    }

    private func log(_ dir: URL, _ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        let url = dir.appendingPathComponent("transcribe.log")
        if let handle = FileHandle(forWritingAtPath: url.path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    private func publish(_ status: Status) {
        statusHandler?(status)
    }
}

/// Canonical transcript. Property names are the JSON schema — this struct
/// exists to be serialized. Internal (not private) so the offset-preserving
/// merge math is unit-testable.
struct Transcript: Codable {
    struct SpeakerMatch: Codable, Equatable {
        let profile_id: String
        let distance: Float
        let margin: Float

        init(_ match: VoiceMatch) {
            profile_id = match.profileID
            distance = match.distance
            margin = match.margin
        }
    }

    struct Diarization: Codable, Equatable {
        struct Speaker: Codable, Equatable {
            let id: String
            let cluster_id: String
            let label: String
            let profile_id: String?
            let match_distance: Float?
            let match_margin: Float?
            /// The call tile (account or room) this voice mostly spoke from.
            let call_tile: String?

            init(_ speaker: AttributedSpeaker) {
                id = speaker.speakerID
                cluster_id = speaker.clusterID
                label = speaker.label
                profile_id = speaker.match?.profileID
                match_distance = speaker.match?.distance
                match_margin = speaker.match?.margin
                call_tile = speaker.tile
            }

            init(_ speaker: Speaker, id: String, cluster_id: String, label: String) {
                self.id = id
                self.cluster_id = cluster_id
                self.label = label
                profile_id = speaker.profile_id
                match_distance = speaker.match_distance
                match_margin = speaker.match_margin
                call_tile = speaker.call_tile
            }

            /// Named (or stripped of a wrong name) by the user: no voiceprint
            /// vouches for the label.
            init(_ speaker: Speaker, byHand label: String) {
                id = speaker.id
                cluster_id = speaker.cluster_id
                self.label = label
                profile_id = nil
                match_distance = nil
                match_margin = nil
                call_tile = speaker.call_tile
            }
        }

        let model: String
        let speakers: [Speaker]
    }

    struct Segment: Codable, Equatable {
        let speaker: String
        let speaker_id: String?
        let speaker_cluster: String?
        let speaker_match: SpeakerMatch?
        let start_ms: Int
        let end_ms: Int
        let text: String

        init(
            speaker: String,
            speaker_id: String? = nil,
            speaker_cluster: String? = nil,
            speaker_match: SpeakerMatch? = nil,
            start_ms: Int,
            end_ms: Int,
            text: String
        ) {
            self.speaker = speaker
            self.speaker_id = speaker_id
            self.speaker_cluster = speaker_cluster
            self.speaker_match = speaker_match
            self.start_ms = start_ms
            self.end_ms = end_ms
            self.text = text
        }
    }

    let engine: String
    let model: String
    let created_at: String
    let diarization: Diarization?
    let segments: [Segment]

    init(
        engine: String, model: String, created_at: String,
        diarization: Diarization? = nil, segments: [Segment]
    ) {
        self.engine = engine
        self.model = model
        self.created_at = created_at
        self.diarization = diarization
        self.segments = segments
    }

    /// Shift one audio file's transcript segments onto the session clock by
    /// the file's start offset. Segments are never collapsed against a
    /// previous file's end — a capture gap stays visible as a timestamp gap.
    static func shifted(
        _ segments: [TranscriptSegment], speaker: String, offsetMs: Int
    ) -> [Segment] {
        segments.map {
            Segment(
                speaker: speaker,
                start_ms: Int($0.start * 1000) + offsetMs,
                end_ms: Int($0.end * 1000) + offsetMs,
                text: $0.text
            )
        }
    }

    /// The same shift for speaker-attributed segments from diarization.
    static func shifted(_ segments: [AttributedTranscriptSegment], offsetMs: Int) -> [Segment] {
        segments.map {
            Segment(
                speaker: $0.speaker,
                speaker_id: $0.speakerID,
                speaker_cluster: $0.clusterID,
                speaker_match: $0.match.map(SpeakerMatch.init),
                start_ms: Int($0.start * 1000) + offsetMs,
                end_ms: Int($0.end * 1000) + offsetMs,
                text: $0.text
            )
        }
    }

    /// Write transcript.json and render transcript.md. Both writes are atomic
    /// (temp file + rename), so a partially written transcript never exists on
    /// disk — resumePending treats presence of transcript.json as "done".
    /// `captureStatus` (v2 sessions only) is persisted in the readable header
    /// so an incomplete recording stays visibly incomplete after the
    /// transient notification disappears.
    func write(to dir: URL, captureStatus: TrackStatus? = nil) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try Data(rendered(title: dir.lastPathComponent, captureStatus: captureStatus).utf8)
            .write(to: dir.appendingPathComponent("transcript.md"), options: .atomic)
        // Last: its presence means the session needs nothing more.
        try encoder.encode(self)
            .write(to: dir.appendingPathComponent("transcript.json"), options: .atomic)
    }

    func rendered(title: String, captureStatus: TrackStatus? = nil) -> String {
        var lines = ["# \(title)", "", "engine: \(engine) (\(model))"]
        if let captureStatus, captureStatus != .complete {
            lines.append("capture: \(captureStatus.rawValue)")
        }
        lines.append("")
        for seg in segments {
            lines.append("**[\(Self.clock(seg.start_ms))] \(seg.speaker):** \(seg.text)")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func clock(_ ms: Int) -> String {
        let total = ms / 1000
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
