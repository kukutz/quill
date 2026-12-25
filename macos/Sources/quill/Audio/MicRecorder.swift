import AVFoundation
import CoreAudio
import Foundation

/// Records the default input device to a file via AVAudioEngine, encoding AAC
/// mono. Buffers stream straight to disk — nothing is held in memory, so
/// session length is unbounded.
///
/// With optional voice processing on, Apple's echo canceller subtracts
/// speaker playback from the mic so the system track doesn't bleed into the
/// mic track. VoiceProcessingIO is a duplex unit, not an input effect: it
/// needs a rendered output path and one explicit mono client format on both
/// sides, or it silently delivers zeroed buffers (rca-001). A first-second
/// liveness check catches routes where even the correct graph stays silent
/// and reports it so the session can rotate to a raw-capture segment.
///
/// While another app has the built-in microphone in voice processing (Safari in
/// a call), macOS shows the microphone's separate capsules as three channels,
/// and an engine on it gets no buffers at all. Such a device is read directly,
/// without the engine; so is any device once an engine on it stayed silent.
///
/// One start/stop pair is one segment. The recorder observes route and engine
/// configuration changes while a segment runs and reports them as health
/// events (rca-006); the session owns the recovery decision. All graph
/// construction and teardown is serialized on a private control queue so the
/// main actor never blocks on Core Audio.
final class MicRecorder: TrackRecorder, @unchecked Sendable {
    enum RecorderError: Error, CustomStringConvertible {
        case alreadyRecording
        case engineStartFailed(Error)
        case fileCreationFailed(Error)
        case formatUnsupported(AVAudioFormat)
        case deviceUnavailable(OSStatus)

        var description: String {
            switch self {
            case .alreadyRecording: return "mic segment already active"
            case .engineStartFailed(let e): return "mic engine start failed: \(e)"
            case .fileCreationFailed(let e): return "mic file creation failed: \(e)"
            case .formatUnsupported(let f): return "can't downmix mic format \(f)"
            case .deviceUnavailable(let s): return "mic device can't be read (OSStatus \(s))"
            }
        }
    }

    let kind = TrackKind.mic

    private let control = DispatchQueue(label: "com.digimata.quill.mic-control")
    private let ioQueue = DispatchQueue(label: "com.digimata.quill.mic-io", qos: .userInitiated)
    private var engine: AVAudioEngine?
    /// The device read without an engine.
    private var direct: (device: AudioDeviceID, proc: AudioDeviceIOProcID, rateListener: AudioObjectPropertyListenerBlock)?
    /// Read the next segment directly: the last engine gave nothing. The other
    /// way round after a direct segment that gave nothing.
    private var preferDirect = false
    private var segment: SegmentFile?
    private var configObserver: NSObjectProtocol?
    private var routeListener: AudioObjectPropertyListenerBlock?
    /// Set once voice processing has proven silent on this session's route;
    /// every later segment captures raw.
    private let preferRaw = AtomicFlag()
    private var lastStats: SegmentStats?
    private let active = ActiveSegment()

    /// Start a new segment. Throws if one is already active.
    func start(url: URL, clock: SessionClock, onEvent: @escaping @Sendable (RecorderEvent) -> Void) throws {
        try control.sync {
            guard engine == nil, direct == nil else { throw RecorderError.alreadyRecording }
            let voice = Config.micVoiceProcessing() && !preferRaw.value
            try attach(url: url, clock: clock, voiceProcessing: voice, onEvent: onEvent)
        }
    }

    /// Stop the active segment and return its stats. Bounded: if Core Audio
    /// teardown wedges, gives up after 5 s and reports stats from telemetry
    /// rather than hanging the caller.
    func stop() -> SegmentStats? {
        // Close the file first so a wedged Core Audio stop can't leave it
        // without its packet table (#78). Later callbacks are dropped.
        let closed = active.close()
        let done = DispatchSemaphore(value: 0)
        control.async {
            self.lastStats = self.teardownLocked()
            done.signal()
        }
        if done.wait(timeout: .now() + 5) == .timedOut {
            FileHandle.standardError.write(Data("mic teardown timed out\n".utf8))
            return closed
        }
        return lastStats ?? closed
    }

    func telemetry() -> TelemetrySnapshot {
        active.current?.telemetry.snapshot() ?? TelemetrySnapshot()
    }

    // MARK: -

    /// Build the engine graph, create the AAC file, start capture, and attach
    /// route observers. Runs on the control queue.
    private func attach(
        url: URL,
        clock: SessionClock,
        voiceProcessing: Bool,
        onEvent: @escaping @Sendable (RecorderEvent) -> Void
    ) throws {
        // Opening a Bluetooth headset mic would drop the headphones into the
        // hands-free profile, and a closed lid silences the built-in one.
        // Before the snapshot, so it isn't undone.
        PreferredInputGuard.fixDefaultNow()
        let selectedInput = DefaultInputDeviceSnapshot()
        defer { selectedInput.restoreIfChanged(context: "microphone startup") }

        if !voiceProcessing, let device = selectedInput.device,
            preferDirect || Self.channels(of: device) > 2
        {
            do {
                try attachDirectly(device, url: url, clock: clock, onEvent: onEvent)
                return
            } catch {
                FileHandle.standardError.write(Data("mic: \(error) — using the engine\n".utf8))
            }
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode

        var voice = voiceProcessing
        if voice {
            do {
                try input.setVoiceProcessingEnabled(true)
                // The live voice unit makes macOS treat the session like a
                // call and duck all other audio — meetings played through the
                // speakers would get quieter the moment recording starts.
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    .init(enableAdvancedDucking: false, duckingLevel: .min)
            } catch {
                FileHandle.standardError.write(
                    Data(
                        "warning: mic voice processing unavailable (\(error)) — recording raw mic\n".utf8
                    ))
                voice = false
            }
        }
        let inputFormat = input.outputFormat(forBus: 0)

        // One explicit mono client format. With voice processing this is the
        // Voice I/O boundary format on both sides of the duplex unit — never
        // accept the inherited multichannel route format (a 9-channel device
        // yielded digital silence). Raw capture downmixes to the same shape;
        // speech models want one channel anyway.
        guard
            let monoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: inputFormat.sampleRate,
                channels: 1,
                interleaved: false
            )
        else {
            throw RecorderError.formatUnsupported(inputFormat)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: monoFormat.sampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: monoFormat.commonFormat,
                interleaved: monoFormat.isInterleaved
            )
        } catch {
            throw RecorderError.fileCreationFailed(error)
        }
        let segment = SegmentFile(
            file: file,
            fileName: url.lastPathComponent,
            sampleRateHz: Int(monoFormat.sampleRate),
            channels: 1,
            clock: clock
        )

        if voice {
            // Complete the duplex graph: VoiceProcessingIO must render to an
            // output device or the input side never produces audio. The mixer
            // has no sources — nothing is monitored or played — its connection
            // exists solely to give the unit a formatted output path.
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: monoFormat)
            installVoiceTap(on: input, format: monoFormat, segment: segment, onEvent: onEvent)
        } else {
            try installRawTap(
                on: input, inputFormat: inputFormat, monoFormat: monoFormat,
                segment: segment, onEvent: onEvent
            )
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            _ = segment.finish()
            throw RecorderError.engineStartFailed(error)
        }

        self.engine = engine
        self.segment = segment
        active.set(segment)
        observeRoute(engine: engine, onEvent: onEvent)

        let report =
            "mic: segment=\(url.lastPathComponent) "
            + "voiceProcessing=\(input.isVoiceProcessingEnabled) "
            + "input=\(input.outputFormat(forBus: 0)) tap=\(monoFormat)\n"
        FileHandle.standardError.write(Data(report.utf8))
    }

    /// Read the device's own buffers and mix them down, no engine in between.
    private func attachDirectly(
        _ device: AudioDeviceID, url: URL, clock: SessionClock, onEvent: @escaping @Sendable (RecorderEvent) -> Void
    ) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat, mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var native = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &native)
        guard status == noErr, native.mSampleRate > 0, native.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            native.mBitsPerChannel == 32,
            let mono = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: native.mSampleRate, channels: 1, interleaved: false)
        else { throw RecorderError.deviceUnavailable(status) }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forWriting: url,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: mono.sampleRate, AVNumberOfChannelsKey: 1,
                ],
                commonFormat: mono.commonFormat, interleaved: mono.isInterleaved)
        } catch {
            throw RecorderError.fileCreationFailed(error)
        }
        let segment = SegmentFile(
            file: file, fileName: url.lastPathComponent, sampleRateHz: Int(mono.sampleRate), channels: 1, clock: clock)

        // The built-in capsules come without the gain macOS otherwise gives them.
        let gain = Self.isBuiltIn(device) ? MicMix.capsuleGain : 1
        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, ioQueue) { _, data, time, _, _ in
            guard let buffer = MicMix.mono(data, format: mono, capsuleGain: gain) else { return }
            let hostTime = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee.mHostTime : nil
            if let error = segment.write(buffer, hostTime: hostTime) {
                onEvent(.writeFailed(error))
            } else {
                LiveAudioBus.shared.publish(.mic, buffer)
            }
        }
        guard status == noErr, let proc else {
            _ = segment.finish()
            throw RecorderError.deviceUnavailable(status)
        }
        status = AudioDeviceStart(device, proc)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(device, proc)
            _ = segment.finish()
            throw RecorderError.deviceUnavailable(status)
        }

        // The file has one sample rate; the number of channels may change.
        let rateListener: AudioObjectPropertyListenerBlock = { _, _ in onEvent(.transportStopped) }
        var rate = Self.rateAddress
        AudioObjectAddPropertyListenerBlock(device, &rate, control, rateListener)
        direct = (device, proc, rateListener)
        self.segment = segment
        active.set(segment)
        observeDefaultInput(onEvent: onEvent)
        FileHandle.standardError.write(
            Data("mic: segment=\(url.lastPathComponent) read directly, \(native.mChannelsPerFrame) ch, \(Int(native.mSampleRate)) Hz\n".utf8))
    }

    private static let rateAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static func isBuiltIn(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr
            && transport == kAudioDeviceTransportTypeBuiltIn
    }

    private static func channels(of device: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat, mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &format) == noErr else { return 0 }
        return Int(format.mChannelsPerFrame)
    }

    /// Watch for the engine's graph being reconfigured by a route change and
    /// for the system default input moving. Both mark the track suspect; the
    /// watchdog decides whether callbacks actually stopped. An engine that is
    /// no longer running after a configuration change is reported immediately.
    private func observeRoute(engine: AVAudioEngine, onEvent: @escaping @Sendable (RecorderEvent) -> Void) {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            onEvent(.routeChanged)
            guard let self else { return }
            self.control.async {
                if let engine = self.engine, !engine.isRunning {
                    onEvent(.transportStopped)
                }
            }
        }
        observeDefaultInput(onEvent: onEvent)
    }

    private func observeDefaultInput(onEvent: @escaping @Sendable (RecorderEvent) -> Void) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            onEvent(.routeChanged)
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, control, listener
        )
        if status == noErr {
            routeListener = listener
        } else {
            FileHandle.standardError.write(
                Data(
                    "warning: default-input listener failed (OSStatus \(status))\n".utf8
                ))
        }
    }

    /// Idempotent, ordered teardown: stop engine, remove tap, detach
    /// observers, close file, release graph. Runs on the control queue.
    private func teardownLocked() -> SegmentStats? {
        guard engine != nil || direct != nil else { return nil }
        let selectedInput = DefaultInputDeviceSnapshot()
        defer { selectedInput.restoreIfChanged(context: "microphone shutdown") }

        let wasDirect = direct != nil
        if let direct {
            AudioDeviceStop(direct.device, direct.proc)
            var rate = Self.rateAddress
            AudioObjectRemovePropertyListenerBlock(direct.device, &rate, control, direct.rateListener)
            AudioDeviceDestroyIOProcID(direct.device, direct.proc)
        }
        direct = nil
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if let routeListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, control, routeListener
            )
            self.routeListener = nil
        }
        let stats: SegmentStats?
        if let segment {
            _ = segment.finish()
            stats = segment.stats()
        } else {
            stats = nil
        }
        if let stats, stats.framesWritten == 0 { preferDirect = !wasDirect }
        segment = nil
        active.set(nil)
        engine = nil
        return stats
    }

    /// Voice-processing path: the unit converts to the mono client format
    /// itself, so tapped buffers write straight to the file. Tracks signal
    /// peak over the first second — an unsupported route (device pair, macOS
    /// AUVPAggregate defects) delivers callbacks full of digital zeros, and
    /// the only recovery is a raw-capture segment, which the session rotates
    /// to on the reported event.
    private func installVoiceTap(
        on input: AVAudioInputNode,
        format: AVAudioFormat,
        segment: SegmentFile,
        onEvent: @escaping @Sendable (RecorderEvent) -> Void
    ) {
        let checkFrames = Int(format.sampleRate)
        let preferRaw = preferRaw
        // Liveness state is only touched from the serially invoked tap.
        final class Liveness: @unchecked Sendable {
            var frames = 0
            var peak: Float = 0
            var settled = false
        }
        let liveness = Liveness()
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, when in
            if !liveness.settled {
                let frames = Int(buffer.frameLength)
                if let data = buffer.floatChannelData?[0] {
                    for i in 0..<frames {
                        liveness.peak = max(liveness.peak, abs(data[i]))
                    }
                }
                liveness.frames += frames
                if liveness.frames >= checkFrames {
                    liveness.settled = true
                    if liveness.peak == 0 {
                        preferRaw.set()
                        onEvent(.voiceProcessingSilent)
                        return
                    }
                }
            }
            let hostTime = when.isHostTimeValid ? when.hostTime : nil
            if let error = segment.write(buffer, hostTime: hostTime) {
                onEvent(.writeFailed(error))
            } else {
                LiveAudioBus.shared.publish(.mic, buffer)
            }
        }
    }

    /// Raw path: tap at the device's native format and downmix to mono. Same
    /// sample rate on both sides, so the one-shot convert applies.
    private func installRawTap(
        on input: AVAudioInputNode,
        inputFormat: AVAudioFormat,
        monoFormat: AVAudioFormat,
        segment: SegmentFile,
        onEvent: @escaping @Sendable (RecorderEvent) -> Void
    ) throws {
        guard let converter = AVAudioConverter(from: inputFormat, to: monoFormat) else {
            throw RecorderError.formatUnsupported(inputFormat)
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, when in
            let mono: AVAudioPCMBuffer
            if inputFormat.channelCount > 2 {
                // The converter knows no way from bare channels to mono and
                // gives silence.
                guard let mixed = MicMix.mono(buffer.audioBufferList, format: monoFormat) else { return }
                mono = mixed
            } else {
                guard let converted = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameCapacity) else { return }
                do {
                    try converter.convert(to: converted, from: buffer)
                } catch {
                    onEvent(.writeFailed("mic downmix failed: \(error)"))
                    return
                }
                mono = converted
            }
            let hostTime = when.isHostTimeValid ? when.hostTime : nil
            if let error = segment.write(mono, hostTime: hostTime) {
                onEvent(.writeFailed(error))
            } else {
                LiveAudioBus.shared.publish(.mic, mono)
            }
        }
    }
}

/// Any number of Float32 channels, interleaved or not, averaged into one.
enum MicMix {
    /// Bare capsules are about 30 dB quieter than the finished microphone.
    static let capsuleGain: Float = 31.6

    /// `capsuleGain` applies only while there are more than two channels: the
    /// microphone goes back to one, with its own gain, as the other app ends.
    static func mono(
        _ list: UnsafePointer<AudioBufferList>, format: AVAudioFormat, capsuleGain: Float = 1
    ) -> AVAudioPCMBuffer? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let sources = buffers.compactMap { buffer -> (samples: UnsafePointer<Float>, channels: Int, frames: Int)? in
            guard let data = buffer.mData, buffer.mNumberChannels > 0 else { return nil }
            let channels = Int(buffer.mNumberChannels)
            return (
                UnsafePointer(data.assumingMemoryBound(to: Float.self)), channels,
                Int(buffer.mDataByteSize) / (channels * MemoryLayout<Float>.size)
            )
        }
        let total = sources.reduce(0) { $0 + $1.channels }
        guard let frames = sources.map(\.frames).min(), frames > 0,
            let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
            let out = mono.floatChannelData?[0]
        else { return nil }
        mono.frameLength = AVAudioFrameCount(frames)
        let gain = total > 2 ? capsuleGain : 1
        for i in 0..<frames {
            var sum: Float = 0
            for source in sources {
                for channel in 0..<source.channels { sum += source.samples[i * source.channels + channel] }
            }
            let sample = sum / Float(total)
            out[i] = gain == 1 ? sample : limited(sample * gain)
        }
        return mono
    }

    /// Untouched up to half of full scale, then bent so as never to reach it.
    static func limited(_ sample: Float) -> Float {
        let size = abs(sample)
        guard size > 0.5 else { return sample }
        return (sample < 0 ? -1 : 1) * (0.5 + 0.5 * tanh((size - 0.5) / 0.5))
    }
}
