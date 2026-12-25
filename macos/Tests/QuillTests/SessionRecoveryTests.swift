@preconcurrency import AVFoundation
import Foundation
import Testing

@testable import quill

/// Writes real AAC streams of synthetic clicks, one per second.
private final class ClickRecorder: TrackRecorder, @unchecked Sendable {
    let kind: TrackKind
    private(set) var segment: SegmentFile?

    init(kind: TrackKind) { self.kind = kind }

    func start(url: URL, clock: SessionClock, onEvent: @escaping @Sendable (RecorderEvent) -> Void) throws {
        let file = try AVAudioFile(
            forWriting: url,
            settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1],
            commonFormat: .pcmFormatFloat32, interleaved: false)
        segment = SegmentFile(file: file, fileName: url.lastPathComponent, sampleRateHz: 48000, channels: 1, clock: clock)
    }

    func record(seconds: Int) {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000)!
        buffer.frameLength = 48000
        for i in 0..<48000 { buffer.floatChannelData![0][i] = i < 200 ? 0.8 * sin(Float(i) * 0.5) : 0 }
        for _ in 0..<seconds { _ = segment?.write(buffer, hostTime: nil) }
    }

    func stop() -> SegmentStats? {
        defer { segment = nil }
        _ = segment?.finish()
        return segment?.stats()
    }

    func telemetry() -> TelemetrySnapshot { segment?.telemetry.snapshot() ?? TelemetrySnapshot() }
}

/// Where the clicks are, in samples.
private func clicks(in url: URL) throws -> [Int] {
    let file = try AVAudioFile(forReading: url)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    var found: [Int] = []
    var i = 0
    while i < Int(buffer.frameLength) {
        if abs(buffer.floatChannelData![0][i]) > 0.2 { found.append(i); i += 24000 } else { i += 1 }
    }
    return found
}

@Suite("Interrupted recordings", .serialized)
@MainActor
struct SessionRecoveryTests {
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quill-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func aCleanStopKeepsOneAlignedFilePerTrack() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (mic, system) = (ClickRecorder(kind: .mic), ClickRecorder(kind: .system))
        let session = try RecordingSession(root: root, recorders: [mic, system])
        try session.start()
        mic.record(seconds: 5)
        system.record(seconds: 5)
        session.tick()
        #expect(SessionJournal.read(from: session.dir)?.tracks.map(\.segments.count) == [1, 1])
        #expect(session.stop().dir == session.dir)
        let files = try FileManager.default.contentsOfDirectory(atPath: session.dir.path).sorted()
        #expect(files == ["meta.json", "mic.caf", "system.caf"])
        #expect(try SessionMeta.readInputs(from: session.dir).inputs.map(\.file) == ["mic.caf", "system.caf"])
        let heard = try clicks(in: session.dir.appendingPathComponent("mic.caf"))
        #expect(heard.count == 5)
        for (n, at) in heard.enumerated() { #expect(abs(at - n * 48000) < 50) }
    }

    nonisolated private static func crashFolder(_ parent: Int32) -> URL {
        URL(fileURLWithPath: "/private/tmp/quill-crash-test-\(parent)")
    }

    /// The real thing: a process that records is killed outright.
    @Test func aKilledRecordingIsFinishedOnTheNextLaunch() async throws {
        let root = Self.crashFolder(getpid())
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(processExitsWith: .signal(SIGKILL)) {
            try await MainActor.run {
                let (mic, system) = (ClickRecorder(kind: .mic), ClickRecorder(kind: .system))
                let session = try RecordingSession(
                    root: SessionRecoveryTests.crashFolder(getppid()), recorders: [mic, system])
                try session.start()
                mic.record(seconds: 20)
                system.record(seconds: 20)
                session.tick()
                kill(getpid(), SIGKILL)
            }
        }
        // As long as the recorder lives, its files are its own.
        #expect(SessionRecovery.interrupted(in: root, isRecording: { _ in true }).isEmpty)
        let dir = try #require(SessionRecovery.interrupted(in: root).first)
        #expect(try SessionRecovery.recover(dir))
        let (inputs, status) = try SessionMeta.readInputs(from: dir)
        #expect(inputs.map(\.file).sorted() == ["mic.caf", "system.caf"])
        #expect(status == .incomplete)
        let heard = try clicks(in: dir.appendingPathComponent("mic.caf"))
        #expect(heard.count >= 19)
        for (n, at) in heard.enumerated() { #expect(abs(at - n * 48000) < 50) }
        #expect(SessionRecovery.interrupted(in: root).isEmpty)
        #expect(try !SessionRecovery.recover(dir))
    }

    /// A power loss can leave half a packet, or zeros, at the end.
    @Test(arguments: [false, true]) func aTornEndCostsOnlyTheEnd(_ zeros: Bool) throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = ClickRecorder(kind: .mic)
        let stream = root.appendingPathComponent("mic.aac")
        try recorder.start(url: stream, clock: .started()) { _ in }
        recorder.record(seconds: 10)
        _ = recorder.stop()
        var data = try Data(contentsOf: stream)
        data.removeLast(data.count / 5 + 3)
        if zeros { data.append(Data(count: 5000)) }
        try data.write(to: stream)
        #expect(SegmentArchive.finish("mic.caf", in: root) == "mic.caf")
        let audio = SegmentArchive.frames(of: root.appendingPathComponent("mic.caf"))
        #expect(audio.count > 6 * 48000 && audio.count < 10 * 48000)
        #expect(try clicks(in: root.appendingPathComponent("mic.caf")).count >= 7)
    }

    @Test func aFolderWithoutSoundIsLeftAlone() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try SessionJournal(
            pid: 0, started: "2026-01-02T03:04:05Z",
            tracks: [.init(kind: .mic, segments: [.init(file: "mic.caf", start_offset_ms: 0)])]
        ).write(to: root)
        #expect(try !SessionRecovery.recover(root))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}

@Suite("Names given by hand")
struct HandNamesTests {
    private func transcript() -> Transcript {
        func speaker(_ n: Int, _ label: String, profile: String? = nil) -> Transcript.Diarization.Speaker {
            .init(AttributedSpeaker(
                clusterID: "S\(n)", speakerID: "participant_\(n)", label: label,
                match: profile.map { VoiceMatch(profileID: $0, name: label, distance: 0.3, margin: 0.2) }))
        }
        func line(_ n: Int, _ label: String, _ start: Int, _ end: Int) -> Transcript.Segment {
            .init(speaker: label, speaker_id: "participant_\(n)", speaker_cluster: "S\(n)", start_ms: start, end_ms: end, text: "words")
        }
        return Transcript(
            engine: "e", model: "m", created_at: "now",
            diarization: .init(model: "d", speakers: [speaker(1, "Oleg", profile: "oleg"), speaker(2, "participant_2")]),
            segments: [
                line(1, "Oleg", 0, 10_000), line(2, "participant_2", 10_000, 20_000), line(1, "Oleg", 20_000, 30_000),
                line(1, "Room · 2", 30_000, 31_000), .init(speaker: "me", start_ms: 31_000, end_ms: 32_000, text: "words"),
            ])
    }

    private func names(_ first: (Bool, String?), _ second: (Bool, String?)) -> HandNames {
        HandNames(voices: [
            .init(id: 0, by_hand: first.0, name: first.1, spans: [[500, 10_400], [20_300, 30_000]]),
            .init(id: 1, by_hand: second.0, name: second.1, spans: [[10_400, 20_300]]),
        ])
    }

    @Test func aRejectedNameGivesWayToTheNumber() {
        let fixed = names((true, nil), (false, nil)).apply(to: transcript())
        #expect(fixed.segments.map(\.speaker) == ["participant_1", "participant_2", "participant_1", "Room · 2", "me"])
        #expect(fixed.diarization?.speakers.first?.profile_id == nil)
    }

    @Test func aTypedNameStaysAndCanBeCorrectedAgain() {
        let once = names((true, nil), (true, "Anna")).apply(to: transcript())
        #expect(once.segments.map(\.speaker).prefix(3) == ["participant_1", "Anna", "participant_1"])
        let twice = names((true, "Boris"), (true, "Anna")).apply(to: once)
        #expect(twice.segments.map(\.speaker) == ["Boris", "Anna", "Boris", "Room · 2", "me"])
    }

    @Test func voicesNobodyJudgedChangeNothing() {
        #expect(names((false, nil), (false, nil)).apply(to: transcript()).segments == transcript().segments)
        // Named by hand, but heard only in passing while participant 1 spoke.
        var few = names((false, nil), (true, "Anna"))
        few.voices[1].spans = [[9_000, 10_000]]
        #expect(few.apply(to: transcript()).segments == transcript().segments)
    }

    @Test func aFinishedTranscriptTakesALateName() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quill-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let coordinator = TranscriptionCoordinator()
        try names((true, "Clara"), (false, nil)).write(to: dir)
        await coordinator.applyHandNames(to: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path))
        try transcript().write(to: dir)
        await coordinator.applyHandNames(to: dir)
        let text = try String(contentsOf: dir.appendingPathComponent("transcript.md"), encoding: .utf8)
        #expect(text.contains("Clara:") && !text.contains("Oleg:"))
    }
}
