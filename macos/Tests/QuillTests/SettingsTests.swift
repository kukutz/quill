import AppKit
import Foundation
import SwiftUI
import Testing

@testable import quill

/// Runs `body` with a config file of its own, holding `json` if given.
private func withConfig<R>(_ json: String? = nil, _ body: (URL) throws -> R) throws -> R {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quill-config-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("config.json")
    if let json { try Data(json.utf8).write(to: url) }
    return try Config.$path.withValue(url) { try body(url) }
}

@Suite("Defaults without a config")
struct DefaultsTests {
    /// Nothing that watches calls, reads the screen, sends text anywhere or
    /// stops a recording is on unless the user asked for it.
    @Test func everythingOptionalIsOff() throws {
        try withConfig { _ in
            #expect(!Config.zoomAutoRecordEnabled())
            #expect(!Config.telemostAutoRecordEnabled())
            #expect(!Config.talkAutoRecordEnabled())
            #expect(!Config.browserAutoRecordEnabled())
            #expect(!Config.callNamesEnabled())
            #expect(!Config.callNamesFromScreen())
            #expect(!Config.liveEnabled())
            #expect(!Config.liveRememberVoices())
            #expect(!Config.callProbe())
            #expect(!Config.diarizationEnabled())
            #expect(!Config.micVoiceProcessing())
            #expect(Config.preferredInput() == nil)
            #expect(Config.autoStopSilenceMinutes() == 0)
            #expect(Config.autoStopMaxHours() == 0)
            #expect(Config.onStop() == nil)
            #expect(Config.uiLanguage() == .en)
        }
    }

    @Test func whisperIsTheDefaultEngine() throws {
        try withConfig { _ in
            #expect(Config.transcriptionEnabled())
            #expect(Config.transcriptionEngine() == "whisper")
        }
    }

    @Test func assistantGoesNowhereUntilConfigured() throws {
        try withConfig(#"{"live": {"enabled": true, "assist": {"enabled": true}}}"#) { _ in
            #expect(Config.assistEnabled())
            #expect(Config.assistEndpoint() == nil)
            #expect(Config.assistModel() == nil)
            #expect(Config.assistAuthScheme() == "Bearer")
            #expect(throws: LiveAssistant.AssistError.self) { try LiveAssistant.fromConfig() }
        }
        try withConfig(#"{"live": {"assist": {"endpoint": "file:///etc/hosts", "model": "m"}}}"#) { _ in
            #expect(Config.assistEndpoint() == nil)
        }
        try withConfig(#"{"live": {"assist": {"endpoint": "http://localhost:11434/v1/chat/completions", "model": "m"}}}"#) { _ in
            let assistant = try LiveAssistant.fromConfig()
            #expect(assistant.isLocal)
        }
        try withConfig(#"{"live": {"assist": {"endpoint": "https://example.com/v1/chat/completions", "model": "m"}}}"#) { _ in
            let assistant = try LiveAssistant.fromConfig()
            #expect(!assistant.isLocal)
        }
    }
}

@Suite("Config file")
struct ConfigFileTests {
    @Test func changesOneValueAndKeepsTheRest() throws {
        try withConfig(#"{"mine": [1, 2], "live": {"enabled": true, "own": "x"}}"#) { url in
            try ConfigFile().set("live.assist.model", to: "m")
            try ConfigFile().set("live.enabled", to: false)
            let json = try ConfigFile().read()
            let live = json["live"] as? [String: Any]
            #expect(json["mine"] as? [Int] == [1, 2])
            #expect(live?["own"] as? String == "x")
            #expect(live?["enabled"] as? Bool == false)
            #expect((live?["assist"] as? [String: Any])?["model"] as? String == "m")
            // Removing the last value removes its empty section.
            try ConfigFile().set("live.assist.model", to: nil)
            let left = try ConfigFile().read()["live"] as? [String: Any]
            #expect(left?["assist"] == nil)
            #expect(url.lastPathComponent == "config.json")
        }
    }

    @Test func createsTheFileAndRefusesABrokenOne() throws {
        try withConfig { url in
            try ConfigFile().set("ui_language", to: "ru")
            #expect(Config.uiLanguage() == .ru)
            try Data("{ oops".utf8).write(to: url)
            #expect(throws: ConfigFile.Problem.self) { try ConfigFile().set("ui_language", to: "en") }
            #expect(try String(contentsOf: url, encoding: .utf8) == "{ oops")
        }
    }

    @Test func writesThroughALink() throws {
        try withConfig { url in
            let real = url.deletingLastPathComponent().appendingPathComponent("dotfile.json")
            try Data("{}".utf8).write(to: real)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: real)
            try ConfigFile().set("on_stop", to: "x")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == real.path)
            #expect(try String(contentsOf: real, encoding: .utf8).contains("on_stop"))
        }
    }

    @Test func aNewEngineDropsAModelItDoesNotKnow() throws {
        try withConfig(#"{"transcription": {"engine": "parakeet", "model": "v3"}}"#) { _ in
            try ConfigFile().chooseEngine("whisper")
            #expect(Config.transcriptionEngine() == "whisper")
            #expect(Config.transcriptionModel() == nil)
            try ConfigFile().set("transcription.model", to: "large-v3")
            try ConfigFile().chooseEngine("whisper")
            #expect(Config.transcriptionModel() == "large-v3")
            // A model of one's own stays too, until another engine is chosen.
            try ConfigFile().set("transcription.model", to: "/models/mine")
            try ConfigFile().chooseEngine("whisper")
            #expect(Config.transcriptionModel() == "/models/mine")
            try ConfigFile().chooseModel(engine: "gigaam", value: "")
            #expect(Config.transcriptionEngine() == "gigaam")
            #expect(Config.transcriptionModel() == nil)
        }
    }
}

@Suite("Assistant token")
struct AssistTokenTests {
    @Test func isQuotedForTheSecurityTool() {
        let command = AssistToken.storeCommand(#"a"b\c"#, service: "s")
        #expect(command?.contains(#"-w "a\"b\\c""#) == true)
        #expect(command?.hasSuffix("\n") == true)
        // A line break would end the command and start another.
        #expect(AssistToken.storeCommand("a\nb", service: "s") == nil)
        #expect(AssistToken.storeCommand("a b", service: "s") == nil)
        #expect(AssistToken.storeCommand("", service: "s") == nil)
    }
}

@Suite("GigaAM setup")
struct GigaAMInstallerTests {
    /// A server's worth of small files on disk, fetched by file URL.
    private func withFiles(_ body: (URL, URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quill-gigaam-\(UUID().uuidString)")
        let (source, target) = (dir.appendingPathComponent("source"), dir.appendingPathComponent("models"))
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await body(source, target)
    }

    private func item(_ file: URL, name: String, sha256: String? = nil, archived: Bool = false) throws -> GigaAMInstaller.Item {
        let bytes = try Data(contentsOf: file).count
        return .init(
            name: name, source: file, bytes: Int64(bytes), sha256: try sha256 ?? GigaAMInstaller.sha256(of: file),
            archived: archived)
    }

    @Test func installsPlainAndArchivedFiles() async throws {
        try await withFiles { source, target in
            let plain = source.appendingPathComponent("model.onnx")
            try Data(repeating: 7, count: 300_000).write(to: plain)
            let lib = source.appendingPathComponent("pack/lib", isDirectory: true)
            try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
            try Data("library".utf8).write(to: lib.appendingPathComponent("lib.1.dylib"))
            try FileManager.default.createSymbolicLink(
                atPath: lib.appendingPathComponent("lib.dylib").path, withDestinationPath: "lib.1.dylib")
            let archive = source.appendingPathComponent("pack.tgz")
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-czf", archive.path, "-C", source.path, "pack"]
            try tar.run()
            tar.waitUntilExit()

            let installer = GigaAMInstaller(
                directory: target,
                items: [try item(plain, name: "model.onnx"), try item(archive, name: "lib.1.dylib", archived: true)])
            #expect(installer.missing.count == 2)
            try await installer.install()
            #expect(installer.missing.isEmpty)
            #expect(try String(contentsOf: target.appendingPathComponent("lib.1.dylib"), encoding: .utf8) == "library")
            // Nothing but the files themselves is left behind.
            #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).sorted() == ["lib.1.dylib", "model.onnx"])
        }
    }

    @Test func discardsAFileThatIsNotTheExpectedOne() async throws {
        try await withFiles { source, target in
            let file = source.appendingPathComponent("model.onnx")
            try Data("tampered".utf8).write(to: file)
            let installer = GigaAMInstaller(
                directory: target, items: [try item(file, name: "model.onnx", sha256: String(repeating: "0", count: 64))])
            await #expect(throws: GigaAMInstaller.Failure.self) { try await installer.install() }
            #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        }
    }

    @Test func coversEveryFileTheEngineNeeds() {
        #expect(Set(GigaAMInstaller.items.map(\.name)) == Set(GigaAM.files))
        for item in GigaAMInstaller.items {
            #expect(item.source.scheme == "https")
            #expect(item.sha256.count == 64)
        }
    }
}

@Suite("Settings window")
@MainActor
struct SettingsWindowTests {
    /// Never the real library: its names would end up in the pictures.
    private func library(_ config: URL) -> VoiceProfileStore {
        VoiceProfileStore(url: config.deletingLastPathComponent().appendingPathComponent("voices/voiceprints.json"))
    }

    @Test func listsRenamesAndDeletesSavedVoices() throws {
        try withConfig { url in
            let library = library(url)
            let anna = try library.add(name: "Anna", embeddings: [[Float](repeating: 1, count: 256)])
            try library.add(name: "Boris", embeddings: [[Float](repeating: -1, count: 256)])
            let store = SettingsStore(file: ConfigFile(url: url), library: library)
            store.refresh()
            #expect(store.voices.map(\.name) == ["Anna", "Boris"])
            store.renameVoice(anna.id, to: "boris")
            #expect(store.problem != nil)
            store.renameVoice(anna.id, to: "Clara")
            #expect(store.problem == nil)
            #expect(store.voices.map(\.name) == ["Boris", "Clara"])
            store.removeVoice(anna.id)
            #expect(try library.load().profiles.map(\.name) == ["Boris"])
        }
    }

    @Test func namesAreSplitByComma() {
        #expect(SettingsView.list(" Ann,  Annie ,") == ["Ann", "Annie"])
        #expect(SettingsView.list("  ") == nil)
    }

    @Test func aSwitchWritesTheFile() throws {
        try withConfig { url in
            let store = SettingsStore(file: ConfigFile(url: url), library: library(url))
            var changes = 0
            store.onChange = { changes += 1 }
            let live = store.binding("live.enabled", Config.liveEnabled)
            #expect(!live.wrappedValue)
            live.wrappedValue = true
            #expect(live.wrappedValue)
            #expect(changes == 1)
            try Data("{".utf8).write(to: url)
            live.wrappedValue = false
            #expect(changes == 1)
            #expect(store.problem != nil)
        }
    }

    /// Every pane lays out in both languages. With `QUILL_SNAPSHOTS=<folder>`
    /// the pictures are kept, to look at them.
    @Test(arguments: UILanguage.allCases) func everyPaneDraws(_ language: UILanguage) throws {
        let everything = """
            {"auto_record": {"zoom": true}, "call_names": {"enabled": true, "my_name": "Ann Lee"},
             "live": {"enabled": true, "assist": {"enabled": true, "endpoint": "https://example.com/v1/chat/completions"}},
             "diarization": {"enabled": true}, "auto_stop": {"silence_minutes": 15}, "transcription": {"engine": "gigaam"},
             "preferred_input": "built-in"}
            """
        let own = #"{"transcription": {"model": "someone/their-models/whisper-fine-tuned"}}"#
        for (state, json) in [("defaults", "{}"), ("all", everything), ("own", own)] {
            try withConfig(json) { url in
                if state == "all" {
                    try library(url).add(name: "Anna", embeddings: [[Float](repeating: 1, count: 256)])
                    try library(url).add(name: "Boris", embeddings: [[Float](repeating: -1, count: 256)])
                }
                try UILanguage.$forced.withValue(language) {
                    for pane in SettingsView.Pane.allCases {
                        let store = SettingsStore(file: ConfigFile(url: url), library: library(url))
                        store.refresh()
                        let view = NSHostingView(rootView: SettingsView(store: store, pane: pane))
                        let window = NSWindow(
                            contentRect: NSRect(x: 0, y: 0, width: 620, height: 760), styleMask: [.titled], backing: .buffered,
                            defer: false)
                        window.contentView = view
                        view.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                        #expect(view.fittingSize.width > 0)
                        guard let folder = ProcessInfo.processInfo.environment["QUILL_SNAPSHOTS"],
                            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                        else { continue }
                        view.cacheDisplay(in: view.bounds, to: bitmap)
                        try bitmap.representation(using: .png, properties: [:])?.write(
                            to: URL(fileURLWithPath: folder).appendingPathComponent("\(language)-\(state)-\(pane).png"))
                    }
                }
            }
        }
    }
}
