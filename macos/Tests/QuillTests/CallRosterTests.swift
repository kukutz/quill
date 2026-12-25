import Foundation
import Testing

@testable import quill

private func angle(_ degrees: Double) -> [Float] {
    var v = [Float](repeating: 0, count: 256)
    v[0] = Float(cos(degrees * .pi / 180))
    v[1] = Float(sin(degrees * .pi / 180))
    return v
}

@Suite("Call roster")
struct CallRosterTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    @Test func parsesZoomTileDescriptions() {
        let speaking = SpeakerTimeline.zoomTile("Ann Lee, Computer audio unmuted, Video on, active speaker")
        #expect(speaking?.name == "Ann Lee")
        #expect(speaking?.speaking == true)
        let quiet = SpeakerTimeline.zoomTile("North Room 5, Computer audio muted, Video off")
        #expect(quiet?.name == "North Room 5")
        #expect(quiet?.speaking == false)
        #expect(SpeakerTimeline.zoomTile("") == nil)
    }

    @Test func dominantTileWithLag() {
        var t = SpeakerTimeline()
        t.record("A", at: at(0))
        t.record("B", at: at(10.5))
        t.record(nil, at: at(20))
        // Speech 0–10 s: the mark runs 0.5 s behind, still A.
        #expect(t.tile(from: at(0), to: at(10)) == "A")
        #expect(t.tile(from: at(10), to: at(19)) == "B")
        // Half A, half B: no clear tile.
        #expect(t.tile(from: at(6), to: at(15)) == nil)
        // Nobody marked.
        #expect(t.tile(from: at(25), to: at(30)) == nil)
    }

    @Test func ownTileIsIgnored() {
        var t = SpeakerTimeline()
        t.record("Me", at: at(0))
        t.record("A", at: at(12))
        t.record(nil, at: at(30))
        t.noteMine(from: at(0), to: at(11.5))
        #expect(t.ownTile == "Me")
        #expect(t.tile(from: at(1), to: at(10)) == nil)
        #expect(t.tile(from: at(13), to: at(25)) == "A")
    }

    @Test func differentTilesStayApartAndTakeTheirNames() {
        var c = VoiceClusters()
        // Two voices close enough to merge by sound alone.
        let a = c.assign(angle(0), seconds: 5, tile: "North Room") { _ in nil }
        let b = c.assign(angle(25), seconds: 5, tile: "South Room") { _ in nil }
        #expect(a?.id != b?.id)
        #expect(a?.label == "North Room")
        #expect(b?.label == "South Room")
        // Without a hint it may still join either; with one it goes home.
        let a2 = c.assign(angle(20), seconds: 5, tile: "North Room") { _ in nil }
        #expect(a2?.id == a?.id)
        #expect(c.count == 2)
    }

    @Test func secondVoiceInARoomIsNumbered() {
        var c = VoiceClusters()
        let a = c.assign(angle(0), seconds: 5, tile: "Room") { _ in nil }
        let b = c.assign(angle(90), seconds: 5, tile: "Room") { _ in nil }
        #expect(a?.label == "Room")
        #expect(b?.label == "Room · 2")
    }

    @Test func voiceprintNameBeatsTileName() {
        var c = VoiceClusters()
        let first = c.assign(angle(0), seconds: 5, tile: "Room") { _ in "Татьяна" }
        #expect(first?.label == "Room")
        // Two matching utterances name the voice.
        let v = c.assign(angle(5), seconds: 5, tile: "Room") { _ in "Татьяна" }
        #expect(v?.label == "Татьяна")
    }

    @Test func anAccountsNameBeatsAResemblingVoiceprint() {
        // Named by the tile; then a voiceprint of somebody else matches
        // twice and must not take over.
        var c = VoiceClusters()
        for i in 0..<4 {
            let v = c.assign(angle(Double(i)), seconds: 5, tile: "Rodion Raskolnikov") { _ in "Евгений Базаров" }
            #expect(v?.label == "Rodion Raskolnikov")
        }
        // Speech with no tile in sight keeps the name.
        #expect(c.assign(angle(2), seconds: 5) { _ in "Евгений Базаров" }?.label == "Rodion Raskolnikov")

        // Matched before the tile was known: corrected, earlier lines too.
        var late = VoiceClusters()
        _ = late.assign(angle(0), seconds: 5) { _ in "Евгений Базаров" }
        #expect(late.assign(angle(1), seconds: 5) { _ in "Евгений Базаров" }?.label == "Евгений Базаров")
        var last: LiveVoice?
        for _ in 0..<2 { last = late.assign(angle(1), seconds: 5, tile: "Rodion Raskolnikov") { _ in "Евгений Базаров" } }
        #expect(last?.label == "Rodion Raskolnikov")

        // The account owner's own voiceprint keeps the name it was saved under.
        var same = VoiceClusters()
        _ = same.assign(angle(0), seconds: 5, tile: "Pavel Chichikov") { _ in "Павел Чичиков" }
        #expect(same.assign(angle(1), seconds: 5, tile: "Pavel Chichikov") { _ in "Павел Чичиков" }?.label == "Павел Чичиков")

        // A name given by hand always stays.
        var hand = VoiceClusters()
        let v = hand.assign(angle(0), seconds: 5, tile: "Rodion Raskolnikov") { _ in nil }
        _ = hand.name(v!.id, as: "Родя")
        #expect(hand.assign(angle(1), seconds: 5, tile: "Rodion Raskolnikov") { _ in "Евгений Базаров" }?.label == "Родя")
    }

    @Test func personalAccountsAreToldFromRooms() {
        for name in ["Rodion Raskolnikov", "Наташа Ростова", "Sonya Marmeladova"] { #expect(TilePerson.isPersonal(name)) }
        for name in ["LAB 3.Walnut", "LAB EST 4.210 #555", "LAB EST 4.Slvr Wlnt Con...", "iPhone", "Meeting Room", "Room"] {
            #expect(!TilePerson.isPersonal(name))
        }
        #expect(TilePerson.same("Павел Чичиков", "Pavel Chichikov"))
        #expect(TilePerson.same("Илья Обломов", "Ilya Oblomov"))
        #expect(TilePerson.same("Андрей Болконский", "Andrey Bolkonsky"))
        #expect(TilePerson.same("Татьяна Ларина", "Larina Tatyana"))
        #expect(!TilePerson.same("Евгений Базаров", "Rodion Raskolnikov"))
        #expect(!TilePerson.same("Долли Облонская", "Stiva Oblonskaya"))
        #expect(!TilePerson.same("Павел Чичиков", "Rodion Raskolnikov"))
    }

    @Test func labelChangeRelabelsEarlierLines() {
        var c = VoiceClusters()
        // First utterance too short to tie the voice to a tile (needs 4 s).
        let first = c.assign(angle(0), seconds: 3, tile: "Ann") { _ in nil }
        #expect(first?.label == LiveSpeakers.numbered(1))
        let second = c.assign(angle(3), seconds: 3, tile: "Ann") { _ in nil }
        #expect(second?.label == "Ann")
        #expect(second?.named == true)
    }

    @Test func newTileFoundsAVoiceEvenWhenBrief() {
        var c = VoiceClusters()
        _ = c.assign(angle(0), seconds: 5, tile: "A") { _ in nil }
        _ = c.assign(angle(5), seconds: 5, tile: "A") { _ in nil }
        let b = c.assign(angle(120), seconds: 1.5, tile: "B") { _ in nil }
        #expect(b != nil)
        #expect(c.count == 2)
        // Without a hint a brief far voice is dropped as before.
        var plain = VoiceClusters()
        _ = plain.assign(angle(0), seconds: 5) { _ in nil }
        #expect(plain.assign(angle(120), seconds: 1.5) { _ in nil } == nil)
    }

    @Test func aVoiceprintNameStaysWithOneTile() {
        var c = VoiceClusters()
        _ = c.assign(angle(0), seconds: 5, tile: "South") { _ in "Татьяна" }
        let south = c.assign(angle(3), seconds: 5, tile: "South") { _ in "Татьяна" }
        #expect(south?.label == "Татьяна")
        // A similar voice from another room matches the same print.
        _ = c.assign(angle(30), seconds: 5, tile: "North") { _ in "Татьяна" }
        let north = c.assign(angle(32), seconds: 5, tile: "North") { _ in "Татьяна" }
        #expect(north?.id != south?.id)
        #expect(north?.label == "North")
    }

    /// Window gone while in another Space (same people
    /// return), then a different meeting straight after the first.
    @Test func newMeetingIsToldFromTheSameOneReturning() {
        var b = MeetingBoundary()
        let first: Set<String> = ["Ann", "South", "North", "Me", "Bob"]
        var fired: [Double] = []
        func feed(_ tiles: Set<String>?, _ from: Double, _ to: Double, own: String? = nil) {
            var t = from
            while t < to {
                if b.observe(tiles, own: own, helper: nil, at: at(t)) { fired.append(t) }
                t += 0.5
            }
        }
        feed(first, 0, 700)
        feed(first.union(["Eve"]), 700, 1660)
        feed(nil, 1660, 1734)  // another Space
        feed(first.union(["Eve"]), 1734, 3262)
        feed(nil, 3262, 3285)  // meeting over, the next one opening
        feed(["Me"], 3285, 3286)  // tiles still loading
        feed(["Me", "Dan"], 3286, 3300)
        #expect(fired.count == 1)
        #expect((fired.first ?? 0) >= 3289)
    }

    @Test func ownTileDoesNotCountAsAnOldFace() {
        var b = MeetingBoundary()
        _ = b.observe(["Me", "A", "B"], own: "Me", helper: nil, at: at(0))
        _ = b.observe(nil, own: "Me", helper: nil, at: at(1))
        _ = b.observe(["Me", "C"], own: "Me", helper: nil, at: at(2))
        #expect(b.observe(["Me", "C"], own: "Me", helper: nil, at: at(5)) == true)
    }

    @Test func sameTeamBackAfterAGapIsTheSameMeeting() {
        var b = MeetingBoundary()
        _ = b.observe(["Me", "A", "B", "C"], own: nil, helper: nil, at: at(0))
        _ = b.observe(nil, own: nil, helper: nil, at: at(1))
        _ = b.observe(["Me", "A", "B", "C", "D"], own: nil, helper: nil, at: at(10))
        #expect(b.observe(["Me", "A", "B", "C", "D"], own: nil, helper: nil, at: at(14)) == false)
    }

    /// Alone in the call, off to another Space, back when someone has joined.
    @Test func joiningAWaitingUserIsTheSameMeeting() {
        for own in ["Me", nil] {
            var b = MeetingBoundary()
            _ = b.observe(["Me"], own: own, helper: nil, at: at(0))
            _ = b.observe(nil, own: own, helper: nil, at: at(1))
            _ = b.observe(["Me", "Ann"], own: own, helper: nil, at: at(10))
            #expect(b.observe(["Me", "Ann"], own: own, helper: nil, at: at(14)) == false)
            // From then on Ann is company, and other people are a new meeting.
            _ = b.observe(nil, own: own, helper: nil, at: at(20))
            _ = b.observe(["Me", "Bob"], own: own, helper: nil, at: at(30))
            #expect(b.observe(["Me", "Bob"], own: own, helper: nil, at: at(34)) == true)
        }
    }

    @Test func ownTileIsFoundByAnyOfTheUsersNames() {
        let names = Config.myNames(nil, defaults: ["Ann Lee", "alee", ""])
        #expect(names == ["Ann Lee", "alee"])
        #expect(SpeakerTimeline.mine(["Bob", "ALee"], names: names) == "ALee")
        #expect(SpeakerTimeline.mine(["Bob", "ann lee"], names: names) == "ann lee")
        #expect(SpeakerTimeline.mine(["Bob", ""], names: names) == nil)
        #expect(Config.myNames("Me", defaults: names) == ["Me"])
        #expect(Config.myNames(["Me", "I"], defaults: names) == ["Me", "I"])
    }

    @Test func readsZoomHeadCount() {
        #expect(SpeakerTimeline.participantCount("Open participants panel, closed, 2 participants") == 2)
        #expect(SpeakerTimeline.participantCount("Open participants panel, closed, 1 participant") == 1)
        #expect(SpeakerTimeline.participantCount("Participants options") == nil)
    }

    /// Zoom marks no one in a call of two: the other tile is the speaker.
    @Test func callOfTwoCreditsTheOtherTile() {
        let two = [(name: "Me", speaking: false), (name: "Ann", speaking: false)]
        func who(_ tiles: [(name: String, speaking: Bool)], own: String? = "Me", n: Int?, seen: Int) -> String? {
            SpeakerTimeline.speaking(tiles, own: own, participants: n, everSeen: seen)
        }
        #expect(who(two, n: 2, seen: 2) == "Ann")
        #expect(who(two, n: nil, seen: 2) == "Ann")
        // Speaker view without my tile.
        #expect(who([(name: "Ann", speaking: false)], n: 2, seen: 2) == "Ann")
        // Two tiles on screen out of five, or it isn't known which is mine.
        #expect(who(two, n: 5, seen: 2) == nil)
        #expect(who(two, n: nil, seen: 5) == nil)
        #expect(who(two, own: nil, n: 2, seen: 2) == nil)
        // A mark always wins; two marks are ambiguous.
        #expect(who([(name: "Me", speaking: true), (name: "Ann", speaking: false)], n: 2, seen: 2) == "Me")
        #expect(who([(name: "A", speaking: true), (name: "B", speaking: true)], n: 3, seen: 3) == nil)
    }

    @Test func knownOwnTileIsIgnoredFromTheStart() {
        var t = SpeakerTimeline()
        t.knownOwn = "Me"
        t.record("Me", at: at(0))
        #expect(t.tile(from: at(1), to: at(4)) == nil)
        // Talking a lot in a call of two doesn't make the other tile mine.
        t.record("Ann", at: at(5))
        t.noteMine(from: at(5), to: at(60))
        t.record(nil, at: at(65))
        #expect(t.tile(from: at(20), to: at(30)) == "Ann")
    }

    /// Feed the same reading twice a second; the times a new meeting began.
    private func feed(
        _ b: inout MeetingBoundary, _ tiles: Set<String>?, _ span: Range<Double>, helper: pid_t? = nil,
        own: String? = "Me"
    ) -> [Double] {
        stride(from: span.lowerBound, to: span.upperBound, by: 0.5).filter {
            b.observe(tiles, own: own, helper: helper, at: at($0))
        }
    }

    /// The user is first into the next meeting.
    @Test func enteringTheNextMeetingFirstIsStillANewMeeting() {
        for own in ["Me", nil] {
            var b = MeetingBoundary()
            #expect(feed(&b, ["Me", "A", "B", "C"], 0..<10, own: own).isEmpty)
            #expect(feed(&b, nil, 10..<30, own: own).isEmpty)
            #expect(feed(&b, ["Me"], 30..<60, own: own).isEmpty)
            #expect(feed(&b, ["Me", "D"], 60..<61, own: own).isEmpty)
            #expect(feed(&b, ["Me", "D", "E"], 61..<70, own: own).count == 1)
            #expect(b.seen == ["Me", "D", "E"])
        }
    }

    @Test func aColleagueFromTheLastMeetingComesFirst() {
        var b = MeetingBoundary()
        _ = feed(&b, ["Me", "A", "B", "C"], 0..<10)
        _ = feed(&b, nil, 10..<30)
        #expect(feed(&b, ["Me", "A"], 30..<50).isEmpty)
        #expect(feed(&b, ["Me", "A", "D", "E"], 50..<60).count == 1)
    }

    @Test func afterTwoMinutesTheMeetingIsTakenForTheSame() {
        var b = MeetingBoundary()
        _ = feed(&b, ["Me", "A", "B", "C"], 0..<10)
        _ = feed(&b, nil, 10..<30)
        #expect(feed(&b, ["Me", "A"], 30..<160).isEmpty)
        #expect(feed(&b, ["Me", "A", "D", "E"], 160..<180).isEmpty)
    }

    @Test func aNewZoomHelperMeansANewMeeting() {
        var b = MeetingBoundary()
        _ = feed(&b, ["Me", "A", "B", "C"], 0..<10, helper: 100)
        _ = feed(&b, nil, 10..<20, helper: 100)
        _ = feed(&b, nil, 20..<30)
        // Alone in the next meeting: known at once, not when others join.
        #expect(feed(&b, ["Me"], 30..<40, helper: 200).count == 1)
        #expect(feed(&b, ["Me", "D"], 40..<60, helper: 200).isEmpty)
    }

    @Test func aRestartedHelperDoesNotSplitTheSameCrowd() {
        var b = MeetingBoundary()
        _ = feed(&b, ["Me", "A", "B", "C"], 0..<10, helper: 100)
        _ = feed(&b, nil, 10..<30, helper: 200)
        #expect(feed(&b, ["Me", "A", "B"], 30..<60, helper: 200).isEmpty)
        // The window never left: a helper alone says nothing.
        #expect(feed(&b, ["Me", "A", "B"], 60..<90, helper: 300).isEmpty)
    }
}
