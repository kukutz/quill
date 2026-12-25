@preconcurrency import AVFoundation
import Foundation

/// Live transcript for one recording: subscribes to captured audio, streams
/// each track through its own `LiveTranscriber`, builds utterances, appends
/// finished ones to `live.md` in the session folder, and publishes snapshots
/// for the window and the hotkey assistant.
///
/// Live text is a working aid, not the record: after stop, the configured
/// offline engine still writes the canonical transcript.
/// A copied capture buffer, owned solely by the live consumer from here on.
struct CapturedBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    /// When capture handed it over: the end of this buffer in real time.
    var arrived = Date()
}

actor LiveSession {
    let dir: URL
    private let language: String?
    private let chunkMs: Int
    private var transcript = LiveTranscript()
    private var transcribers: [TrackKind: LiveTranscriber] = [:]
    private var position: [TrackKind: Double] = [:]
    private var consumers: [Task<Void, Never>] = []
    private var continuations: [TrackKind: AsyncStream<CapturedBuffer>.Continuation] = [:]
    private var onChange: (@Sendable ([LiveUtterance]) -> Void)?
    private var onStatus: (@Sendable (String) -> Void)?
    private var lastPublish = Date.distantPast
    private var failed = false
    /// 16 kHz audio of each track's current utterance, for the re-pass.
    private var audio: [TrackKind: [Float]] = [:]
    private var refinements: [Task<Void, Never>] = []
    private let refine = Config.liveRefine()
    /// Remote voices; nil when off or the embedding model didn't load.
    private var speakers: LiveSpeakers?
    private var stopped = false
    private var stopping = false
    /// Who the call app shows as speaking (Zoom); names and separates voices.
    private var roster: CallRoster?

    /// How line times are measured. `.wall`: from when audio arrived, so
    /// both tracks share one clock even if one starts late or pauses (the
    /// system tap delivers nothing while the call app is silent). `.samples`:
    /// from sample counts, for replaying files faster than real time.
    enum Clock: Sendable { case wall, samples }
    private let clock: Clock
    private var origin = Date()

    init(dir: URL, language: String?, chunkMs: Int, clock: Clock = .wall) {
        self.clock = clock
        self.dir = dir
        self.language = LiveTranscriber.promptLanguage(language)
        self.chunkMs = chunkMs
    }

    func setRoster(_ roster: CallRoster?) {
        self.roster = roster
    }

    func setOnChange(_ handler: @escaping @Sendable ([LiveUtterance]) -> Void) {
        onChange = handler
    }

    /// Short state for the window title: loading, listening, failed.
    func setOnStatus(_ handler: @escaping @Sendable (String) -> Void) {
        onStatus = handler
    }

    /// Subscribe to capture right away (audio queues while the model loads),
    /// then load the model and start consuming.
    func start() async {
        var streams: [TrackKind: AsyncStream<CapturedBuffer>] = [:]
        for kind in TrackKind.allCases {
            let (stream, continuation) = AsyncStream<CapturedBuffer>.makeStream(
                bufferingPolicy: .unbounded)
            streams[kind] = stream
            continuations[kind] = continuation
        }
        let sinks = continuations
        origin = Date()
        LiveAudioBus.shared.subscribe { kind, buffer in
            sinks[kind]?.yield(CapturedBuffer(buffer: buffer))
        }

        if refine {
            Task.detached(priority: .utility) { _ = try? await LiveRefiner.shared.prepare() }
        }
        // Voice labels join when their model is in; the transcript itself
        // must not wait for it (a Neural Engine compile can take minutes).
        if Config.liveSpeakers() {
            Task { [weak self] in
                let speakers = LiveSpeakers()
                do {
                    try await speakers.prepare()
                    await self?.attach(speakers)
                } catch {
                    await self?.log("live: voice model failed to load — no speaker labels: \(error)")
                }
            }
        }
        do {
            let started = Date()
            if await !LiveModelCache.shared.isReady {
                onStatus?(tr("loading the speech model…", "загружаю модель распознавания…"))
            }
            let models = try await LiveModelCache.shared.models(language: language, chunkMs: chunkMs)
            for kind in TrackKind.allCases {
                transcribers[kind] = try await LiveTranscriber.make(models: models, language: language)
            }
            log("live: model ready in \(Int(Date().timeIntervalSince(started)))s")
            onStatus?(tr("listening", "слушаю"))
        } catch {
            failed = true
            LiveAudioBus.shared.subscribe(nil)
            log("live: model failed to load — live transcript off for this session: \(error)")
            onStatus?(tr("the model didn't load — see /tmp/quill.err.log", "модель не загрузилась — см. /tmp/quill.err.log"))
            return
        }

        for kind in TrackKind.allCases {
            guard let stream = streams[kind] else { continue }
            consumers.append(
                Task { [weak self] in
                    for await captured in stream {
                        await self?.consume(kind, captured.buffer, arrived: captured.arrived)
                    }
                })
        }
    }

    private func attach(_ speakers: LiveSpeakers) async {
        guard !stopped, !stopping else { await speakers.release(); return }
        self.speakers = speakers
    }

    /// Stop listening and flush whatever is still open.
    func stop() async {
        stopping = true
        LiveAudioBus.shared.subscribe(nil)
        for continuation in continuations.values { continuation.finish() }
        for consumer in consumers { await consumer.value }
        consumers = []
        for kind in TrackKind.allCases { await closeUtterance(kind) }
        transcribers = [:]
        for task in refinements { await task.value }
        refinements = []
        if refine { await LiveRefiner.shared.release() }
        await speakers?.release()
        // Voices get named and merged as the meeting goes on; rewrite the
        // file with the final labels.
        // Keep `speakers` (its model is released): voices can still be
        // named from the window after the call.
        if speakers != nil { rewrite() }
        await saveHandNames()
        stopped = true
        publish(force: true)
    }

    /// The user clicked a voice label and said who it is; with `remember`,
    /// also save the voice for future meetings. Returns a short status line.
    func nameVoice(id: Int, name: String?, remember: Bool = false) async -> String? {
        guard let speakers, let voice = await speakers.name(id, as: name) else { return nil }
        transcript.rename(voice)
        if stopped { rewrite() }
        publish(force: true)
        await saveHandNames()
        guard remember, let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        switch await speakers.remember(id, as: name) {
        case .saved(let seconds):
            log("live: voice saved to the voiceprint library (\(Int(seconds))s)")
            return tr("voice “\(name)” remembered (\(Int(seconds)) s of speech)", "голос «\(name)» запомнен (\(Int(seconds)) с речи)")
        case .tooLittle(let seconds):
            let (have, need) = (Int(seconds), Int(LiveSpeakers.rememberSeconds))
            return tr(
                "named for this meeting; too little speech to remember yet (\(have) of \(need) s) — click again later",
                "имя есть на этой встрече; запомнить пока мало речи (\(have) с из \(need)) — нажмите ещё раз позже")
        case .failed(let reason):
            log("live: couldn't save voice: \(reason)")
            return tr("couldn't remember the voice — see /tmp/quill.err.log", "не удалось запомнить голос — см. /tmp/quill.err.log")
        }
    }

    /// Leave the user's corrections for the final transcript.
    private func saveHandNames() async {
        guard let judged = await speakers?.judged, judged.contains(where: \.byHand) else { return }
        let names = HandNames(
            voices: judged.map { voice in
                .init(
                    id: voice.id, by_hand: voice.byHand, name: voice.byHand ? voice.name : nil,
                    spans: transcript.finals.filter { $0.voiceID == voice.id }
                        .map { [Int($0.start * 1000), Int($0.end * 1000)] })
            })
        do {
            try names.write(to: dir)
        } catch {
            log("live: \(HandNames.fileName) write failed: \(error)")
        }
    }

    /// Current transcript and the session-relative time of the newest audio.
    func snapshot() -> (lines: [LiveUtterance], now: Double) {
        (transcript.lines, position.values.max() ?? 0)
    }

    var isAvailable: Bool { !failed }

    // MARK: -

    private func consume(_ kind: TrackKind, _ buffer: AVAudioPCMBuffer, arrived: Date) async {
        guard let transcriber = transcribers[kind] else { return }
        let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
        let counted = (position[kind] ?? 0) + seconds
        let at = clock == .wall ? max(position[kind] ?? 0, arrived.timeIntervalSince(origin)) : counted
        position[kind] = at
        do {
            let samples = try await transcriber.resample(buffer)
            if refine || (kind == .system && speakers != nil) {
                var kept = audio[kind, default: []]
                kept.append(contentsOf: samples)
                // Between utterances keep only a short pre-roll.
                if !transcript.isOpen(speaker: kind.speaker), kept.count > Self.preRoll {
                    kept.removeFirst(kept.count - Self.preRoll)
                }
                audio[kind] = kept
            }
            let text = try await transcriber.feed(samples: samples)
            transcript.update(speaker: kind.speaker, text: text, at: at)
        } catch {
            log("live: \(kind.label) chunk failed: \(error)")
        }
        if transcript.shouldClose(speaker: kind.speaker, at: at) {
            await closeUtterance(kind)
        }
        publish(force: false)
    }

    private func closeUtterance(_ kind: TrackKind) async {
        guard let transcriber = transcribers[kind] else { return }
        let at = position[kind] ?? 0
        let text = (try? await transcriber.finishUtterance()) ?? ""
        let samples = audio[kind] ?? []
        audio[kind] = []
        guard let line = transcript.close(speaker: kind.speaker, finalText: text, at: at) else { return }
        let id = line.id
        if kind == .mic, let roster {
            roster.noteMine(from: origin.addingTimeInterval(line.start), to: origin.addingTimeInterval(line.end))
        }
        // The buffer ends now and starts with pre-roll; the voice is taken
        // from the utterance itself, without the trailing pause.
        let bufferStart = at - Double(samples.count) / 16_000
        let from = max(0, min(samples.count, Int((line.start - bufferStart) * 16_000)))
        let to = max(from, min(samples.count, Int((line.end + 0.5 - bufferStart) * 16_000)))
        let speakers = kind == .system ? self.speakers : nil
        let voiceSamples = speakers == nil ? [] : Array(samples[from..<to])
        let voiceOffset = Double(from) / 16_000
        let repass = refine && samples.count >= 8_000
        guard repass || speakers != nil else {
            transcript.refine(id: id, text: nil)
            if let line = transcript.final(id: id) { append(line) }
            return
        }
        let draft = line.text
        let tile: @Sendable (Range<Double>) -> String?
        if let roster, clock == .wall {
            let start = origin.addingTimeInterval(bufferStart + voiceOffset)
            tile = { span in
                roster.tile(from: start.addingTimeInterval(span.lowerBound), to: start.addingTimeInterval(span.upperBound))
            }
        } else {
            tile = { _ in nil }
        }
        refinements.append(
            Task { [weak self] in
                let runs = await speakers?.identify(voiceSamples, tile: tile) ?? []
                // Label now: the re-pass may queue behind others (or a model load).
                if !runs.isEmpty { await self?.label(id: id, runs: runs) }
                let better =
                    repass ? await LiveRefiner.shared.refine(samples, draft: draft, words: runs.count > 1) : nil
                await self?.finish(
                    id: id, runs: runs, voiceOffset: voiceOffset, bufferStart: bufferStart, refined: better)
            })
    }

    /// Show the dominant voice right away, before Whisper's text arrives.
    private func label(id: Int, runs: [VoiceRun]) {
        transcript.setVoice(id: id, runs.max { $0.end - $0.start < $1.end - $1.start }?.voice)
        for run in runs where run.voice.relabels { transcript.rename(run.voice) }
        publish(force: true)
    }

    /// Apply the voice labels and the re-pass to a closed utterance; split it
    /// where the voice changes if Whisper's word timings allow it.
    private func finish(
        id: Int, runs: [VoiceRun], voiceOffset: Double, bufferStart: Double, refined: LiveRefiner.Refined?
    ) {
        let parts = Self.parts(runs: runs, voiceOffset: voiceOffset, bufferStart: bufferStart, words: refined?.words ?? [])
        if parts.count > 1 {
            for line in transcript.split(id: id, into: parts) { append(line) }
        } else {
            // One voice, or no word timings: label with the longest run.
            transcript.setVoice(id: id, runs.max { $0.end - $0.start < $1.end - $1.start }?.voice)
            for run in runs where run.voice.relabels { transcript.rename(run.voice) }
            transcript.refine(id: id, text: refined?.text)
            if let line = transcript.final(id: id) { append(line) }
        }
        publish(force: true)
    }

    /// Group Whisper's words by the voice run their midpoint falls in.
    /// Times: runs from the voice audio, words from the whole buffer.
    static func parts(
        runs: [VoiceRun], voiceOffset: Double, bufferStart: Double, words: [TranscriptWord]
    ) -> [(start: Double, end: Double, text: String, voice: LiveVoice)] {
        guard runs.count > 1, !words.isEmpty else { return [] }
        var parts: [(start: Double, end: Double, text: String, voice: LiveVoice)] = []
        for word in words {
            let mid = (word.start + word.end) / 2 - voiceOffset
            let run = runs.last { $0.start <= mid } ?? runs[0]
            if let last = parts.last, last.voice.id == run.voice.id {
                parts[parts.count - 1].end = bufferStart + word.end
                parts[parts.count - 1].text += " " + word.text
            } else {
                parts.append((bufferStart + word.start, bufferStart + word.end, word.text, run.voice))
            }
        }
        // Whisper words carry their own spacing/punctuation; tidy joins.
        return parts.map { part in
            var text = part.text.replacingOccurrences(of: "  ", with: " ")
            for mark in [" ,", " .", " ?", " !", " :", " ;"] {
                text = text.replacingOccurrences(of: mark, with: String(mark.dropFirst()))
            }
            return (part.start, part.end, text.trimmingCharacters(in: .whitespaces), part.voice)
        }
    }

    /// Audio kept before an utterance opens. The streaming model emits the
    /// first word 1–2 s after it is spoken, so keep 3 s of lead-in.
    private static let preRoll = 48_000

    /// Snapshots go to the UI at most ~4 times a second.
    private func publish(force: Bool) {
        guard let onChange else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastPublish) >= 0.25 else { return }
        lastPublish = now
        onChange(transcript.lines)
    }

    private func rewrite() {
        let body = transcript.finals.map(Self.entry).joined()
        guard !body.isEmpty else { return }
        let header = "# \(dir.lastPathComponent) — live\n\n"
        try? Data((header + body).utf8).write(to: dir.appendingPathComponent("live.md"), options: .atomic)
    }

    private static func entry(_ line: LiveUtterance) -> String {
        "[\(LiveTranscript.clock(line.start))] \(line.who): \(line.text)\n\n"
    }

    private func append(_ line: LiveUtterance) {
        let url = dir.appendingPathComponent("live.md")
        let entry = Self.entry(line)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(entry.utf8))
            try? handle.close()
        } else {
            let header = "# \(dir.lastPathComponent) — live\n\n"
            try? Data((header + entry).utf8).write(to: url)
        }
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
