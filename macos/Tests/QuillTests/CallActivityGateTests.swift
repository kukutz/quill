import Testing
@testable import quill

@Suite("Automatic call boundaries")
struct CallActivityGateTests {
    private let zoomOne = CallIdentity(service: .zoom, processID: 101)
    private let zoomTwo = CallIdentity(service: .zoom, processID: 202)

    @Test
    func debouncesStartAndStop() {
        var gate = CallActivityGate(startDelay: 3, stopDelay: 20)

        #expect(gate.observe(call: zoomOne, at: 0) == nil)
        #expect(gate.observe(call: zoomOne, at: 2.9) == nil)
        #expect(gate.observe(call: zoomOne, at: 3) == .started(zoomOne))
        #expect(gate.observe(call: nil, at: 10) == nil)
        #expect(gate.observe(call: nil, at: 29.9) == nil)
        #expect(gate.observe(call: nil, at: 30) == .stopped(zoomOne))
    }

    @Test
    func newZoomHostSplitsBeforeStopDelay() {
        var gate = CallActivityGate(startDelay: 3, stopDelay: 20)
        _ = gate.observe(call: zoomOne, at: 0)
        #expect(gate.observe(call: zoomOne, at: 3) == .started(zoomOne))

        // A short no-audio gap would normally be absorbed by stopDelay.
        #expect(gate.observe(call: nil, at: 10) == nil)
        #expect(gate.observe(call: zoomTwo, at: 11) == nil)
        #expect(gate.observe(call: zoomTwo, at: 13.9) == nil)
        #expect(
            gate.observe(call: zoomTwo, at: 14)
                == .switched(from: zoomOne, to: zoomTwo)
        )
        #expect(gate.observe(call: zoomTwo, at: 15) == nil)
    }

    @Test
    func unstableReplacementDoesNotSplit() {
        var gate = CallActivityGate(startDelay: 3, stopDelay: 20)
        _ = gate.observe(call: zoomOne, at: 0)
        _ = gate.observe(call: zoomOne, at: 3)

        #expect(gate.observe(call: zoomTwo, at: 10) == nil)
        #expect(gate.observe(call: zoomOne, at: 11) == nil)
        #expect(gate.activeCall == zoomOne)
    }

    @Test
    func switchingServicesCreatesBoundary() {
        let telemost = CallIdentity(service: .telemost, processID: 303)
        var gate = CallActivityGate(startDelay: 0, stopDelay: 20)

        #expect(gate.observe(call: zoomOne, at: 0) == .started(zoomOne))
        #expect(
            gate.observe(call: telemost, at: 1)
                == .switched(from: zoomOne, to: telemost)
        )
    }
}
