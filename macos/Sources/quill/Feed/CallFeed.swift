import Foundation

/// What a program that sees a call tells quill about it: a snapshot, sent when
/// something changes and every few seconds in between, so a lost one does no
/// harm. The format is described in `browser/PROTOCOL.md`; anything unknown in
/// it is ignored, so that it can grow.
struct FedCall: Decodable, Equatable, Sendable {
    struct Person: Decodable, Equatable, Sendable {
        var name: String
        var speaking: Bool?
    }

    /// The same for as long as the call lasts, another for another call.
    var call: String
    /// "Google Meet", for the log and the menu.
    var service: String
    var in_call: Bool
    /// The user's own name in the call.
    var me: String?
    var people: [Person]?

    enum Problem: Error, CustomStringConvertible {
        case bad(String)
        var description: String {
            switch self {
            case .bad(let what): what
            }
        }
    }

    static func read(_ data: Data) throws -> FedCall {
        var call: FedCall
        do {
            call = try JSONDecoder().decode(FedCall.self, from: data)
        } catch let DecodingError.keyNotFound(key, _) {
            throw Problem.bad("\"\(key.stringValue)\" is missing")
        } catch let DecodingError.typeMismatch(_, context) {
            throw Problem.bad("\"\(context.codingPath.map(\.stringValue).joined(separator: "."))\" has the wrong type")
        } catch {
            throw Problem.bad("not valid JSON")
        }
        call.service = clean(call.service, limit: 60)
        guard !call.call.isEmpty, call.call.count <= 200 else { throw Problem.bad("\"call\" must have 1 to 200 characters") }
        guard !call.service.isEmpty else { throw Problem.bad("\"service\" is empty") }
        call.me = call.me.map { clean($0, limit: 100) }.flatMap { $0.isEmpty ? nil : $0 }
        // One person can have two tiles, a camera and a shared screen.
        var people: [Person] = []
        for person in call.people?.prefix(500) ?? [] {
            let name = clean(person.name, limit: 100)
            if name.isEmpty { continue }
            if let known = people.firstIndex(where: { $0.name == name }) {
                people[known].speaking = people[known].speaking == true || person.speaking == true
            } else {
                people.append(.init(name: name, speaking: person.speaking))
            }
        }
        call.people = call.people == nil ? nil : people
        return call
    }

    /// One line without control characters: it comes from a web page and goes
    /// into logs and transcripts.
    private static func clean(_ text: String, limit: Int) -> String {
        String(
            String.UnicodeScalarView(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || $0 == "\u{2028}" ? " " : $0 })
        ).split(separator: " ").joined(separator: " ").prefix(limit).trimmingCharacters(in: .whitespaces)
    }
}

/// The calls reported right now.
final class CallFeed: @unchecked Sendable {
    static let shared = CallFeed()

    /// A call not heard of for this long is over: the browser quit or crashed.
    /// Background tabs may be slowed down, so it's several reports long.
    static let patience: TimeInterval = 15

    private struct Entry {
        var call: FedCall
        var since: Date
        var at: Date
        var seen: Set<String>
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var recordingNow = false

    /// Whether quill is recording, for the reporter to show.
    var recording: Bool {
        get { lock.withLock { recordingNow } }
        set { lock.withLock { recordingNow = newValue } }
    }

    /// `source` tells reporters apart: one ending a call doesn't end the
    /// other's.
    func take(_ call: FedCall, from source: String, at now: Date = Date()) {
        let key = "\(source)\n\(call.call)"
        lock.withLock {
            guard call.in_call else {
                entries[key] = nil
                return
            }
            let old = entries[key].flatMap { now.timeIntervalSince($0.at) < Self.patience ? $0 : nil }
            entries[key] = Entry(
                call: call, since: old?.since ?? now, at: now,
                seen: (old?.seen ?? []).union(call.people?.map(\.name) ?? []))
        }
    }

    /// Calls going on, the one joined last first.
    func calls(at now: Date = Date()) -> [CallIdentity] {
        alive(at: now).map { CallIdentity(service: .fed, processID: 0, meeting: $0.call.call, site: $0.call.service) }
    }

    /// Who is in the call `meeting`, or in the one joined last when that isn't
    /// reported. `everSeen`: how many people it has had.
    func people(in meeting: String?, at now: Date = Date()) -> (people: [FedCall.Person], me: String?, everSeen: Int)? {
        let alive = alive(at: now)
        guard let entry = alive.first(where: { $0.call.call == meeting }) ?? alive.first, let people = entry.call.people else { return nil }
        return (people, entry.call.me, entry.seen.count)
    }

    private func alive(at now: Date) -> [Entry] {
        lock.withLock {
            entries = entries.filter { now.timeIntervalSince($0.value.at) < Self.patience }
            return entries.sorted { $0.value.since == $1.value.since ? $0.key < $1.key : $0.value.since > $1.value.since }.map(\.value)
        }
    }

    /// The call to follow in a browser. `fed` is what is reported, `seen` what
    /// quill made out itself in the browser's window. Both can tell of one
    /// call, and either can lose sight of it, which must not cut a recording.
    static func follow(active: CallIdentity?, fed: [CallIdentity], seen: CallIdentity?) -> CallIdentity? {
        guard let active, active.service == .fed || CallService.inBrowser.contains(active.service) else { return fed.first ?? seen }
        if active == seen || fed.contains(active) { return active }
        // The same meeting, told by the other one.
        if ([seen].compactMap { $0 } + fed).contains(where: { $0.meeting == active.meeting }) { return active }
        // The extension went silent, being updated or switched off.
        if active.service == .fed, fed.isEmpty, seen != nil { return active }
        return fed.first ?? seen
    }
}
