import Accelerate
import Foundation

/// GigaAM v4 E2E RNN-T (Sber, MIT licence): Russian speech to punctuated,
/// cased text. A port of onnx-asr's reference inference, checked word for
/// word against it. Not thread-safe; `GigaAM` serializes access.
final class GigaAMModel {
    static let sampleRate = 16_000
    /// One encoder frame: 10 ms features, 4x subsampling.
    static let frameSeconds = 0.04
    private static let blank = 1024
    private static let maxTokensPerFrame = 10
    private static let encoderSize = 768
    private static let stateSize = 320

    private let encoder: OnnxSession
    private let decoder: OnnxSession
    private let joint: OnnxSession
    private let vocabulary: [String]
    private let mel = LogMel()

    init(_ runtime: OnnxRuntime, directory: URL) throws {
        encoder = try OnnxSession(runtime, model: directory.appendingPathComponent("v4_rnnt_encoder.onnx"), threads: 4)
        decoder = try OnnxSession(runtime, model: directory.appendingPathComponent("v4_rnnt_e2e_decoder.onnx"), threads: 1)
        joint = try OnnxSession(runtime, model: directory.appendingPathComponent("v4_rnnt_e2e_joint.onnx"), threads: 1)
        vocabulary = try Self.vocabulary(
            String(contentsOf: directory.appendingPathComponent("v4_rnnt_e2e_vocab.txt"), encoding: .utf8))
    }

    /// Words of one window, timed from its first sample. The model was
    /// measured on windows of up to 18 s.
    func recognize(_ samples: ArraySlice<Float>) throws -> [TranscriptWord] {
        let (features, frames) = mel.features(samples)
        guard frames > 0 else { return [] }
        let encoded = try encoder.run(
            [("audio_signal", .floats(features, [1, LogMel.bands, frames])), ("length", .ints([Int64(frames)], [1]))],
            outputs: ["encoded", "encoded_len"])
        let steps = encoded[0].shape[2]
        let length = min(steps, Int(encoded[1].ints[0]))
        let signal = encoded[0].floats

        var tokens: [(id: Int, frame: Int)] = []
        var h = [Float](repeating: 0, count: Self.stateSize)
        var c = h
        var prediction: (output: [Float], h: [Float], c: [Float])?
        var frame = 0
        var emitted = 0
        var column = [Float](repeating: 0, count: Self.encoderSize)
        while frame < length {
            for row in 0..<Self.encoderSize { column[row] = signal[row * steps + frame] }
            if prediction == nil {
                let last = Int64(tokens.last?.id ?? Self.blank)
                let state = [1, 1, Self.stateSize]
                let out = try decoder.run(
                    [("x", .ints([last], [1, 1])), ("h.1", .floats(h, state)), ("c.1", .floats(c, state))],
                    outputs: ["dec", "h", "c"])
                prediction = (out[0].floats, out[1].floats, out[2].floats)
            }
            let logits = try joint.run(
                [
                    ("enc", .floats(column, [1, Self.encoderSize, 1])),
                    ("dec", .floats(prediction!.output, [1, Self.stateSize, 1])),
                ], outputs: ["joint"])[0].floats
            let best = Int(vDSP.indexOfMaximum(logits).0)
            if best != Self.blank {
                tokens.append((best, frame))
                (h, c) = (prediction!.h, prediction!.c)
                prediction = nil
                emitted += 1
            }
            if best == Self.blank || emitted == Self.maxTokensPerFrame {
                frame += 1
                emitted = 0
            }
        }
        return Self.words(tokens.map { (vocabulary[$0.id], $0.frame) })
    }

    /// Join sentencepiece tokens into words: "▁" opens a new one, punctuation
    /// sticks to the word before it.
    static func words(_ tokens: [(text: String, frame: Int)]) -> [TranscriptWord] {
        var words: [(start: Int, end: Int, text: String)] = []
        for (text, frame) in tokens {
            let opens = text.hasPrefix("\u{2581}")
            let piece = text.replacingOccurrences(of: "\u{2581}", with: "")
            if opens || words.isEmpty {
                words.append((frame, frame, piece))
            } else {
                words[words.count - 1].text += piece
                words[words.count - 1].end = frame
            }
        }
        return words.filter { !$0.text.isEmpty }.map {
            TranscriptWord(
                start: Double($0.start) * frameSeconds, end: Double($0.end + 1) * frameSeconds, text: $0.text)
        }
    }

    /// Lines of "token id"; ids are dense and end with the blank.
    static func vocabulary(_ file: String) throws -> [String] {
        let rows = file.split(separator: "\n").compactMap { line -> (Int, String)? in
            guard let space = line.lastIndex(of: " "), let id = Int(line[line.index(after: space)...]) else { return nil }
            return (id, String(line[..<space]))
        }
        guard rows.count == blank + 1, rows.enumerated().allSatisfy({ $0.offset == $0.element.0 }) else {
            throw OnnxRuntime.Failure.call("unexpected GigaAM vocabulary (\(rows.count) tokens)")
        }
        return rows.map(\.1)
    }
}

/// GigaAM v4 features: 64 log-mel bands (HTK scale), 20 ms periodic Hann
/// window, 10 ms step, no padding.
final class LogMel {
    static let bands = 64
    private static let size = 320
    private static let hop = 160
    private static let bins = 161

    private let window: [Float]
    private let filters: [Float]  // bins × bands
    private let dft: vDSP.DiscreteFourierTransform<Float>

    init() {
        // 320 = 5 × 2⁶ is a length vDSP supports, so this cannot fail.
        dft = try! vDSP.DiscreteFourierTransform(
            count: Self.size, direction: .forward, transformType: .complexComplex, ofType: Float.self)
        window = (0..<Self.size).map { Float(0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(Self.size))) }
        let top = 2595 * log10(1 + 8000.0 / 700)
        let edges = (0..<Self.bands + 2).map { 700 * (pow(10, top * Double($0) / Double(Self.bands + 1) / 2595) - 1) }
        var filters = [Float](repeating: 0, count: Self.bins * Self.bands)
        for bin in 0..<Self.bins {
            let hertz = 50 * Double(bin)
            for band in 0..<Self.bands {
                let rise = (hertz - edges[band]) / (edges[band + 1] - edges[band])
                let fall = (edges[band + 2] - hertz) / (edges[band + 2] - edges[band + 1])
                filters[bin * Self.bands + band] = Float(max(0, min(rise, fall)))
            }
        }
        self.filters = filters
    }

    /// Features as bands × frames, the encoder's layout.
    func features(_ samples: ArraySlice<Float>) -> (values: [Float], frames: Int) {
        guard samples.count >= Self.size else { return ([], 0) }
        let frames = (samples.count - Self.size) / Self.hop + 1
        var power = [Float](repeating: 0, count: frames * Self.bins)
        let zeros = [Float](repeating: 0, count: Self.size)
        for frame in 0..<frames {
            let from = samples.startIndex + frame * Self.hop
            let input = vDSP.multiply(samples[from..<from + Self.size], window)
            let (real, imaginary) = dft.transform(real: input, imaginary: zeros)
            for bin in 0..<Self.bins {
                power[frame * Self.bins + bin] = real[bin] * real[bin] + imaginary[bin] * imaginary[bin]
            }
        }
        var energies = [Float](repeating: 0, count: frames * Self.bands)
        vDSP_mmul(power, 1, filters, 1, &energies, 1, vDSP_Length(frames), vDSP_Length(Self.bands), vDSP_Length(Self.bins))
        var out = [Float](repeating: 0, count: frames * Self.bands)
        vDSP_mtrans(vForce.log(vDSP.clip(energies, to: 1e-9...1e9)), 1, &out, 1, vDSP_Length(Self.bands), vDSP_Length(frames))
        return (out, frames)
    }
}
