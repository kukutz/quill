import AppKit
import ApplicationServices
import ArgumentParser
import Foundation

/// Developer probe: once a second, walk the call app's accessibility tree
/// (Zoom, Telemost, Kontur Talk) and append what changed to `call-probe.log` in the
/// session folder, with session-relative times. Used to learn whether the
/// app marks who is speaking, so live voices could get account names.
///
/// Needs the Accessibility permission for quill (System Settings → Privacy &
/// Security → Accessibility). Everything stays in the session folder.
final class CallProbe: @unchecked Sendable {
    static let bundleIDs = ["us.zoom.xos", "ru.yandex.desktop.telemost", "kontur.talk"]

    private let url: URL
    private let apps: [String]
    private let queue = DispatchQueue(label: "quill.call-probe", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var handle: FileHandle?
    private var last: Set<String> = []
    private var started = Date()
    private var trustedLogged: Bool?
    private var webEnabled: Set<pid_t> = []
    nonisolated(unsafe) private static var prompted = false  // only touched on `queue`

    static let maxNodes = 4_000
    static let maxDepth = 30

    /// `only`: a part of the bundle id, to leave the other apps' windows out.
    init(file: URL, only: String? = nil) {
        url = file
        apps = Self.bundleIDs.filter { only == nil || $0.contains(only!) }
    }

    func start() {
        queue.async { [self] in
            started = Date()
            FileManager.default.createFile(
                atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            handle = try? FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
            write("# call probe · \(ISO8601DateFormatter().string(from: started))")
            if !AXIsProcessTrusted(), !Self.prompted {
                Self.prompted = true
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 1.0, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            write("# stopped")
            try? handle?.close()
            handle = nil
        }
    }

    // MARK: -

    private func tick() {
        let trusted = AXIsProcessTrusted()
        if trustedLogged != trusted {
            trustedLogged = trusted
            write(trusted ? "# accessibility: granted" : "# accessibility: NOT granted — nothing to read")
        }
        guard trusted else { return }
        var lines = Set<String>()
        var budget = Self.maxNodes
        for bundleID in apps {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
                let pid = app.processIdentifier
                let element = AXUIElementCreateApplication(pid)
                let short = bundleID.contains("zoom") ? "zoom" : bundleID.contains("talk") ? "talk" : "telemost"
                if short != "zoom", !webEnabled.contains(pid) {
                    // Chromium-based UIs expose web content only when asked.
                    AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                    AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                    webEnabled.insert(pid)
                }
                let windows: [AXUIElement] = Self.attribute(element, kAXWindowsAttribute) ?? []
                for (i, window) in windows.enumerated() {
                    walk(window, path: "\(short)/w\(i)", depth: 0, into: &lines, budget: &budget)
                }
            }
        }
        let t = String(format: "%.1f", Date().timeIntervalSince(started))
        let added = lines.subtracting(last).sorted()
        let removed = last.subtracting(lines).sorted()
        if !added.isEmpty || !removed.isEmpty {
            var chunk = ""
            for line in removed { chunk += "\(t) - \(line)\n" }
            for line in added { chunk += "\(t) + \(line)\n" }
            if budget <= 0 { chunk += "\(t) # node budget exhausted\n" }
            handle?.write(Data(chunk.utf8))
        }
        last = lines
    }

    private func walk(_ element: AXUIElement, path: String, depth: Int, into lines: inout Set<String>, budget: inout Int) {
        guard budget > 0, depth <= Self.maxDepth else { return }
        budget -= 1
        let role: String = Self.attribute(element, kAXRoleAttribute) ?? "?"
        if role == kAXMenuBarRole as String { return }
        var fields = ["role=\(role)"]
        for (key, name) in [
            (kAXSubroleAttribute, "sub"), (kAXTitleAttribute, "title"), (kAXDescriptionAttribute, "desc"),
            (kAXHelpAttribute, "help"), (kAXIdentifierAttribute, "id"), (kAXRoleDescriptionAttribute, "roledesc"),
        ] {
            if let text: String = Self.attribute(element, key), !text.isEmpty { fields.append("\(name)=\(Self.clip(text))") }
        }
        if let value = Self.valueText(element) { fields.append("value=\(value)") }
        if let selected: Bool = Self.attribute(element, kAXSelectedAttribute), selected { fields.append("selected") }
        if let frame = Self.frame(element) { fields.append("frame=\(frame)") }
        lines.insert("\(path) " + fields.joined(separator: " | "))
        let children: [AXUIElement] = Self.attribute(element, kAXChildrenAttribute) ?? []
        for (i, child) in children.enumerated() {
            walk(child, path: "\(path)/\(i)", depth: depth + 1, into: &lines, budget: &budget)
        }
    }

    private func write(_ line: String) {
        handle?.write(Data((line + "\n").utf8))
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    private static func valueText(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success, let value
        else { return nil }
        if let text = value as? String { return text.isEmpty ? nil : clip(text) }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func frame(_ element: AXUIElement) -> String? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
            AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
            let position, let size
        else { return nil }
        var point = CGPoint.zero
        var extent = CGSize.zero
        // swiftlint:disable:next force_cast
        AXValueGetValue(position as! AXValue, .cgPoint, &point)
        // swiftlint:disable:next force_cast
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return "\(Int(point.x)),\(Int(point.y)),\(Int(extent.width))x\(Int(extent.height))"
    }

    private static func clip(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 200 ? String(flat.prefix(200)) + "…" : flat
    }
}

/// One-off run of the probe from a terminal. macOS checks the Accessibility
/// permission of the app that launched it (e.g. Terminal), not quill's; run
/// it through launchd (`launchctl submit`) to use quill's own.
struct CallProbeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "call-probe",
        abstract: "Log the call app's accessibility tree changes for N seconds.",
        shouldDisplay: false
    )

    @Option(help: "Output file.")
    var out: String

    @Option(help: "How long to run, in seconds.")
    var seconds: Int = 120

    @Option(help: "Only the app whose bundle id has this in it, e.g. zoom.")
    var app: String?

    @Flag(help: "Only Zoom's meeting window, but every attribute of every element, next to who the screen shows as speaking.")
    var full = false

    @Flag(help: "Only who Telemost's window outlines as speaking.")
    var telemost = false

    @Flag(help: "The same for Kontur Talk.")
    var talk = false

    @Flag(help: "Only calls in browsers: who has the microphone open, and what is seen of meeting tabs.")
    var browsers = false

    func run() throws {
        let url = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
        if browsers {
            try BrowserProbe(file: url, only: app).run(seconds: seconds)
            print("wrote \(out)")
            return
        }
        if telemost || talk {
            _ = DispatchQueue.main.sync { MainActor.assumeIsolated { NSApplication.shared } }
            try Self.watch(talk ? .talk : .telemost, url, seconds: seconds)
            print("wrote \(out)")
            return
        }
        if full {
            // ScreenCaptureKit aborts without a window-server connection.
            _ = DispatchQueue.main.sync { MainActor.assumeIsolated { NSApplication.shared } }
            try FullProbe(file: url).run(seconds: seconds)
        } else {
            let probe = CallProbe(file: url, only: app)
            probe.start()
            Thread.sleep(forTimeInterval: TimeInterval(seconds))
            probe.stop()
        }
        print("wrote \(out)")
    }

    /// One line per change: time, cost of the reading, who is outlined.
    private static func watch(_ look: TileLook, _ url: URL, seconds: Int) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: url)
        let screen = TileScreen(look)
        let started = Date()
        var last = ""
        while Date().timeIntervalSince(started) < Double(seconds) {
            screen.refresh()
            Thread.sleep(forTimeInterval: 0.5)
            let shown = screen.latest.map { ($0.names.sorted() + Array(repeating: "?", count: $0.unread)).joined(separator: " + ") } ?? "unavailable"
            if shown != last {
                handle.write(Data(String(format: "%.1f\t%.0f ms\t%@\n", Date().timeIntervalSince(started), screen.lastCost, shown).utf8))
                last = shown
            }
        }
    }
}

/// Every attribute of every element of Zoom's meeting window, twice a
/// second, logging changes. Finds out whether Zoom exposes the speaker
/// anywhere, by lining the changes up with the green frame on screen.
private final class FullProbe {
    private let handle: FileHandle
    private var last: [String: String] = [:]
    /// Structure, not state; `AXFrame` repeats position and size.
    private static let skipped: Set<String> = [
        "AXParent", "AXChildren", "AXChildrenInNavigationOrder", "AXWindow", "AXTopLevelUIElement", "AXVisibleChildren",
        "AXContents", "AXTabs", "AXRows", "AXColumns", "AXPosition", "AXSize",
    ]

    init(file: URL) throws {
        FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        handle = try FileHandle(forWritingTo: file)
    }

    func run(seconds: Int) throws {
        let started = Date()
        let screen = ZoomScreen()
        log("# full probe · accessibility \(AXIsProcessTrusted()) · screen \(ZoomScreen.permitted)")
        while Date().timeIntervalSince(started) < Double(seconds) {
            let t = String(format: "%.1f", Date().timeIntervalSince(started))
            var now: [String: String] = [:]
            screen.refresh(ZoomWindow.read())
            now["screen speaker"] = screen.latest.map { $0.name ?? "none" } ?? "unavailable"
            if let element = ZoomWindow.element() {
                walk(element, path: "w", depth: 0, into: &now)
            } else {
                now["window"] = "absent"
            }
            for key in Set(now.keys).union(last.keys).sorted() where now[key] != last[key] {
                log("\(t) \(key) = \(now[key] ?? "(gone)")")
            }
            last = now
            Thread.sleep(forTimeInterval: 0.5)
        }
        log("# stopped")
    }

    private func walk(_ element: AXUIElement, path: String, depth: Int, into result: inout [String: String]) {
        guard depth <= 12, result.count < 20_000 else { return }
        var names: CFArray?
        AXUIElementCopyAttributeNames(element, &names)
        for name in (names as? [String]) ?? [] where !Self.skipped.contains(name) {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value else { continue }
            result["\(path) \(name)"] = String(String(describing: value).replacingOccurrences(of: "\n", with: " ").prefix(200))
        }
        var actions: CFArray?
        AXUIElementCopyActionNames(element, &actions)
        if let actions = actions as? [String], !actions.isEmpty { result["\(path) actions"] = actions.joined(separator: ",") }
        var children: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
        for (i, child) in ((children as? [AXUIElement]) ?? []).enumerated() {
            walk(child, path: "\(path)/\(i)", depth: depth + 1, into: &result)
        }
    }

    private func log(_ line: String) { handle.write(Data((line + "\n").utf8)) }
}
