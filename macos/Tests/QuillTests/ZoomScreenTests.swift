import CoreGraphics
import Testing

@testable import quill

@Suite("Zoom screen speaker")
struct ZoomScreenTests {
    typealias RGB = (UInt8, UInt8, UInt8)
    let tiles = [CGRect(x: 10, y: 10, width: 170, height: 96), CGRect(x: 10, y: 114, width: 170, height: 96)]

    /// Grey tiles on black, with a ring of `color` drawn `offset` points
    /// inside the edge of each tile in `framed`.
    func picture(framed: [Int], color: RGB = (35, 217, 89), offset: Int = 0, thick: Int = 2, fill: RGB = (90, 90, 90)) -> Pixels {
        let (w, h) = (190, 220)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        func set(_ x: Int, _ y: Int, _ c: RGB) {
            guard x >= 0, y >= 0, x < w, y < h else { return }
            let i = (y * w + x) * 4
            (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]) = (c.0, c.1, c.2, 255)
        }
        for (i, tile) in tiles.enumerated() {
            let (x0, y0, x1, y1) = (Int(tile.minX), Int(tile.minY), Int(tile.maxX) - 1, Int(tile.maxY) - 1)
            for y in y0...y1 { for x in x0...x1 { set(x, y, fill) } }
            guard framed.contains(i) else { continue }
            for k in offset..<(offset + thick) {
                for x in (x0 + k)...(x1 - k) { set(x, y0 + k, color); set(x, y1 - k, color) }
                for y in (y0 + k)...(y1 - k) { set(x0 + k, y, color); set(x1 - k, y, color) }
            }
        }
        return Pixels(width: w, height: h, bytes: bytes)
    }

    @Test func findsTheFramedTile() {
        #expect(SpeakerFrame.framed(tiles, in: picture(framed: [1])) == [1])
        #expect(SpeakerFrame.framed(tiles, in: picture(framed: [])).isEmpty)
        #expect(SpeakerFrame.framed(tiles, in: picture(framed: [0, 1])) == [0, 1])
        // Drawn just outside or a little inside the tile, thin or blended.
        #expect(SpeakerFrame.framed(tiles, in: picture(framed: [0], offset: -2)) == [0])
        #expect(SpeakerFrame.framed(tiles, in: picture(framed: [0], offset: 4, thick: 1)) == [0])
        #expect(SpeakerFrame.framed(tiles, in: picture(framed: [0], color: (130, 161, 120))) == [0])
    }

    @Test func otherColoursAndGreenPicturesAreNotFrames() {
        #expect(SpeakerFrame.framed(tiles, in: picture(framed: [0], color: (240, 240, 240))).isEmpty)
        #expect(SpeakerFrame.framed(tiles, in: picture(framed: [0], color: (40, 90, 230))).isEmpty)
        // A video that is green all over.
        #expect(SpeakerFrame.framed(tiles, in: picture(framed: [], fill: (30, 160, 60))).isEmpty)
        // A tile that lies outside the capture.
        #expect(SpeakerFrame.framed([CGRect(x: 500, y: 500, width: 170, height: 96)], in: picture(framed: [0])).isEmpty)
    }

    @Test func matchesReadLabelsToKnownNames() {
        let names = ["Ann Lee", "Bob Stone", "LAB Room 5.Maple", "LAB Room 6.Cedar"]
        #expect(SpeakerFrame.match(["Ann Lee"], to: names) == "Ann Lee")
        #expect(SpeakerFrame.match(["noise", "B0b Stone"], to: names) == "Bob Stone")
        #expect(SpeakerFrame.match(["LAB Room 6.Ced…"], to: names) == "LAB Room 6.Cedar")
        // Cut before the rooms differ, unknown, or nothing read.
        #expect(SpeakerFrame.match(["LAB Room…"], to: names) == nil)
        #expect(SpeakerFrame.match(["Someone Else"], to: names) == nil)
        #expect(SpeakerFrame.match([], to: names) == nil)
    }

    @Test func readsTheFloatingTilesWhileTheMeetingWindowIsAway() {
        let workplace = (id: String?.none, title: String?("Zoom Workplace"))
        let floating = (id: String?.none, title: String?("zoom floating video window"))
        let meeting = (id: String?("zm.meeting.window.main"), title: String?("Zoom Meeting"))
        #expect(ZoomWindow.choose([workplace, floating]) == 1)
        #expect(ZoomWindow.choose([floating, workplace, meeting]) == 2)
        #expect(ZoomWindow.choose([workplace]) == nil)
    }
}
