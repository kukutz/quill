import AppKit

/// Status bar item in the top-right of the menu bar. Shows recording state at
/// a glance and provides the only persistent control surface for the daemon
/// (since we run as `.accessory` — no dock icon, no main window).
///
/// The menu is never touched while it is open unless the recording state
/// itself changes. Rewriting items once a second (elapsed counter, tint,
/// hidden lines) makes AppKit re-lay out the open menu and drop the
/// highlighted item; a trackpad tap has no pointer movement to restore it, so
/// the click selected nothing and only key equivalents worked.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    /// What the menu communicates about capture. Recovering and degraded are
    /// distinct from healthy recording so a user glancing mid-meeting can see
    /// that something happened; elapsed time stays visible in every recording
    /// state.
    enum Display: Equatable {
        case idle
        case recording(elapsed: String)
        case recovering(track: String, elapsed: String)
        case degraded(track: String, elapsed: String)
    }

    private let statusItem: NSStatusItem
    private let stateLabel: NSMenuItem
    private let warningLabel: NSMenuItem
    private let transcriptionLabel: NSMenuItem
    private let toggleItem: NSMenuItem
    private let openFolderItem: NSMenuItem
    private let settingsItem: NSMenuItem
    private let quitItem: NSMenuItem
    private var liveItems: [NSMenuItem] = []
    private var menuIsOpen = false
    private var shown: (display: Display, signalWarning: Bool)?
    private var latest: (display: Display, signalWarning: Bool) = (.idle, false)
    private var shownTranscription: String??
    private var latestTranscription: String?

    var onToggle: (() -> Void)?
    var onOpenFolder: (() -> Void)?
    var onSettings: (() -> Void)?
    var onQuit: (() -> Void)?
    var onToggleLive: (() -> Void)?
    var onAsk: (() -> Void)?

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        menu.autoenablesItems = false

        stateLabel = NSMenuItem(title: "idle", action: nil, keyEquivalent: "")
        stateLabel.isEnabled = false
        menu.addItem(stateLabel)

        warningLabel = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        warningLabel.isEnabled = false
        warningLabel.isHidden = true
        menu.addItem(warningLabel)

        transcriptionLabel = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        transcriptionLabel.isEnabled = false
        transcriptionLabel.isHidden = true
        menu.addItem(transcriptionLabel)

        menu.addItem(.separator())

        toggleItem = NSMenuItem(
            title: "",
            action: #selector(toggleClicked),
            keyEquivalent: "r"
        )
        menu.addItem(toggleItem)

        openFolderItem = NSMenuItem(
            title: "",
            action: #selector(openFolderClicked),
            keyEquivalent: "o"
        )
        menu.addItem(openFolderItem)

        menu.addItem(.separator())

        settingsItem = NSMenuItem(title: "", action: #selector(settingsClicked), keyEquivalent: ",")
        menu.addItem(settingsItem)

        quitItem = NSMenuItem(
            title: "",
            action: #selector(quitClicked),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)

        super.init()
        for item in [toggleItem, openFolderItem, settingsItem, quitItem] {
            item.target = self
        }

        menu.delegate = self
        statusItem.menu = menu

        if let button = statusItem.button {
            let image = Self.featherImage()
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeft
        }
        relabel()
    }

    /// Put the titles in the current interface language.
    func relabel() {
        openFolderItem.title = tr("Open recordings folder", "Открыть папку записей")
        settingsItem.title = tr("Settings…", "Настройки…")
        quitItem.title = tr("Quit quill", "Выйти из quill")
        shown = nil
        apply(latest.display, signalWarning: latest.signalWarning)
    }

    /// Reflect capture state in the icon tint and menu item titles. The menu
    /// bar shows only the feather (red while healthy, orange while capture is
    /// recovering or lost); the elapsed counter lives in the menu's state
    /// label. Call once a second while recording and on every status change.
    /// `signalWarning` is a secondary diagnostic (exact digital silence on a
    /// track that is still delivering callbacks) — its own line, never the
    /// same visual state as stopped callbacks.
    func update(_ display: Display, signalWarning: Bool = false) {
        latest = (display, signalWarning)
        // While the menu is open, only a change of recording state (start,
        // stop, recovery) is applied; elapsed ticks wait for it to close.
        if menuIsOpen, let shown, Self.sameState(shown.display, display),
            shown.signalWarning == signalWarning
        {
            return
        }
        apply(display, signalWarning: signalWarning)
    }

    /// Show transcription progress/failure as a second status line in the
    /// menu; nil hides it. Independent of recording state — a new recording
    /// can run while the last one transcribes.
    func updateTranscription(_ text: String?) {
        latestTranscription = text
        // Progress text changes often; don't relayout an open menu for it,
        // but do show the line appearing or disappearing.
        if menuIsOpen, let shown = shownTranscription, (shown == nil) == (text == nil) { return }
        applyTranscription(text)
    }

    func menuWillOpen(_ menu: NSMenu) {
        apply(latest.display, signalWarning: latest.signalWarning)
        applyTranscription(latestTranscription)
        menuIsOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        apply(latest.display, signalWarning: latest.signalWarning)
        applyTranscription(latestTranscription)
    }

    private static func sameState(_ a: Display, _ b: Display) -> Bool {
        switch (a, b) {
        case (.idle, .idle), (.recording, .recording): return true
        case (.recovering(let x, _), .recovering(let y, _)): return x == y
        case (.degraded(let x, _), .degraded(let y, _)): return x == y
        default: return false
        }
    }

    private func applyTranscription(_ text: String?) {
        if let shown = shownTranscription, shown == text { return }
        shownTranscription = .some(text)
        set(transcriptionLabel, title: text ?? "", hidden: text == nil)
    }

    /// Assign only what changed: every NSMenuItem setter invalidates the
    /// menu's layout even when the value is the same.
    private func set(_ item: NSMenuItem, title: String, hidden: Bool? = nil) {
        if item.title != title { item.title = title }
        if let hidden, item.isHidden != hidden { item.isHidden = hidden }
    }

    private func apply(_ display: Display, signalWarning: Bool) {
        if let shown, shown.display == display, shown.signalWarning == signalWarning { return }
        shown = (display, signalWarning)
        let state: String
        let toggle: String
        let tint: NSColor?
        switch display {
        case .idle:
            state = tr("idle", "запись не идёт")
            toggle = tr("Start recording", "Начать запись")
            tint = nil
        case .recording(let elapsed):
            state = tr("● recording · \(elapsed)", "● идёт запись · \(elapsed)")
            toggle = tr("Stop recording", "Остановить запись")
            tint = .systemRed
        case .recovering(let track, let elapsed):
            state = tr("◐ recovering \(track) · \(elapsed)", "◐ восстанавливаю \(track) · \(elapsed)")
            toggle = tr("Stop recording", "Остановить запись")
            tint = .systemOrange
        case .degraded(let track, let elapsed):
            state = tr("⚠ \(track) capture lost · \(elapsed)", "⚠ не пишется \(track) · \(elapsed)")
            toggle = tr("Stop recording", "Остановить запись")
            tint = .systemOrange
        }
        set(stateLabel, title: state)
        set(toggleItem, title: toggle)
        if statusItem.button?.contentTintColor != tint {
            statusItem.button?.contentTintColor = tint
        }
        let warn = signalWarning && display != .idle
        set(warningLabel, title: warn ? tr("△ system audio silent", "△ нет звука собеседников") : "", hidden: !warn)
    }

    // Inlined Lucide feather SVG. Keeping it in source means the executable
    // has no separate resource bundle to install alongside it — true
    // single-binary.
    private static let featherSVG = """
        <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" \
        viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" \
        stroke-linecap="round" stroke-linejoin="round">\
        <path d="M12.67 19a2 2 0 0 0 1.416-.588l6.154-6.172a6 6 0 0 0-8.49-8.49L5.586 9.914A2 2 0 0 0 5 11.328V18a1 1 0 0 0 1 1z"/>\
        <path d="M16 8 2 22"/>\
        <path d="M17.5 15H9"/>\
        </svg>
        """

    private static func featherImage() -> NSImage? {
        guard let data = featherSVG.data(using: .utf8),
            let image = NSImage(data: data)
        else { return nil }
        // Menu-bar status icons are nominally 18pt tall; size the SVG to match.
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    @objc private func toggleClicked() { onToggle?() }
    @objc private func openFolderClicked() { onOpenFolder?() }
    @objc private func settingsClicked() { onSettings?() }
    @objc private func quitClicked() { onQuit?() }
    @objc private func liveClicked() { onToggleLive?() }
    @objc private func askClicked() { onAsk?() }

    /// Live transcript entries, there only while `live.enabled` is set.
    func setLiveItems(enabled: Bool, assistHotkey: String?) {
        guard let menu = statusItem.menu else { return }
        liveItems.forEach(menu.removeItem)
        liveItems = []
        guard enabled else { return }
        liveItems.append(
            NSMenuItem(
                title: tr("Live transcript", "Живая расшифровка"), action: #selector(liveClicked),
                keyEquivalent: "l"))
        if let assistHotkey {
            liveItems.append(
                NSMenuItem(
                    title: tr("What was just said? (\(assistHotkey))", "Что сейчас обсуждают? (\(assistHotkey))"),
                    action: #selector(askClicked), keyEquivalent: ""))
        }
        var index = menu.index(of: openFolderItem) + 1
        for item in liveItems {
            item.target = self
            menu.insertItem(item, at: index)
            index += 1
        }
    }
}
