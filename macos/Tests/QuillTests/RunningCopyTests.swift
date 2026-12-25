import Foundation
import Testing

@testable import quill

@Suite("Starting quill")
struct RunningCopyTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("quill-start-\(UUID().uuidString)")

    @Test func onlyOneCopyRuns() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("lock")
        #expect(RunningCopy.claim(file: file))
        #expect(!RunningCopy.claim(file: file))
    }

    @Test func aClickIsToldFromATerminalAndFromLogin() {
        #expect(RunningCopy.isOpenedByIcon(bundle: "/Applications/Quill.app", arguments: 1, terminal: false))
        #expect(!RunningCopy.isOpenedByIcon(bundle: "/Applications/Quill.app", arguments: 1, terminal: true))
        #expect(!RunningCopy.isOpenedByIcon(bundle: "/Applications/Quill.app", arguments: 2, terminal: false))
        #expect(!RunningCopy.isOpenedByIcon(bundle: "/usr/local/bin", arguments: 1, terminal: false))
    }

    @Test func openingAtLoginIsAFileThatNamesTheProgram() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let agent = LoginAgent(
            plist: folder.appendingPathComponent("agents/quill.plist"),
            program: URL(fileURLWithPath: "/Applications/Quill.app/Contents/MacOS/quill"))
        #expect(!agent.isOn)
        try agent.turnOn()
        #expect(agent.isOn)
        let contents = try PropertyListSerialization.propertyList(from: Data(contentsOf: agent.plist), format: nil) as? [String: Any]
        #expect(contents?["ProgramArguments"] as? [String] == ["/Applications/Quill.app/Contents/MacOS/quill", "run"])
        try agent.turnOff()
        try agent.turnOff()
        #expect(!agent.isOn)
    }
}
