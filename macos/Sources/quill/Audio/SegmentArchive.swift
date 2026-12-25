import AudioToolbox
import Foundation

/// Audio is recorded as a plain AAC stream (`mic.aac`): every packet carries its
/// own header, so whatever reached the disk plays even if quill is killed or
/// the Mac loses power. A CAF doesn't: without the packet table written on
/// closing, an AAC one can't be decoded at all. After the recording the same
/// packets are moved, without re-encoding, into the CAF the session keeps;
/// an hour takes a fraction of a second.
enum SegmentArchive {
    static let recordingExtension = "aac"
    /// Silence Apple's AAC encoder puts first. The stream has no place to say
    /// so; the CAF does, and then plays aligned to the sample.
    static let encoderPriming: Int32 = 2112

    enum Failure: Error, CustomStringConvertible {
        case audioFile(String, OSStatus)

        var description: String {
            switch self {
            case .audioFile(let step, let status): return "\(step) failed (OSStatus \(status))"
            }
        }
    }

    /// Where a segment to be kept as "mic.caf" is recorded.
    static func recordingName(for name: String) -> String {
        (name as NSString).deletingPathExtension + "." + recordingExtension
    }

    static func finalName(for name: String) -> String {
        (name as NSString).deletingPathExtension + ".caf"
    }

    /// Turn the stream recorded for `name` into the final file and return the
    /// name of the file that holds the audio now: the stream itself if the
    /// repacking failed, since it is readable too.
    static func finish(_ name: String, in dir: URL) -> String {
        let stream = dir.appendingPathComponent(recordingName(for: name))
        guard FileManager.default.fileExists(atPath: stream.path) else { return name }
        do {
            let partial = dir.appendingPathComponent(name + ".partial")
            defer { try? FileManager.default.removeItem(at: partial) }
            guard try repack(stream, into: partial) > 0 else { return stream.lastPathComponent }
            let final = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: final.path) {
                try FileManager.default.removeItem(at: final)
            }
            try FileManager.default.moveItem(at: partial, to: final)
            try FileManager.default.removeItem(at: stream)
            return name
        } catch {
            FileHandle.standardError.write(
                Data("\(stream.lastPathComponent) stays as it is: \(error)\n".utf8))
            return stream.lastPathComponent
        }
    }

    /// Frames a segment plays; 0 if nothing in it can be read.
    static func frames(of file: URL) -> (count: Int64, sampleRate: Double, channels: Int) {
        do {
            let audio = try open(file, type: file.pathExtension == recordingExtension ? kAudioFileAAC_ADTSType : 0)
            defer { AudioFileClose(audio) }
            let format = try property(kAudioFilePropertyDataFormat, of: audio, AudioStreamBasicDescription())
            let packets = try property(kAudioFilePropertyAudioDataPacketCount, of: audio, UInt64(0))
            var frames = max(0, Int64(packets) * Int64(format.mFramesPerPacket) - Int64(encoderPriming))
            // Only the CAF says exactly.
            if let table = try? property(kAudioFilePropertyPacketTableInfo, of: audio, AudioFilePacketTableInfo()) {
                frames = table.mNumberValidFrames
            }
            return (frames, format.mSampleRate, Int(format.mChannelsPerFrame))
        } catch {
            return (0, 0, 0)
        }
    }

    /// Copies the packets and returns how many there were. A last packet cut
    /// short by a crash ends the copy.
    private static func repack(_ stream: URL, into target: URL) throws -> Int64 {
        let source = try open(stream, type: kAudioFileAAC_ADTSType)
        defer { AudioFileClose(source) }
        var format = try property(kAudioFilePropertyDataFormat, of: source, AudioStreamBasicDescription())
        var created: AudioFileID?
        try check(AudioFileCreateWithURL(target as CFURL, kAudioFileCAFType, &format, .eraseFile, &created), "creating the file")
        guard let caf = created else { throw Failure.audioFile("creating the file", -1) }
        var open = true
        defer { if open { AudioFileClose(caf) } }

        var cookieSize: UInt32 = 0
        try check(AudioFileGetPropertyInfo(source, kAudioFilePropertyMagicCookieData, &cookieSize, nil), "reading the format")
        var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
        try check(AudioFileGetProperty(source, kAudioFilePropertyMagicCookieData, &cookieSize, &cookie), "reading the format")
        try check(AudioFileSetProperty(caf, kAudioFilePropertyMagicCookieData, cookieSize, &cookie), "writing the format")

        let capacity = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        var packets = [AudioStreamPacketDescription](repeating: .init(), count: 1024)
        var position: Int64 = 0
        while true {
            var bytes = UInt32(capacity)
            var count = UInt32(packets.count)
            let status = AudioFileReadPacketData(source, false, &bytes, &packets, position, &count, buffer)
            guard count > 0 else { break }
            var written = count
            try check(AudioFileWritePackets(caf, false, bytes, &packets, position, &written, buffer), "writing")
            guard written == count else { throw Failure.audioFile("writing", -1) }
            position += Int64(count)
            if status != noErr { break }
        }
        guard position > 0 else { return 0 }
        let frames = position * Int64(format.mFramesPerPacket)
        let priming = Int32(min(Int64(encoderPriming), frames))
        var table = AudioFilePacketTableInfo(
            mNumberValidFrames: frames - Int64(priming), mPrimingFrames: priming, mRemainderFrames: 0)
        try check(
            AudioFileSetProperty(
                caf, kAudioFilePropertyPacketTableInfo, UInt32(MemoryLayout<AudioFilePacketTableInfo>.size), &table),
            "writing the packet table")
        open = false
        try check(AudioFileClose(caf), "closing the file")
        return position
    }

    private static func open(_ url: URL, type: AudioFileTypeID) throws -> AudioFileID {
        var file: AudioFileID?
        try check(AudioFileOpenURL(url as CFURL, .readPermission, type, &file), "opening \(url.lastPathComponent)")
        guard let file else { throw Failure.audioFile("opening \(url.lastPathComponent)", -1) }
        return file
    }

    private static func property<T>(_ id: AudioFilePropertyID, of file: AudioFileID, _ initial: T) throws -> T {
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioFileGetProperty(file, id, &size, &value), "reading the file")
        return value
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw Failure.audioFile(step, status) }
    }
}
