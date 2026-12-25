import Foundation
import Testing

@testable import quill

@Suite("Live transcript")
struct LiveTranscriptTests {
    @Test func utteranceGrowsThenClosesAfterPause() {
        var t = LiveTranscript()
        t.update(speaker: "me", text: "привет", at: 2)
        t.update(speaker: "me", text: "привет как дела", at: 3)
        #expect(t.lines.count == 1)
        #expect(t.lines[0].text == "привет как дела")
        #expect(!t.shouldClose(speaker: "me", at: 4))
        #expect(t.shouldClose(speaker: "me", at: 4.6))
        let closed = t.close(speaker: "me", finalText: "Привет, как дела?", at: 4.6)
        #expect(closed?.isFinal == true)
        #expect(t.finals.map(\.text) == ["Привет, как дела?"])
    }

    @Test func speakersInterleaveByStart() {
        var t = LiveTranscript()
        t.update(speaker: "them", text: "вопрос", at: 5)
        t.update(speaker: "me", text: "ответ", at: 8)
        #expect(t.lines.map(\.speaker) == ["them", "me"])
    }

    @Test func emptyCloseIsDropped() {
        var t = LiveTranscript()
        #expect(t.close(speaker: "me", finalText: "  ", at: 10) == nil)
        #expect(t.lines.isEmpty)
    }

    @Test func longMonologueIsCut() {
        var t = LiveTranscript()
        t.update(speaker: "them", text: "раз", at: 1)
        t.update(speaker: "them", text: "раз два", at: 47)
        #expect(t.shouldClose(speaker: "them", at: 47))
    }

    @Test func recentWindow() {
        var t = LiveTranscript()
        t.update(speaker: "me", text: "старое", at: 10)
        t.close(speaker: "me", finalText: "старое", at: 12)
        t.update(speaker: "them", text: "новое", at: 200)
        #expect(t.recent(seconds: 120, now: 200).map(\.text) == ["новое"])
    }
}

@Suite("Live assistant")
@MainActor
struct LiveAssistantTests {
    @Test func hotkeyParsing() {
        #expect(GlobalHotKey.parse("ctrl+alt+space") != nil)
        #expect(GlobalHotKey.parse("cmd+shift+k") != nil)
        #expect(GlobalHotKey.parse("space") == nil)  // needs a modifier
        #expect(GlobalHotKey.parse("ctrl+F13") == nil)
    }

    @Test func promptSplitsRecentFromEarlier() {
        let lines = [
            LiveUtterance(speaker: "them", start: 10, end: 15, text: "обсудим бюджет", isFinal: true),
            LiveUtterance(speaker: "me", start: 290, end: 295, text: "давай по второму варианту", isFinal: true),
        ]
        let p = LiveAssistant.prompt(lines: lines, now: 300, myNames: ["Миша"], question: nil, language: .ru)
        let earlier = p.user.range(of: "Ранее на встрече:")!
        let recent = p.user.range(of: "Последние 2 минуты:\n")!
        #expect(p.user[earlier.upperBound..<recent.lowerBound].contains("бюджет"))
        #expect(p.user[recent.upperBound...].contains("второму варианту"))
        #expect(p.system.contains("Миша"))
    }

    @Test func readsPlainAndWrappedResponses() throws {
        let openai = #"{"choices":[{"message":{"content":" ok "}}]}"#
        let wrapped = #"{"id":1,"response":{"choices":[{"message":{"content":"ok"}}]}}"#
        #expect(try LiveAssistant.content(of: Data(openai.utf8)) == "ok")
        #expect(try LiveAssistant.content(of: Data(wrapped.utf8)) == "ok")
    }
}

@Suite("Live refiner")
struct LiveRefinerTests {
    @Test func acceptsWhisperText() {
        #expect(LiveRefiner.accept(" Поезд отходит в 9:15 утра. ", draft: "поезд отходит в девять пятнадцать утра")
            == "Поезд отходит в 9:15 утра.")
    }

    @Test func rejectsEmptyAndHallucinations() {
        #expect(LiveRefiner.accept("", draft: "привет") == nil)
        #expect(LiveRefiner.accept("Продолжение следует...", draft: "ну да") == nil)
        #expect(LiveRefiner.accept("Субтитры сделал DimaTorzok", draft: "угу") == nil)
    }

    @Test func rejectsWhenWhisperDroppedMostWords() {
        #expect(LiveRefiner.accept("да", draft: "давай обсудим бюджет на следующий квартал") == nil)
    }

    @Test func rejectsRunawayRepetition() {
        let loop = Array(repeating: "спасибо", count: 30).joined(separator: " ")
        #expect(LiveRefiner.accept(loop, draft: "спасибо всем") == nil)
    }

    @Test func refinementReplacesDraftInPlace() {
        var t = LiveTranscript()
        t.update(speaker: "them", text: "в девять пятнадцать", at: 5)
        t.close(speaker: "them", finalText: "в девять пятнадцать", at: 7)
        #expect(t.finals[0].refined == false)
        t.refine(id: t.finals[0].id, text: "В 9:15.")
        #expect(t.finals[0].text == "В 9:15.")
        #expect(t.finals[0].refined)
        t.refine(id: 99, text: "unknown id is ignored")
        #expect(t.finals.count == 1)
    }
}
