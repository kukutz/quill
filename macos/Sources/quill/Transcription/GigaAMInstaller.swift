import CryptoKit
import Foundation

/// Fetches GigaAM's files from where their authors publish them, pinned to one
/// version each and checked against a known SHA-256 before use. Runs only when
/// the user asks (Settings or `quill setup-gigaam`).
struct GigaAMInstaller: Sendable {
    struct Item: Sendable {
        /// Name in the model folder.
        let name: String
        let source: URL
        let bytes: Int64
        let sha256: String
        /// The source is a .tgz that holds `name`.
        var archived = false
    }

    enum Failure: Error, CustomStringConvertible {
        case needsAppleSilicon
        case http(String, Int)
        case checksum(String)
        case noSpace(neededMB: Int)
        case archive(String)

        var description: String {
            switch self {
            case .needsAppleSilicon:
                tr("GigaAM setup supports Apple Silicon only", "GigaAM ставится только на Mac с Apple Silicon")
            case .http(let name, let code):
                tr("\(name): the server answered \(code)", "\(name): сервер ответил \(code)")
            case .checksum(let name):
                tr("\(name): wrong checksum, file discarded", "\(name): не сошлась контрольная сумма, файл удалён")
            case .noSpace(let mb):
                tr("not enough disk space: \(mb) MB needed", "мало места на диске: нужно \(mb) МБ")
            case .archive(let name):
                tr("couldn't unpack \(name)", "не удалось распаковать \(name)")
            }
        }
    }

    private static let model =
        "https://huggingface.co/istupakov/gigaam-v4-onnx/resolve/8dc5855a691fb7f77081a46bf74c33980647c137/"

    static let items = [
        Item(
            name: "v4_rnnt_encoder.onnx", source: URL(string: model + "v4_rnnt_encoder.onnx")!, bytes: 943_176_567,
            sha256: "401ab97114efab14de7e88a94a86e13e70867a38b065d1a1dd059e62bf94f26e"),
        Item(
            name: "v4_rnnt_e2e_decoder.onnx", source: URL(string: model + "v4_rnnt_e2e_decoder.onnx")!,
            bytes: 4_620_615, sha256: "0dff58fd3ae31fb45eee39c31c4b1ceccba22af23ae86cd6363bf87596e6f0e3"),
        Item(
            name: "v4_rnnt_e2e_joint.onnx", source: URL(string: model + "v4_rnnt_e2e_joint.onnx")!, bytes: 2_724_327,
            sha256: "290ab323122f1c2381168000dc89d8fd172734f1480cf6ad8887353b865bfe4c"),
        Item(
            name: "v4_rnnt_e2e_vocab.txt", source: URL(string: model + "v4_rnnt_e2e_vocab.txt")!, bytes: 9_982,
            sha256: "4af4f59269ff664ea6a55838b12fa0cb5e07bd5e019202b4d38b3fbc9275e923"),
        Item(
            name: "silero_vad_v6.onnx",
            source: URL(
                string:
                    "https://raw.githubusercontent.com/SYSTRAN/faster-whisper/v1.2.1/faster_whisper/assets/silero_vad_v6.onnx"
            )!, bytes: 1_245_151, sha256: "4cbf549b8326f60f80f2536d9eefeb450a9abe83365a098031c89719f1be17d2"),
        Item(
            name: "libonnxruntime.1.32.0.dylib",
            source: URL(
                string:
                    "https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/onnxruntime-osx-arm64-1.32.0.tgz"
            )!, bytes: 38_721_388, sha256: "8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043",
            archived: true),
    ]

    var directory = GigaAM.directory
    var items = GigaAMInstaller.items

    var missing: [Item] {
        items.filter { !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.name).path) }
    }

    /// Bytes still to download.
    var remaining: Int64 { missing.reduce(0) { $0 + $1.bytes } }

    /// Download what is missing. `progress` gets the fraction done, 0...1.
    /// Files already in place are left alone; a failed or cancelled run keeps
    /// the files that were finished.
    func install(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        #if !arch(arm64)
            throw Failure.needsAppleSilicon
        #else
            let missing = self.missing
            let total = max(1, remaining)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Room for the largest file twice: the download and its final copy.
            let needed = Int(total / 1_048_576) + 200
            if let free = AutoStop.freeMB(at: directory), free < Double(needed) { throw Failure.noSpace(neededMB: needed) }
            var done: Int64 = 0
            for item in missing {
                let before = done
                try await fetch(item) { received in progress(Double(before + received) / Double(total)) }
                done += item.bytes
                progress(Double(done) / Double(total))
            }
        #endif
    }

    private func fetch(_ item: Item, received: @escaping @Sendable (Int64) -> Void) async throws {
        let scratch = directory.appendingPathComponent(".download-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let file = scratch.appendingPathComponent("file")
        try await Download(to: file, received: received).run(item.source, name: item.name)
        guard try Self.sha256(of: file) == item.sha256 else { throw Failure.checksum(item.name) }

        let ready = item.archived ? try Self.unpack(item.name, from: file, in: scratch) : file
        let target = directory.appendingPathComponent(item.name)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: ready, to: target)
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func unpack(_ name: String, from archive: URL, in scratch: URL) throws -> URL {
        let folder = scratch.appendingPathComponent("unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xzf", archive.path, "-C", folder.path]
        tar.standardError = FileHandle.nullDevice
        try tar.run()
        tar.waitUntilExit()
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = files?.nextObject() as? URL {
            // The release also has links to the library under shorter names.
            if url.lastPathComponent == name,
                (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            {
                return url
            }
        }
        throw Failure.archive(name)
    }
}

/// One download to a file with progress; cancelling the task cancels it.
private final class Download: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let target: URL
    private let received: @Sendable (Int64) -> Void
    private var name = ""
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    init(to target: URL, received: @escaping @Sendable (Int64) -> Void) {
        self.target = target
        self.received = received
    }

    func run(_ source: URL, name: String) async throws {
        self.name = name
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: source)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        received(totalBytesWritten)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {
        // The file is gone when this returns, so move it here.
        do {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                throw GigaAMInstaller.Failure.http(name, http.statusCode)
            }
            try FileManager.default.moveItem(at: location, to: target)
        } catch {
            failure = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result = failure ?? error
        if let result { continuation?.resume(throwing: result) } else { continuation?.resume() }
        continuation = nil
    }
}
