import Testing

@testable import quill

@Suite("Kontur Talk calls")
struct TalkCallTests {
    private func call(
        main: (Bool, Bool), helper: (Bool, Bool), helperPid: Int32 = 20, more: [AudioProcess] = [],
        services: Set<CallService> = [.zoom, .telemost, .talk], current: CallIdentity? = nil
    ) -> CallIdentity? {
        CallActivityMonitor.activeCall(
            among: [
                .init(bundleID: "kontur.talk.helper", pid: helperPid, input: helper.0, output: helper.1),
                .init(bundleID: "kontur.talk.helper", pid: 21, input: false, output: false),
                .init(bundleID: "kontur.talk", pid: 10, input: main.0, output: main.1),
            ] + more, in: services, current: current)
    }
    private let talk = CallIdentity(service: .talk, processID: 10)

    @Test func microphoneAndSoundTogetherStartACall() {
        #expect(call(main: (true, false), helper: (true, true)) == talk)
        #expect(call(main: (true, false), helper: (false, true)) == talk)
        #expect(call(main: (false, false), helper: (false, true)) == nil, "a notification")
        #expect(call(main: (true, false), helper: (true, false)) == nil, "a microphone check")
        #expect(call(main: (false, false), helper: (false, false)) == nil)
    }

    @Test func eitherKeepsACallGoing() {
        #expect(call(main: (false, false), helper: (false, true), current: talk) == talk, "muted")
        #expect(call(main: (true, false), helper: (false, false), current: talk) == talk)
        #expect(call(main: (false, false), helper: (false, false), current: talk) == nil)
    }

    @Test func aNewHelperIsTheSameCall() {
        #expect(call(main: (false, false), helper: (true, true), helperPid: 30, current: talk) == talk)
    }

    @Test func offUnlessAskedAndBehindZoom() {
        #expect(call(main: (true, false), helper: (true, true), services: [.zoom, .telemost]) == nil)
        let zoom = AudioProcess(bundleID: "us.zoom.xos", pid: 40, input: true, output: true)
        #expect(call(main: (true, false), helper: (true, true), more: [zoom])?.service == .zoom)
    }
}
