import AVFoundation
import Foundation

/// Hands copies of captured buffers to the live transcript while a session
/// records. Recorders publish after every successful file write; with no
/// subscriber the call is one lock and a nil check, so capture is unaffected
/// when the live transcript is off.
final class LiveAudioBus: @unchecked Sendable {
    static let shared = LiveAudioBus()

    typealias Sink = @Sendable (TrackKind, AVAudioPCMBuffer) -> Void

    private let lock = NSLock()
    private var sink: Sink?

    func subscribe(_ sink: Sink?) {
        lock.lock()
        defer { lock.unlock() }
        self.sink = sink
    }

    /// Called from capture callbacks. The buffer is copied because capture
    /// reuses its memory once the callback returns.
    func publish(_ kind: TrackKind, _ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let sink = sink
        lock.unlock()
        guard let sink, buffer.frameLength > 0, let copy = Self.copy(buffer) else { return }
        sink(kind, copy)
    }

    static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength)
        else { return nil }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, target) {
            guard let src = from.mData, let dst = to.mData else { continue }
            memcpy(dst, src, Int(min(from.mDataByteSize, to.mDataByteSize)))
        }
        return copy
    }
}
