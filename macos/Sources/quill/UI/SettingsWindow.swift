import AppKit
import ApplicationServices
import SwiftUI

/// The Settings window: every option a user needs, over `config.json`. Each
/// change is written at once; the file stays the only place settings live, so
/// editing it by hand works just as well.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    private let store = SettingsStore()
    private var window: NSWindow?

    var onChange: (() -> Void)? {
        didSet { store.onChange = onChange }
    }

    func show() {
        Self.installEditMenu()
        store.refresh()
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(store: store)))
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 620, height: 620))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("quill.settings")
            self.window = window
        }
        window?.title = tr("quill Settings", "Настройки quill")
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) { store.refresh() }

    /// Take a value still being typed when the window closes.
    func windowWillClose(_ notification: Notification) { window?.makeFirstResponder(nil) }

    /// A menu-bar app has no main menu, and without one ⌘C/⌘V/⌘W do nothing
    /// in its windows.
    private static func installEditMenu() {
        guard NSApp.mainMenu == nil else { return }
        let main = NSMenu()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for submenu in [NSMenu(title: "quill"), edit] {
            let item = NSMenuItem()
            item.submenu = submenu
            main.addItem(item)
        }
        NSApp.mainMenu = main
    }
}

@MainActor
final class SettingsStore: ObservableObject {
    enum Install: Equatable {
        case idle, running(Double), failed(String)
    }

    @Published private(set) var problem: String?
    @Published private(set) var install = Install.idle
    @Published private(set) var tokenStored = false
    @Published private(set) var microphones: [String] = []
    /// Bumped to redraw: the values themselves are read from `Config`, which
    /// also knows the defaults.
    @Published private var revision = 0
    private var installing: Task<Void, Never>?
    private let file: ConfigFile
    var onChange: (() -> Void)?

    init(file: ConfigFile = ConfigFile()) { self.file = file }

    func refresh() {
        do {
            _ = try file.read()
            problem = nil
        } catch {
            problem = "\(error)"
        }
        microphones = PreferredInputGuard.inputDevices().filter { !$0.isBuiltIn }.map(\.name)
        tokenStored = AssistToken.isStored()
        revision += 1
    }

    func set(_ path: String, _ value: Any?) { edit { try $0.set(path, to: value) } }

    func chooseEngine(_ engine: String) { edit { try $0.chooseEngine(engine) } }

    private func edit(_ change: (ConfigFile) throws -> Void) {
        do {
            try change(file)
            problem = nil
            onChange?()
        } catch {
            problem = "\(error)"
        }
        revision += 1
    }

    func binding<Value>(_ path: String, _ read: @escaping () -> Value) -> Binding<Value> {
        Binding(get: read, set: { [weak self] in self?.set(path, $0) })
    }

    func saveToken(_ token: String) {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        problem =
            AssistToken.store(token) ? nil : tr("couldn't save the token to the keychain", "не удалось сохранить токен в связку ключей")
        tokenStored = AssistToken.isStored()
    }

    func removeToken() {
        _ = AssistToken.remove()
        tokenStored = AssistToken.isStored()
    }

    func installGigaAM() {
        guard installing == nil else { return }
        install = .running(0)
        installing = Task { [weak self] in
            do {
                try await GigaAMInstaller().install { fraction in
                    Task { @MainActor in
                        if let self, case .running(let shown) = self.install, fraction - shown >= 0.005 || fraction == 1 {
                            self.install = .running(fraction)
                        }
                    }
                }
                self?.install = .idle
                self?.onChange?()
            } catch {
                self?.install = Task.isCancelled ? .idle : .failed("\(error)")
            }
            self?.installing = nil
        }
    }

    func cancelInstall() { installing?.cancel() }
}

struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general, transcription, calls, live, assistant
        var id: Self { self }

        var title: String {
            switch self {
            case .general: tr("General", "Основные")
            case .transcription: tr("Transcription", "Расшифровка")
            case .calls: tr("Calls", "Звонки")
            case .live: tr("Live", "Вживую")
            case .assistant: tr("Assistant", "Помощник")
            }
        }

        var icon: String {
            switch self {
            case .general: "gearshape"
            case .transcription: "text.quote"
            case .calls: "phone"
            case .live: "captions.bubble"
            case .assistant: "sparkles"
            }
        }
    }

    @ObservedObject var store: SettingsStore
    @State var pane = Pane.general

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $pane) {
                ForEach(Pane.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().padding([.horizontal, .top], 14)
            if let problem = store.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red).font(.callout).padding([.horizontal, .top], 14)
            }
            Form {
                switch pane {
                case .general: general
                case .transcription: transcription
                case .calls: calls
                case .live: live
                case .assistant: assistant
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text(
                    tr(
                        "Saved at once. During a recording or a call, window, call and microphone changes wait until it ends.",
                        "Сохраняется сразу. Во время записи или звонка изменения окна, автозаписи и микрофона ждут его конца.")
                )
                .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Show config.json", "Показать config.json")) {
                    NSWorkspace.shared.activateFileViewerSelecting([Config.path])
                }
                .controlSize(.small)
                .disabled(!FileManager.default.fileExists(atPath: Config.path.path))
            }
            .padding(12)
        }
        .frame(minWidth: 560, minHeight: 420)
    }

    // MARK: General

    @ViewBuilder private var general: some View {
        Section {
            Picker(tr("Interface language", "Язык интерфейса"), selection: store.binding("ui_language") { Config.uiLanguage().rawValue }) {
                Text(verbatim: "English").tag("en")
                Text(verbatim: "Русский").tag("ru")
            }
            LabeledContent(tr("Recordings folder", "Папка записей")) {
                HStack {
                    Text(verbatim: (Config.resolveRoot(cliOverride: nil).path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                    Button(tr("Choose…", "Выбрать…"), action: chooseFolder)
                }
            }
        }
        Section {
            Picker(tr("Keep as the Mac's microphone", "Держать микрофоном Mac"), selection: microphone) {
                Text(tr("Don't change", "Не менять")).tag("")
                Text(tr("Built-in", "Встроенный")).tag("built-in")
                ForEach(microphoneNames, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            Toggle(isOn: store.binding("mic_voice_processing", Config.micVoiceProcessing)) {
                Text(tr("Cancel echo from the speakers", "Убирать эхо от колонок"))
                Text(tr("For meetings without headphones; other sound gets a little quieter.", "Для встреч без наушников; остальной звук станет чуть тише."))
            }
        } header: {
            Text(tr("Microphone", "Микрофон"))
        } footer: {
            note(
                tr(
                    "Headphones switch the Mac to their own mic when they connect. With a microphone chosen here, quill switches it back and never records from a Bluetooth headset.",
                    "Наушники при подключении переключают Mac на свой микрофон. Если выбрать микрофон здесь, quill вернёт его и не будет писать с Bluetooth-гарнитуры."))
        }
        Section(tr("Forgotten recordings", "Забытые записи")) {
            limit(
                tr("Stop after silence", "Останавливать после тишины"), tr("min", "мин"), "auto_stop.silence_minutes",
                Config.autoStopSilenceMinutes, initial: 15)
            limit(
                tr("Stop a long recording", "Останавливать долгую запись"), tr("h", "ч"), "auto_stop.max_hours",
                Config.autoStopMaxHours, initial: 4)
            limit(
                tr("Stop when the disk has less than", "Останавливать, если на диске меньше"), tr("MB", "МБ"), "disk.stop_mb",
                Config.diskStopMB, initial: 500)
        }
        Section {
            TextRow(tr("Command after each recording", "Команда после каждой записи"), value: Config.onStop() ?? "", prompt: tr("none", "нет")) {
                store.set("on_stop", $0.isEmpty ? nil : $0)
            }
        } footer: {
            note(tr("Gets the recording's folder as its argument.", "Получает папку записи аргументом."))
        }
    }

    private var microphone: Binding<String> {
        Binding {
            let value = Config.preferredInput() ?? ""
            return PreferredInputGuard.Preference(config: value) == .builtIn ? "built-in" : value
        } set: {
            store.set("preferred_input", $0.isEmpty ? nil : $0)
        }
    }

    /// Connected ones, and the chosen one even when it isn't.
    private var microphoneNames: [String] {
        let chosen = microphone.wrappedValue
        var names = store.microphones
        if !["", "built-in"].contains(chosen), !names.contains(chosen) { names.append(chosen) }
        return names
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = Config.resolveRoot(cliOverride: nil)
        if panel.runModal() == .OK, let url = panel.url { store.set("recordings_dir", url.path) }
    }

    // MARK: Transcription

    @ViewBuilder private var transcription: some View {
        let engine = Config.transcriptionEngine()
        Section {
            Toggle(
                tr("Transcribe recordings", "Расшифровывать записи"),
                isOn: store.binding("transcription.enabled", Config.transcriptionEnabled))
            Picker(
                tr("Engine", "Модель"),
                selection: Binding(get: { engine }, set: { store.chooseEngine($0) })
            ) {
                Text(tr("Whisper — any language", "Whisper — любой язык")).tag("whisper")
                Text(tr("Parakeet — faster, less accurate", "Parakeet — быстрее, но менее точная")).tag("parakeet")
                Text(tr("GigaAM — Russian only", "GigaAM — только русский")).tag("gigaam")
                if !["whisper", "parakeet", "gigaam"].contains(engine) { Text(verbatim: engine).tag(engine) }
            }
            if let models = ConfigFile.models[engine] {
                Picker(tr("Version", "Версия"), selection: store.binding("transcription.model") { Config.transcriptionModel() ?? models[0] }) {
                    ForEach(models, id: \.self) { model in
                        Text(verbatim: WhisperEngine.Model(rawValue: model).map { "\(model) (\($0.approximateDownload))" } ?? model)
                            .tag(model)
                    }
                }
            }
            if engine != "gigaam" {
                TextRow(
                    tr("Language of the meetings", "Язык встреч"), value: Config.transcriptionLanguage() ?? "",
                    prompt: tr("detect (or en, ru, de…)", "определять (или en, ru, de…)")
                ) { store.set("transcription.language", $0.isEmpty ? nil : $0.lowercased()) }
            }
        } footer: {
            note(tr("Models run on this Mac. Whisper and Parakeet download themselves on first use.", "Модели работают на этом Mac. Whisper и Parakeet скачиваются сами при первом запуске."))
        }
        gigaAM(chosen: engine == "gigaam")
        Section {
            Toggle(tr("Tell remote speakers apart", "Различать собеседников"), isOn: store.binding("diarization.enabled", Config.diarizationEnabled))
            if Config.diarizationEnabled() {
                Toggle(tr("Name voices saved before", "Подписывать знакомые голоса"), isOn: store.binding("diarization.identify_speakers", Config.speakerIdentificationEnabled))
                Stepper(value: store.binding("diarization.max_speakers", Config.diarizationMaxSpeakers), in: 2...20) {
                    LabeledContent(tr("Remote speakers at most", "Собеседников не больше"), value: "\(Config.diarizationMaxSpeakers())")
                }
            }
        } header: {
            Text(tr("Speakers", "Голоса"))
        }
    }

    @ViewBuilder private func gigaAM(chosen: Bool) -> some View {
        let missing = GigaAMInstaller().missing
        if chosen || !missing.isEmpty {
            Section {
                switch store.install {
                case .running(let fraction):
                    HStack {
                        ProgressView(value: fraction) { Text(tr("Downloading… \(Int(fraction * 100))%", "Скачиваю… \(Int(fraction * 100))%")) }
                        Button(tr("Cancel", "Отмена")) { store.cancelInstall() }
                    }
                default:
                    if missing.isEmpty {
                        Label(tr("GigaAM is ready", "GigaAM готова"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        LabeledContent(tr("GigaAM isn't downloaded", "GigaAM не скачана")) {
                            Button(tr("Download (\(size))", "Скачать (\(size))")) { store.installGigaAM() }
                        }
                    }
                    if case .failed(let why) = store.install { Text(why).foregroundStyle(.red).font(.callout) }
                }
            } footer: {
                if !missing.isEmpty {
                    note(
                        (chosen ? tr("Until then Whisper does the work. ", "Пока её нет, работает Whisper. ") : "")
                            + tr(
                                "The files come from Hugging Face and GitHub and are checked before use.",
                                "Файлы берутся с Hugging Face и GitHub и проверяются перед использованием."))
                }
            }
        }
    }

    private var size: String {
        ByteCountFormatter.string(fromByteCount: GigaAMInstaller().remaining, countStyle: .file)
    }

    // MARK: Calls

    @ViewBuilder private var calls: some View {
        Section {
            Toggle("Zoom", isOn: store.binding("auto_record.zoom", Config.zoomAutoRecordEnabled))
            Toggle(tr("Yandex Telemost (desktop app)", "Яндекс Телемост (приложение)"), isOn: store.binding("auto_record.telemost", Config.telemostAutoRecordEnabled))
            if Config.zoomAutoRecordEnabled() || Config.telemostAutoRecordEnabled() {
                NumberRow(tr("Start after", "Начинать через"), unit: tr("s", "с"), value: Config.autoRecordStartDelay()) {
                    store.set("auto_record.start_delay_seconds", $0)
                }
                NumberRow(tr("Stop after the call has been silent for", "Останавливать, если звонок молчит"), unit: tr("s", "с"), value: Config.autoRecordStopDelay()) {
                    store.set("auto_record.stop_delay_seconds", $0)
                }
            }
        } header: {
            Text(tr("Record calls automatically", "Записывать звонки автоматически"))
        } footer: {
            note(tr("Tell the people in the call that you are recording.", "Предупреждайте собеседников о записи."))
        }
        Section {
            Toggle(isOn: store.binding("call_names.enabled", Config.callNamesEnabled)) {
                Text(tr("Take names from the call window", "Брать имена из окна звонка"))
                Text(
                    tr(
                        "Names voices after the Zoom or Telemost tile that is speaking, and starts a new recording when one Zoom meeting follows another.",
                        "Подписывает голоса по говорящей плитке Zoom или Телемоста и начинает новую запись, когда одна встреча Zoom сменяет другую."))
            }
            if Config.callNamesEnabled() {
                permission(
                    tr("Accessibility (Zoom)", "Универсальный доступ (Zoom)"), granted: AXIsProcessTrusted(),
                    pane: "Privacy_Accessibility")
                Toggle(isOn: store.binding("call_names.screen", Config.callNamesScreenWanted)) {
                    Text(tr("Find the speaker on screen", "Искать говорящего на экране"))
                    Text(tr("Looks for the green frame in the call window twice a second. Pictures stay in memory.", "Дважды в секунду ищет зелёную рамку в окне звонка. Снимки не сохраняются."))
                }
                if Config.callNamesFromScreen() {
                    permission(tr("Screen Recording", "Запись экрана"), granted: ZoomScreen.permitted, pane: "Privacy_ScreenCapture")
                }
                TextRow(
                    tr("Your name in calls", "Ваше имя в звонках"), value: Config.callMyNames().joined(separator: ", "),
                    prompt: NSFullUserName()
                ) { store.set("call_names.my_name", Self.list($0)) }
            }
        } header: {
            Text(tr("Names", "Имена"))
        }
    }

    private func permission(_ title: String, granted: Bool, pane: String) -> some View {
        LabeledContent(title) {
            if granted {
                Label(tr("allowed", "разрешено"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button(tr("Allow in System Settings…", "Разрешить в Системных настройках…")) {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
                }
            }
        }
    }

    // MARK: Live

    @ViewBuilder private var live: some View {
        Section {
            Toggle(isOn: store.binding("live.enabled", Config.liveEnabled)) {
                Text(tr("Transcribe during the meeting", "Расшифровывать во время встречи"))
                Text(tr("Works on this Mac. The first start downloads a model and takes a few minutes.", "Работает на этом Mac. При первом включении скачивается модель, это несколько минут."))
            }
            if Config.liveEnabled() {
                Toggle(tr("Open the window when a recording starts", "Открывать окно с началом записи"), isOn: store.binding("live.show_window", Config.liveShowWindow))
                Toggle(isOn: store.binding("live.refine", Config.liveRefine)) {
                    Text(tr("Correct each line with the main engine", "Уточнять каждую реплику основной моделью"))
                    Text(tr("More accurate; the model stays in memory during the recording.", "Точнее, но модель занимает память всю запись."))
                }
                TextRow(
                    tr("Language", "Язык"), value: Config.liveLanguageOverride() ?? "",
                    prompt: tr("as in Transcription", "как в «Расшифровке»")
                ) { store.set("live.language", $0.isEmpty ? nil : $0.lowercased()) }
                Picker(tr("Show words", "Показывать слова"), selection: store.binding("live.chunk_ms", Config.liveChunkMs)) {
                    Text(tr("faster (0.6 s)", "быстрее (0,6 с)")).tag(560)
                    Text(tr("normally (1.1 s)", "обычно (1,1 с)")).tag(1120)
                    Text(tr("later, with better punctuation (2.2 s)", "позже, с лучшей пунктуацией (2,2 с)")).tag(2240)
                }
            }
        }
        if Config.liveEnabled() {
            Section {
                Toggle(tr("Tell voices apart", "Различать голоса"), isOn: store.binding("live.speakers", Config.liveSpeakers))
                if Config.liveSpeakers() {
                    Toggle(isOn: store.binding("live.remember_voices", Config.liveRememberVoices)) {
                        Text(tr("Offer to remember a voice I name", "Предлагать запомнить голос, который я подписываю"))
                        Text(tr("Ticks the box in the naming dialog. Voiceprints are biometric data and stay on this Mac.", "Заранее ставит галочку в окне имени. Отпечатки голоса — биометрия, они остаются на этом Mac."))
                    }
                }
            } header: {
                Text(tr("Voices", "Голоса"))
            }
        }
    }

    // MARK: Assistant

    @ViewBuilder private var assistant: some View {
        Section {
            Toggle(isOn: store.binding("live.assist.enabled", Config.assistWanted)) {
                Text(tr("Ask a language model about the meeting", "Спрашивать языковую модель о встрече"))
                Text(tr("What was just said, what was asked of you, or your own question.", "Что сейчас обсуждают, что просили у вас или свой вопрос."))
            }
            .disabled(!Config.liveEnabled())
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if !Config.liveEnabled() {
                    note(tr("Needs the live transcript.", "Нужна живая расшифровка (раздел «Вживую»)."))
                }
                Label(
                    tr(
                        "The only feature that sends the meeting's text off this Mac: to the address below, and only when you ask.",
                        "Единственная функция, которая отправляет текст встречи за пределы Mac: на адрес ниже и только когда вы спросили."),
                    systemImage: "network"
                )
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            }
        }
        if Config.assistEnabled() {
            Section {
                TextRow(
                    tr("Address", "Адрес"), value: Config.assistEndpointText(), prompt: "https://…/v1/chat/completions"
                ) { store.set("live.assist.endpoint", $0.isEmpty ? nil : $0) }
                if !Config.assistEndpointText().isEmpty, Config.assistEndpoint() == nil {
                    Text(tr("Not an http(s) address.", "Это не адрес http(s).")).foregroundStyle(.red).font(.callout)
                }
                TextRow(tr("Model", "Модель"), value: Config.assistModel() ?? "", prompt: tr("required", "обязательно")) {
                    store.set("live.assist.model", $0.isEmpty ? nil : $0)
                }
                TokenRow(store: store)
                TextRow(tr("Token type", "Тип токена"), value: Config.assistAuthScheme()) {
                    store.set("live.assist.auth_scheme", $0.isEmpty ? nil : $0)
                }
            } header: {
                Text(tr("Server (OpenAI-compatible)", "Сервер (совместимый с OpenAI)"))
            } footer: {
                note(
                    tr(
                        "The saved token is sent to this address. When you change the server, replace the token too.",
                        "Сохранённый токен отправляется на этот адрес. Меняете сервер — замените и токен."))
            }
            Section {
                TextRow(tr("Shortcut", "Сочетание клавиш"), value: Config.assistHotkey()) {
                    store.set("live.assist.hotkey", $0.isEmpty ? nil : $0)
                }
                if GlobalHotKey.parse(Config.assistHotkey()) == nil {
                    Text(tr("Not a shortcut: use for example ctrl+alt+space.", "Не сочетание клавиш: нужно, например, ctrl+alt+space.")).foregroundStyle(.red).font(.callout)
                }
                TextRow(
                    tr("How people call you", "Как к вам обращаются"), value: Config.assistMyNames().joined(separator: ", "),
                    prompt: tr("Ann, Annie", "Анна, Аня")
                ) { store.set("live.assist.my_names", Self.list($0)) }
            } footer: {
                note(tr("Names help to spot requests addressed to you.", "По именам помощник находит просьбы к вам."))
            }
        }
    }

    // MARK: Parts

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A limit that 0 turns off.
    @ViewBuilder private func limit(
        _ title: String, _ unit: String, _ path: String, _ read: @escaping () -> Double, initial: Double
    ) -> some View {
        Toggle(title, isOn: Binding(get: { read() > 0 }, set: { store.set(path, $0 ? initial : 0) }))
        if read() > 0 {
            NumberRow(tr("Limit", "Предел"), unit: unit, value: read()) { store.set(path, $0) }
        }
    }

    /// "Ann, Annie" as a list; nil when empty.
    static func list(_ text: String) -> [String]? {
        let names = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return names.isEmpty ? nil : names
    }
}

/// A text field saved on Return or when the cursor leaves it, not on every
/// letter: half an address is not a setting.
private struct TextRow: View {
    let title: String
    let value: String
    var prompt = ""
    let save: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    init(_ title: String, value: String, prompt: String = "", save: @escaping (String) -> Void) {
        (self.title, self.value, self.prompt, self.save) = (title, value, prompt, save)
    }

    var body: some View {
        TextField(title, text: $text, prompt: Text(verbatim: prompt))
            .focused($focused)
            .onAppear { text = value }
            .onChange(of: value) { _, new in if !focused { text = new } }
            .onSubmit(commit)
            .onChange(of: focused) { _, now in if !now { commit() } }
            .onDisappear(perform: commit)
    }

    private func commit() {
        let new = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if new != value { save(new) }
    }
}

private struct NumberRow: View {
    let title: String
    let unit: String
    let value: Double
    let save: (Double) -> Void

    init(_ title: String, unit: String, value: Double, save: @escaping (Double) -> Void) {
        (self.title, self.unit, self.value, self.save) = (title, unit, value, save)
    }

    var body: some View {
        TextRow("\(title), \(unit)", value: value.formatted(.number.grouping(.never))) { text in
            if let number = Double(text.replacingOccurrences(of: ",", with: ".")), number > 0 { save(number) }
        }
    }
}

/// The token is written to the login keychain and never shown again.
private struct TokenRow: View {
    @ObservedObject var store: SettingsStore
    @State private var token = ""

    var body: some View {
        LabeledContent(tr("Token", "Токен")) {
            HStack {
                SecureField("", text: $token, prompt: Text(store.tokenStored ? tr("saved in the keychain", "сохранён в связке ключей") : tr("not needed for a local server", "для локального сервера не нужен")))
                    .labelsHidden().onSubmit(save)
                Button(tr("Save", "Сохранить"), action: save).disabled(token.isEmpty)
                if store.tokenStored { Button(tr("Remove", "Удалить")) { store.removeToken() } }
            }
        }
    }

    private func save() {
        store.saveToken(token)
        token = ""
    }
}
