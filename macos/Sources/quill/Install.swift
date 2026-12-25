import ArgumentParser
import Foundation

/// Manage quill's LaunchAgent so it starts at login.
struct Install: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Install or remove the launch-at-login LaunchAgent."
    )

    @Flag(name: .long, help: "Start quill now and at every login.")
    var launchAtLogin: Bool = false

    @Flag(name: .long, help: "Remove the launch-at-login agent.")
    var uninstall: Bool = false

    func run() throws {
        if launchAtLogin == uninstall {
            FileHandle.standardError.write(
                Data(
                    "specify exactly one of --launch-at-login or --uninstall\n".utf8
                ))
            throw ExitCode(64)
        }
        let login = LoginAgent()
        if uninstall {
            guard login.isOn else {
                print("nothing to remove (no agent at \(login.plist.path))")
                return
            }
            _ = runLaunchctl(["bootout", "gui/\(getuid())", login.plist.path])
            try login.turnOff()
            print("✓ launch-at-login removed")
            return
        }

        try login.turnOn()
        // Best-effort bootstrap; ignore failure if already loaded.
        _ = runLaunchctl(["bootout", "gui/\(getuid())", login.plist.path])
        let result = runLaunchctl(["bootstrap", "gui/\(getuid())", login.plist.path])
        if result.status != 0 {
            FileHandle.standardError.write(
                Data(
                    "warning: launchctl bootstrap exited \(result.status):\n\(result.stderr)\n".utf8
                ))
        }
        print("✓ launch-at-login installed")
        print("  plist:  \(login.plist.path)")
        print("  binary: \(login.program.path)")
        print("  logs:   /tmp/quill.out.log, \(RunningCopy.log)")
    }

    private func runLaunchctl(_ args: [String]) -> (status: Int32, stderr: String) {
        let task = Process()
        task.launchPath = "/bin/launchctl"
        task.arguments = args
        let errPipe = Pipe()
        task.standardError = errPipe
        task.standardOutput = Pipe()
        do {
            try task.run()
        } catch {
            return (-1, "\(error)")
        }
        task.waitUntilExit()
        let err =
            String(
                data: errPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? ""
        return (task.terminationStatus, err)
    }
}

/// The LaunchAgent's file. A plain one rather than `SMAppService`: it works for
/// the bare binary as well as for Quill.app, and starts quill again if it
/// crashes. A change of the file alone counts from the next login.
struct LoginAgent {
    static let label = "com.digimata.quill"

    var plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    var program = Self.ownProgram()

    var isOn: Bool { FileManager.default.fileExists(atPath: plist.path) }

    func turnOn() throws {
        let contents: [String: Any] = [
            "Label": Self.label,
            "ProgramArguments": [program.path, "run"],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false] as [String: Any],
            "ProcessType": "Interactive",
            "StandardOutPath": "/tmp/quill.out.log",
            "StandardErrorPath": RunningCopy.log,
        ]
        try FileManager.default.createDirectory(
            at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: contents, format: .xml, options: 0)
            .write(to: plist, options: .atomic)
    }

    func turnOff() throws {
        if isOn { try FileManager.default.removeItem(at: plist) }
    }

    /// This very program, past the `quill` link on the PATH: macOS gives
    /// Quill.app its permissions only when it runs from inside the bundle.
    private static func ownProgram() -> URL {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    }
}
