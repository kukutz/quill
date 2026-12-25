import AVFoundation
import ArgumentParser
import Foundation

/// Developer check for live transcription: stream a recorded track through
/// the live model at capture cadence and report speed and text, so its
/// accuracy can be compared with the offline transcript of the same file.
struct LiveTest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "live-test",
        abstract: "Stream an audio file through the live model and report speed.",
        shouldDisplay: false
    )

    @Argument(help: "Audio file (e.g. a session's mic.caf or system.caf).")
    var audio: String

    @Option(help: "Language code, e.g. ru or ru-RU (default: transcription.language).")
    var language: String?

    @Option(help: "Model chunk size in ms: 560, 1120 or 2240.")
    var chunkMs: Int = 1120

    @Option(help: "Only stream the first N seconds.")
    var seconds: Int?

    @Option(help: "Write the final text here.")
    var out: String?

    mutating func run() async throws {
        let url = URL(fileURLWithPath: (audio as NSString).expandingTildeInPath)
        let lang = LiveTranscriber.promptLanguage(language ?? Config.transcriptionLanguage())
        let loadStart = Date()
        let live = try await LiveTranscriber.make(language: lang, chunkMs: chunkMs)
        let load = Date().timeIntervalSince(loadStart)

        var samples = try LiveTranscriber.samples(of: url)
        if let seconds { samples = Array(samples.prefix(seconds * 16_000)) }
        let block = 1_600  // 100 ms, the cadence of capture callbacks
        var worst = 0.0
        var slowCalls = 0
        var calls: [Double] = []
        let start = Date()
        var i = 0
        while i < samples.count {
            let slice = Array(samples[i..<min(i + block, samples.count)])
            let t0 = Date()
            _ = try await live.feed(samples: slice)
            let dt = Date().timeIntervalSince(t0)
            calls.append(dt)
            worst = max(worst, dt)
            i += block
        }
        let text = try await live.finish()
        let total = Date().timeIntervalSince(start)
        let audioSeconds = Double(samples.count) / 16_000
        // A call that processes a whole model chunk must finish within that
        // chunk's audio duration, or live capture falls behind.
        slowCalls = calls.filter { $0 > Double(chunkMs) / 1000 }.count
        let sorted = calls.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)]
        print(
            String(
                format:
                    "model=%@ lang=%@ chunk=%dms load=%.1fs audio=%.0fs processing=%.1fs RTFx=%.1f worst_call=%.2fs p95_call=%.3fs calls_over_budget=%d words=%d",
                LiveTranscriber.modelName, lang ?? "auto", chunkMs, load, audioSeconds, total,
                audioSeconds / max(total, 0.001), worst, p95, slowCalls,
                text.split(separator: " ").count))
        if let out {
            try text.write(toFile: (out as NSString).expandingTildeInPath, atomically: true, encoding: .utf8)
        } else {
            print(text)
        }
    }
}

/// Store the assistant's API token in the login keychain without echoing it.
struct AssistTokenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "assist-token",
        abstract: "Store the live assistant's API token in the keychain."
    )

    @Option(help: "Read the token from this environment variable (otherwise from stdin).")
    var fromEnv: String?

    func run() throws {
        let token: String
        if let fromEnv {
            token = ProcessInfo.processInfo.environment[fromEnv] ?? ""
        } else {
            token = readLine(strippingNewline: true) ?? ""
        }
        guard !token.isEmpty else { throw ValidationError("empty token") }
        guard AssistToken.store(token) else { throw ValidationError("keychain write failed") }
        print("stored in keychain (service \(AssistToken.service))")
    }
}

/// Developer check of the whole live path: replay a recorded session's two
/// tracks through the capture bus into a `LiveSession` at 100 ms cadence,
/// write live.md to `--out`, then optionally ask the assistant.
struct LiveReplay: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "live-replay",
        abstract: "Replay a session through the live transcript (and assistant).",
        shouldDisplay: false
    )

    @Argument(help: "Session directory with mic.caf and system.caf.")
    var session: String

    @Option(help: "Directory for live.md.")
    var out: String

    @Option(help: "Only replay the first N seconds.")
    var seconds: Int = 300

    @Flag(help: "Ask the assistant about the last two minutes at the end.")
    var ask = false

    @Option(help: "Ask a window-button summary instead: recent | asks.")
    var preset: String?

    @Option(help: "Ask this question instead of the default summary.")
    var question: String?

    mutating func run() async throws {
        let dir = URL(fileURLWithPath: (session as NSString).expandingTildeInPath)
        let outDir = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let live = LiveSession(dir: outDir, language: Config.liveLanguage(), chunkMs: Config.liveChunkMs(), clock: .samples)
        await live.start()

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        var tracks: [(TrackKind, [Float])] = []
        for kind in TrackKind.allCases {
            let samples = try LiveTranscriber.samples(of: dir.appendingPathComponent("\(kind.rawValue).caf"))
            tracks.append((kind, Array(samples.prefix(seconds * 16_000))))
        }
        let block = 1_600
        let longest = tracks.map(\.1.count).max() ?? 0
        let started = Date()
        var offset = 0
        while offset < longest {
            for (kind, samples) in tracks where offset < samples.count {
                let slice = samples[offset..<min(offset + block, samples.count)]
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(slice.count))!
                buffer.frameLength = AVAudioFrameCount(slice.count)
                slice.withUnsafeBufferPointer { src in
                    buffer.floatChannelData![0].update(from: src.baseAddress!, count: slice.count)
                }
                LiveAudioBus.shared.publish(kind, buffer)
            }
            offset += block
        }
        await live.stop()
        let (lines, now) = await live.snapshot()
        print(
            String(
                format: "replayed %.0fs in %.1fs · %d utterances (%d me, %d them)",
                Double(longest) / 16_000, Date().timeIntervalSince(started), lines.count,
                lines.filter { $0.speaker == "me" }.count, lines.filter { $0.speaker == "them" }.count))
        let durations = await LiveRefiner.shared.durations.sorted()
        if !durations.isEmpty {
            let pick = { (q: Double) in durations[min(durations.count - 1, Int(Double(durations.count) * q))] }
            print(
                String(
                    format: "re-pass: %d utterances · median %.2fs · p95 %.2fs · max %.2fs · %d kept draft",
                    durations.count, pick(0.5), pick(0.95), durations.last!,
                    lines.filter { $0.isFinal && !$0.refined }.count))
        }
        let them = lines.filter { $0.speaker == "them" }
        let voices = Dictionary(grouping: them.compactMap(\.voice), by: { $0 }).mapValues(\.count)
        if !voices.isEmpty {
            print(
                "voices: \(them.filter { $0.voice != nil }.count)/\(them.count) them-utterances labelled · "
                    + voices.sorted { $0.value > $1.value }.map { "\($0.key): \($0.value)" }.joined(separator: ", "))
        }
        let presets: [LiveAssistant.Preset?] = (preset ?? "").split(separator: ",").compactMap {
            switch $0 { case "recent": .recent; case "asks": .asksOfMe; default: nil }
        }
        let asks: [LiveAssistant.Preset?] = presets.isEmpty ? (ask || question != nil ? [nil] : []) : presets
        guard !asks.isEmpty else { return }
        let assistant = try LiveAssistant.fromConfig()
        for chosen in asks {
            let t0 = Date()
            let answer = try await assistant.ask(lines: lines, now: now, question: question, preset: chosen)
            print(String(format: "--- %@ (%.1fs) ---", chosen?.title ?? "assistant", Date().timeIntervalSince(t0)))
            print(answer)
        }
    }
}
