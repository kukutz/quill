import FluidAudio
import Foundation

/// The speech models quill offers by name. Settings shows this list; the
/// engines read the config through it, so the two can't drift apart.
/// Any other Whisper model can be used by its address, see `WhisperSource`.
struct SpeechModel: Equatable, Identifiable, Sendable {
    enum Languages: Sendable { case any, european, english, russian }

    /// `transcription.engine`.
    let engine: String
    /// `transcription.model`; empty for an engine with a single model.
    let value: String
    let name: String
    let maker: String
    let megabytes: Int
    let languages: Languages
    /// The folder in argmaxinc/whisperkit-coreml, for Whisper.
    var folder = ""
    /// The same model with its weights squeezed: smaller, a bit less exact.
    var compressed = false

    /// The full name, with the maker and the size.
    var title: String {
        "\(name)\(compressed ? tr(" compressed", " сжатая") : "") (\(maker)), \(size)"
    }
    var id: String { "\(engine):\(value)" }

    static let whisper = [
        whisper("large-v3-turbo", "Large v3 Turbo", 1640, "openai_whisper-large-v3-v20240930_turbo"),
        whisper("large-v3-turbo-626mb", "Large v3 Turbo", 627, "openai_whisper-large-v3-v20240930_626MB", compressed: true),
        whisper("large-v3", "Large v3", 3090, "openai_whisper-large-v3"),
        whisper("large-v3-947mb", "Large v3", 948, "openai_whisper-large-v3_947MB", compressed: true),
        whisper("large-v2", "Large v2", 3090, "openai_whisper-large-v2"),
        whisper("medium", "Medium", 1530, "openai_whisper-medium"),
        whisper("small", "Small", 486, "openai_whisper-small"),
        whisper("base", "Base", 147, "openai_whisper-base"),
        whisper("tiny", "Tiny", 77, "openai_whisper-tiny"),
        SpeechModel(
            engine: "whisper", value: "distil-large-v3", name: "Distil-Whisper Large v3", maker: "Hugging Face",
            megabytes: 1515, languages: .english, folder: "distil-whisper_distil-large-v3"),
    ]

    static let parakeet = [
        SpeechModel(
            engine: "parakeet", value: "v3", name: "Parakeet TDT 0.6B v3", maker: "NVIDIA", megabytes: 483, languages: .european),
        SpeechModel(
            engine: "parakeet", value: "ultra", name: "Parakeet Ultra", maker: "Moondream", megabytes: 632, languages: .european),
        SpeechModel(
            engine: "parakeet", value: "redux", name: "Parakeet Redux", maker: "Moondream", megabytes: 220, languages: .european),
        SpeechModel(
            engine: "parakeet", value: "v2", name: "Parakeet TDT 0.6B v2", maker: "NVIDIA", megabytes: 464, languages: .english),
        SpeechModel(
            engine: "parakeet", value: "bark3", name: "Underdog Bark 3.0", maker: "Conway Research", megabytes: 436, languages: .english),
    ]

    static let gigaAM = SpeechModel(
        engine: "gigaam", value: "", name: "GigaAM v4 E2E RNN-T", maker: "Sber", megabytes: 1000, languages: .russian)

    static let all = whisper + [gigaAM] + parakeet

    private static func whisper(_ value: String, _ name: String, _ megabytes: Int, _ folder: String, compressed: Bool = false) -> SpeechModel {
        SpeechModel(
            engine: "whisper", value: value, name: "Whisper \(name)", maker: "OpenAI", megabytes: megabytes, languages: .any,
            folder: folder, compressed: compressed)
    }

    /// The listed model a config value names; nil value means the engine's
    /// default, its first one.
    static func listed(engine: String, value: String?) -> SpeechModel? {
        if engine == gigaAM.engine { return gigaAM }
        let models = all.filter { $0.engine == engine }
        return value == nil ? models.first : models.first { $0.value == value }
    }

    /// Whether the engine can do anything with the value.
    static func accepts(engine: String, value: String) -> Bool {
        engine == "whisper"
            ? WhisperEngine.resolveModel(value) != nil
            : engine != gigaAM.engine && listed(engine: engine, value: value) != nil
    }

    /// What it is best at, for the ones worth choosing first.
    var recommendedFor: String? {
        switch id {
        case "whisper:large-v3-turbo": tr("for any language", "для любого языка")
        case "gigaam:": tr("for Russian", "для русского")
        case "parakeet:v3": tr("the fastest", "самая быстрая")
        default: nil
        }
    }

    var languageNames: String {
        switch languages {
        case .any: tr("about 100 languages", "около 100 языков")
        case .european: tr("25 European languages, Russian included", "25 европейских языков, включая русский")
        case .english: tr("English only", "только английский")
        case .russian: tr("Russian only", "только русский")
        }
    }

    var size: String {
        guard megabytes >= 1000 else { return tr("\(megabytes) MB", "\(megabytes) МБ") }
        let gigabytes = (Double(megabytes) / 1000).formatted(
            .number.precision(.fractionLength(0...1)).locale(Locale(identifier: tr("en_US", "ru_RU"))))
        return tr("\(gigabytes) GB", "\(gigabytes) ГБ")
    }

    var parakeetVersion: AsrModelVersion {
        switch value {
        case "ultra": .ultra
        case "redux": .redux
        case "v2": .v2
        case "bark3": .bark3
        default: .v3
        }
    }

    var isDownloaded: Bool {
        switch engine {
        case "whisper": return WhisperEngine.resolveModel(value)?.missingParts.isEmpty == true
        case "parakeet":
            let version = parakeetVersion
            return AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: version), version: version)
        default: return GigaAM.missingFiles().isEmpty
        }
    }
}

/// Where a Whisper model converted to Core ML for WhisperKit comes from: a
/// folder in a Hugging Face repository or one on this Mac.
struct WhisperSource: Equatable, Sendable {
    static let mainRepo = "argmaxinc/whisperkit-coreml"

    /// "owner/name", nil for a folder on this Mac.
    var repo: String?
    /// The folder's name in the repository, or its path on this Mac.
    var folder: String

    /// Accepts the address of a model the list doesn't have:
    /// - a folder of the main repository, "openai_whisper-small.en";
    /// - "owner/repository/folder" on Hugging Face, or the page's link;
    /// - "/path" or "~/path" on this Mac.
    init?(address raw: String) {
        var address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.hasPrefix("/") || address.hasPrefix("~/") {
            self.init(repo: nil, folder: (address as NSString).expandingTildeInPath)
            return
        }
        if let link = address.range(of: "https://huggingface.co/", options: .anchored) {
            address.removeSubrange(link)
            address = address.replacingOccurrences(of: "/tree/main/", with: "/")
        }
        let parts = address.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // The library matches folders by wildcard, so only plain names pass.
        guard parts.allSatisfy({ $0.wholeMatch(of: /[A-Za-z0-9_-][A-Za-z0-9._-]*/) != nil }) else { return nil }
        switch parts.count {
        case 1 where address.contains("whisper"): self.init(repo: Self.mainRepo, folder: address)
        case 3: self.init(repo: parts[0...1].joined(separator: "/"), folder: parts[2])
        default: return nil
        }
    }

    init(repo: String?, folder: String) { (self.repo, self.folder) = (repo, folder) }

    /// The folder with the model's files, there already or once downloaded.
    var directory: URL {
        guard let repo else { return URL(fileURLWithPath: folder, isDirectory: true) }
        return WhisperEngine.modelStore.appendingPathComponent("models/\(repo)/\(folder)", isDirectory: true)
    }

    /// The parts of the model that aren't in the folder.
    var missingParts: [String] {
        ["MelSpectrogram", "AudioEncoder", "TextDecoder"].filter { part in
            !["mlmodelc", "mlpackage"].contains {
                FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(part).\($0)").path)
            }
        }
    }
}
