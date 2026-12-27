import Foundation
import Network

/// A tiny HTTP server for programs on this Mac: loopback only, one short JSON
/// request per connection.
final class LocalServer: @unchecked Sendable {
    struct Request: Equatable {
        var method: String
        var path: String
        /// Names in lower case.
        var headers: [String: String]
        var body: Data

        enum Problem: Error { case malformed, tooLong }

        static let headLimit = 16 * 1024
        static let bodyLimit = 256 * 1024

        /// nil while more is to come.
        static func parse(_ data: Data) throws -> Request? {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
                if data.count > headLimit { throw Problem.tooLong }
                return nil
            }
            guard end.lowerBound - data.startIndex <= headLimit else { throw Problem.tooLong }
            guard let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else { throw Problem.malformed }
            let lines = head.components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            guard first.count == 3, first[2].hasPrefix("HTTP/1.") else { throw Problem.malformed }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { throw Problem.malformed }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard headers["transfer-encoding"] == nil else { throw Problem.malformed }
            let length = try headers["content-length"].map { text in
                guard let length = Int(text), length >= 0 else { throw Problem.malformed }
                return length
            } ?? 0
            guard length <= bodyLimit else { throw Problem.tooLong }
            guard data.endIndex - end.upperBound >= length else { return nil }
            let path = first[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
            return Request(
                method: String(first[0]), path: String(path), headers: headers,
                body: Data(data[end.upperBound..<(end.upperBound + length)]))
        }
    }

    struct Response {
        var status: Int
        var json: [String: Any]

        var data: Data {
            let body = (try? JSONSerialization.data(withJSONObject: json, options: .sortedKeys)) ?? Data("{}".utf8)
            let reason = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found"][status] ?? "Error"
            return Data(
                "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
                + body
        }
    }

    private let port: UInt16
    private let handle: @Sendable (Request) -> Response
    private let queue = DispatchQueue(label: "quill.local-server", qos: .utility)
    private var listener: NWListener?
    private var open = 0
    private static let maxOpen = 32

    init(port: UInt16, handle: @escaping @Sendable (Request) -> Response) {
        self.port = port
        self.handle = handle
    }

    /// `onState` gets nil once it listens, or why it doesn't.
    func start(onState: @escaping @Sendable (String?) -> Void) {
        queue.async { [self] in
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
            parameters.allowLocalEndpointReuse = true
            do {
                let listener = try NWListener(using: parameters)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: onState(nil)
                    case .failed(let error), .waiting(let error): onState("\(error)")
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] in self?.serve($0) }
                self.listener = listener
                listener.start(queue: queue)
            } catch {
                onState("\(error)")
            }
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
        }
    }

    private func serve(_ connection: NWConnection) {
        guard open < Self.maxOpen else {
            connection.cancel()
            return
        }
        open += 1
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed: connection.cancel()
            case .cancelled:
                self?.open -= 1
                connection.stateUpdateHandler = nil
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak connection] in connection?.cancel() }
        receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ before: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self, error == nil else { return connection.cancel() }
            let data = before + (data ?? Data())
            let response: Response
            do {
                if let request = try Request.parse(data) {
                    response = handle(request)
                } else if done {
                    return connection.cancel()
                } else {
                    return receive(connection, data)
                }
            } catch {
                response = Response(status: 400, json: ["error": "malformed or too long request"])
            }
            connection.send(content: response.data, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
