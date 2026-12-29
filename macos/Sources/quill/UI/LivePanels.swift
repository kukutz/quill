import AppKit
import Carbon.HIToolbox

/// Drawn in its own colour: a title bar would blend it into the background.
private final class PlainButton: NSButton {
    override var allowsVibrancy: Bool { false }
}

/// A panel whose text the user can make larger or smaller: A− and A+ in its
/// title bar, or ⌘+, ⌘− and ⌘0 once it is clicked.
@MainActor
final class TextPanel: NSPanel {
    /// The size the user asked for.
    var onTextSize: ((Int) -> Void)?
    private var smaller: NSButton?
    private var larger: NSButton?
    private(set) var textSize = Config.liveTextSize() {
        didSet { enableButtons() }
    }

    func addTextSizeButtons() {
        let smaller = button("A−", tr("Smaller text (⌘−)", "Мельче (⌘−)"), #selector(makeSmaller))
        let larger = button("A+", tr("Larger text (⌘+)", "Крупнее (⌘+)"), #selector(makeLarger))
        (self.smaller, self.larger) = (smaller, larger)
        let row = NSStackView(views: [smaller, larger])
        row.spacing = 2
        row.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 6)
        row.frame.size = row.fittingSize
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = row
        accessory.layoutAttribute = .trailing
        addTitlebarAccessoryViewController(accessory)
        enableButtons()
    }

    private func button(_ title: String, _ about: String, _ action: Selector) -> NSButton {
        let button = PlainButton(title: title, target: self, action: action)
        button.isBordered = false
        button.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor])
        button.toolTip = about
        button.setAccessibilityLabel(about)
        return button
    }

    private func enableButtons() {
        smaller?.isEnabled = textSize > Config.liveTextSizes.lowerBound
        larger?.isEnabled = textSize < Config.liveTextSizes.upperBound
    }

    @objc func makeSmaller() { ask(textSize - 1) }
    @objc func makeLarger() { ask(textSize + 1) }

    private func ask(_ size: Int) {
        guard Config.liveTextSizes.contains(size), size != textSize else { return }
        textSize = size
        onTextSize?(size)
    }

    /// Another panel or the settings changed it.
    func take(_ size: Int) { textSize = size }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control])
        guard flags == .command else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers {
        case "+", "=": makeLarger()
        case "-", "_": makeSmaller()
        case "0": ask(Config.liveTextSizeDefault)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

/// Floating, non-activating window with the live transcript. It stays above
/// the meeting app without taking keyboard focus from it.
@MainActor
final class LiveTranscriptPanel: NSObject, NSWindowDelegate, NSTextViewDelegate {
    private let panel: TextPanel
    private let textView: NSTextView
    private var lastRendered: [LiveUtterance] = []
    private var status: String?
    private let summaryBar: NSStackView

    /// Set to show the summary buttons (only when the assistant is enabled).
    var onPreset: ((LiveAssistant.Preset) -> Void)? {
        didSet {
            summaryBar.isHidden = onPreset == nil
            guard let scroll = textView.enclosingScrollView, let content = scroll.superview else { return }
            let inset = summaryBar.isHidden ? 0 : Self.barHeight
            scroll.frame = NSRect(
                x: 0, y: inset, width: content.bounds.width, height: content.bounds.height - inset)
        }
    }
    private static let barHeight: CGFloat = 34

    /// A remote voice's label was clicked and given a name ("" clears it);
    /// the flag asks to remember the voice for future meetings.
    var onNameVoice: ((Int, String?, Bool) -> Void)?

    /// The size of the text was changed in this window.
    var onTextSize: ((Int) -> Void)? {
        didSet { panel.onTextSize = { [weak self] in self?.resized($0) } }
    }

    private func resized(_ size: Int) {
        redraw()
        onTextSize?(size)
    }

    /// The size of the text was changed elsewhere.
    func setTextSize(_ size: Int) {
        guard size != panel.textSize else { return }
        panel.take(size)
        redraw()
    }

    /// Draw the same lines in another size, with the same one on top.
    private func redraw() {
        guard let clip = textView.enclosingScrollView?.contentView, let layout = textView.layoutManager,
            let container = textView.textContainer
        else { return }
        let origin = textView.textContainerOrigin
        let top = layout.characterIndex(
            for: NSPoint(x: 0, y: clip.bounds.minY - origin.y), in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        draw()
        guard !follow, top < (textView.string as NSString).length else { return }
        layout.ensureLayout(for: container)
        let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: top), effectiveRange: nil)
        scrollingProgrammatically = true
        clip.scroll(to: NSPoint(x: 0, y: line.minY + origin.y))
        textView.enclosingScrollView?.reflectScrolledClipView(clip)
        scrollingProgrammatically = false
    }

    @objc private func askRecent() { onPreset?(.recent) }
    @objc private func askAsksOfMe() { onPreset?(.asksOfMe) }
    /// Follow new lines while the user keeps the view at (or near) the end.
    /// Decided when *the user* scrolls, not at update time: the old check
    /// ran against a layout that hadn't caught up yet and missed half the time.
    private var follow = true
    private var scrollingProgrammatically = false
    private static let followSlack: CGFloat = 80

    override init() {
        panel = TextPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 360),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered, defer: true)
        panel.title = "quill — live"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.setFrameAutosaveName("quill.live")

        let scroll = NSTextView.scrollableTextView()
        textView = scroll.documentView as! NSTextView
        textView.isEditable = false
        textView.isSelectable = true
        textView.textContainerInset = NSSize(width: 8, height: 8)
        panel.addTextSizeButtons()

        // Transcript on top, a bar with the one-click summaries below.
        let recent = NSButton(title: tr("Last 2 min", "Последние 2 мин"), target: nil, action: nil)
        let asks = NSButton(title: tr("Asked of me", "Что просили у меня"), target: nil, action: nil)
        for button in [recent, asks] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        }
        let bar = NSStackView(views: [recent, asks])
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 6, right: 8)
        // Fixed frames with autoresizing, not a stack: the scroll view must
        // have its real size before the first update, or scroll-to-end
        // lands short until the window happens to lay out.
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 360))
        bar.frame = NSRect(x: 0, y: 0, width: content.bounds.width, height: Self.barHeight)
        bar.autoresizingMask = [.width, .maxYMargin]
        scroll.frame = content.bounds
        scroll.autoresizingMask = [.width, .height]
        content.addSubview(scroll)
        content.addSubview(bar)
        panel.contentView = content
        summaryBar = bar
        bar.isHidden = true
        super.init()
        recent.target = self
        recent.action = #selector(askRecent)
        asks.target = self
        asks.action = #selector(askAsksOfMe)
        panel.delegate = self
        textView.delegate = self
        // Keep each label's own colour; links only get a pointer and a dotted underline.
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(userScrolled), name: NSView.boundsDidChangeNotification,
            object: scroll.contentView)
        if panel.frame.origin == .zero { panel.center() }
    }

    var isVisible: Bool { panel.isVisible }

    func show() { panel.orderFrontRegardless() }
    func hide() { panel.orderOut(nil) }
    func toggle() { isVisible ? hide() : show() }

    @objc private func userScrolled() {
        guard !scrollingProgrammatically else { return }
        follow = distanceFromBottom() <= Self.followSlack
    }

    var debugContentView: NSView? { panel.contentView }
    var debugWindow: TextPanel { panel }

    /// For tests: the first line in view.
    var debugTopLine: String {
        guard let clip = textView.enclosingScrollView?.contentView, let layout = textView.layoutManager,
            let container = textView.textContainer
        else { return "" }
        let point = NSPoint(x: 0, y: clip.bounds.minY - textView.textContainerOrigin.y + 1)
        let index = layout.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        let whole = textView.string as NSString
        return whole.substring(with: whole.lineRange(for: NSRange(location: index, length: 0)))
    }

    /// For tests: how far the view is from the end, and whether it follows.
    var debugScrollState: (distanceFromBottom: CGFloat, follow: Bool) { (distanceFromBottom(), follow) }

    /// For tests: scroll as a user would.
    func debugUserScroll(toY y: CGFloat) {
        guard let scroll = textView.enclosingScrollView else { return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func distanceFromBottom() -> CGFloat {
        guard let clip = textView.enclosingScrollView?.contentView else { return 0 }
        return textView.frame.height - clip.bounds.maxY
    }

    private func scrollToEnd() {
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return }
        layout.ensureLayout(for: container)
        scrollingProgrammatically = true
        textView.scrollRangeToVisible(NSRange(location: (textView.string as NSString).length, length: 0))
        scrollingProgrammatically = false
    }

    func clear() {
        lastRendered = []
        follow = true
        textView.string = ""
        setStatus(nil)
    }

    /// Shown in the title bar: "quill — live · listening".
    func setStatus(_ status: String?) {
        self.status = status
        panel.title = status.map { "quill — live · \($0)" } ?? "quill — live"
    }

    var debugAttributedText: NSAttributedString { textView.attributedString() }

    static func voiceLink(_ id: Int) -> URL { URL(string: "quill-voice:\(id)")! }

    static func voiceID(from link: Any) -> Int? {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url, url.scheme == "quill-voice" else { return nil }
        return Int(url.absoluteString.dropFirst("quill-voice:".count))
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let id = Self.voiceID(from: link) else { return false }
        let current = lastRendered.last { $0.voiceID == id }?.voice ?? Self.unnamed
        if let (name, remember) = Self.askName(current: current) { onNameVoice?(id, name, remember) }
        return true
    }

    private static var unnamed: String { tr("speaker", "собеседник") }

    /// "Who is this?" with the current label prefilled unless it's a number.
    /// Returns the typed name ("" to go back to the number, as "Someone else"
    /// does) and whether to remember the voice; nil if cancelled.
    private static func askName(current: String) -> (String, Bool)? {
        let alert = NSAlert()
        alert.messageText = tr("Who is “\(current)”?", "Кто это — «\(current)»?")
        alert.informativeText = tr(
            "The name goes on every line of this voice in this meeting, in the final transcript too.",
            "Имя будет у всех реплик этого голоса на этой встрече, и в итоговой расшифровке тоже.")
        let field = NSTextField(frame: NSRect(x: 0, y: 30, width: 280, height: 24))
        let named = !current.hasPrefix(LiveSpeakers.numberedPrefix) && current != unnamed
        field.stringValue = named ? current : ""
        field.placeholderString = tr("Name", "Имя")
        let remember = NSButton(checkboxWithTitle: tr("Remember this voice for future meetings", "Запомнить голос для следующих встреч"),
            target: nil, action: nil)
        remember.state = (rememberChoice ?? Config.liveRememberVoices()) ? .on : .off
        remember.frame = NSRect(x: 0, y: 0, width: 280, height: 22)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 56))
        box.addSubview(field)
        box.addSubview(remember)
        alert.accessoryView = box
        alert.addButton(withTitle: tr("Done", "Готово"))
        alert.addButton(withTitle: tr("Cancel", "Отмена"))
        // For a wrong name when the right one isn't known.
        if named { alert.addButton(withTitle: tr("Someone else", "Это кто-то другой")) }
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        let answer = alert.runModal()
        if answer == .alertThirdButtonReturn { return ("", false) }
        guard answer == .alertFirstButtonReturn else { return nil }
        rememberChoice = remember.state == .on
        return (field.stringValue, remember.state == .on)
    }

    /// The checkbox keeps the user's last choice within the daemon's run.
    private static var rememberChoice: Bool?

    /// Show a short note in the title for a few seconds, then the status again.
    func flash(_ note: String) {
        panel.title = "quill — live · \(note)"
        let restore = status
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.status == restore else { return }
            self.setStatus(restore)
        }
    }

    /// One colour per remote voice; unlabelled lines stay orange.
    static func voiceColor(_ id: Int?) -> NSColor {
        let palette: [NSColor] = [
            .systemOrange, .systemPurple, .systemGreen, .systemPink, .systemTeal, .systemBrown, .systemIndigo, .systemRed,
        ]
        guard let id else { return .systemOrange }
        return palette[id % palette.count]
    }

    /// Re-render; keeps following the tail unless the user scrolled up.
    func update(_ lines: [LiveUtterance]) {
        guard lines != lastRendered else { return }
        lastRendered = lines
        draw()
    }

    private func draw() {
        let size = CGFloat(panel.textSize)
        let text = NSMutableAttributedString()
        for line in lastRendered {
            let mine = line.speaker == TrackKind.mic.speaker
            let head: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: size - 2, weight: .semibold),
                .foregroundColor: mine ? NSColor.systemBlue : Self.voiceColor(line.voiceID),
            ]
            text.append(NSAttributedString(string: "\(LiveTranscript.clock(line.start)) ", attributes: head))
            var label = head
            if !mine, let id = line.voiceID, onNameVoice != nil {
                label[.link] = Self.voiceLink(id)
                label[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                label[.toolTip] = tr("Click to say who this is", "Нажмите, чтобы написать, кто это")
            }
            text.append(NSAttributedString(string: mine ? tr("me", "я") : line.voice ?? tr("them", "они"), attributes: label))
            text.append(NSAttributedString(string: "  ", attributes: head))
            text.append(
                NSAttributedString(
                    string: line.text + "\n",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: size),
                        .foregroundColor: line.refined ? NSColor.labelColor : NSColor.secondaryLabelColor,
                    ]))
        }
        // Replacing the text can nudge the clip view; don't read that as
        // the user scrolling away.
        scrollingProgrammatically = true
        textView.textStorage?.setAttributedString(text)
        scrollingProgrammatically = false
        if follow { scrollToEnd() }
    }
}

/// Small floating panel for the assistant's answer, with a field for a
/// follow-up question. It does take focus, so the question can be typed.
@MainActor
final class AssistPanel: NSObject, NSTextFieldDelegate {
    private let panel: TextPanel
    private let answer: NSTextView
    private var shown = ""
    private let field: NSTextField
    var onAsk: ((String?) -> Void)?

    override init() {
        panel = TextPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 320),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered, defer: true)
        panel.title = tr("quill — what is being said", "quill — что сейчас обсуждают")
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.setFrameAutosaveName("quill.assist")

        let scroll = NSTextView.scrollableTextView()
        answer = scroll.documentView as! NSTextView
        answer.isEditable = false
        answer.textContainerInset = NSSize(width: 8, height: 8)
        panel.addTextSizeButtons()

        field = NSTextField()
        field.placeholderString = tr("Your question about the meeting — Enter", "Свой вопрос по встрече — Enter")

        let stack = NSStackView(views: [scroll, field])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        field.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = stack
        super.init()
        field.delegate = self
        field.target = self
        field.action = #selector(submit)
        if panel.frame.origin == .zero { panel.center() }
    }

    var onTextSize: ((Int) -> Void)? {
        didSet {
            panel.onTextSize = { [weak self] size in
                guard let self else { return }
                set(shown)
                onTextSize?(size)
            }
        }
    }

    func setTextSize(_ size: Int) {
        guard size != panel.textSize else { return }
        panel.take(size)
        set(shown)
    }

    func showThinking(_ question: String?) {
        set(
            question.map { tr("Thinking about: \($0)…", "Думаю над вопросом: \($0)…") }
                ?? tr("Going over the last 2 minutes…", "Собираю, что обсуждали последние 2 минуты…"))
        present()
    }

    func showThinking(preset: LiveAssistant.Preset) {
        set(tr("\(preset.title): working…", "\(preset.title): собираю…"))
        present()
    }

    func show(answer text: String) {
        set(text)
        present()
    }

    private func present() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func set(_ markdown: String) {
        shown = markdown
        let size = CGFloat(panel.textSize)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let parsed = try? AttributedString(markdown: markdown, options: options) {
            let ns = NSMutableAttributedString(parsed)
            ns.addAttribute(
                .foregroundColor, value: NSColor.labelColor,
                range: NSRange(location: 0, length: ns.length))
            ns.enumerateAttribute(.font, in: NSRange(location: 0, length: ns.length)) { value, range, _ in
                let bold = (value as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) ?? false
                ns.addAttribute(
                    .font, value: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size),
                    range: range)
            }
            answer.textStorage?.setAttributedString(ns)
        } else {
            answer.string = markdown
            answer.font = .systemFont(ofSize: size)
        }
    }

    @objc private func submit() {
        let question = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        field.stringValue = ""
        onAsk?(question)
    }
}

/// System-wide hotkey through Carbon's RegisterEventHotKey, which needs no
/// Accessibility permission.
@MainActor
final class GlobalHotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let id: UInt32
    private static var actions: [UInt32: () -> Void] = [:]
    private static var nextID: UInt32 = 1

    /// Parse "ctrl+alt+space"-style specs.
    static func parse(_ spec: String) -> (key: UInt32, modifiers: UInt32)? {
        var modifiers: UInt32 = 0
        var key: UInt32?
        for part in spec.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch part {
            case "ctrl", "control": modifiers |= UInt32(controlKey)
            case "alt", "opt", "option": modifiers |= UInt32(optionKey)
            case "cmd", "command": modifiers |= UInt32(cmdKey)
            case "shift": modifiers |= UInt32(shiftKey)
            case "space": key = UInt32(kVK_Space)
            case "return", "enter": key = UInt32(kVK_Return)
            default:
                let letters: [String: Int] = [
                    "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
                    "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
                    "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
                    "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
                    "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
                    "z": kVK_ANSI_Z, "/": kVK_ANSI_Slash, ".": kVK_ANSI_Period,
                ]
                guard let code = letters[part] else { return nil }
                key = UInt32(code)
            }
        }
        guard let key, modifiers != 0 else { return nil }
        return (key, modifiers)
    }

    init?(spec: String, action: @escaping () -> Void) {
        guard let parsed = Self.parse(spec) else { return nil }
        id = Self.nextID
        Self.nextID += 1
        Self.actions[id] = action

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                var hotKeyID = EventHotKeyID()
                GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
                let id = hotKeyID.id
                MainActor.assumeIsolated { GlobalHotKey.actions[id]?() }
                return noErr
            }, 1, &eventType, nil, &handler)
        guard status == noErr else { return nil }
        let hotKeyID = EventHotKeyID(signature: OSType(0x7175_696C), id: id)  // 'quil'
        let registered = RegisterEventHotKey(
            parsed.key, parsed.modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        guard registered == noErr else { return nil }
    }

    /// Give the key back to the system; the object is of no use afterwards.
    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
        (ref, handler) = (nil, nil)
        Self.actions[id] = nil
    }
}
