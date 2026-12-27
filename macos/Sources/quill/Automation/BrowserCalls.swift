import AppKit
import ApplicationServices
import CryptoKit
import Foundation

/// A meeting open in a browser tab, told by its address.
struct BrowserMeeting: Hashable, Sendable {
    enum Site: String, Sendable, CaseIterable {
        case meet = "Google Meet"
        case zoom = "Zoom"
        case telemost = "Telemost"

        var service: CallService {
            switch self {
            case .meet: .meetWeb
            case .zoom: .zoomWeb
            case .telemost: .telemostWeb
            }
        }
    }

    let site: Site
    /// The meeting's code in the address.
    let code: String

    /// "https://meet.google.com/abc-defg-hij?authuser=0", also without the
    /// scheme, as address bars show it.
    static func parse(address: String) -> BrowserMeeting? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let url = URLComponents(string: text), let host = url.host?.lowercased() else { return nil }
        let path = url.path.split(separator: "/").map(String.init)
        if host == "meet.google.com" {
            guard let code = path.first, code.wholeMatch(of: /[a-z]{3}-[a-z]{4}-[a-z]{3}/) != nil else { return nil }
            return .init(site: .meet, code: code)
        }
        if host == "zoom.us" || host.hasSuffix(".zoom.us") {
            // app.zoom.us/wc/123456789/join, /wc/join/123456789: the web
            // client. /j/123456789 only hands the meeting to the Zoom app.
            guard path.first == "wc", let code = path.first(where: { $0.wholeMatch(of: /\d{9,12}/) != nil }) else { return nil }
            return .init(site: .zoom, code: code)
        }
        if host.hasPrefix("telemost."), host.contains("yandex") {
            guard path.count >= 2, path[0] == "j", path[1].allSatisfy(\.isNumber) else { return nil }
            return .init(site: .telemost, code: path[1])
        }
        return nil
    }

    /// Enough to tell two meetings apart in a log without writing the code.
    var tag: String {
        SHA256.hash(data: Data(code.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
    }
}

/// Browsers by bundle id. Chromium's helpers and installed web apps carry the
/// browser's id with a suffix, in Arc in another case; Safari's sound comes
/// from WebKit's process, Firefox's from its container.
enum Browser {
    static let safari = "com.apple.Safari"
    static let known = [
        "com.google.Chrome", "ru.yandex.desktop.yandex-browser", safari, "org.mozilla.firefox",
        "com.microsoft.edgemac", "company.thebrowser.Browser", "company.thebrowser.dia", "com.brave.Browser",
        "com.operasoftware.Opera", "com.operasoftware.OperaGX", "com.vivaldi.Vivaldi", "org.chromium.Chromium",
    ]

    /// With whatever else on this Mac is a browser on Chromium.
    static let all: [String] = {
        guard let page = URL(string: "https://meet.google.com/") else { return known }
        let others = NSWorkspace.shared.urlsForApplications(toOpen: page)
            .filter(isChromium).compactMap { Bundle(url: $0)?.bundleIdentifier }
        return known + Set(others).subtracting(known).sorted()
    }()

    /// Terminals and players open links too; Chromium's data file tells them apart.
    static func isChromium(_ app: URL) -> Bool {
        let frameworks = app.appending(path: "Contents/Frameworks")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: frameworks.path)) ?? []
        return names.contains {
            $0.hasSuffix(".framework")
                && FileManager.default.fileExists(atPath: frameworks.appending(path: "\($0)/Resources/icudtl.dat").path)
        }
    }

    static func of(bundleID: String, among browsers: [String] = all) -> String? {
        if bundleID == "com.apple.WebKit.GPU" { return safari }
        if bundleID == "org.mozilla.plugincontainer" { return "org.mozilla.firefox" }
        let id = bundleID.lowercased()
        return browsers.first { id == $0.lowercased() || id.hasPrefix($0.lowercased() + ".") }
    }
}

/// A meeting page in sight.
struct MeetingPage: Equatable, Sendable {
    enum State: Sendable {
        /// The way out is there, so the call is on.
        case inCall
        /// Only the way in: before joining, or after leaving. The page may
        /// hold the microphone and the sound just as in a call.
        case lobby
        /// Neither; Meet hides its buttons for seconds at a time.
        case unclear
    }

    let meeting: BrowserMeeting
    let state: State

    /// Buttons are named in the page's language: English and Russian.
    static func state(buttons: some Sequence<String>) -> State {
        var lobby = false
        // Telemost's side panel can hang up before one has joined.
        var panel = false
        var entrance = false
        for button in buttons {
            if button.lowercased().contains(/^\s*(завершить звонок|end call)\s*$/) {
                panel = true
            } else if leaves(button) {
                return .inCall
            }
            if joins(button) { lobby = true }
            if button.lowercased().contains(/^\s*(подключиться|join)\s*$/) { entrance = true }
        }
        if panel, !entrance { return .inCall }
        return lobby ? .lobby : .unclear
    }

    /// The way out, or, in Zoom, whose way out hides after seconds, the
    /// microphone button it has only in a call.
    static func leaves(_ button: String) -> Bool {
        button.lowercased().contains(
            /\b(leave (call|meeting)|end (call|meeting)|hang up|leave$)|^(un)?mute my microphone|покинуть|выйти из|^выйти$|завершить (звонок|встречу|конференцию)/)
    }

    static func joins(_ button: String) -> Bool {
        button.lowercased().contains(/\b(join|rejoin)\b|присоедин|подключиться|^войти|попросить/)
    }
}

/// Follows a call in a browser. The microphone alone doesn't tell a call: any
/// page may use it, and so does the screen before joining. A call starts when
/// a browser holds the microphone and shows a meeting page with the way out;
/// it goes on, whatever tab is in front, until the microphone is let go or the
/// page is back at the way in.
struct BrowserCallTracker {
    private(set) var call: (browser: String, identity: CallIdentity)?
    /// The page showed the way in since the call was last seen on.
    private var left = false

    /// `holding`: browsers with the microphone open and the process that has
    /// it. `pages`: what each shows right now; none when not in sight.
    mutating func observe(holding: [String: pid_t], pages: [String: [MeetingPage]]) -> CallIdentity? {
        if let call, let seen = pages[call.browser]?.filter({ $0.meeting.code == call.identity.meeting }), !seen.isEmpty {
            if seen.contains(where: { $0.state == .inCall }) {
                left = false
            } else if seen.contains(where: { $0.state == .lobby }) {
                left = true
            }
        }
        if let call, !left, holding[call.browser] != nil,
            !(pages[call.browser] ?? []).contains(where: { $0.state == .inCall && $0.meeting.code != call.identity.meeting })
        {
            return call.identity
        }
        for (browser, pid) in holding.sorted(by: { $0.key < $1.key }) {
            guard let page = pages[browser]?.first(where: { $0.state == .inCall }) else { continue }
            left = false
            // The browser's process can change within a call.
            if let call, call.browser == browser, call.identity.meeting == page.meeting.code { return call.identity }
            let identity = CallIdentity(service: page.meeting.site.service, processID: pid, meeting: page.meeting.code)
            call = (browser, identity)
            return identity
        }
        return nil
    }

    /// The call is over for good: the microphone in use again is something new.
    mutating func forget() {
        call = nil
        left = false
    }
}

/// Reads meeting pages off browsers' windows through accessibility: each
/// window's front tab, its address and, on a meeting page, its buttons.
/// Nothing is kept or logged.
final class BrowserPages: @unchecked Sendable {
    private let queue = DispatchQueue(label: "quill.browser-pages", qos: .utility)
    private let lock = NSLock()
    private var reading: (pages: [String: [MeetingPage]], at: Date)?
    private var busy = false
    private var idleSince: Date?
    /// Browsers asked to show their pages; only touched on `queue`.
    private var asked: Set<pid_t> = []
    private static let maxNodes = 5_000
    private static let restAfter: TimeInterval = 60

    /// The last reading, unless it's stale.
    var latest: [String: [MeetingPage]] {
        lock.withLock { reading.flatMap { Date().timeIntervalSince($0.at) < 4 ? $0.pages : nil } ?? [:] }
    }

    /// Start reading `browsers` unless a reading is running.
    func refresh(_ browsers: [String]) {
        let go = lock.withLock { () -> Bool in
            idleSince = nil
            guard !busy else { return false }
            busy = true
            return true
        }
        guard go else { return }
        // The workspace list also has web apps installed from the browser.
        let apps = browsers.map { browser in
            (browser, NSRunningApplication.runningApplications(withBundleIdentifier: browser).map(\.processIdentifier)
                + NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier?.hasPrefix(browser + ".app.") == true }
                .map(\.processIdentifier))
        }
        queue.async { [self] in
            var pages: [String: [MeetingPage]] = [:]
            if AXIsProcessTrusted() {
                for (browser, pids) in apps {
                    pages[browser] = pids.flatMap { pid in
                        let sight = Self.read(pid, safari: browser == Browser.safari)
                        if sight.hidden, asked.insert(pid).inserted {
                            Self.showPages(of: pid, true)
                            FileHandle.standardError.write(Data("browser calls: \(browser) hides its pages — asked to show them\n".utf8))
                        }
                        return sight.meetings
                    }
                }
            }
            lock.withLock {
                reading = (pages, Date())
                busy = false
            }
        }
    }

    /// No browser holds the microphone. After a while, let the browsers asked
    /// to show their pages stop: it costs them some work.
    func rest() {
        let now = Date()
        let due = lock.withLock { () -> Bool in
            guard let since = idleSince else {
                idleSince = now
                return false
            }
            guard now.timeIntervalSince(since) > Self.restAfter else { return false }
            idleSince = .distantFuture
            return true
        }
        guard due else { return }
        queue.async { [self] in
            for pid in asked { Self.showPages(of: pid, false) }
            asked = []
        }
    }

    /// What a browser's windows show.
    struct Sight {
        var windows = 0
        /// Windows whose page can be read, a meeting or not.
        var pages = 0
        var meetings: [MeetingPage] = []

        /// Chromium builds the accessibility tree of its pages only when
        /// something asks for it.
        var hidden: Bool { windows > 0 && pages == 0 }
    }

    static func read(_ pid: pid_t, safari: Bool) -> Sight {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        var sight = Sight(windows: windows.count)
        for window in windows {
            var budget = maxNodes
            var pages = 0
            if let meeting = page(in: window, safari: safari, depth: 0, budget: &budget, pages: &pages) { sight.meetings.append(meeting) }
            if pages > 0 { sight.pages += 1 }
        }
        return sight
    }

    /// The switch assistive apps use.
    static func showPages(of pid: pid_t, _ on: Bool) {
        AXUIElementSetAttributeValue(
            AXUIElementCreateApplication(pid), "AXEnhancedUserInterface" as CFString, on ? kCFBooleanTrue : kCFBooleanFalse)
    }

    /// The meeting page of a window, if its front tab is one. `pages` counts
    /// the pages met on the way.
    private static func page(in element: AXUIElement, safari: Bool, depth: Int, budget: inout Int, pages: inout Int) -> MeetingPage? {
        guard budget > 0, depth <= 40 else { return nil }
        budget -= 1
        switch attribute(element, kAXRoleAttribute) as String? {
        case "AXWebArea":
            guard let address = (attribute(element, kAXURLAttribute) as URL?)?.absoluteString, !address.isEmpty else { return nil }
            pages += 1
            guard let meeting = BrowserMeeting.parse(address: address) else { return nil }
            var buttons: [String] = []
            collect(element, depth: 0, budget: &budget, into: &buttons)
            return MeetingPage(meeting: meeting, state: MeetingPage.state(buttons: buttons))
        // A strip of thousands of tabs takes seconds and holds up the browser.
        // Safari keeps the page itself inside the tab group.
        case kAXTabGroupRole where !safari: return nil
        case kAXRadioButtonRole, "AXTab", kAXMenuBarRole, kAXToolbarRole: return nil
        default: break
        }
        var children: [AXUIElement] = attribute(element, kAXChildrenAttribute) ?? []
        if children.count > 3, children.prefix(3).contains(where: { isTab($0) }) {
            guard safari else { return nil }
            // The page can only be next to the strip.
            children = Array(children.prefix(3) + children.suffix(3))
        }
        for child in children {
            if let found = page(in: child, safari: safari, depth: depth + 1, budget: &budget, pages: &pages) { return found }
        }
        return nil
    }

    private static func isTab(_ element: AXUIElement) -> Bool {
        [kAXRadioButtonRole, "AXTab"].contains((attribute(element, kAXRoleAttribute) as String?) ?? "")
    }

    /// Names of the page's buttons, up to the one that leaves the call.
    private static func collect(_ element: AXUIElement, depth: Int, budget: inout Int, into buttons: inout [String]) {
        guard budget > 0, depth <= 60 else { return }
        budget -= 1
        if (attribute(element, kAXRoleAttribute) as String?) == kAXButtonRole {
            for name in [attribute(element, kAXTitleAttribute) as String?, attribute(element, kAXDescriptionAttribute)] {
                guard let name, !name.isEmpty, name.count < 80 else { continue }
                buttons.append(name)
                if MeetingPage.leaves(name) { budget = 0 }
            }
            return
        }
        let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) ?? []
        for child in children { collect(child, depth: depth + 1, budget: &budget, into: &buttons) }
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
