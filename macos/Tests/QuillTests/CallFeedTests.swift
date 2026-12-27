import Foundation
import Testing

@testable import quill

@Suite("Calls told by a browser extension")
struct CallFeedTests {
    private func call(_ id: String = "abc", on: Bool = true, me: String? = nil, _ people: [(String, Bool)]? = nil) -> FedCall {
        FedCall(call: id, service: "Test Call", in_call: on, me: me, people: people?.map { .init(name: $0.0, speaking: $0.1) })
    }

    // MARK: The report

    @Test func aReportIsReadAndTheUnknownIgnored() throws {
        let read = try FedCall.read(Data(#"{"call":"a","service":"Meet\nme","in_call":true,"new":[1],"people":[{"name":" Ann  Example ","speaking":false,"hand":1},{"name":"Ann Example","speaking":true},{"name":""}]}"#.utf8))
        #expect(read.service == "Meet me")
        #expect(read.people == [.init(name: "Ann Example", speaking: true)])
        #expect(read.me == nil)
    }

    @Test func aWrongReportSaysWhatIsWrong() {
        for (text, why) in [
            (#"{"service":"Meet","in_call":true}"#, "call"), (#"{"call":"a","service":"Meet","in_call":"yes"}"#, "in_call"),
            (#"{"call":"","service":"Meet","in_call":true}"#, "call"), ("nonsense", "JSON"),
        ] {
            let error = #expect(throws: FedCall.Problem.self) { try FedCall.read(Data(text.utf8)) }
            #expect(error?.description.contains(why) == true)
        }
    }

    // MARK: Calls going on

    @Test func aCallLastsWhileItIsReported() {
        let feed = CallFeed()
        let now = Date()
        feed.take(call(), from: "x", at: now)
        #expect(feed.calls(at: now.addingTimeInterval(10)).map(\.meeting) == ["abc"])
        #expect(feed.calls(at: now.addingTimeInterval(16)).isEmpty)
        feed.take(call(), from: "x", at: now)
        feed.take(call(on: false), from: "other", at: now)
        #expect(feed.calls(at: now).count == 1)
        feed.take(call(on: false), from: "x", at: now)
        #expect(feed.calls(at: now).isEmpty)
    }

    @Test func peopleAreThoseOfTheCallRecorded() {
        let feed = CallFeed()
        let now = Date()
        feed.take(call("one", me: "Ann", [("Ann", false), ("Boris", true)]), from: "x", at: now)
        feed.take(call("one", [("Ann", false)]), from: "x", at: now.addingTimeInterval(1))
        feed.take(call("two", [("Clara", true)]), from: "x", at: now.addingTimeInterval(2))
        let one = feed.people(in: "one", at: now.addingTimeInterval(3))
        #expect(one?.people.map(\.name) == ["Ann"])
        #expect(one?.everSeen == 2)
        #expect(feed.people(in: nil, at: now.addingTimeInterval(3))?.people.map(\.name) == ["Clara"])
    }

    @Test func whoIsCredited() {
        func credited(_ people: [(String, Bool)], own: String? = "Ann", everSeen: Int = 3) -> String? {
            SpeakerTimeline.reported(people.map { .init(name: $0.0, speaking: $0.1) }, own: own, everSeen: everSeen)
        }
        #expect(credited([("Ann", false), ("Boris", true), ("Clara", false)]) == "Boris")
        #expect(credited([("Ann", true), ("Boris", true)]) == "Boris")
        #expect(credited([("Boris", true), ("Clara", true)]) == nil)
        #expect(credited([("Ann", false), ("Boris", false)], everSeen: 2) == "Boris")
        #expect(credited([("Ann", false), ("Boris", false)], everSeen: 3) == nil)
    }

    // MARK: Together with what quill sees itself

    private let fedOne = CallIdentity(service: .fed, processID: 0, meeting: "one", site: "Test Call")
    private let fedTwo = CallIdentity(service: .fed, processID: 0, meeting: "two", site: "Test Call")
    private let seenOne = CallIdentity(service: .meetWeb, processID: 7, meeting: "one")
    private let seenTwo = CallIdentity(service: .meetWeb, processID: 7, meeting: "two")

    @Test func oneCallToldTwiceStaysOne() {
        #expect(CallFeed.follow(active: nil, fed: [fedOne], seen: seenOne) == fedOne)
        #expect(CallFeed.follow(active: fedOne, fed: [fedOne], seen: seenOne) == fedOne)
        // The extension was connected during the call.
        #expect(CallFeed.follow(active: seenOne, fed: [fedOne], seen: seenOne) == seenOne)
        // Muted: the browser let the microphone go.
        #expect(CallFeed.follow(active: seenOne, fed: [fedOne], seen: nil) == seenOne)
        // The extension was reloaded.
        #expect(CallFeed.follow(active: fedOne, fed: [], seen: seenOne) == fedOne)
    }

    @Test func anotherCallIsAnother() {
        #expect(CallFeed.follow(active: fedOne, fed: [fedTwo], seen: seenTwo) == fedTwo)
        #expect(CallFeed.follow(active: seenOne, fed: [], seen: seenTwo) == seenTwo)
        #expect(CallFeed.follow(active: fedOne, fed: [], seen: nil) == nil)
        #expect(CallFeed.follow(active: .init(service: .zoom, processID: 1), fed: [fedOne], seen: nil) == fedOne)
    }

    // MARK: Who may tell

    private func scratch() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("quill-\(UUID().uuidString)/connections.json") }
    private let key = String(repeating: "k", count: 40)

    private func request(
        _ path: String, key: String? = nil, body: String = "{}", _ more: [String: String] = [:]
    ) -> LocalServer.Request {
        var headers = ["host": "127.0.0.1:\(FeedServer.port)"].merging(more) { $1 }
        if let key { headers["authorization"] = "Bearer \(key)" }
        return .init(method: "POST", path: path, headers: headers, body: Data(body.utf8))
    }

    @Test func onlyTheAllowedAreHeard() throws {
        let file = scratch()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let connections = FeedConnections(file: file)
        let feed = CallFeed()
        let server = FeedServer(feed: feed, connections: connections)
        let report = #"{"call":"a","service":"Test","in_call":true}"#
        #expect(server.answer(request("/v1/call", body: report)).status == 401)
        #expect(server.answer(request("/v1/call", key: "short", body: report)).status == 401)
        #expect(server.answer(request("/v1/call", key: key, body: report)).status == 401)
        #expect(server.answer(request("/v1/pair", key: key, body: #"{"name":"Mine"}"#)).status == 202)
        #expect(server.answer(request("/v1/call", key: key, body: report)).status == 401)
        #expect(feed.calls().isEmpty)

        try connections.allow(connections.waiting()[0].id)
        #expect(server.answer(request("/v1/pair", key: key)).status == 200)
        #expect(server.answer(request("/v1/call", key: key, body: report)).status == 200)
        #expect(server.answer(request("/v1/call", key: key, body: "{}")).status == 400)
        #expect(feed.calls().count == 1)
        // Kept for the next launch, without the key itself.
        #expect(FeedConnections(file: file).find(key)?.name == "Mine")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains(key))

        try connections.remove(FeedConnections.id(key))
        #expect(server.answer(request("/v1/call", key: key, body: report)).status == 401)
    }

    @Test func webPagesAreTurnedAway() throws {
        let file = scratch()
        let server = FeedServer(feed: CallFeed(), connections: FeedConnections(file: file))
        for more in [["origin": "https://example.com"], ["origin": "http://127.0.0.1"], ["origin": "null"], ["host": "evil.example:\(FeedServer.port)"], ["host": "127.0.0.1"]] {
            #expect(server.answer(request("/v1/pair", key: key, more)).status == 403, "\(more)")
        }
        #expect(server.answer(request("/v1/pair", key: key, ["origin": "moz-extension://abc"])).status == 202)
    }

    @Test func aRefusedOneDoesNotAskAgain() {
        let connections = FeedConnections(file: scratch())
        #expect(connections.ask(key: "one", name: "", origin: "chrome-extension://a") == .waiting)
        connections.refuse(FeedConnections.id("one"))
        #expect(connections.ask(key: "one", name: "", origin: "chrome-extension://a") == .refused)
        #expect(connections.ask(key: "two", name: "", origin: "chrome-extension://a") == .refused)
        #expect(connections.ask(key: "three", name: "", origin: "chrome-extension://b") == .waiting)
    }

    // MARK: HTTP

    @Test func requestsAreReadInPieces() throws {
        let whole = Data("POST /v1/call?x=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\n\r\nbody".utf8)
        for length in [0, 10, 40, whole.count - 1] { #expect(try LocalServer.Request.parse(whole.prefix(length)) == nil) }
        let request = try LocalServer.Request.parse(whole)
        #expect(request == .init(method: "POST", path: "/v1/call", headers: ["host": "a", "content-length": "4"], body: Data("body".utf8)))
    }

    @Test func oddRequestsAreRefused() {
        for text in [
            "nonsense\r\n\r\n", "GET / HTTP/1.1\r\nContent-Length: -1\r\n\r\n", "GET / HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n",
            "GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", String(repeating: "x", count: 17_000),
        ] {
            #expect(throws: LocalServer.Request.Problem.self) { try LocalServer.Request.parse(Data(text.utf8)) }
        }
    }
}
