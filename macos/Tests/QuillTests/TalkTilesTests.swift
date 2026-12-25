import CoreGraphics
import Foundation
import Testing

@testable import quill

@Suite("Kontur Talk speaking tiles")
struct TalkTilesTests {
    typealias RGB = (UInt8, UInt8, UInt8)
    let left = CGRect(x: 10, y: 40, width: 200, height: 120)
    let right = CGRect(x: 214, y: 40, width: 200, height: 120)

    /// Two tiles four points apart; `line` colours a tile's outline by place.
    func picture(_ outlined: [CGRect], strength: Double = 1, line: (Int) -> RGB, tile: (Int, Int) -> RGB) -> Pixels {
        let (w, h) = (430, 240)
        var bytes = [UInt8](repeating: 22, count: w * h * 4)
        for box in [left, right] {
            for y in Int(box.minY)..<Int(box.maxY) {
                for x in Int(box.minX)..<Int(box.maxX) {
                    var c = tile(x, y)
                    let depth = min(x - Int(box.minX), Int(box.maxX) - 1 - x, y - Int(box.minY), Int(box.maxY) - 1 - y)
                    if outlined.contains(box), depth < 5 {
                        let l = line(x + y)
                        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8(Double(a) * strength + Double(b) * (1 - strength)) }
                        c = (mix(l.0, c.0), mix(l.1, c.1), mix(l.2, c.2))
                    }
                    let i = (y * w + x) * 4
                    (bytes[i], bytes[i + 1], bytes[i + 2]) = c
                }
            }
        }
        return Pixels(width: w, height: h, bytes: bytes)
    }
    let stripes: (Int) -> RGB = { [(255, 255, 255), (60, 110, 240), (255, 255, 255), (70, 160, 80)][$0 / 12 % 4] }
    let empty: (Int, Int) -> RGB = { _, _ in (33, 33, 33) }
    let checked: (Int, Int) -> RGB = { ($0 / 3 + $1 / 3) % 2 == 0 ? (40, 45, 50) : (190, 180, 170) }

    @Test func tellsTilesApartWhateverIsInThem() {
        for tile in [empty, checked] {
            #expect(TalkTiles.tiles(in: picture([], line: stripes, tile: tile), scale: 1) == [left, right])
        }
    }

    @Test func findsAnOutlineOfAnyColour() {
        let plain: (Int) -> RGB = { _ in (60, 110, 240) }
        for line in [stripes, plain] {
            #expect(TalkTiles.outlined(in: picture([right], line: line, tile: empty), scale: 1) == [right])
            #expect(TalkTiles.outlined(in: picture([left, right], line: line, tile: empty), scale: 1) == [left, right])
            #expect(TalkTiles.outlined(in: picture([left], strength: 0.4, line: line, tile: empty), scale: 1) == [left], "fading")
        }
    }

    @Test func aPatternedPictureIsNoOutline() {
        #expect(TalkTiles.outlined(in: picture([], line: stripes, tile: checked), scale: 1).isEmpty)
        #expect(TalkTiles.outlined(in: picture([], line: stripes, tile: empty), scale: 1).isEmpty)
    }

    @Test func smallAndEmptyPicturesAreFine() {
        #expect(TalkTiles.outlined(in: Pixels(width: 4, height: 4, bytes: [UInt8](repeating: 0, count: 64)), scale: 1).isEmpty)
        #expect(TalkTiles.outlined(in: Pixels(width: 300, height: 200, bytes: [UInt8](repeating: 0, count: 240_000)), scale: 1).isEmpty)
    }

    @Test func readsTheNameFromTheCorner() {
        #expect(TileNameBook.cornerLabel([("shelf", 0.8), ("Anna Petrova", 0.2)]) == "Anna Petrova")
        #expect(TileNameBook.cornerLabel([]) == nil)
        let tile = CGRect(x: 100, y: 100, width: 600, height: 400)
        #expect(TileLook.talk.labelArea(tile) == CGRect(x: 105, y: 471, width: 300, height: 24))
    }
}
