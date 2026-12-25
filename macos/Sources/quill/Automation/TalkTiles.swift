import CoreGraphics
import Foundation

/// Kontur Talk's speaking tiles: a line about five points wide around each,
/// fading in and out with the voice. Its colours change (stripes for the New
/// Year), so nothing here knows them: tiles are found by the flat background
/// between them, and the line by how sharply a tile's edge differs from the
/// picture behind it, all the way round.
enum TalkTiles {
    /// Smallest tile looked for, points.
    static let minSize = CGSize(width: 100, height: 60)
    private typealias RGB = (r: Int, g: Int, b: Int)
    private static let flatness = 8

    static func outlined(in pixels: Pixels, scale: Double) -> [CGRect] {
        tiles(in: pixels, scale: scale).filter { isOutlined($0, in: pixels, scale: scale) }
    }

    /// Everything of a tile's size standing apart on the background, by
    /// cutting the window along rows and columns that are background all
    /// through.
    static func tiles(in pixels: Pixels, scale: Double) -> [CGRect] {
        guard let ground = background(pixels) else { return [] }
        let (w, h) = (pixels.width, pixels.height)
        let (minWidth, minHeight) = (Int(minSize.width * scale), Int(minSize.height * scale))
        var flat = [Bool](repeating: false, count: w * h)
        pixels.bytes.withUnsafeBufferPointer { bytes in
            for i in 0..<(w * h) {
                flat[i] = abs(Int(bytes[i * 4]) - ground.r) <= flatness && abs(Int(bytes[i * 4 + 1]) - ground.g) <= flatness
                    && abs(Int(bytes[i * 4 + 2]) - ground.b) <= flatness
            }
        }
        var found: [CGRect] = []
        func isFlatRow(_ y: Int, _ xs: Range<Int>) -> Bool { !xs.contains { !flat[y * w + $0] } }
        func isFlatColumn(_ x: Int, _ ys: Range<Int>) -> Bool { !ys.contains { !flat[$0 * w + x] } }
        /// The stretches between flat lines.
        func parts(_ range: Range<Int>, _ isFlat: (Int) -> Bool) -> [Range<Int>] {
            var result: [Range<Int>] = []
            var start: Int?
            for i in range {
                if isFlat(i) {
                    if let from = start { result.append(from..<i) }
                    start = nil
                } else if start == nil {
                    start = i
                }
            }
            if let from = start { result.append(from..<range.upperBound) }
            return result
        }
        func cut(_ xs: Range<Int>, _ ys: Range<Int>, depth: Int) {
            guard xs.count >= minWidth, ys.count >= minHeight else { return }
            let rows = parts(ys) { isFlatRow($0, xs) }
            guard let row = rows.first else { return }
            if rows.count > 1, depth < 12 {
                for row in rows { cut(xs, row, depth: depth + 1) }
                return
            }
            let columns = parts(xs) { isFlatColumn($0, row) }
            guard let column = columns.first else { return }
            if columns.count > 1, depth < 12 {
                for column in columns { cut(column, row, depth: depth + 1) }
                return
            }
            guard column.count >= minWidth, row.count >= minHeight else { return }
            found.append(CGRect(x: column.lowerBound, y: row.lowerBound, width: column.count, height: row.count))
        }
        cut(0..<w, 0..<h, depth: 0)
        return found
    }

    /// The colour most of the window's left and right edges have.
    private static func background(_ pixels: Pixels) -> RGB? {
        guard pixels.width >= 8, pixels.height >= 8 else { return nil }
        var votes: [Int: Int] = [:]
        var all = 0
        for y in stride(from: 0, to: pixels.height, by: 3) {
            for x in [2, 3, pixels.width - 4, pixels.width - 3] {
                let c = pixels.rgb(x, y)
                votes[c.r << 16 | c.g << 8 | c.b, default: 0] += 1
                all += 1
            }
        }
        guard let (colour, count) = votes.max(by: { $0.value < $1.value }), count * 2 > all else { return nil }
        return (colour >> 16, colour >> 8 & 255, colour & 255)
    }

    /// Whether a line runs along the tile's edge. A patterned picture also
    /// differs from place to place, so what counts is that the edge differs
    /// more than the picture just behind it does.
    static func isOutlined(_ tile: CGRect, in pixels: Pixels, scale: Double) -> Bool {
        func px(_ points: Double) -> Int { Int((points * scale).rounded()) }
        let band = max(1, px(2.5))
        let (edge, behind, deeper) = (max(1, px(1)), max(4, px(6.5)), max(6, px(11)))
        let (x0, x1) = (Int(tile.minX), Int(tile.maxX) - 1)
        let (y0, y1) = (Int(tile.minY), Int(tile.maxY) - 1)
        guard min(x1 - x0, y1 - y0) > 2 * (deeper + band) else { return false }

        /// Shares of places where the edge differs from behind it, and where
        /// behind it differs from deeper. `at`: place along, depth.
        func side(_ from: Int, _ to: Int, _ at: (Int, Int) -> RGB) -> (edge: Double, picture: Double) {
            func mean(_ place: Int, _ depth: Int) -> RGB {
                var sum: RGB = (0, 0, 0)
                for d in depth..<(depth + band) {
                    let c = at(place, d)
                    sum = (sum.r + c.r, sum.g + c.g, sum.b + c.b)
                }
                return (sum.r / band, sum.g / band, sum.b / band)
            }
            func differ(_ a: RGB, _ b: RGB) -> Bool { max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b)) >= 24 }
            // Corners are rounded and the name sits near one: leave out a tenth.
            let places = (from + (to - from) / 10)...(to - (to - from) / 10)
            var (first, second) = (0, 0)
            for place in places {
                let middle = mean(place, behind)
                if differ(mean(place, edge), middle) { first += 1 }
                if differ(middle, mean(place, deeper)) { second += 1 }
            }
            return (Double(first) / Double(places.count), Double(second) / Double(places.count))
        }
        let sides = [
            side(x0, x1) { pixels.rgb($0, y0 + $1) }, side(x0, x1) { pixels.rgb($0, y1 - $1) },
            side(y0, y1) { pixels.rgb(x0 + $1, $0) }, side(y0, y1) { pixels.rgb(x1 - $1, $0) },
        ]
        return sides.count { $0.edge >= 0.8 } >= 3 && sides.map { $0.edge - $0.picture }.reduce(0, +) >= 1
    }
}

extension Pixels {
    func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        let i = (y * width + x) * 4
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
    }
}
