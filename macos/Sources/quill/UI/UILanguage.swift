import Synchronization

/// Language of quill's own menus, windows and assistant answers.
enum UILanguage: String, CaseIterable, Sendable {
    case en, ru

    private static let cached = Mutex<UILanguage?>(nil)

    /// For tests.
    @TaskLocal static var forced: UILanguage?

    /// The configured one, read once: labels are drawn many times a second.
    static var current: UILanguage {
        if let forced { return forced }
        return cached.withLock { value in
            if let value { return value }
            let configured = Config.uiLanguage()
            value = configured
            return configured
        }
    }

    /// Call after the config changed.
    static func reload() { cached.withLock { $0 = nil } }
}

/// The text in the interface language. Both versions sit side by side at the
/// call site: two languages don't justify a resource bundle, which a single
/// binary couldn't carry anyway.
func tr(_ english: String, _ russian: String) -> String {
    UILanguage.current == .ru ? russian : english
}
