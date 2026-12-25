import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision

/// Zoom's meeting window as its accessibility tree shows it.
struct ZoomWindow: Sendable {
    struct Tile: Sendable, Equatable {
        var name: String
        var speaking: Bool
        /// Points, from the window's top-left corner.
        var frame: CGRect
    }

    var frame: CGRect = .zero
    var tiles: [Tile] = []
    var participants: Int?
    /// The window's title: the meeting itself or the floating tiles.
    var title = Self.title

    static let bundleID = "us.zoom.xos"
    static let title = "Zoom Meeting"
    /// The small window the tiles move to while you share your screen and the
    /// meeting window is away.
    static let floatingTitle = "zoom floating video window"

    /// The meeting window, or nil when there's no meeting or it's in another Space.
    static func element() -> AXUIElement? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        else { return nil }
        let windows: [AXUIElement] = attribute(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) ?? []
        return choose(windows.map { (attribute($0, kAXIdentifierAttribute), attribute($0, kAXTitleAttribute)) }).map { windows[$0] }
    }

    /// Which window has the tiles. Zoom can show both; the meeting goes first.
    static func choose(_ windows: [(id: String?, title: String?)]) -> Int? {
        windows.firstIndex { $0.id == "zm.meeting.window.main" || $0.title == title }
            ?? windows.firstIndex { $0.title == floatingTitle }
    }

    static func read() -> ZoomWindow? {
        guard let element = element() else { return nil }
        var window = ZoomWindow()
        if (attribute(element, kAXTitleAttribute) as String?) == floatingTitle { window.title = floatingTitle }
        window.frame = frame(element) ?? .zero
        var budget = 600
        window.collect(element, depth: 0, budget: &budget)
        return window
    }

    private mutating func collect(_ element: AXUIElement, depth: Int, budget: inout Int) {
        guard depth <= 6, budget > 0 else { return }
        budget -= 1
        if (Self.attribute(element, kAXRoleDescriptionAttribute) as String?) == "Video render" {
            if let text: String = Self.attribute(element, kAXDescriptionAttribute),
                let tile = SpeakerTimeline.zoomTile(text)
            {
                let box = (Self.frame(element) ?? .zero).offsetBy(dx: -frame.minX, dy: -frame.minY)
                tiles.append(Tile(name: tile.name, speaking: tile.speaking, frame: box))
            }
            return
        }
        if participants == nil, let text: String = Self.attribute(element, kAXDescriptionAttribute) {
            participants = SpeakerTimeline.participantCount(text)
        }
        let children: [AXUIElement] = Self.attribute(element, kAXChildrenAttribute) ?? []
        for child in children { collect(child, depth: depth + 1, budget: &budget) }
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
            AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
            let position, let size
        else { return nil }
        var rect = CGRect.zero
        // swiftlint:disable:next force_cast
        AXValueGetValue(position as! AXValue, .cgPoint, &rect.origin)
        // swiftlint:disable:next force_cast
        AXValueGetValue(size as! AXValue, .cgSize, &rect.size)
        return rect
    }
}

/// One picture of part of a window.
enum WindowCapture {
    /// ScreenCaptureKit may never answer for a hidden window, and a reading
    /// left waiting would block all later ones.
    static let timeout: TimeInterval = 2

    static func image(_ window: SCWindow, _ region: CGRect, scale: CGFloat) async -> CGImage? {
        let config = SCStreamConfiguration()
        config.sourceRect = region
        config.width = Int(region.width * scale)
        config.height = Int(region.height * scale)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let filter = SCContentFilter(desktopIndependentWindow: window)
        return await first(within: timeout) { done in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in done(image) }
        }
    }

    /// What `start` reports, or nil once the time is up.
    static func first<T: Sendable>(
        within seconds: TimeInterval, _ start: (@escaping @Sendable (T?) -> Void) -> Void
    ) async -> T? {
        await withCheckedContinuation { continuation in
            let once = Once(continuation)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { once.finish(nil) }
            start { once.finish($0) }
        }
    }

    private final class Once<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?
        init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }
        func finish(_ value: T?) {
            let waiting = lock.withLock { () -> CheckedContinuation<T?, Never>? in
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: value)
        }
    }
}

/// RGBA pixels of a capture at one pixel per point.
struct Pixels: Sendable {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    init?(_ image: CGImage) {
        let (width, height) = (image.width, image.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.init(width: width, height: height, bytes: bytes)
    }

    /// Clearly green, whatever the exact shade: a frame a couple of points
    /// wide blends with what's next to it.
    func isGreen(_ x: Int, _ y: Int) -> Bool {
        guard x >= 0, y >= 0, x < width, y < height else { return false }
        let i = (y * width + x) * 4
        let (r, g, b) = (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
        return g >= 90 && g > r + 20 && g > b + 20
    }
}

/// Finds the tile with the active speaker's green frame.
enum SpeakerFrame {
    /// How far the frame may sit outside (negative) or inside the tile's edge.
    static let offsets = -4...6
    /// Green this deep inside the tile is its picture, not a frame.
    static let inner = 14

    static func isFramed(_ tile: CGRect, in pixels: Pixels) -> Bool {
        guard tile.width >= 40, tile.height >= 30 else { return false }
        let (x0, x1) = (Int(tile.minX.rounded()), Int(tile.maxX.rounded()) - 1)
        let (y0, y1) = (Int(tile.minY.rounded()), Int(tile.maxY.rounded()) - 1)
        // Corners are rounded: leave out a tenth at each end.
        let xs = (x0 + (x1 - x0) / 10)...(x1 - (x1 - x0) / 10)
        let ys = (y0 + (y1 - y0) / 10)...(y1 - (y1 - y0) / 10)
        func share(_ range: ClosedRange<Int>, _ green: (Int) -> Bool) -> Double {
            Double(range.count(where: green)) / Double(range.count)
        }
        let sides: [(Int) -> Double] = [
            { o in share(xs) { pixels.isGreen($0, y0 + o) } },
            { o in share(xs) { pixels.isGreen($0, y1 - o) } },
            { o in share(ys) { pixels.isGreen(x0 + o, $0) } },
            { o in share(ys) { pixels.isGreen(x1 - o, $0) } },
        ]
        let framed = sides.count { side in
            (offsets.map(side).max() ?? 0) >= 0.7 && side(inner) <= 0.4
        }
        return framed >= 3
    }

    /// The framed tiles' indices.
    static func framed(_ tiles: [CGRect], in pixels: Pixels) -> [Int] {
        tiles.indices.filter { isFramed(tiles[$0], in: pixels) }
    }

    /// The known name a tile's label reads as, allowing for recognition
    /// slips and a label cut short; nil when unclear.
    static func match(_ read: [String], to names: [String]) -> String? {
        func key(_ s: String) -> [Character] { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        var scored: [(name: String, distance: Double)] = []
        for name in Set(names) {
            let full = key(name)
            let best = read.compactMap { line -> Double? in
                let got = key(line)
                guard got.count >= 3, !full.isEmpty else { return nil }
                let cut = line.contains("…") || line.hasSuffix("..")
                let target = cut ? Array(full.prefix(got.count)) : full
                return Double(edits(got, target)) / Double(max(got.count, target.count))
            }.min()
            if let best { scored.append((name, best)) }
        }
        scored.sort { $0.distance < $1.distance }
        guard let first = scored.first, first.distance <= 0.3,
            scored.count < 2 || scored[1].distance - first.distance >= 0.15
        else { return nil }
        return first.name
    }

    static func edits(_ a: [Character], _ b: [Character]) -> Int {
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for (j, y) in b.enumerated() {
                let next = min(row[j] + 1, row[j + 1] + 1, diagonal + (x == y ? 0 : 1))
                diagonal = row[j + 1]
                row[j + 1] = next
            }
        }
        return row[b.count]
    }
}

/// Who Zoom frames as speaking on screen. Captures only Zoom's meeting
/// window, also when it's in another Space, looks for the frame and drops
/// the picture: nothing is stored or sent.
final class ZoomScreen: @unchecked Sendable {
    struct Reading: Sendable {
        /// nil: nobody is framed, or several are.
        var name: String?
        var at: Date
    }

    /// Whether macOS lets quill read the screen. Asks nothing.
    static var permitted: Bool { CGPreflightScreenCaptureAccess() }

    private let lock = NSLock()
    private var reading: Reading?
    private var busy = false
    private var layout: ZoomWindow?
    private var layoutIsCurrent = false
    private var names: Set<String> = []
    /// Capture target, looked up again when it ages or fails.
    private var target: (window: SCWindow, title: String, found: Date)?
    /// The last label read off the screen, by tile position.
    private var label: (frame: CGRect, name: String?, at: Date)?
    /// Milliseconds the last capture and search took.
    private(set) var lastCost = 0.0

    /// The last reading, unless it's stale.
    var latest: Reading? {
        lock.withLock { reading.flatMap { Date().timeIntervalSince($0.at) < 2 ? $0 : nil } }
    }

    /// Start a reading unless one is running. `window` is the current tree,
    /// nil while it can't be read; the last known layout serves then.
    func refresh(_ window: ZoomWindow?) {
        let go = lock.withLock { () -> Bool in
            layoutIsCurrent = window != nil
            if let window, !window.tiles.isEmpty {
                if layout?.title != window.title { label = nil }
                layout = window
                names.formUnion(window.tiles.map(\.name))
            }
            guard !busy, layout != nil else { return false }
            busy = true
            return true
        }
        guard go else { return }
        guard Self.permitted else {
            lock.withLock { busy = false }
            return
        }
        Task.detached(priority: .utility) { [self] in
            let started = Date()
            let result = await read()
            lock.withLock {
                if let result { reading = Reading(name: result.name, at: Date()) }
                lastCost = Date().timeIntervalSince(started) * 1000
                busy = false
            }
        }
    }

    // MARK: -

    /// nil when the window can't be captured.
    private func read() async -> (name: String?, Void)? {
        let (layout, current, names) = lock.withLock { (self.layout, layoutIsCurrent, Array(self.names)) }
        guard let layout, let window = await meetingWindow(layout) else { return nil }
        let bounds = CGRect(origin: .zero, size: window.frame.size)
        let region = layout.tiles.map(\.frame).reduce(CGRect.null) { $0.union($1) }
            .insetBy(dx: -8, dy: -8).intersection(bounds).integral
        guard !region.isEmpty, let image = await WindowCapture.image(window, region, scale: 1), let pixels = Pixels(image) else {
            lock.withLock { target = nil }
            return nil
        }
        let local = layout.tiles.map { $0.frame.offsetBy(dx: -region.minX, dy: -region.minY) }
        let framed = SpeakerFrame.framed(local, in: pixels)
        // The speaker can have two tiles: the big one and one in the strip.
        guard Set(framed.map { layout.tiles[$0].name }).count == 1 else { return (nil, ()) }
        let tile = layout.tiles[framed[0]]
        // Tiles move between them while the tree can't be read: trust the
        // label on the picture, not the old layout.
        if current { return (tile.name, ()) }
        if let label = lock.withLock({ self.label }), label.frame == tile.frame, Date().timeIntervalSince(label.at) < 3 {
            return (label.name, ())
        }
        let name = await readLabel(window, tile.frame.intersection(bounds), names)
        lock.withLock { label = (tile.frame, name, Date()) }
        return (name, ())
    }

    private func meetingWindow(_ layout: ZoomWindow) async -> SCWindow? {
        if let target = lock.withLock({ self.target }), target.title == layout.title, Date().timeIntervalSince(target.found) < 10 { return target.window }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        else { return nil }
        let windows = content.windows.filter { $0.owningApplication?.bundleIdentifier == ZoomWindow.bundleID }
        let window =
            windows.first { $0.title == layout.title }
            ?? windows.first { $0.frame.size == layout.frame.size && $0.windowLayer == 0 }
        lock.withLock { target = window.map { ($0, layout.title, Date()) } }
        return window
    }

    /// Read the name on a tile, on this Mac (Vision).
    private func readLabel(_ window: SCWindow, _ frame: CGRect, _ names: [String]) async -> String? {
        guard let image = await WindowCapture.image(window, frame, scale: 3) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US", "ru-RU"]
        try? VNImageRequestHandler(cgImage: image).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return SpeakerFrame.match(lines, to: names)
    }
}
