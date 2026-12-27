import AppKit
import ApplicationServices
import Foundation

/// Who the call app shows as speaking, over time. Zoom up to 7.1.9 marks the
/// active speaker in each video tile's accessibility description ("Name,
/// Computer audio unmuted, Video on, active speaker"), 7.2.5 only for
/// VoiceOver, so `ZoomScreen` finds the green frame; Telemost exposes neither
/// tiles nor names, so `TileScreen` reads both off the screen, as for Kontur Talk.
///
/// A tile is an account or a meeting room, so a tile name is a hint that
/// keeps different tiles' voices apart and names a voice, not proof of who
/// spoke: a room tile holds several people.
struct SpeakerTimeline: Sendable {
    /// One poll: the single tile marked as speaking, or nil (none, several).
    private var marks: [(at: Date, tile: String?)] = []
    /// Every change since the start, for the final transcript.
    private(set) var history: [(at: Date, tile: String?)] = []
    /// When the user spoke (mic track), to tell which tile is their own.
    private var mine: [(from: Date, to: Date)] = []
    /// The indicator follows the voice by about this much.
    var lag: TimeInterval = 0.5
    /// Polls older than this are dropped.
    var keep: TimeInterval = 30 * 60

    mutating func record(_ tile: String?, at: Date) {
        if let last = marks.last, last.tile == tile { return }
        marks.append((at, tile))
        history.append((at, tile))
        if let first = marks.first, at.timeIntervalSince(first.at) > keep + 60 {
            marks.removeAll { at.timeIntervalSince($0.at) > keep }
        }
    }

    mutating func noteMine(from: Date, to: Date) {
        mine.append((from, to))
        if mine.count > 2_000 { mine.removeFirst(mine.count - 2_000) }
    }

    /// Seconds each tile was marked within `from..<to`.
    func seconds(from: Date, to: Date) -> [String: Double] {
        guard to > from else { return [:] }
        var result: [String: Double] = [:]
        for (i, mark) in marks.enumerated() {
            guard let tile = mark.tile else { continue }
            let end = i + 1 < marks.count ? marks[i + 1].at : .distantFuture
            let overlap = min(end, to).timeIntervalSince(max(mark.at, from))
            if overlap > 0 { result[tile, default: 0] += overlap }
        }
        return result
    }

    /// The user's own tile when its name is known for sure.
    var knownOwn: String?

    /// The user's own tile: known by name, else the one marked mostly while
    /// they spoke.
    var ownTile: String? {
        if let knownOwn { return knownOwn }
        var marked: [String: Double] = [:]
        var whileMine: [String: Double] = [:]
        for (i, mark) in marks.enumerated() {
            guard let tile = mark.tile, i + 1 < marks.count else { continue }
            let end = marks[i + 1].at
            marked[tile, default: 0] += end.timeIntervalSince(mark.at)
            for span in mine {
                let overlap = min(end, span.to).timeIntervalSince(max(mark.at, span.from))
                if overlap > 0 { whileMine[tile, default: 0] += overlap }
            }
        }
        return marked.filter { $0.value >= 8 && (whileMine[$0.key] ?? 0) / $0.value >= 0.5 }
            .max { $0.value < $1.value }?.key
    }

    /// The tile that spoke this stretch of remote audio: marked for at least
    /// `share` of it, and not the user's own tile.
    func tile(from: Date, to: Date, share: Double = 0.6) -> String? {
        let from = from.addingTimeInterval(lag)
        let to = to.addingTimeInterval(lag)
        let length = to.timeIntervalSince(from)
        guard length > 0, let (tile, seconds) = seconds(from: from, to: to).max(by: { $0.value < $1.value }),
            seconds / length >= share, tile != ownTile
        else { return nil }
        return tile
    }

    /// The tile to credit remote speech to right now. Zoom marks nobody in a
    /// call of two, but then whoever isn't the user is the other tile.
    /// `participants` is Zoom's own count when its toolbar shows it;
    /// `everSeen` is how many people this meeting has had on screen, so a
    /// speaker view showing two tiles of many isn't taken for a call of two.
    static func speaking(
        _ tiles: [(name: String, speaking: Bool)], own: String?, participants: Int?, everSeen: Int
    ) -> String? {
        let marked = tiles.filter(\.speaking).map(\.name)
        if !marked.isEmpty { return marked.count == 1 ? marked[0] : nil }
        guard let own, (participants ?? everSeen) == 2 else { return nil }
        let others = tiles.map(\.name).filter { $0 != own }
        return others.count == 1 ? others[0] : nil
    }

    /// The tile to credit when several can be outlined at once (Telemost):
    /// the only remote one, your own when nobody else is, else nobody.
    static func outlined(_ names: [String], unread: Int, own: String?) -> String? {
        let others = Set(names).subtracting([own].compactMap { $0 })
        if others.isEmpty, unread == 0 { return names.first }
        return others.count == 1 && unread == 0 ? others.first : nil
    }

    /// The person to credit by a browser extension's report: the only other
    /// one speaking, or the only other one there is.
    static func reported(_ people: [FedCall.Person], own: String?, everSeen: Int) -> String? {
        let speaking = people.filter { $0.speaking == true }.map(\.name)
        if !speaking.isEmpty { return outlined(speaking, unread: 0, own: own) }
        return self.speaking(people.map { ($0.name, false) }, own: own, participants: nil, everSeen: everSeen)
    }

    /// A tile's name turned out longer than first read.
    mutating func rename(_ old: String, to new: String) {
        for i in marks.indices where marks[i].tile == old { marks[i].tile = new }
        for i in history.indices where history[i].tile == old { history[i].tile = new }
        if knownOwn == old { knownOwn = new }
    }

    /// "Open participants panel, closed, 5 participants" → 5.
    static func participantCount(_ description: String) -> Int? {
        guard description.contains("participants panel"),
            let match = description.firstMatch(of: /(\d+) participants?/)
        else { return nil }
        return Int(match.1)
    }

    /// The tile carrying one of the user's own names.
    static func mine(_ tiles: [String], names: [String]) -> String? {
        tiles.first { tile in names.contains { tile.compare($0, options: .caseInsensitive) == .orderedSame } }
    }

    /// Parse a Zoom tile description: its name, and whether it's speaking.
    static func zoomTile(_ description: String) -> (name: String, speaking: Bool)? {
        let parts = description.components(separatedBy: ", ")
        guard let name = parts.first?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        return (name, parts.dropFirst().contains { $0.trimmingCharacters(in: .whitespaces) == "active speaker" })
    }
}

/// Tells a new Zoom meeting from the same one coming back. Zoom can keep its
/// audio process (and audio) running from one meeting straight into the next,
/// so the audio monitor sees one call. The meeting window does close between
/// them, but it also vanishes while the user is in another Space; what
/// differs is who is there, and the helper process Zoom starts per meeting.
struct MeetingBoundary: Sendable {
    /// Everyone seen in the current meeting.
    private(set) var seen: Set<String> = []
    /// The last reading before the window vanished.
    private var last: Set<String> = []
    private var helper: pid_t?
    private(set) var away = false
    private var returned: Date?
    private var pending: (tiles: Set<String>, since: Date)?
    /// Tiles must hold still this long after the window returns.
    var settle: TimeInterval = 3
    /// People come into a new meeting one by one, the user often first, so a
    /// few familiar tiles settle nothing until this long after the return.
    var undecided: TimeInterval = 120

    /// `tiles`: names in the meeting window, nil without one. `helper`: pid of
    /// Zoom's meeting helper. True when a different meeting has begun.
    mutating func observe(_ tiles: Set<String>?, own: String?, helper current: pid_t?, at now: Date) -> Bool {
        guard let tiles, !tiles.isEmpty else {
            if !seen.isEmpty { away = true }
            pending = nil
            return false
        }
        guard away else {
            seen.formUnion(tiles)
            last = tiles
            helper = current ?? helper
            return false
        }
        if returned == nil { returned = now }
        if pending?.tiles != tiles { pending = (tiles, now) }
        guard let since = pending?.since, now.timeIntervalSince(since) >= settle else { return false }

        let mine = Set([own].compactMap { $0 })
        let others = tiles.subtracting(mine)
        let before = last.subtracting(mine)
        let fresh = others.subtracting(seen).count
        let back = others.intersection(before).count
        // Someone joining while you waited alone doesn't make a new meeting.
        // Without knowing which tile is yours, one tile may be just you.
        let hadCompany = own == nil ? seen.count > 1 : !seen.subtracting(mine).isEmpty
        let newHelper = helper != nil && current != nil && helper != current
        let mostlyFresh = !others.isEmpty && fresh * 2 >= others.count
        let mostlyBack = !before.isEmpty && back * 2 >= before.count
        if hadCompany, mostlyFresh || (newHelper && !mostlyBack) {
            seen = tiles
            settled(tiles, current)
            return true
        }
        if !hadCompany || mostlyBack || now.timeIntervalSince(returned ?? now) >= undecided {
            seen.formUnion(tiles)
            settled(tiles, current)
        }
        return false
    }

    private mutating func settled(_ tiles: Set<String>, _ current: pid_t?) {
        away = false
        returned = nil
        pending = nil
        last = tiles
        helper = current ?? helper
    }
}

/// `CptHost`, a process Zoom starts with each meeting.
enum ZoomHelper {
    static func pid(named name: String = "CptHost") -> pid_t? {
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        guard count > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 64)
        // The newest one, should an old one still be on its way out.
        return pids.prefix(count).filter { pid in
            pid > 0 && proc_name(pid, &buffer, UInt32(buffer.count)) > 0 && strcmp(buffer, name) == 0
        }.max()
    }
}

/// Polls the call app's meeting window twice a second during a recording and
/// keeps a `SpeakerTimeline`; for a call in a browser, takes what the extension
/// reports instead. Zoom needs the Accessibility permission,
/// Telemost and Kontur Talk Screen Recording; silently does nothing without them or a meeting.
final class CallRoster: @unchecked Sendable {
    static let zoomBundleID = "us.zoom.xos"

    private let queue = DispatchQueue(label: "quill.call-roster", qos: .utility)
    private let lock = NSLock()
    private var timeline = SpeakerTimeline()
    private var boundary = MeetingBoundary()
    /// Called (on the roster's queue) when Zoom moves on to another meeting.
    var onNewMeeting: (@Sendable () -> Void)?
    private var timer: DispatchSourceTimer?
    private var seen = false
    private var talkCheck = (at: Date.distantPast, inCall: false)
    private let screen = ZoomScreen()
    private let telemost = TileScreen(.telemost)
    private let talk = TileScreen(.talk)
    /// The app this recording follows; nil when started by hand.
    private let service: CallService?
    private let meeting: String?
    private var lastWindow = Date.distantPast
    private var frameSeen = false
    /// The last reading credited the other tile of a call of two.
    private var lastWasPair = false
    /// The user's Zoom display names; matched to a tile when one carries them.
    private let myNames: [String]

    init(service: CallService? = nil, meeting: String? = nil, myNames: [String] = Config.callMyNames()) {
        self.service = service
        self.meeting = meeting
        self.myNames = myNames
        for screen in [telemost, talk] {
            screen.onRename = { [weak self] old, new in
                guard let self else { return }
                lock.withLock { timeline.rename(old, to: new) }
            }
        }
    }

    func start() {
        queue.async { [self] in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 0.5, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.poll() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    func tile(from: Date, to: Date) -> String? {
        lock.withLock { timeline.tile(from: from, to: to) }
    }

    /// Who was marked over the whole recording, on its clock.
    func recorded(startedAt: Date, endedAt: Date = Date()) -> CallTiles {
        lock.withLock {
            CallTiles(history: timeline.history, own: timeline.ownTile, startedAt: startedAt, endedAt: endedAt)
        }
    }

    func noteMine(from: Date, to: Date) {
        lock.withLock { timeline.noteMine(from: from, to: to) }
    }

    // MARK: -

    private func poll() {
        switch service ?? guess() {
        case .telemost: if Config.callNamesFromScreen() { poll(telemost) }
        case .talk: if Config.callNamesFromScreen() { poll(talk) }
        case .zoom: pollZoom()
        case .meetWeb, .zoomWeb, .telemostWeb, .fed: pollFeed()
        }
    }

    /// The app a recording started by hand is probably of.
    private func guess() -> CallService {
        if ZoomHelper.pid() != nil { return .zoom }
        if !CallFeed.shared.calls().isEmpty { return .fed }
        if Date().timeIntervalSince(talkCheck.at) >= 5 {
            talkCheck = (Date(), CallActivityMonitor.activeCall(among: AudioProcess.all(), in: [.talk]) != nil)
        }
        if talkCheck.inCall { return .talk }
        return telemost.running ? .telemost : .zoom
    }

    private func pollFeed() {
        let now = Date()
        guard let (people, me, everSeen) = CallFeed.shared.people(in: meeting, at: now) else {
            lock.withLock { timeline.record(nil, at: now) }
            return
        }
        if !seen, !people.isEmpty {
            seen = true
            FileHandle.standardError.write(Data("live: the browser extension names \(people.count) people — naming voices from them\n".utf8))
        }
        let mine = me ?? SpeakerTimeline.mine(people.map(\.name), names: myNames)
        lock.withLock {
            if let mine { timeline.knownOwn = mine }
            timeline.record(SpeakerTimeline.reported(people, own: timeline.ownTile, everSeen: everSeen), at: now)
        }
    }

    private func poll(_ screen: TileScreen) {
        screen.refresh()
        let shown = screen.latest
        let names = shown?.names ?? []
        if !seen, !names.isEmpty {
            seen = true
            FileHandle.standardError.write(
                Data("live: \(screen.look.name) speakers found (\(names.count) outlined, \(Int(screen.lastCost)) ms) — naming voices from them\n".utf8))
        }
        let mine = SpeakerTimeline.mine(names, names: myNames)
        let now = Date()
        lock.withLock {
            if let mine { timeline.knownOwn = mine }
            timeline.record(
                SpeakerTimeline.outlined(names, unread: shown?.unread ?? 0, own: timeline.ownTile), at: now)
        }
    }

    private func pollZoom() {
        guard AXIsProcessTrusted() else { return }
        let window = ZoomWindow.read()
        // Zoom 7.2.5 names the active speaker only to VoiceOver, so the green
        // frame around the tile is read off the screen when that's permitted.
        if Config.callNamesFromScreen() { screen.refresh(window) }
        let shown = screen.latest
        if !frameSeen, shown?.name != nil {
            frameSeen = true
            FileHandle.standardError.write(
                Data("live: active speaker found by the green frame (window \(window == nil ? "in another Space" : "visible"), \(Int(screen.lastCost)) ms)\n".utf8))
        }
        let tiles = window?.tiles.map { tile in
            (name: tile.name, speaking: tile.speaking || tile.name == shown?.name)
        }
        let mine = SpeakerTimeline.mine(tiles?.map(\.name) ?? [], names: myNames)
        let own = lock.withLock {
            if let mine { timeline.knownOwn = mine }
            return timeline.ownTile
        }
        let helper = ZoomHelper.pid()
        let wasAway = boundary.away
        let isNew = boundary.observe(tiles.map { Set($0.map(\.name)) }, own: own, helper: helper, at: Date())
        if wasAway != boundary.away || isNew {
            // No names: enough to tell from the log why a meeting was or wasn't split.
            FileHandle.standardError.write(
                Data("live: Zoom window \(boundary.away ? "gone" : isNew ? "back, new meeting" : "back, same meeting") · \(tiles?.count ?? 0) tile(s) · helper \(helper.map(String.init) ?? "none")\n".utf8))
        }
        if isNew { onNewMeeting?() }
        guard let tiles else {
            // The window is in another Space or gone. The screen still tells;
            // without it a call of two keeps its other tile, and a mark that
            // can't be refreshed lapses.
            let now = Date()
            if let shown {
                if !lastWasPair { lock.withLock { timeline.record(shown.name, at: now) } }
            } else if !lastWasPair, now.timeIntervalSince(lastWindow) > 5 {
                lock.withLock { timeline.record(nil, at: now) }
            }
            return
        }
        lastWindow = Date()
        if !seen, !tiles.isEmpty {
            seen = true
            FileHandle.standardError.write(Data("live: Zoom tiles found (\(tiles.count)) — naming voices from them\n".utf8))
        }
        let speaking = SpeakerTimeline.speaking(
            tiles, own: own, participants: window?.participants, everSeen: boundary.seen.count)
        lastWasPair = speaking != nil && !tiles.contains(where: \.speaking)
        let now = Date()
        lock.withLock { timeline.record(speaking, at: now) }
    }
}
