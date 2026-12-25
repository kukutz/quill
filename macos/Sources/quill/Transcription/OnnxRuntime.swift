import Foundation

/// The few ONNX Runtime calls GigaAM and Silero need, without a package
/// dependency: Microsoft's Swift package is gone from GitHub, and the C API
/// is a table of function pointers whose order is frozen (new versions only
/// append). `Slot` lists the positions used, from onnxruntime_c_api.h 1.32.0.
final class OnnxRuntime {
    enum Failure: Error, CustomStringConvertible {
        case library(String)
        case call(String)

        var description: String {
            switch self {
            case .library(let message): return "ONNX Runtime not usable: \(message)"
            case .call(let message): return "ONNX Runtime: \(message)"
            }
        }
    }

    fileprivate enum Slot: Int {
        case errorMessage = 2, createEnv = 3, createSession = 7, run = 9, createOptions = 10
        case disableArena = 19, intraThreads = 24, interThreads = 25
        case createTensor = 49, tensorData = 51, elementType = 60, dimensionCount = 61
        case dimensions = 62, tensorInfo = 65, cpuMemoryInfo = 69
        case releaseEnv = 92, releaseStatus = 93, releaseMemoryInfo = 94, releaseSession = 95
        case releaseValue = 96, releaseTensorInfo = 99, releaseOptions = 100, addConfig = 130
    }

    /// Every slot above exists since API version 6; asking for a later one
    /// keeps very old libraries out.
    private static let apiVersion: UInt32 = 16

    private let table: UnsafePointer<UnsafeRawPointer?>
    fileprivate let env: OpaquePointer
    fileprivate let memory: OpaquePointer

    init(library: URL) throws {
        guard let handle = dlopen(library.path, RTLD_NOW | RTLD_LOCAL) else {
            throw Failure.library(dlerror().map { String(cString: $0) } ?? library.path)
        }
        // The library stays loaded for the process lifetime: its worker
        // threads must never return into unmapped code.
        typealias GetBase = @convention(c) () -> UnsafePointer<UnsafeRawPointer?>?
        typealias GetApi = @convention(c) (UInt32) -> UnsafePointer<UnsafeRawPointer?>?
        guard let symbol = dlsym(handle, "OrtGetApiBase"),
            let base = unsafeBitCast(symbol, to: GetBase.self)(),
            let getApi = base[0],
            let table = unsafeBitCast(getApi, to: GetApi.self)(Self.apiVersion)
        else { throw Failure.library("no C API v\(Self.apiVersion) in \(library.lastPathComponent)") }
        self.table = table

        typealias CreateEnv = @convention(c) (Int32, UnsafePointer<CChar>, UnsafeMutablePointer<OpaquePointer?>) -> OpaquePointer?
        typealias CreateMemory = @convention(c) (Int32, Int32, UnsafeMutablePointer<OpaquePointer?>) -> OpaquePointer?
        var env: OpaquePointer?
        try Self.check(table, Self.function(table, .createEnv, CreateEnv.self)(3, "quill", &env))
        var memory: OpaquePointer?
        try Self.check(table, Self.function(table, .cpuMemoryInfo, CreateMemory.self)(0, 0, &memory))
        self.env = env!
        self.memory = memory!
    }

    deinit {
        release(.releaseMemoryInfo, memory)
        release(.releaseEnv, env)
    }

    fileprivate func function<T>(_ slot: Slot, _ type: T.Type) -> T { Self.function(table, slot, type) }
    fileprivate func check(_ status: OpaquePointer?) throws { try Self.check(table, status) }

    fileprivate func release(_ slot: Slot, _ object: OpaquePointer?) {
        guard let object else { return }
        function(slot, (@convention(c) (OpaquePointer) -> Void).self)(object)
    }

    private static func function<T>(_ table: UnsafePointer<UnsafeRawPointer?>, _ slot: Slot, _ type: T.Type) -> T {
        unsafeBitCast(table[slot.rawValue]!, to: type)
    }

    private static func check(_ table: UnsafePointer<UnsafeRawPointer?>, _ status: OpaquePointer?) throws {
        guard let status else { return }
        typealias Message = @convention(c) (OpaquePointer) -> UnsafePointer<CChar>
        let text = String(cString: function(table, .errorMessage, Message.self)(status))
        function(table, .releaseStatus, (@convention(c) (OpaquePointer) -> Void).self)(status)
        throw Failure.call(text)
    }
}

/// A tensor going into a model, or one that came out of it.
struct OnnxTensor {
    enum Values {
        case floats([Float])
        case ints([Int64])
    }

    let values: Values
    let shape: [Int]

    static func floats(_ values: [Float], _ shape: [Int]) -> Self { .init(values: .floats(values), shape: shape) }
    static func ints(_ values: [Int64], _ shape: [Int]) -> Self { .init(values: .ints(values), shape: shape) }

    var floats: [Float] { if case .floats(let v) = values { v } else { [] } }
    var ints: [Int64] { if case .ints(let v) = values { v } else { [] } }
}

final class OnnxSession {
    private let runtime: OnnxRuntime
    private let session: OpaquePointer

    init(_ runtime: OnnxRuntime, model: URL, threads: Int32) throws {
        typealias Out = UnsafeMutablePointer<OpaquePointer?>
        typealias CreateOptions = @convention(c) (Out) -> OpaquePointer?
        typealias SetThreads = @convention(c) (OpaquePointer, Int32) -> OpaquePointer?
        typealias Simple = @convention(c) (OpaquePointer) -> OpaquePointer?
        typealias AddConfig = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafePointer<CChar>) -> OpaquePointer?
        typealias Create = @convention(c) (OpaquePointer, UnsafePointer<CChar>, OpaquePointer, Out) -> OpaquePointer?

        var options: OpaquePointer?
        try runtime.check(runtime.function(.createOptions, CreateOptions.self)(&options))
        defer { runtime.release(.releaseOptions, options) }
        try runtime.check(runtime.function(.intraThreads, SetThreads.self)(options!, threads))
        try runtime.check(runtime.function(.interThreads, SetThreads.self)(options!, 1))
        // Idle workers must sleep, not spin: a call is running on this Mac.
        try runtime.check(
            runtime.function(.addConfig, AddConfig.self)(options!, "session.intra_op.allow_spinning", "0"))
        // Windows differ in length; the arena would keep the largest of each.
        try runtime.check(runtime.function(.disableArena, Simple.self)(options!))
        var session: OpaquePointer?
        try runtime.check(
            runtime.function(.createSession, Create.self)(runtime.env, model.path, options!, &session))
        self.runtime = runtime
        self.session = session!
    }

    deinit { runtime.release(.releaseSession, session) }

    func run(_ inputs: [(name: String, tensor: OnnxTensor)], outputs names: [String]) throws -> [OnnxTensor] {
        typealias CreateTensor = @convention(c) (
            OpaquePointer, UnsafeMutableRawPointer, Int, UnsafePointer<Int64>, Int, Int32,
            UnsafeMutablePointer<OpaquePointer?>
        ) -> OpaquePointer?
        typealias Run = @convention(c) (
            OpaquePointer, OpaquePointer?, UnsafePointer<UnsafePointer<CChar>?>, UnsafePointer<OpaquePointer?>, Int,
            UnsafePointer<UnsafePointer<CChar>?>, Int, UnsafeMutablePointer<OpaquePointer?>
        ) -> OpaquePointer?

        var buffers: [UnsafeMutableRawPointer] = []
        var tensors: [OpaquePointer?] = []
        var results = [OpaquePointer?](repeating: nil, count: names.count)
        let inputNames = inputs.map { UnsafePointer(strdup($0.name)) }
        let outputNames = names.map { UnsafePointer(strdup($0)) }
        defer {
            for value in tensors + results { runtime.release(.releaseValue, value) }
            for buffer in buffers { buffer.deallocate() }
            for name in inputNames + outputNames { free(UnsafeMutablePointer(mutating: name)) }
        }

        for (_, tensor) in inputs {
            // Tensors borrow their memory, so it has to outlive the run.
            let (buffer, bytes, type): (UnsafeMutableRawPointer, Int, Int32)
            switch tensor.values {
            case .floats(let v): (buffer, bytes, type) = (Self.copy(v), v.count * 4, 1)
            case .ints(let v): (buffer, bytes, type) = (Self.copy(v), v.count * 8, 7)
            }
            buffers.append(buffer)
            var value: OpaquePointer?
            try runtime.check(
                runtime.function(.createTensor, CreateTensor.self)(
                    runtime.memory, buffer, bytes, tensor.shape.map(Int64.init), tensor.shape.count, type, &value))
            tensors.append(value)
        }
        try runtime.check(
            runtime.function(.run, Run.self)(
                session, nil, inputNames, tensors, tensors.count, outputNames, names.count, &results))
        return try results.map { try read($0!) }
    }

    private static func copy<T>(_ values: [T]) -> UnsafeMutableRawPointer {
        let raw = UnsafeMutableRawPointer.allocate(byteCount: max(1, values.count * MemoryLayout<T>.stride), alignment: 16)
        values.withUnsafeBytes { if let base = $0.baseAddress { raw.copyMemory(from: base, byteCount: $0.count) } }
        return raw
    }

    private func read(_ value: OpaquePointer) throws -> OnnxTensor {
        typealias GetInfo = @convention(c) (OpaquePointer, UnsafeMutablePointer<OpaquePointer?>) -> OpaquePointer?
        typealias GetType = @convention(c) (OpaquePointer, UnsafeMutablePointer<Int32>) -> OpaquePointer?
        typealias GetCount = @convention(c) (OpaquePointer, UnsafeMutablePointer<Int>) -> OpaquePointer?
        typealias GetDimensions = @convention(c) (OpaquePointer, UnsafeMutablePointer<Int64>, Int) -> OpaquePointer?
        typealias GetData = @convention(c) (OpaquePointer, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> OpaquePointer?

        var info: OpaquePointer?
        try runtime.check(runtime.function(.tensorInfo, GetInfo.self)(value, &info))
        defer { runtime.release(.releaseTensorInfo, info) }
        var type: Int32 = 0
        try runtime.check(runtime.function(.elementType, GetType.self)(info!, &type))
        var rank = 0
        try runtime.check(runtime.function(.dimensionCount, GetCount.self)(info!, &rank))
        var dimensions = [Int64](repeating: 0, count: rank)
        try runtime.check(runtime.function(.dimensions, GetDimensions.self)(info!, &dimensions, rank))
        var data: UnsafeMutableRawPointer?
        try runtime.check(runtime.function(.tensorData, GetData.self)(value, &data))

        let shape = dimensions.map(Int.init)
        let count = shape.reduce(1, *)
        func elements<T>(_ type: T.Type) -> [T] {
            guard count > 0, let data else { return [] }
            return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: type), count: count))
        }
        switch type {
        case 1: return .floats(elements(Float.self), shape)
        case 6: return .ints(elements(Int32.self).map(Int64.init), shape)
        case 7: return .ints(elements(Int64.self), shape)
        default: throw OnnxRuntime.Failure.call("unexpected output type \(type)")
        }
    }
}
