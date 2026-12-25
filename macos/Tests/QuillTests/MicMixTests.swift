import AVFoundation
import Testing

@testable import quill

@Suite("Mixing the microphone's channels")
struct MicMixTests {
    private let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!

    private func buffer(interleaved: Bool) throws -> AVAudioPCMBuffer {
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: interleaved, channelLayout: layout)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
        buffer.frameLength = 64
        let data = try #require(buffer.floatChannelData)
        for channel in 0..<3 {
            for i in 0..<64 { data[channel][i * buffer.stride] = Float(channel + 1) * 0.1 }
        }
        return buffer
    }

    @Test(arguments: [true, false])
    func threeCapsulesBecomeOneVoice(interleaved: Bool) throws {
        let capsules = try buffer(interleaved: interleaved)
        let mixed = try withExtendedLifetime(capsules) {
            try #require(MicMix.mono(capsules.audioBufferList, format: mono))
        }
        #expect(mixed.frameLength == 64)
        let out = try #require(mixed.floatChannelData)[0]
        for i in 0..<64 { #expect(abs(out[i] - 0.2) < 0.0001) }
    }

    @Test func quietCapsulesAreRaisedButNeverClip() throws {
        let capsules = try buffer(interleaved: true)
        let raised = try withExtendedLifetime(capsules) {
            try #require(MicMix.mono(capsules.audioBufferList, format: mono, capsuleGain: 2))
        }
        #expect(abs(try #require(raised.floatChannelData)[0][10] - 0.4) < 0.0001)
        #expect(MicMix.limited(0.3) == 0.3)
        #expect(MicMix.limited(5) <= 1)
        #expect(MicMix.limited(-0.9) == -MicMix.limited(0.9))
    }

    @Test func aFinishedMicrophoneKeepsItsLevel() throws {
        let one = try #require(AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 8))
        one.frameLength = 8
        for i in 0..<8 { try #require(one.floatChannelData)[0][i] = 0.9 }
        let same = try withExtendedLifetime(one) {
            try #require(MicMix.mono(one.audioBufferList, format: mono, capsuleGain: MicMix.capsuleGain))
        }
        #expect(abs(try #require(same.floatChannelData)[0][3] - 0.9) < 0.0001)
    }

    @Test func nothingComesOfNothing() throws {
        let empty = try buffer(interleaved: false)
        empty.frameLength = 0
        withExtendedLifetime(empty) { #expect(MicMix.mono(empty.audioBufferList, format: mono) == nil) }
    }
}
