import AppKit
import ApplicationServices
import Foundation

/// Developer probe (`quill call-probe --browsers`): once a second, what
/// macOS shows of calls in browsers — who has the microphone and the sound
/// open, and, only while a browser has the microphone (and a little after),
/// what its windows, address bars and tab strips say of meeting pages.
/// Other pages are only counted, never named; meeting codes are hashed.
final class BrowserProbe {
    private let handle: FileHandle
    private let browsers: [String]
    private var last: [String: String] = [:]
    /// Until when each browser is worth reading.
    private var watched: [String: Date] = [:]
    /// Strips can hold a thousand tabs, so they are read less often.
    private var strips: [String: (at: Date, lines: [String: String])] = [:]
    private static let keepWatching: TimeInterval = 90
    private static let stripEvery: TimeInterval = 5
    private static let longStrip = 100

    /// `only`: a part of the bundle id.
    init(file: URL, only: String? = nil) throws {
        browsers = Browser.all.filter { only == nil || $0.contains(only!) }
        FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        handle = try FileHandle(forWritingTo: file)
    }

    func run(seconds: Int) {
        let started = Date()
        log("# browser probe · \(ISO8601DateFormatter().string(from: started)) · accessibility \(AXIsProcessTrusted())")
        if AXIsProcessTrusted() { survey() }
        while Date().timeIntervalSince(started) < Double(seconds) {
            let begun = Date()
            var now: [String: String] = [:]
            for process in AudioProcess.all() where process.input || process.output {
                guard let browser = Browser.of(bundleID: process.bundleID), browsers.contains(browser) else { continue }
                now["audio \(process.bundleID) \(process.pid)"] = (process.input ? "mic " : "") + (process.output ? "sound" : "")
                if process.input { watched[browser] = begun.addingTimeInterval(Self.keepWatching) }
            }
            for (browser, until) in watched where until > begun {
                // The workspace list also has installed web apps, but only the
                // lookup by id is fresh without a main run loop.
                let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier?.hasPrefix(browser + ".app.") == true }
                    + NSRunningApplication.runningApplications(withBundleIdentifier: browser)
                for app in apps where !app.isTerminated { read(app, into: &now) }
            }
            let time = DateFormatter.localizedString(from: begun, dateStyle: .none, timeStyle: .medium)
            for key in Set(now.keys).union(last.keys).sorted() where now[key] != last[key] {
                log("\(time) \(key) = \(now[key] ?? "(gone)")")
            }
            last = now
            let cost = Date().timeIntervalSince(begun)
            if cost > 0.3 { log("\(time) # slow reading: \(Int(cost * 1000)) ms") }
            Thread.sleep(forTimeInterval: max(0.2, 1 - cost))
        }
        log("# stopped")
    }

    /// How many windows of each running browser have a readable page, and, where
    /// none has, whether asking for them helps.
    private func survey() {
        log("# looked for: \(browsers.joined(separator: " "))")
        for browser in browsers {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: browser) {
                let pid = app.processIdentifier
                // From the state a browser is in when nothing has asked.
                BrowserPages.showPages(of: pid, false)
                Thread.sleep(forTimeInterval: 2)
                var sight = BrowserPages.read(pid, safari: browser == Browser.safari)
                log("# \(browser): \(sight.pages) readable pages in \(sight.windows) windows")
                outline(pid)
                guard sight.hidden else { continue }
                BrowserPages.showPages(of: pid, true)
                let asked = Date()
                while sight.hidden, Date().timeIntervalSince(asked) < 10 {
                    Thread.sleep(forTimeInterval: 0.5)
                    sight = BrowserPages.read(pid, safari: browser == Browser.safari)
                }
                log("# \(browser): asked, \(sight.pages) readable after \(Int(Date().timeIntervalSince(asked) * 1000)) ms")
                BrowserPages.showPages(of: pid, false)
            }
        }
    }

    /// The shape of each window, roles only.
    private func outline(_ pid: pid_t) {
        var windows: CFTypeRef?
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
        for (i, window) in ((windows as? [AXUIElement]) ?? []).enumerated() {
            var minimized: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized)
            var roles: [String: Int] = [:]
            var web = "no page"
            var budget = 400
            let begun = Date()
            func visit(_ element: AXUIElement, _ depth: Int) {
                guard budget > 0, depth < 25 else { return }
                budget -= 1
                let role = text(element, kAXRoleAttribute) ?? "?"
                roles[role, default: 0] += 1
                var value: CFTypeRef?
                if role == "AXWebArea" {
                    let status = AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &value)
                    let scheme = (value as? URL)?.scheme ?? "none"
                    web = "page at \(depth), address \(status.rawValue) \(scheme)"
                    return
                }
                AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
                let children = (value as? [AXUIElement]) ?? []
                for child in children.prefix(12) { visit(child, depth + 1) }
            }
            visit(window, 0)
            let shape = roles.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " ")
            log("#   w\(i) minimized \((minimized as? NSNumber)?.intValue ?? -1) · \(web) · \(Int(Date().timeIntervalSince(begun) * 1000)) ms · \(shape)")
        }
    }

    private func read(_ app: NSRunningApplication, into now: inout [String: String]) {
        let id = app.bundleIdentifier ?? "?"
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        var windows: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &windows)
        now["\(id) windows"] = status == .success ? "\((windows as? [AXUIElement])?.count ?? 0)" : "error \(status.rawValue)"
        for (i, window) in ((windows as? [AXUIElement]) ?? []).enumerated() {
            let name = "\(id) w\(i)"
            if let title = text(window, kAXTitleAttribute), let shown = Self.masked(title) { now["\(name) title"] = shown }
            var budget = 1_500
            var strip: [AXUIElement] = []
            walk(window, name: name, depth: 0, inPage: false, budget: &budget, strip: &strip, into: &now)
            if budget <= 0 { now["\(name) tree"] = "too big" }
            guard !strip.isEmpty else { continue }
            // Reading thousands of tabs takes seconds and holds up the browser.
            guard strip.count <= Self.longStrip else {
                now["\(name) tabs"] = "too many to read"
                continue
            }
            if let known = strips[name], Date().timeIntervalSince(known.at) < Self.stripEvery {
                now.merge(known.lines) { $1 }
            } else {
                let lines = read(strip: strip, name: name)
                strips[name] = (Date(), lines)
                now.merge(lines) { $1 }
            }
        }
    }

    private func read(strip: [AXUIElement], name: String) -> [String: String] {
        let begun = Date()
        var lines: [String: String] = [:]
        for tab in strip {
            guard let title = text(tab, kAXTitleAttribute) ?? text(tab, kAXDescriptionAttribute), let shown = Self.masked(title) else { continue }
            let more = [text(tab, kAXDescriptionAttribute), text(tab, kAXHelpAttribute), text(tab, kAXValueDescriptionAttribute)]
                .compactMap { $0 }.filter { $0 != title }.compactMap(Self.masked)
            var selected: CFTypeRef?
            AXUIElementCopyAttributeValue(tab, kAXValueAttribute as CFString, &selected)
            lines["\(name) tab \(([shown] + more).joined(separator: " ¦ "))"] = "selected \((selected as? NSNumber)?.stringValue ?? "?")"
        }
        lines["\(name) tabs"] = "\(strip.count)"
        let cost = Date().timeIntervalSince(begun)
        if cost > 0.2 { log("# reading \(strip.count) tabs took \(Int(cost * 1000)) ms") }
        return lines
    }

    private func walk(
        _ element: AXUIElement, name: String, depth: Int, inPage: Bool, budget: inout Int, strip: inout [AXUIElement],
        into now: inout [String: String]
    ) {
        guard budget > 0, depth <= 40 else { return }
        budget -= 1
        let role = text(element, kAXRoleAttribute) ?? "?"
        var inPage = inPage
        switch role {
        case kAXMenuBarRole: return
        case "AXWebArea":
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &value)
            guard let address = (value as? URL)?.absoluteString, let meeting = BrowserMeeting.parse(address: address) else { return }
            now["\(name) page"] = "\(meeting.site.rawValue) \(meeting.tag)"
            inPage = true
        case kAXTextFieldRole, kAXComboBoxRole:
            if !inPage, let value = text(element, kAXValueAttribute), let meeting = BrowserMeeting.parse(address: value) {
                now["\(name) address"] = "\(meeting.site.rawValue) \(meeting.tag)"
            }
        case kAXButtonRole where inPage:
            let said = [text(element, kAXTitleAttribute), text(element, kAXDescriptionAttribute)].compactMap { $0 }.joined(separator: " ")
            if said.count < 60, said.lowercased().contains(/leave|join|покинуть|выйти|войти|присоедин|подключ|завершить|mute|микрофон|microphone/) {
                now["\(name) button \(said)"] = "shown"
            }
            return
        default: break
        }
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        let children = (value as? [AXUIElement]) ?? []
        // Tabs are siblings: one look at the first few tells a strip.
        if !inPage, children.prefix(3).contains(where: { [kAXRadioButtonRole, "AXTab"].contains(text($0, kAXRoleAttribute) ?? "") }) {
            strip += children
            return
        }
        for child in children {
            walk(child, name: name, depth: depth + 1, inPage: inPage, budget: &budget, strip: &strip, into: &now)
        }
    }

    /// A title only when it is a meeting page's, with codes and long numbers
    /// hidden; for others, only that the tab strip says they are recording.
    static func masked(_ title: String) -> String? {
        let low = title.lowercased()
        guard low.contains(/^\W*(google )?meet($| ?[:–—-])|zoom|telemost|телемост/) else {
            return low.contains(/microphone recording|camera recording|using (your )?(microphone|camera)|использует (микрофон|камеру)|запись с (микрофона|камеры)/)
                ? "(another page) uses microphone or camera" : nil
        }
        return title.replacing(/[a-z]{3}-[a-z]{4}-[a-z]{3}/, with: "<code>").replacing(/\d{6,}/, with: "<number>")
    }

    private func text(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
            let text = value as? String, !text.isEmpty
        else { return nil }
        return text
    }

    private func log(_ line: String) { handle.write(Data((line + "\n").utf8)) }
}
