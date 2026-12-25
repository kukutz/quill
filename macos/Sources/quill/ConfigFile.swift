import Foundation

/// Edits `config.json` one value at a time and leaves everything else in it,
/// including keys quill doesn't know, as it was.
struct ConfigFile {
    enum Problem: Error, CustomStringConvertible {
        case notJSON(URL)

        var description: String {
            switch self {
            case .notJSON(let url):
                tr(
                    "\(url.path) is not valid JSON; fix or remove it first",
                    "\(url.path) — не JSON; сначала исправьте или удалите файл")
            }
        }
    }

    var url = Config.path

    func read() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Problem.notJSON(url)
        }
        return json
    }

    /// Set (or with nil remove) the value at a dotted path such as
    /// "live.assist.model".
    func set(_ path: String, to value: Any?) throws {
        let json = Self.setting(try read(), path.split(separator: ".").map(String.init)[...], to: value)
        var data = try JSONSerialization.data(
            withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        // The file may be a link into somebody's dotfiles: write through it.
        let target = url.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
    }

    /// Switch the engine. `transcription.model` means something else to each
    /// engine, so a value the new one doesn't know goes.
    func chooseEngine(_ engine: String) throws {
        try set("transcription.engine", to: engine)
        let model = (try read()["transcription"] as? [String: Any])?["model"] as? String
        if let model, !SpeechModel.accepts(engine: engine, value: model) { try set("transcription.model", to: nil) }
    }

    /// Switch the engine and its model together; an empty value means the
    /// engine's default.
    func chooseModel(engine: String, value: String) throws {
        try set("transcription.engine", to: engine)
        try set("transcription.model", to: value.isEmpty ? nil : value)
    }

    static func setting(_ json: [String: Any], _ path: ArraySlice<String>, to value: Any?) -> [String: Any] {
        guard let key = path.first else { return json }
        var json = json
        if path.count == 1 {
            json[key] = value
        } else {
            let inner = setting(json[key] as? [String: Any] ?? [:], path.dropFirst(), to: value)
            json[key] = inner.isEmpty ? nil : inner
        }
        return json
    }
}
