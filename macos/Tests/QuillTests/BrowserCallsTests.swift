import Testing

@testable import quill

@Suite("Calls in browsers")
struct BrowserCallsTests {
    @Test func aMeetingIsToldByItsAddress() {
        #expect(BrowserMeeting.parse(address: "https://meet.google.com/abc-defg-hij?authuser=0") == .init(site: .meet, code: "abc-defg-hij"))
        #expect(BrowserMeeting.parse(address: "meet.google.com/abc-defg-hij") == .init(site: .meet, code: "abc-defg-hij"))
        #expect(BrowserMeeting.parse(address: "https://app.zoom.us/wc/12345678901/join?pwd=x") == .init(site: .zoom, code: "12345678901"))
        #expect(BrowserMeeting.parse(address: "https://example.zoom.us/wc/join/12345678901") == .init(site: .zoom, code: "12345678901"))
        #expect(BrowserMeeting.parse(address: "https://telemost.yandex.ru/j/12345678901234") == .init(site: .telemost, code: "12345678901234"))
    }

    @Test func otherPagesAreNotMeetings() {
        for address in [
            "https://meet.google.com/", "https://meet.google.com/landing", "https://zoom.us/pricing",
            "https://example.zoom.us/j/12345678901", "https://telemost.yandex.ru/", "https://notzoom.us/wc/12345678901/join",
            "https://example.com/?next=https://meet.google.com/abc-defg-hij", "how to join a meeting", "",
        ] {
            #expect(BrowserMeeting.parse(address: address) == nil, "\(address)")
        }
    }

    @Test func helpersAndWebAppsBelongToTheirBrowser() {
        #expect(Browser.of(bundleID: "com.google.Chrome.helper") == "com.google.Chrome")
        #expect(Browser.of(bundleID: "com.google.Chrome.app.abcdef") == "com.google.Chrome")
        #expect(Browser.of(bundleID: "ru.yandex.desktop.yandex-browser.helper") == "ru.yandex.desktop.yandex-browser")
        #expect(Browser.of(bundleID: "com.apple.WebKit.GPU") == "com.apple.Safari")
        #expect(Browser.of(bundleID: "ru.yandex.desktop.telemost") == nil)
        #expect(Browser.of(bundleID: "company.thebrowser.browser.helper") == "company.thebrowser.Browser")
        #expect(Browser.of(bundleID: "org.mozilla.plugincontainer") == "org.mozilla.firefox")
        #expect(Browser.of(bundleID: "org.example.new.helper", among: ["org.example.new"]) == "org.example.new")
        #expect(Browser.of(bundleID: "org.example.newer", among: ["org.example.new"]) == nil)
    }

    @Test func theProbeNamesOnlyMeetingPages() {
        #expect(BrowserProbe.masked("My bank account") == nil)
        #expect(BrowserProbe.masked("Meet - abc-defg-hij") == "Meet - <code>")
        #expect(BrowserProbe.masked("Private page - Microphone recording") == "(another page) uses microphone or camera")
    }

    @Test func aBrowserHidesItsPagesOnlyWhenNoWindowHasOne() {
        #expect(BrowserPages.Sight(windows: 3, pages: 0).hidden)
        #expect(!BrowserPages.Sight(windows: 3, pages: 1).hidden)
        #expect(!BrowserPages.Sight(windows: 0, pages: 0).hidden)
    }

    // MARK: Following a call

    private let chrome = "com.google.Chrome"
    private func page(_ state: MeetingPage.State, _ code: String = "abc-defg-hij") -> [String: [MeetingPage]] {
        [chrome: [.init(meeting: .init(site: .meet, code: code), state: state)]]
    }

    @Test func buttonsTellACallFromTheWayIn() {
        #expect(MeetingPage.state(buttons: ["Turn off microphone", "Join now", "Other ways to join"]) == .lobby)
        #expect(MeetingPage.state(buttons: ["Turn off microphone", "Leave call"]) == .inCall)
        #expect(MeetingPage.state(buttons: ["Выключить микрофон", "Завершить звонок"]) == .inCall)
        #expect(MeetingPage.state(buttons: ["Join a breakout room", "Выйти из встречи"]) == .inCall)
        #expect(MeetingPage.state(buttons: ["Подключиться"]) == .lobby)
        #expect(MeetingPage.state(buttons: ["Войти", "Завершить звонок", "Подключиться"]) == .lobby, "Telemost's side panel before joining")
        #expect(MeetingPage.state(buttons: ["Войти", "Завершить звонок", "Выйти из встречи"]) == .inCall)
        #expect(MeetingPage.state(buttons: ["Войти", "Завершить звонок"]) == .inCall)
        #expect(MeetingPage.state(buttons: ["Mute", "Join"]) == .lobby)
        #expect(MeetingPage.state(buttons: ["Mute", "Use microphone and camera"]) == .unclear)
        #expect(MeetingPage.state(buttons: ["Leave"]) == .inCall)
        #expect(MeetingPage.state(buttons: ["unmute my microphone"]) == .inCall)
        #expect(MeetingPage.state(buttons: ["Turn on microphone"]) == .unclear)
        #expect(MeetingPage.state(buttons: []) == .unclear)
    }

    @Test func theWayInIsNoCallThoughItHoldsTheMicrophone() {
        var tracker = BrowserCallTracker()
        #expect(tracker.observe(holding: [chrome: 5], pages: page(.lobby)) == nil)
        #expect(tracker.observe(holding: [chrome: 5], pages: page(.unclear)) == nil)
        #expect(tracker.observe(holding: [chrome: 5], pages: [:]) == nil, "another page uses the microphone")
        #expect(tracker.observe(holding: [:], pages: page(.inCall)) == nil, "no microphone")
        #expect(tracker.observe(holding: [chrome: 5], pages: page(.inCall))?.service == .meetWeb)
    }

    @Test func aCallGoesOnOutOfSight() {
        var tracker = BrowserCallTracker()
        let call = tracker.observe(holding: [chrome: 5], pages: page(.inCall))
        #expect(call != nil)
        #expect(tracker.observe(holding: [chrome: 5], pages: page(.unclear)) == call, "buttons hidden")
        #expect(tracker.observe(holding: [chrome: 5], pages: [:]) == call, "another tab in front")
        #expect(tracker.observe(holding: [chrome: 6], pages: page(.inCall)) == call, "the browser's process changed")
        #expect(tracker.observe(holding: [:], pages: [:]) == nil)
        #expect(tracker.observe(holding: [chrome: 6], pages: [:]) == call, "a short break")
    }

    @Test func backAtTheWayInTheCallIsOver() {
        var tracker = BrowserCallTracker()
        let call = tracker.observe(holding: [chrome: 5], pages: page(.inCall))
        #expect(tracker.observe(holding: [chrome: 5], pages: page(.lobby)) == nil)
        #expect(tracker.observe(holding: [chrome: 5], pages: [:]) == nil, "still over in another tab")
        #expect(tracker.observe(holding: [chrome: 5], pages: page(.inCall)) == call, "joined again soon")
        _ = tracker.observe(holding: [:], pages: [:])
        tracker.forget()
        #expect(tracker.observe(holding: [chrome: 5], pages: [:]) == nil, "dictation later isn't the call")
    }

    @Test func anotherMeetingIsAnotherCall() {
        var tracker = BrowserCallTracker()
        let first = tracker.observe(holding: [chrome: 5], pages: page(.inCall))
        let second = tracker.observe(holding: [chrome: 5], pages: page(.inCall, "xyz-abcd-efg"))
        #expect(second != nil && second != first)
        #expect(tracker.observe(holding: [chrome: 5], pages: [:]) == second)
    }
}
