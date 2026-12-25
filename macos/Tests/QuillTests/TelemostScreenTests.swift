import CoreGraphics
import Foundation
import Testing

@testable import quill

@Suite("Telemost screen speaker")
struct TelemostScreenTests {
    typealias RGB = (UInt8, UInt8, UInt8)
    static let green: RGB = (75, 197, 99)
    let left = CGRect(x: 20, y: 60, width: 190, height: 108)
    let right = CGRect(x: 220, y: 60, width: 190, height: 108)

    func picture(_ outlines: [CGRect], color: RGB = green, thick: Int = 4, cover: CGRect? = nil, tiles: RGB = (90, 90, 90)) -> Pixels {
        let (w, h) = (430, 300)
        var bytes = [UInt8](repeating: 20, count: w * h * 4)
        func fill(_ r: CGRect, _ c: RGB) {
            for y in Int(r.minY)..<Int(r.maxY) {
                for x in Int(r.minX)..<Int(r.maxX) {
                    let i = (y * w + x) * 4
                    (bytes[i], bytes[i + 1], bytes[i + 2]) = c
                }
            }
        }
        for tile in [left, right] { fill(tile, tiles) }
        for o in outlines {
            fill(o, color)
            let inside = o.insetBy(dx: CGFloat(thick), dy: CGFloat(thick))
            if !inside.isNull { fill(inside, tiles) }
        }
        if let cover { fill(cover, (50, 50, 55)) }
        return Pixels(width: w, height: h, bytes: bytes)
    }

    @Test func findsEveryOutline() {
        #expect(GreenOutlines.find(in: picture([])).isEmpty)
        #expect(GreenOutlines.find(in: picture([right])) == [right])
        #expect(Set(GreenOutlines.find(in: picture([left, right])).map(\.minX)) == [20, 220])
        // Scaled down (full screen) the line is thinner and blended.
        #expect(GreenOutlines.find(in: picture([left], color: (47, 108, 60), thick: 2)) == [left])
    }

    @Test func survivesAButtonOverTheCorner() {
        let button = CGRect(x: 10, y: 40, width: 36, height: 36)
        #expect(GreenOutlines.find(in: picture([left], cover: button)) == [left])
    }

    @Test func ignoresOtherGreen() {
        // A solid block, a pale card border, a green picture, a lone line.
        #expect(GreenOutlines.find(in: picture([left], thick: 54)).isEmpty)
        #expect(GreenOutlines.find(in: picture([left], color: (160, 205, 175))).isEmpty)
        #expect(GreenOutlines.find(in: picture([], tiles: (60, 140, 50))).isEmpty)
        #expect(GreenOutlines.find(in: picture([CGRect(x: 20, y: 200, width: 300, height: 4)])).isEmpty)
    }

    @Test func readsTheLabelInTheMiddle() {
        #expect(TileNameBook.label([("LAB 3", 0.1), ("Anna Petrova", 0.47)]) == "Anna Petrova")
        #expect(TileNameBook.label([("Anna Petrova &", 0.48)]) == "Anna Petrova")
        #expect(TileNameBook.label([("Room 4", 0.5)]) == "Room 4")
        #expect(TileNameBook.label([("Room 0", 0.5)]) == "Room 0")
        #expect(TileNameBook.label([("Anna Petrova O", 0.48)]) == "Anna Petrova")
        #expect(TileNameBook.label([("Anna Petrova o", 0.48)]) == "Anna Petrova")
        #expect(TileNameBook.label([("Anna P", 0.48)]) == "Anna P")
        #expect(TileNameBook.label([("LAB 4 Walnut#11 0", 0.48)]) == "LAB 4 Walnut#11")
        #expect(TileNameBook.label([("whiteboard", 0.9)]) == nil)
        #expect(TileNameBook.label([("®", 0.5)]) == nil)
    }

    @Test func keepsOneSpellingPerPerson() {
        var book = TileNameBook()
        func twice(_ name: String) -> (name: String, renamed: String?)? {
            _ = book.resolve(name)
            return book.resolve(name)
        }
        #expect(twice("LAB 4.Silver Wa...")?.name == "LAB 4.Silver Wa...")
        let full = twice("LAB 4.Silver Walnut")
        #expect(full?.name == "LAB 4.Silver Walnut")
        #expect(full?.renamed == "LAB 4.Silver Wa...")
        #expect(book.resolve("LAB 4.Silver W…")?.name == "LAB 4.Silver Walnut")
        #expect(book.resolve("LAB 4.SiIver Walnut")?.name == "LAB 4.Silver Walnut")
        #expect(twice("Anna Petrova")?.name == "Anna Petrova")
        #expect(book.resolve("anna petrova")?.name == "Anna Petrova")
        #expect(twice("Anna Petrov")?.name == "Anna Petrov")
    }

    @Test func ignoresAPassingMisreading() {
        var book = TileNameBook()
        #expect(book.resolve("Anna Petrova") == nil)
        #expect(book.resolve("Anna Petrova")?.name == "Anna Petrova")
        #expect(book.resolve("Anna Petr") == nil)
        #expect(book.resolve("Anna Petrova")?.name == "Anna Petrova")
        #expect(book.names == ["Anna Petrova"])
        #expect(book.resolve("Anna PetrovaO")?.name == "Anna Petrova")
        for _ in 0..<2 { _ = book.resolve("LAB EST 4.Silver Walnut") }
        #expect(book.resolve("1AB EST 4.Silver Walnut")?.name == "LAB EST 4.Silver Walnut")
        #expect(book.resolve("LAB EST 5.Silver Walnut") == nil)
    }

    @Test func doesntWaitForACaptureThatNeverComes() async {
        let never: Int? = await WindowCapture.first(within: 0.05) { _ in }
        #expect(never == nil)
        let twice: Int? = await WindowCapture.first(within: 0.05) { done in done(1); done(2) }
        #expect(twice == 1)
    }

    @Test func creditsTheOnlyRemoteOne() {
        #expect(SpeakerTimeline.outlined(["Me", "Anna"], unread: 0, own: "Me") == "Anna")
        #expect(SpeakerTimeline.outlined(["Me"], unread: 0, own: "Me") == "Me")
        #expect(SpeakerTimeline.outlined(["Anna", "Boris", "Me"], unread: 0, own: "Me") == nil)
        #expect(SpeakerTimeline.outlined(["Anna"], unread: 1, own: "Me") == nil)
        #expect(SpeakerTimeline.outlined([], unread: 0, own: "Me") == nil)
        #expect(SpeakerTimeline.outlined(["Anna"], unread: 0, own: nil) == "Anna")
    }

    @Test func renamesWhatWasAlreadyMarked() {
        let start = Date(timeIntervalSince1970: 0)
        var timeline = SpeakerTimeline()
        timeline.record("Room Wa...", at: start)
        timeline.rename("Room Wa...", to: "Room Walnut")
        #expect(timeline.seconds(from: start, to: start.addingTimeInterval(5)) == ["Room Walnut": 5])
        #expect(timeline.history.map(\.tile) == ["Room Walnut"])
    }
}
