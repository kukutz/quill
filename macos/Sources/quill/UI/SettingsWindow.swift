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

    func show(_ pane: SettingsView.Pane? = nil) {
        Self.installEditMenu()
        if let pane { store.asked = pane }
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
    @Published private(set) var voices: [VoiceProfile] = []
    /// Programs that may tell of calls, and those that ask to.
    @Published private(set) var connections: [FeedConnections.Connection] = []
    @Published private(set) var asking: [FeedConnections.Connection] = []
    /// The pane to turn to.
    @Published var asked: SettingsView.Pane?
    /// Bumped to redraw: the values themselves are read from `Config`, which
    /// also knows the defaults.
    @Published private var revision = 0
    private var installing: Task<Void, Never>?
    private let file: ConfigFile
    private let library: VoiceProfileStore
    private let feeds: FeedConnections
    var onChange: (() -> Void)?

    init(file: ConfigFile = ConfigFile(), library: VoiceProfileStore = VoiceProfileStore(), feeds: FeedConnections = .shared) {
        (self.file, self.library, self.feeds) = (file, library, feeds)
    }

    func refresh() {
        do {
            _ = try file.read()
            problem = nil
        } catch {
            problem = "\(error)"
        }
        microphones = PreferredInputGuard.inputDevices().filter { !$0.isBuiltIn }.map(\.name)
        tokenStored = AssistToken.isStored()
        loadVoices()
        loadConnections()
        revision += 1
    }

    private func loadVoices() {
        do {
            voices = try library.load().profiles.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch {
            voices = []
            problem = "\(error)"
        }
    }

    private func loadConnections() { (connections, asking) = (feeds.list, feeds.waiting()) }

    func allow(_ id: String) { editConnections { try $0.allow(id) } }

    func refuse(_ id: String) { editConnections { $0.refuse(id) } }

    func disconnect(_ id: String) { editConnections { try $0.remove(id) } }

    private func editConnections(_ change: (FeedConnections) throws -> Void) {
        do {
            problem = nil
            try change(feeds)
        } catch {
            problem = "\(error)"
        }
        loadConnections()
    }

    func renameVoice(_ id: String, to name: String) { editVoices { try $0.rename(id: id, to: name) } }

    func removeVoice(_ id: String) { editVoices { try $0.remove(id: id) } }

    private func editVoices(_ change: (VoiceProfileStore) throws -> Void) {
        do {
            problem = nil
            try change(library)
        } catch {
            problem = "\(error)"
            return
        }
        loadVoices()
    }

    var opensAtLogin: Binding<Bool> {
        Binding {
            LoginAgent().isOn
        } set: { [weak self] on in
            do {
                try on ? LoginAgent().turnOn() : LoginAgent().turnOff()
                self?.problem = nil
            } catch {
                self?.problem = "\(error)"
            }
            self?.revision += 1
        }
    }

    func set(_ path: String, _ value: Any?) { edit { try $0.set(path, to: value) } }

    func chooseModel(engine: String, value: String) { edit { try $0.chooseModel(engine: engine, value: value) } }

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
        case general, transcription, voices, calls, live, assistant
        var id: Self { self }

        var title: String {
            switch self {
            case .general: tr("General", "Основные")
            case .transcription: tr("Transcription", "Расшифровка")
            case .voices: tr("Voices", "Голоса")
            case .calls: tr("Calls", "Звонки")
            case .live: tr("Live", "Вживую")
            case .assistant: tr("Assistant", "Помощник")
            }
        }

        var icon: String {
            switch self {
            case .general: "gearshape"
            case .transcription: "text.quote"
            case .voices: "person.wave.2"
            case .calls: "phone"
            case .live: "captions.bubble"
            case .assistant: "sparkles"
            }
        }
    }

    @ObservedObject var store: SettingsStore
    @State var pane = Pane.general
    /// "My own model" is picked but has no address yet.
    @State private var addingModel = false
    @State private var modelProblem: String?
    @State private var renaming: VoiceProfile?
    @State private var newName = ""
    @State private var deleting: VoiceProfile?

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
                case .voices: voices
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
        .onAppear(perform: turn)
        .onChange(of: store.asked) { turn() }
    }

    private func turn() {
        guard let asked = store.asked else { return }
        pane = asked
        store.asked = nil
    }

    // MARK: General

    @ViewBuilder private var general: some View {
        Section {
            LabeledContent(tr("Version", "Версия")) {
                HStack {
                    Text(verbatim: AppVersion.text)
                    Button(tr("What's new…", "Что нового…")) { NSWorkspace.shared.open(AppVersion.releases) }
                }
            }
            Picker(tr("Interface language", "Язык интерфейса"), selection: store.binding("ui_language") { Config.uiLanguage().rawValue }) {
                Text(verbatim: "English").tag("en")
                Text(verbatim: "Русский").tag("ru")
            }
            Toggle(tr("Open at login", "Открывать при входе в систему"), isOn: store.opensAtLogin)
            LabeledContent(tr("Recordings folder", "Папка записей")) {
                HStack {
                    Text(verbatim: (Config.resolveRoot(cliOverride: nil).path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                    Button(tr("Choose…", "Выбрать…"), action: chooseFolder)
                }
            }
        }
        Section {
            Toggle(isOn: Binding(get: { !microphone.wrappedValue.isEmpty }, set: { microphone.wrappedValue = $0 ? "built-in" : "" })) {
                Text(tr("Don't let headphones switch the microphone", "Не давать наушникам переключать микрофон"))
                Text(
                    tr(
                        "When headphones connect, the Mac switches to their microphone. On: quill switches it back to the one chosen here and never records from a Bluetooth headset. Off: quill leaves the microphone alone and records from the one selected in System Settings.",
                        "Когда подключаются наушники, Mac сам переходит на их микрофон. Включено: quill сразу возвращает микрофон, выбранный здесь, и никогда не пишет с Bluetooth-гарнитуры. Выключено: quill ничего не переключает и пишет с того микрофона, который выбран в Системных настройках."))
            }
            if !microphone.wrappedValue.isEmpty {
                Picker(tr("Microphone to use", "Какой микрофон использовать"), selection: microphone) {
                    Text(tr("Built into the Mac", "Встроенный в Mac")).tag("built-in")
                    ForEach(microphoneNames, id: \.self) { Text(verbatim: $0).tag($0) }
                }
            }
            Toggle(isOn: store.binding("mic_voice_processing", Config.micVoiceProcessing)) {
                Text(tr("Cancel echo from the speakers", "Убирать эхо от колонок"))
                Text(tr("For meetings without headphones; other sound gets a little quieter.", "Для встреч без наушников; остальной звук станет чуть тише."))
            }
        } header: {
            Text(tr("Microphone", "Микрофон"))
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
        let value = Config.transcriptionModel()
        let listed = SpeechModel.listed(engine: engine, value: value)
        let own = addingModel || (listed == nil && engine == "whisper")
        Section {
            Toggle(
                tr("Transcribe recordings", "Расшифровывать записи"),
                isOn: store.binding("transcription.enabled", Config.transcriptionEnabled))
            Picker(tr("Model", "Модель"), selection: modelChoice(own ? Self.ownModel : listed?.id ?? "")) {
                if !own, listed == nil {
                    Text(verbatim: [engine, value ?? ""].joined(separator: " ") + tr(" (unknown)", " (неизвестная)")).tag("")
                }
                Section(tr("Recommended", "Рекомендуем")) {
                    ForEach(SpeechModel.all.filter { $0.recommendedFor != nil }) { model in
                        Text(verbatim: "\(model.title) — \(model.recommendedFor ?? "")").tag(model.id)
                    }
                }
                models("Whisper", SpeechModel.whisper)
                models("Parakeet", SpeechModel.parakeet)
                Section {
                    Text(tr("My own Whisper model…", "Своя модель Whisper…")).tag(Self.ownModel)
                }
            }
            if own {
                ownModelRows(value ?? "")
            } else if let listed {
                LabeledContent(tr("About it", "О модели"), value: about(listed))
                if listed.languages == .english, let language = Config.transcriptionLanguage(), language != "en" {
                    Label(
                        tr("This model knows only English, and the meetings are set to “\(language)”.", "Эта модель знает только английский, а язык встреч — «\(language)»."),
                        systemImage: "exclamationmark.triangle"
                    ).foregroundStyle(.orange).font(.callout)
                }
            }
            if engine != "gigaam" {
                TextRow(
                    tr("Language of the meetings", "Язык встреч"), value: Config.transcriptionLanguage() ?? "",
                    prompt: tr("detect (or en, ru, de…)", "определять (или en, ru, de…)")
                ) { store.set("transcription.language", $0.isEmpty ? nil : $0.lowercased()) }
            }
        } footer: {
            note(
                tr(
                    "Models run on this Mac. Whisper and Parakeet download themselves on first use.",
                    "Модели работают на этом Mac. Whisper и Parakeet скачиваются сами при первом запуске."))
        }
        if engine == "gigaam" { gigaAM }
    }

    private static let ownModel = "own"

    private func models(_ title: String, _ models: [SpeechModel]) -> some View {
        Section(tr("Other \(title)", "Другие \(title)")) {
            ForEach(models.filter { $0.recommendedFor == nil }) { Text(verbatim: $0.title).tag($0.id) }
        }
    }

    private func modelChoice(_ current: String) -> Binding<String> {
        Binding { current } set: { id in
            modelProblem = nil
            addingModel = id == Self.ownModel
            guard let model = SpeechModel.all.first(where: { $0.id == id }) else { return }
            store.chooseModel(engine: model.engine, value: model.value)
        }
    }

    private func about(_ model: SpeechModel) -> String {
        model.languageNames + ", "
            + (model.isDownloaded ? tr("downloaded", "скачана") : tr("not downloaded yet", "ещё не скачана"))
    }

    /// Fields for a model that isn't in the list.
    @ViewBuilder private func ownModelRows(_ value: String) -> some View {
        let source = SpeechModel.listed(engine: "whisper", value: value) == nil ? WhisperSource(address: value) : nil
        TextRow(
            tr("Folder or Hugging Face address", "Папка или адрес на Hugging Face"), value: source == nil ? "" : value,
            prompt: tr("owner/repository/folder", "владелец/репозиторий/папка"), save: chooseOwnModel)
        LabeledContent {
            Button(tr("Choose a folder…", "Выбрать папку…"), action: chooseModelFolder)
        } label: {
            if let modelProblem {
                Text(modelProblem).foregroundStyle(.red).font(.callout)
            } else if let source {
                if source.missingParts.isEmpty {
                    Label(tr("The model is in place", "Модель на месте"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if source.repo == nil {
                    Text(Self.incomplete(source)).foregroundStyle(.red).font(.callout)
                } else {
                    Text(tr("Will be downloaded with the first transcription", "Скачается при первой расшифровке"))
                }
            } else {
                Text(tr("Not chosen yet, the previous model works", "Пока не выбрана, работает прежняя"))
            }
        }
        note(
            tr(
                "Any Whisper model converted to Core ML for WhisperKit: a folder with MelSpectrogram, AudioEncoder and TextDecoder. A folder name from argmaxinc/whisperkit-coreml works too, for example openai_whisper-small.en.",
                "Подойдёт любая модель Whisper, переведённая в Core ML для WhisperKit: папка с MelSpectrogram, AudioEncoder и TextDecoder. Можно указать и имя папки из argmaxinc/whisperkit-coreml, например openai_whisper-small.en."))
    }

    private func chooseOwnModel(_ address: String) {
        guard !address.isEmpty else { return }
        guard let source = WhisperSource(address: address) else {
            modelProblem = tr("Not a folder and not owner/repository/folder", "Это не папка и не владелец/репозиторий/папка")
            return
        }
        guard source.repo != nil || source.missingParts.isEmpty else {
            modelProblem = Self.incomplete(source)
            return
        }
        modelProblem = nil
        store.chooseModel(engine: "whisper", value: address)
        addingModel = false
    }

    private static func incomplete(_ source: WhisperSource) -> String {
        let missing = source.missingParts.joined(separator: ", ")
        return tr("The folder has no \(missing)", "В папке нет \(missing)")
    }

    private func chooseModelFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url { chooseOwnModel(url.path) }
    }

    // MARK: Voices

    @ViewBuilder private var voices: some View {
        Section {
            Toggle(tr("Tell remote speakers apart", "Различать собеседников"), isOn: store.binding("diarization.enabled", Config.diarizationEnabled))
            if Config.diarizationEnabled() {
                Toggle(tr("Name the voices saved below", "Подписывать голоса из списка ниже"), isOn: store.binding("diarization.identify_speakers", Config.speakerIdentificationEnabled))
                Stepper(value: store.binding("diarization.max_speakers", Config.diarizationMaxSpeakers), in: 2...20) {
                    LabeledContent(tr("Remote speakers at most", "Собеседников не больше"), value: "\(Config.diarizationMaxSpeakers())")
                }
            }
        } header: {
            Text(tr("In transcripts", "В расшифровках"))
        }
        Section {
            if store.voices.isEmpty {
                Text(tr("No saved voices", "Сохранённых голосов нет")).foregroundStyle(.secondary)
            }
            ForEach(store.voices, id: \.id) { voice in
                LabeledContent {
                    Button(tr("Rename…", "Переименовать…")) {
                        newName = voice.name
                        renaming = voice
                    }
                    Button(tr("Delete…", "Удалить…")) { deleting = voice }
                } label: {
                    Text(verbatim: voice.name)
                    Text(Self.details(voice))
                }
            }
        } header: {
            Text(tr("Saved voices", "Сохранённые голоса"))
        } footer: {
            note(
                tr(
                    "To save a voice, click its label in the live window, type the name and tick “Remember this voice”. The list keeps voiceprints, not sound. They are biometric data and never leave this Mac.",
                    "Чтобы сохранить голос, нажмите на его подпись в живой расшифровке, введите имя и поставьте галочку «Запомнить голос». Здесь хранятся отпечатки голоса, а не звук. Это биометрия, она не покидает этот Mac."))
        }
        .alert(tr("Rename the voice", "Переименовать голос"), isPresented: shown($renaming), presenting: renaming) { voice in
            TextField(tr("Name", "Имя"), text: $newName)
            Button(tr("Rename", "Переименовать")) { store.renameVoice(voice.id, to: newName) }
            Button(tr("Cancel", "Отмена"), role: .cancel) {}
        } message: { _ in
            Text(tr("Transcripts made earlier keep the old name.", "В уже готовых расшифровках останется прежнее имя."))
        }
        .confirmationDialog(
            tr("Delete the voice “\(deleting?.name ?? "")”?", "Удалить голос «\(deleting?.name ?? "")»?"),
            isPresented: shown($deleting), presenting: deleting
        ) { voice in
            Button(tr("Delete", "Удалить"), role: .destructive) { store.removeVoice(voice.id) }
            Button(tr("Cancel", "Отмена"), role: .cancel) {}
        } message: { _ in
            Text(tr("quill will stop recognising it. This can't be undone.", "quill перестанет узнавать этот голос. Отменить удаление нельзя."))
        }
    }

    private func shown(_ voice: Binding<VoiceProfile?>) -> Binding<Bool> {
        Binding(get: { voice.wrappedValue != nil }, set: { if !$0 { voice.wrappedValue = nil } })
    }

    static func details(_ voice: VoiceProfile) -> String {
        let count = voice.embeddings.count
        let date = voice.updatedAt.formatted(
            .dateTime.day().month().year().locale(Locale(identifier: tr("en_GB", "ru_RU"))))
        return tr("Samples: \(count), updated \(date)", "Образцов: \(count), обновлён \(date)")
    }

    /// The download, until the files are there.
    @ViewBuilder private var gigaAM: some View {
        if !GigaAMInstaller().missing.isEmpty {
            Section {
                switch store.install {
                case .running(let fraction):
                    HStack {
                        ProgressView(value: fraction) { Text(tr("Downloading… \(Int(fraction * 100))%", "Скачиваю… \(Int(fraction * 100))%")) }
                        Button(tr("Cancel", "Отмена")) { store.cancelInstall() }
                    }
                default:
                    LabeledContent(tr("GigaAM isn't downloaded", "GigaAM не скачана")) {
                        Button(tr("Download (\(size))", "Скачать (\(size))")) { store.installGigaAM() }
                    }
                    if case .failed(let why) = store.install { Text(why).foregroundStyle(.red).font(.callout) }
                }
            } footer: {
                note(
                    tr(
                        "Until then Whisper does the work. The files come from Hugging Face and GitHub and are checked before use.",
                        "Пока её нет, работает Whisper. Файлы берутся с Hugging Face и GitHub и проверяются перед использованием."))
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
            Toggle(tr("Kontur Talk (desktop app)", "Контур Толк (приложение)"), isOn: store.binding("auto_record.talk", Config.talkAutoRecordEnabled))
            Toggle(isOn: store.binding("auto_record.browsers", Config.browserAutoRecordEnabled)) {
                Text(tr("Calls in a browser", "Звонки в браузере"))
                Text(
                    tr(
                        "Google Meet, Zoom and Telemost. While a browser uses the microphone, quill looks at the address and buttons of its open tab.",
                        "Google Meet, Zoom и Телемост. Пока браузер использует микрофон, quill смотрит на адрес и кнопки открытой вкладки."))
            }
            if Config.browserAutoRecordEnabled(), !Config.browserExtensionEnabled() || store.connections.isEmpty {
                permission(tr("Accessibility", "Универсальный доступ"), granted: AXIsProcessTrusted(), pane: "Privacy_Accessibility")
            }
            if Config.zoomAutoRecordEnabled() || Config.telemostAutoRecordEnabled() || Config.talkAutoRecordEnabled() || Config.browserAutoRecordEnabled() {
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
            Toggle(isOn: store.binding("browser_extension.enabled", Config.browserExtensionEnabled)) {
                Text(tr("Listen to the browser extension", "Слушать расширение браузера"))
                Text(
                    tr(
                        "It tells quill when a call in a browser starts and ends, whichever tab is in front, and who is speaking. New sites are added in the extension, without a new quill.",
                        "Оно сообщает quill, когда звонок в браузере начался и закончился, какая бы вкладка ни была открыта, и кто говорит. Новые сайты добавляются в расширении, без обновления quill."))
            }
            if Config.browserExtensionEnabled() {
                ForEach(store.asking) { one in
                    LabeledContent {
                        Button(tr("Allow", "Разрешить")) { store.allow(one.id) }
                        Button(tr("Refuse", "Отказать")) { store.refuse(one.id) }
                    } label: {
                        Text(tr("“\(one.name)” asks to connect", "«\(one.name)» просит подключиться")).bold()
                        if let origin = one.origin { Text(verbatim: origin) }
                    }
                }
                ForEach(store.connections) { one in
                    LabeledContent {
                        Button(tr("Disconnect", "Отключить")) { store.disconnect(one.id) }
                    } label: {
                        Text(verbatim: one.name)
                        if let origin = one.origin { Text(verbatim: origin) }
                    }
                }
                if store.asking.isEmpty, store.connections.isEmpty {
                    Text(tr("Nothing is connected: click quill's icon in the browser, then Connect.", "Ничего не подключено: нажмите значок quill в браузере, затем «Подключить».")).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(tr("Browser extension", "Расширение браузера"))
        }
        Section {
            Toggle(isOn: store.binding("call_names.enabled", Config.callNamesEnabled)) {
                Text(tr("Take names from the call window", "Брать имена из окна звонка"))
                Text(
                    tr(
                        "Names voices after the Zoom, Telemost or Kontur Talk tile that is speaking, or after the browser extension's word, and starts a new recording when one Zoom meeting follows another.",
                        "Подписывает голоса по говорящей плитке Zoom, Телемоста или Толка либо по данным расширения браузера и начинает новую запись, когда одна встреча Zoom сменяет другую."))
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
                Text(
                    tr(
                        "Works on this Mac with NVIDIA's Nemotron 3.5 ASR Streaming Multilingual 0.6B. The first start downloads it (about 650 MB) and takes a few minutes.",
                        "Работает на этом Mac, модель — Nemotron 3.5 ASR Streaming Multilingual 0.6B (NVIDIA). При первом включении она скачивается (около 650 МБ), это несколько минут."))
            }
            if Config.liveEnabled() {
                Toggle(tr("Open the window when a recording starts", "Открывать окно с началом записи"), isOn: store.binding("live.show_window", Config.liveShowWindow))
                Stepper(value: store.binding("live.text_size", Config.liveTextSize), in: Config.liveTextSizes) {
                    LabeledContent(tr("Text size", "Размер текста")) { Text(verbatim: "\(Config.liveTextSize())") }
                    Text(tr("Also A− and A+ in the window's title bar.", "Ещё это кнопки A− и A+ в заголовке окна."))
                }
                Toggle(isOn: store.binding("live.refine", Config.liveRefine)) {
                    Text(tr("Correct each line with a more accurate model", "Уточнять каждую реплику более точной моделью"))
                    Text(tr("GigaAM when it is chosen in Transcription, otherwise Whisper. It stays in memory during the recording.", "Это GigaAM, если она выбрана в «Расшифровке», иначе Whisper. Модель занимает память всю запись."))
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
