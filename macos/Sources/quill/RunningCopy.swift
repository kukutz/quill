import AppKit
import Foundation

/// One quill at a time: two would record every call twice. A copy started
/// while another runs asks that one to show itself and quits.
enum RunningCopy {
    static let log = "/tmp/quill.err.log"
    private static let show = Notification.Name("com.digimata.quill.show")
    nonisolated(unsafe) private static var lock: Int32 = -1  // set once, at startup

    /// Whether this is the only copy. The system lets go of the lock with the
    /// process, however it ends.
    static func claim(file: URL = defaultFile) -> Bool {
        // Not for the programs quill starts, which may outlive it.
        let descriptor = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        // Better two copies than none.
        guard descriptor >= 0 else { return true }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return false
        }
        lock = descriptor
        return true
    }

    private static let defaultFile = FileManager.default.temporaryDirectory.appendingPathComponent("com.digimata.quill.lock")

    static func askToShow() {
        DistributedNotificationCenter.default().postNotificationName(show, object: nil, deliverImmediately: true)
    }

    /// Opened by its icon: no arguments, and no terminal to talk to.
    static func isOpenedByIcon(
        bundle: String = Bundle.main.bundlePath, arguments: Int = CommandLine.arguments.count,
        terminal: Bool = isatty(STDERR_FILENO) == 1
    ) -> Bool {
        bundle.hasSuffix(".app") && arguments == 1 && !terminal
    }

    /// Answers a click on the icon of the running app, and other copies.
    @MainActor
    final class Delegate: NSObject, NSApplicationDelegate {
        private let onShow: @MainActor () -> Void

        init(onShow: @escaping @MainActor () -> Void) {
            self.onShow = onShow
            super.init()
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(asked), name: RunningCopy.show, object: nil, suspensionBehavior: .deliverImmediately)
        }

        @objc private func asked() { onShow() }

        func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
            onShow()
            return false
        }
    }
}
