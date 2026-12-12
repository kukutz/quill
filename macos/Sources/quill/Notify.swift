import Foundation

/// Best-effort user-visible notification. osascript keeps us free of
/// UserNotifications entitlement requirements (which need an app bundle).
/// `wait` blocks until osascript exits — needed right before process exit,
/// because launchd kills a finished job's whole process group.
func notifyUser(title: String, body: String, wait: Bool = false) {
    func quoted(_ s: String) -> String {
        "\""
            + s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    let script = "display notification \(quoted(body)) with title \(quoted(title))"
    let task = Process()
    task.launchPath = "/usr/bin/osascript"
    task.arguments = ["-e", script]
    try? task.run()
    if wait { task.waitUntilExit() }
}
