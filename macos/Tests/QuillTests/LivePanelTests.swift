import AppKit
import Testing

@testable import quill

@Suite("Live panel scrolling")
@MainActor
struct LivePanelTests {
    private func lines(_ n: Int) -> [LiveUtterance] {
        (0..<n).map {
            LiveUtterance(
                speaker: $0 % 2 == 0 ? "me" : "them", start: Double($0 * 5), end: Double($0 * 5 + 4),
                text: "реплика номер \($0) " + String(repeating: "слово ", count: 12), isFinal: true,
                refined: true)
        }
    }

    @Test func followsTheEndUntilTheUserScrollsUpAndAgainWhenBack() {
        let panel = LiveTranscriptPanel()
        panel.update(lines(60))
        #expect(panel.debugScrollState.distanceFromBottom <= 1)

        panel.debugUserScroll(toY: 0)  // user reads from the top
        #expect(panel.debugScrollState.follow == false)
        panel.update(lines(70))
        #expect(panel.debugScrollState.distanceFromBottom > 200)

        // user drags back to almost the bottom
        let nearBottom = panel.debugScrollState.distanceFromBottom
        panel.debugUserScroll(toY: nearBottom - 30)
        #expect(panel.debugScrollState.follow)
        panel.update(lines(80))
        #expect(panel.debugScrollState.distanceFromBottom <= 1)
    }

    @Test func refinedLineGrowingDoesNotBreakFollowing() {
        let panel = LiveTranscriptPanel()
        panel.onPreset = { _ in }  // summary bar visible
        var current = lines(60)
        panel.update(current)
        current[59].text += String(repeating: " ещё", count: 80)
        panel.update(current)
        #expect(panel.debugScrollState.distanceFromBottom <= 1)
    }

    @Test func remoteVoiceLabelsAreLinksOnlyWhenNamingIsOn() {
        var them = LiveUtterance(speaker: "them", start: 5, end: 9, text: "привет", isFinal: true, refined: true)
        them.voiceID = 2
        them.voice = LiveSpeakers.numbered(3)
        let me = LiveUtterance(speaker: "me", start: 10, end: 12, text: "да", isFinal: true, refined: true)
        func links(_ panel: LiveTranscriptPanel) -> [(String, Int?)] {
            var found: [(String, Int?)] = []
            let text = panel.debugAttributedText
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                if let value { found.append(((text.string as NSString).substring(with: range), LiveTranscriptPanel.voiceID(from: value))) }
            }
            return found
        }
        let plain = LiveTranscriptPanel()
        plain.update([them, me])
        #expect(links(plain).isEmpty)

        let naming = LiveTranscriptPanel()
        naming.onNameVoice = { _, _, _ in }
        naming.update([them, me])
        #expect(links(naming).map(\.0) == [LiveSpeakers.numbered(3)])
        #expect(links(naming).map(\.1) == [2])
        #expect(LiveTranscriptPanel.voiceID(from: "https://example.com") == nil)
    }

    @Test func largerTextKeepsTheSameLineInView() {
        let panel = LiveTranscriptPanel()
        var asked: [Int] = []
        panel.onTextSize = { asked.append($0) }
        panel.setTextSize(13)
        panel.update(lines(60))
        panel.debugWindow.makeLarger()
        #expect(asked == [14])
        #expect(panel.debugScrollState.distanceFromBottom <= 1)
        let text = panel.debugAttributedText
        #expect((text.attribute(.font, at: text.length - 2, effectiveRange: nil) as? NSFont)?.pointSize == 14)

        panel.debugUserScroll(toY: 900)
        let before = panel.debugTopLine
        panel.setTextSize(24)
        #expect(panel.debugTopLine == before)
        #expect(panel.debugScrollState.follow == false)
        #expect(asked == [14])  // set from outside: nothing to save again

        panel.setTextSize(Config.liveTextSizes.upperBound)
        panel.debugWindow.makeLarger()
        #expect(asked == [14])
    }
}
