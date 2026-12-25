import AppKit
import ScreenCaptureKit
import Vision

/// The outlines Telemost draws around speaking tiles: a solid green line a
/// few points wide. Found in the picture alone, because the accessibility
/// tree has neither tiles nor names, and tiles move with every layout
/// (grid, strip above a shared screen, full screen).
enum GreenOutlines {
    /// Shortest side looked for, pixels.
    static let minWidth = 80
    /// Outline thickness the search allows for, pixels.
    static let thickness = 8

    static func find(in pixels: Pixels) -> [CGRect] {
        // Horizontal lines, rows of one line merged.
        var lines: [(x0: Int, x1: Int, top: Int, bottom: Int)] = []
        for y in 0..<pixels.height {
            var x = 0
            while x < pixels.width {
                guard pixels.isOutline(x, y) else { x += 1; continue }
                let start = x
                while x < pixels.width, pixels.isOutline(x, y) { x += 1 }
                guard x - start >= minWidth else { continue }
                if let i = lines.lastIndex(where: {
                    y - $0.bottom == 1 && abs($0.x0 - start) <= 4 && abs($0.x1 - (x - 1)) <= 4
                }) {
                    lines[i].bottom = y
                    lines[i].x0 = min(lines[i].x0, start)
                    lines[i].x1 = max(lines[i].x1, x - 1)
                } else {
                    lines.append((start, x - 1, y, y))
                }
            }
        }
        lines.removeAll { $0.bottom - $0.top >= thickness }

        // A button may cover a corner, so one of the two lines can be shorter.
        func matches(_ a: (x0: Int, x1: Int, top: Int, bottom: Int), _ b: (x0: Int, x1: Int, top: Int, bottom: Int)) -> Bool {
            let (long, short) = a.x1 - a.x0 >= b.x1 - b.x0 ? (a, b) : (b, a)
            let atOneEnd = abs(long.x0 - short.x0) <= 4 || abs(long.x1 - short.x1) <= 4
            return atOneEnd && short.x0 >= long.x0 - 4 && short.x1 <= long.x1 + 4
                && (short.x1 - short.x0) * 10 >= (long.x1 - long.x0) * 7
        }
        var found: [CGRect] = []
        for (i, top) in lines.enumerated() {
            for bottom in lines[(i + 1)...] where matches(top, bottom) {
                let (x0, x1) = (min(top.x0, bottom.x0), max(top.x1, bottom.x1))
                let (width, height) = (x1 - x0 + 1, bottom.bottom - top.top + 1)
                guard height * 10 >= width * 3, height <= width * 2,
                    side(near: x0, step: 1, top.bottom, bottom.top, pixels),
                    side(near: x1, step: -1, top.bottom, bottom.top, pixels)
                else { continue }
                found.append(CGRect(x: x0, y: top.top, width: width, height: height))
                break
            }
        }
        return found
    }

    /// A vertical line running from one horizontal line to the other.
    private static func side(near x: Int, step: Int, _ y0: Int, _ y1: Int, _ pixels: Pixels) -> Bool {
        guard y1 > y0 else { return false }
        return (0..<thickness).contains { offset in
            (y0...y1).count { pixels.isOutline(x + offset * step, $0) } * 10 >= (y1 - y0 + 1) * 8
        }
    }
}

extension Pixels {
    /// Telemost's outline green, about (75, 197, 99), also when a scaled-down
    /// capture has blended it with the dark background.
    func isOutline(_ x: Int, _ y: Int) -> Bool {
        guard x >= 0, y >= 0, x < width, y < height else { return false }
        let i = (y * width + x) * 4
        let (r, g, b) = (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
        return g >= 100 && g - r >= 50 && g - b >= 40 && r <= 125
    }
}

/// Names read off tiles, one spelling per person.
struct TileNameBook: Sendable {
    private(set) var names: [String] = []
    /// New names read once. A tile caught while the layout changes reads as
    /// a piece of its name, so a name counts from its second reading.
    private var once: Set<String> = []

    /// nil until a new name is confirmed. `renamed`: an earlier name this
    /// reading completes (it was cut short).
    mutating func resolve(_ read: String) -> (name: String, renamed: String?)? {
        let (text, cut) = Self.split(read)
        for name in names {
            let (known, knownCut) = Self.split(name)
            // The microphone icon can also stick to the name as an "o".
            if known == text || known + "o" == text || (cut && known.hasPrefix(text)) || (!cut && !knownCut && Self.slip(text, known)) { return (name, nil) }
            guard knownCut, text.hasPrefix(known) else { continue }
            guard confirmed(text) else { return nil }
            names.removeAll { $0 == name }
            names.append(read)
            return (read, name)
        }
        guard confirmed(text) else { return nil }
        names.append(read)
        return (read, nil)
    }

    private mutating func confirmed(_ key: String) -> Bool {
        if once.remove(key) != nil { return true }
        if once.count >= 20 { once = [] }
        once.insert(key)
        return false
    }

    /// One wrong letter in a long name; numbers must agree, rooms differ by them.
    private static func slip(_ a: String, _ b: String) -> Bool {
        min(a.count, b.count) >= 16 && a.filter(\.isNumber) == b.filter(\.isNumber)
            && SpeakerFrame.edits(Array(a), Array(b)) <= 1
    }

    /// Letters recognition mixes up count as one.
    private static func split(_ name: String) -> (key: String, cut: Bool) {
        let cut = name.hasSuffix("…") || name.hasSuffix("..")
        let same: [Character: Character] = ["i": "l", "1": "l", "0": "o"]
        return (String(name.lowercased().filter { $0.isLetter || $0.isNumber }.map { same[$0] ?? $0 }), cut)
    }

    /// The name in a tile's label: the line nearest the tile's middle.
    /// `lines` are positions across the tile, 0...1. The microphone icon next
    /// to the name can read as a stray character.
    static func label(_ lines: [(text: String, middle: Double)]) -> String? {
        lines.filter { abs($0.middle - 0.5) <= 0.2 }.min { abs($0.middle - 0.5) < abs($1.middle - 0.5) }
            .flatMap { name($0.text) }
    }

    /// The name in a label that starts at the left end.
    static func cornerLabel(_ lines: [(text: String, middle: Double)]) -> String? {
        lines.min { $0.middle < $1.middle }.flatMap { name($0.text) }
    }

    private static func name(_ line: String) -> String? {
        var words = line.split(separator: " ").map(String.init)
        // One stray character: a sign, a small letter, a round capital, a zero.
        while words.count > 1, let last = words.last, last.count == 1, let mark = last.first,
            mark == "0" ? words.count > 2 : !mark.isNumber && (!mark.isUppercase || "OQCОС".contains(mark))
        {
            words.removeLast()
        }
        let name = words.joined(separator: " ")
        return name.count(where: \.isLetter) >= 2 ? name : nil
    }
}

/// How one app draws its speaking tiles.
struct TileLook: Sendable {
    let name: String
    let bundleID: String
    /// Wider windows are captured scaled down to this.
    let maxWidth: CGFloat
    /// The outlined tiles in a picture taken at `scale` pixels per point.
    let outlined: @Sendable (_ pixels: Pixels, _ scale: Double) -> [CGRect]
    /// Where on a tile its name is, points.
    let labelArea: @Sendable (_ tile: CGRect) -> CGRect
    /// The name among the lines read there.
    let label: @Sendable (_ lines: [(text: String, middle: Double)]) -> String?

    /// A green outline survives scaling down; the name is centred at the
    /// bottom and doesn't grow with the tile, so the rest of a wide tile only
    /// confuses the recognition.
    static let telemost = TileLook(
        name: "Telemost", bundleID: "ru.yandex.desktop.telemost", maxWidth: 1600,
        outlined: { pixels, _ in GreenOutlines.find(in: pixels) },
        labelArea: { tile in
            let width = min(tile.width, 420)
            return CGRect(x: tile.midX - width / 2, y: tile.maxY - 44, width: width, height: 44).integral
        },
        label: { TileNameBook.label($0) })

    /// The gaps between tiles are four points wide, too thin to scale down;
    /// the name is on a dark patch in the bottom left corner.
    static let talk = TileLook(
        name: "Kontur Talk", bundleID: "kontur.talk", maxWidth: 3200,
        outlined: { TalkTiles.outlined(in: $0, scale: $1) },
        labelArea: { tile in
            CGRect(x: tile.minX + 5, y: tile.maxY - 29, width: min(tile.width - 10, 300), height: 24).integral
        },
        label: { TileNameBook.cornerLabel($0) })
}

/// Who a call app outlines as speaking on screen. Captures only that app's
/// windows, also in another Space or full screen, and drops the picture:
/// nothing is stored or sent.
final class TileScreen: @unchecked Sendable {
    struct Reading: Sendable {
        /// Everyone outlined; several people can be at once.
        var names: [String]
        /// Outlined tiles whose label couldn't be read.
        var unread: Int
        var at: Date
    }

    let look: TileLook

    init(_ look: TileLook) { self.look = look }

    private let lock = NSLock()
    private var reading: Reading?
    private var busy = false
    private(set) var lastCost = 0.0
    /// Called with (cut name, full name) when a longer label turns up.
    var onRename: (@Sendable (String, String) -> Void)?

    // Written only by the one reading in flight, which clears `busy` last.
    private var windows: (list: [SCWindow], found: Date)?
    /// The window outlines were last seen in.
    private var meeting: CGWindowID?
    private var labels: [(frame: CGRect, name: String?, at: Date)] = []
    private var book = TileNameBook()
    /// When each window's picture last changed.
    private var pictures: [CGWindowID: (hash: Int, since: Date)] = [:]
    /// Windows that couldn't be captured, and when.
    private var skipped: [CGWindowID: Date] = [:]
    private var lastLook = Date.distantPast
    /// A picture that hasn't changed at all for this long isn't being drawn
    /// (covered or minimized window): its outlines are old news.
    private static let frozenAfter: TimeInterval = 5

    var latest: Reading? {
        lock.withLock { reading.flatMap { Date().timeIntervalSince($0.at) < 2 ? $0 : nil } }
    }

    var running: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: look.bundleID).isEmpty
    }

    /// Start a reading unless one is running. Without a meeting window in
    /// sight (the app may be a messenger too) it looks less often.
    func refresh() {
        let go = lock.withLock { () -> Bool in
            guard !busy, meeting != nil || Date().timeIntervalSince(lastLook) >= 2 else { return false }
            busy = true
            lastLook = Date()
            return true
        }
        guard go else { return }
        guard ZoomScreen.permitted else {
            lock.withLock { busy = false }
            return
        }
        Task.detached(priority: .utility) { [self] in
            let started = Date()
            let result = await read()
            lock.withLock {
                if let result { reading = result }
                lastCost = Date().timeIntervalSince(started) * 1000
                busy = false
            }
        }
    }

    // MARK: -

    /// nil when there's no window to capture, or none is being drawn.
    private func read() async -> Reading? {
        var quiet: Reading?
        for window in await callWindows() {
            let size = window.frame.size
            let scale = min(1, look.maxWidth / size.width)
            guard let image = await WindowCapture.image(window, CGRect(origin: .zero, size: size), scale: scale),
                let pixels = Pixels(image)
            else {
                // Hidden windows can't be captured; don't wait for them each time.
                skipped[window.windowID] = Date()
                continue
            }
            let outlines = look.outlined(pixels, Double(scale))
            let id = window.windowID
            let hash = pixels.bytes.hashValue
            if pictures[id]?.hash != hash { pictures[id] = (hash, Date()) }
            let frozen = Date().timeIntervalSince(pictures[id]!.since) >= Self.frozenAfter
            // While you share your screen the meeting window hides and a small
            // floating panel shows the tiles; look there when the known window
            // says nothing. Without outlines a window may also be the chats.
            if frozen || outlines.isEmpty {
                if id == meeting, !frozen {
                    quiet = Reading(names: [], unread: 0, at: Date())
                    if window.isOnScreen { return quiet }
                }
                continue
            }
            if meeting != id {
                lock.withLock { meeting = id }
                labels = []
                FileHandle.standardError.write(
                    Data("live: \(look.name) speakers in window \(id) · \(outlines.count) outlined\n".utf8))
            }

            var names: [String] = []
            var fresh: [(frame: CGRect, name: String?, at: Date)] = []
            for outline in outlines {
                let tile = CGRect(
                    x: outline.minX / scale, y: outline.minY / scale,
                    width: outline.width / scale, height: outline.height / scale)
                // Tiles swap places, so a label is trusted only while its
                // outline stays put, and not for long.
                if let known = labels.first(where: { $0.frame == tile && $0.name != nil }), Date().timeIntervalSince(known.at) < 3 {
                    fresh.append(known)
                } else {
                    fresh.append((tile, await readLabel(window, tile), Date()))
                }
                if let name = fresh.last?.name { names.append(name) }
            }
            labels = fresh
            return Reading(names: names, unread: outlines.count - names.count, at: Date())
        }
        return quiet
    }

    /// The app's windows that could show tiles: the one last used first.
    private func callWindows() async -> [SCWindow] {
        if windows == nil || Date().timeIntervalSince(windows!.found) >= 5 {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            else { return [] }
            windows = (
                content.windows.filter {
                    $0.owningApplication?.bundleIdentifier == look.bundleID && $0.frame.width >= 200
                        && $0.frame.height >= 120
                }, Date()
            )
        }
        skipped = skipped.filter { Date().timeIntervalSince($0.value) < 30 }
        // Windows on screen before hidden ones.
        let all = (windows?.list ?? []).filter { skipped[$0.windowID] == nil }
        let list = all.filter(\.isOnScreen) + all.filter { !$0.isOnScreen }
        pictures = pictures.filter { id, _ in list.contains { $0.windowID == id } }
        guard list.contains(where: { $0.windowID == meeting }) else {
            lock.withLock { meeting = nil }
            return list
        }
        return list.filter { $0.windowID == meeting } + list.filter { $0.windowID != meeting }
    }

    /// Read the name on a tile, on this Mac (Vision).
    private func readLabel(_ window: SCWindow, _ tile: CGRect) async -> String? {
        guard let image = await WindowCapture.image(window, look.labelArea(tile), scale: 3) else { return nil }
        guard let read = Self.recognise(image, look.label) else { return nil }
        guard let (name, renamed) = book.resolve(read) else { return nil }
        if let renamed { onRename?(renamed, name) }
        return name
    }

    static func recognise(_ image: CGImage, _ label: ([(text: String, middle: Double)]) -> String?) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["ru-RU", "en-US"]
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return label(
            (request.results ?? []).compactMap { result in
                result.topCandidates(1).first.flatMap { $0.confidence >= 0.5 ? (text: $0.string, middle: Double(result.boundingBox.midX)) : nil }
            })
    }
}
