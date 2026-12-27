import ArgumentParser
import Foundation

/// Takes reports about calls from a browser extension, quill's or anybody
/// else's. See `browser/PROTOCOL.md`.
final class FeedServer: @unchecked Sendable {
    static let port: UInt16 = 47391

    private let feed: CallFeed
    private let connections: FeedConnections
    /// For `quill listen`.
    var onCall: (@Sendable (FedCall, String) -> Void)?
    private var server: LocalServer?

    init(feed: CallFeed = .shared, connections: FeedConnections = .shared) {
        (self.feed, self.connections) = (feed, connections)
    }

    func start(onState: @escaping @Sendable (String?) -> Void) {
        let server = LocalServer(port: Self.port) { [weak self] in
            self?.answer($0) ?? .init(status: 404, json: [:])
        }
        self.server = server
        server.start(onState: onState)
    }

    func stop() {
        server?.stop()
        server = nil
    }

    func answer(_ request: LocalServer.Request) -> LocalServer.Response {
        func refuse(_ status: Int, _ why: String) -> LocalServer.Response { .init(status: status, json: ["error": why]) }

        // A page can reach this port too, directly or under a name of its own
        // that it points here. The browser says whose request it is.
        guard ["127.0.0.1:\(Self.port)", "localhost:\(Self.port)"].contains(request.headers["host"]?.lowercased()) else {
            return refuse(403, "wrong host")
        }
        let origin = request.headers["origin"]
        if let origin, origin == "null" || origin.lowercased().hasPrefix("http") { return refuse(403, "web pages may not connect") }

        let scheme = "bearer "
        guard let header = request.headers["authorization"], header.lowercased().hasPrefix(scheme) else {
            return refuse(401, "no key: send Authorization: Bearer <key>")
        }
        let key = header.dropFirst(scheme.count).trimmingCharacters(in: .whitespaces)
        guard key.count >= FeedConnections.minKey else { return refuse(401, "the key is shorter than \(FeedConnections.minKey) characters") }

        if request.path == "/v1/pair" {
            guard request.method == "POST" else { return refuse(404, "POST only") }
            let name = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?["name"] as? String ?? ""
            switch connections.ask(key: key, name: name, origin: origin) {
            case .allowed: return .init(status: 200, json: ["state": "allowed"])
            case .waiting: return .init(status: 202, json: ["state": "waiting"])
            case .refused: return .init(status: 403, json: ["state": "refused"])
            }
        }
        guard let connection = connections.find(key) else { return refuse(401, "not allowed yet: POST /v1/pair") }
        let status: [String: Any] = ["recording": feed.recording, "names": Config.callNamesEnabled()]
        switch (request.method, request.path) {
        case ("GET", "/v1/status"):
            return .init(status: 200, json: status)
        case ("POST", "/v1/call"):
            do {
                var call = try FedCall.read(request.body)
                // Names are saved only when the user wants them.
                if !Config.callNamesEnabled(), onCall == nil { (call.people, call.me) = (nil, nil) }
                feed.take(call, from: connection.id)
                onCall?(call, connection.name)
                return .init(status: 200, json: status)
            } catch {
                return refuse(400, "\(error)")
            }
        default:
            return refuse(404, "no such address")
        }
    }
}

struct Listen: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show what a browser extension reports, for writing one or a site's rules. Quit Quill first."
    )

    mutating func run() async throws {
        // Lets everybody in, and forgets them.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("quill-listen-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let connections = FeedConnections(file: scratch)
        connections.onAsk = { [weak connections] in
            for one in connections?.waiting() ?? [] {
                try? connections?.allow(one.id)
                print("connected: \(one.name) \(one.origin ?? "")")
                fflush(stdout)
            }
        }
        let server = FeedServer(feed: CallFeed(), connections: connections)
        server.onCall = { call, _ in
            let people = (call.people ?? []).map { ($0.speaking == true ? "*" : "") + $0.name }.joined(separator: ", ")
            let me = call.me.map { " · me: \($0)" } ?? ""
            print("\(Date().formatted(date: .omitted, time: .standard)) \(call.in_call ? "in call" : "left") · \(call.service)\(me) · \(people)")
            fflush(stdout)
        }
        let failure: String? = await withCheckedContinuation { done in
            let first = Once()
            server.start { state in if first.claim() { done.resume(returning: state) } }
        }
        if let failure { throw ValidationError("can't listen on port \(FeedServer.port), is Quill running? (\(failure))") }
        print("listening on 127.0.0.1:\(FeedServer.port) · names speaking now are marked with * · ^C to quit")
        fflush(stdout)
        while true { try await Task.sleep(for: .seconds(3600)) }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func claim() -> Bool { lock.withLock { defer { used = true }; return !used } }
    }
}
