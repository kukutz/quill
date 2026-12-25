import AVFoundation
import Testing

@testable import quill

@Suite("Auto-stop")
struct AutoStopTests {
    private func reason(
        manual: Bool = true, inCall: Bool = false, elapsedS: Double = 600, quietS: Double = 0,
        freeMB: Double? = 50_000
    ) -> AutoStop.Reason? {
        AutoStop.reason(
            manual: manual, inCall: inCall, elapsedS: elapsedS, quietS: quietS, freeMB: freeMB,
            silenceMinutes: 15, maxHours: 4, stopBelowMB: 500)
    }

    @Test func keepsRunningWhileSomethingIsAudible() {
        #expect(reason(quietS: 14 * 60) == nil)
    }

    @Test func stopsForgottenManualRecordingAfterSilence() {
        #expect(reason(quietS: 15 * 60) == .silence(minutes: 15))
    }

    @Test func silenceDuringACallDoesNotStop() {
        #expect(reason(inCall: true, quietS: 60 * 60) == nil)
    }

    @Test func automaticSessionsAreLeftToTheCallMonitor() {
        #expect(reason(manual: false, elapsedS: 10 * 3600, quietS: 60 * 60) == nil)
    }

    @Test func manualRecordingHasAHardCap() {
        #expect(reason(inCall: true, elapsedS: 4 * 3600) == .tooLong(hours: 4))
    }

    @Test func lowDiskStopsEveryRecording() {
        #expect(reason(manual: false, freeMB: 499) == .diskFull(freeMB: 499))
        #expect(reason(manual: false, freeMB: nil) == nil)
    }

    @Test func zeroDisablesLimits() {
        let r = AutoStop.reason(
            manual: true, inCall: false, elapsedS: 80 * 3600, quietS: 80 * 3600, freeMB: 10,
            silenceMinutes: 0, maxHours: 0, stopBelowMB: 0)
        #expect(r == nil)
    }

    @Test func peakFindsLoudestSampleAcrossChannels() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        #expect(SegmentFile.peak(buffer) == 0)
        buffer.floatChannelData![1][100] = -0.5
        #expect(SegmentFile.peak(buffer) == 0.5)
    }
}
