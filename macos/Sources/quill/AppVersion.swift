import Foundation

/// The version `scripts/build-macos` takes from CHANGELOG.md and puts into
/// Quill.app. A binary built without it is a developer's.
enum AppVersion {
    static let releases = URL(string: "https://github.com/kukutz/quill/releases")!

    static var text: String {
        // The `quill` command is a link into the app.
        let program = Bundle.main.executableURL?.resolvingSymlinksInPath()
        let info = program.map { $0.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist") }
        return text(info.flatMap { NSDictionary(contentsOf: $0) as? [String: Any] })
    }

    static func text(_ info: [String: Any]?) -> String {
        guard let version = info?["CFBundleShortVersionString"] as? String else { return "development build" }
        return (info?["CFBundleVersion"] as? String).map { "\(version) (\($0))" } ?? version
    }
}
