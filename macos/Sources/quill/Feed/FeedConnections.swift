import CryptoKit
import Foundation

/// Who may tell quill about calls. A program makes up a key, sends it with
/// every request, and asks to be let in; the user allows it in Settings. Only
/// the key's hash is kept.
final class FeedConnections: @unchecked Sendable {
    struct Connection: Codable, Equatable, Identifiable, Sendable {
        /// The key's SHA-256.
        var id: String
        /// What the program calls itself.
        var name: String
        /// The extension's address, given by the browser and not by it.
        var origin: String?
        var added: Date
    }

    enum Answer: Equatable { case allowed, waiting, refused }

    static let shared = FeedConnections(
        file: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/quill/connections.json"))

    private let file: URL
    private let lock = NSLock()
    private var allowed: [Connection]
    private var pending: [Connection] = []
    /// Keys and addresses refused since launch, so as not to ask again and again.
    private var refused: Set<String> = []
    /// Called on any queue when a program asks to be let in.
    var onAsk: (@Sendable () -> Void)?

    static let minKey = 32
    private static let maxPending = 3
    private static let askFor: TimeInterval = 10 * 60

    init(file: URL) {
        self.file = file
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        allowed = (try? Data(contentsOf: file)).flatMap { try? decoder.decode([Connection].self, from: $0) } ?? []
    }

    var list: [Connection] { lock.withLock { allowed } }

    func waiting(at now: Date = Date()) -> [Connection] {
        lock.withLock {
            pending.removeAll { now.timeIntervalSince($0.added) > Self.askFor }
            return pending
        }
    }

    static func id(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The connection with this key, if it was allowed.
    func find(_ key: String) -> Connection? {
        let id = Self.id(key)
        return lock.withLock { allowed.first { $0.id == id } }
    }

    func ask(key: String, name: String, origin: String?, at now: Date = Date()) -> Answer {
        let id = Self.id(key)
        let waiting = waiting(at: now)
        let isNew: Bool? = lock.withLock {
            if allowed.contains(where: { $0.id == id }) { return nil }
            if waiting.contains(where: { $0.id == id }) { return false }
            guard !refused.contains(id), !refused.contains(origin ?? id), pending.count < Self.maxPending else { return nil }
            let name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(60)
            pending.append(.init(id: id, name: name.isEmpty ? "?" : String(name), origin: origin, added: now))
            return true
        }
        guard let isNew else { return find(key) == nil ? .refused : .allowed }
        if isNew { onAsk?() }
        return .waiting
    }

    func allow(_ id: String) throws {
        try change {
            guard let i = pending.firstIndex(where: { $0.id == id }) else { return }
            allowed.append(pending.remove(at: i))
        }
    }

    func refuse(_ id: String) {
        lock.withLock {
            guard let i = pending.firstIndex(where: { $0.id == id }) else { return }
            let gone = pending.remove(at: i)
            refused.insert(gone.id)
            if let origin = gone.origin { refused.insert(origin) }
        }
    }

    func remove(_ id: String) throws { try change { allowed.removeAll { $0.id == id } } }

    private func change(_ edit: () -> Void) throws {
        try lock.withLock {
            let before = (allowed, pending)
            edit()
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try encoder.encode(allowed).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch {
                (allowed, pending) = before
                throw error
            }
        }
    }
}
