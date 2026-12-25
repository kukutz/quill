import AVFoundation
import FluidAudio
import Foundation

enum CheckStatus {
    case ok
    case warn(String)
    case fail(String)
}

struct Check {
    let name: String
    let status: CheckStatus
    let remediation: String?
}

enum DoctorReport {
    static func run(recordingsRoot: URL) -> [Check] {
        var checks = [
            checkMicrophone(),
            checkSystemAudio(),
            checkRecordingsRoot(recordingsRoot),
            checkTranscription(),
        ]
        if Config.diarizationEnabled() {
            checks.append(checkDiarization())
        }
        return checks
    }

    static func checkMicrophone() -> Check {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return Check(name: "microphone", status: .ok, remediation: nil)
        case .notDetermined:
            return Check(
                name: "microphone",
                status: .warn("not yet requested — will prompt on first recording"),
                remediation: "start a recording once; macOS will prompt"
            )
        case .denied, .restricted:
            return Check(
                name: "microphone",
                status: .fail("denied"),
                remediation: "System Settings → Privacy & Security → Microphone → enable for quill (or your terminal)"
            )
        @unknown default:
            return Check(name: "microphone", status: .fail("unknown state"), remediation: nil)
        }
    }

    /// There is no public API to query the system-audio-capture TCC state
    /// without side effects, so all we can do is describe the flow.
    static func checkSystemAudio() -> Check {
        Check(
            name: "system audio",
            status: .warn("state unknowable until first use — will prompt on first recording"),
            remediation: "if recordings come out silent: System Settings → Privacy & Security → Screen & System Audio Recording"
        )
    }

    static func checkRecordingsRoot(_ root: URL) -> Check {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            return Check(
                name: "recordings folder",
                status: .fail("can't create \(root.path)"),
                remediation: "check permissions on the parent directory"
            )
        }
        guard FileManager.default.isWritableFile(atPath: root.path) else {
            return Check(
                name: "recordings folder",
                status: .fail("\(root.path) is not writable"),
                remediation: "check permissions on the directory"
            )
        }
        return Check(name: "recordings folder", status: .ok, remediation: nil)
    }

    /// Never discover a missing model after an important meeting: report
    /// whether the configured engine's models are already on disk. Checking
    /// the engine the config actually selects, so doctor
    /// doesn't report on a cache nobody will use.
    static func checkTranscription() -> Check {
        guard Config.transcriptionEnabled() else {
            return Check(
                name: "transcription",
                status: .warn("disabled in config"),
                remediation: nil
            )
        }
        let downloadsOnFirstUse =
            "downloads automatically on first transcription — record a short test session while online"

        if Config.transcriptionEngine() == "gigaam" {
            let missing = GigaAM.missingFiles()
            return Check(
                name: "transcription",
                status: missing.isEmpty
                    ? .ok : .warn("gigaam files missing: \(missing.joined(separator: ", ")) — whisper is used instead"),
                remediation: missing.isEmpty
                    ? nil : "download them in Settings → Transcription, or run: quill setup-gigaam"
            )
        }
        if Config.transcriptionEngine() != "parakeet" {
            let selected = WhisperEngine.configuredModel()
            let folder = WhisperEngine.modelStore
                .appendingPathComponent("models/argmaxinc/whisperkit-coreml", isDirectory: true)
                .appendingPathComponent(selected.whisperKitIdentifier, isDirectory: true)
            if FileManager.default.fileExists(atPath: folder.path) {
                return Check(name: "transcription", status: .ok, remediation: nil)
            }
            return Check(
                name: "transcription",
                status: .warn(
                    "whisper \(selected.rawValue) not downloaded "
                        + "(\(selected.approximateDownload))"
                ),
                remediation: downloadsOnFirstUse
            )
        }

        let version = ParakeetEngine.configuredVersion()
        let cache = AsrModels.defaultCacheDirectory(for: version)
        if AsrModels.modelsExist(at: cache, version: version) {
            return Check(name: "transcription", status: .ok, remediation: nil)
        }
        return Check(
            name: "transcription",
            status: .warn("parakeet models not downloaded (~600 MB)"),
            remediation: downloadsOnFirstUse
        )
    }

    static func checkDiarization() -> Check {
        let root = OfflineDiarizerModels.defaultModelsDirectory()
        let required = ModelNames.OfflineDiarizer.requiredModels
        var found: Set<String> = []
        if let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator where required.contains(url.lastPathComponent) {
                found.insert(url.lastPathComponent)
            }
        }
        if required.isSubset(of: found) {
            return Check(name: "speaker diarization", status: .ok, remediation: nil)
        }
        return Check(
            name: "speaker diarization",
            status: .warn("models not downloaded"),
            remediation: "downloads automatically on the first diarized recording or voices enroll"
        )
    }

    static func print(_ checks: [Check]) {
        for c in checks {
            let (mark, label): (String, String) = {
                switch c.status {
                case .ok: return ("✓", "ok")
                case .warn(let msg): return ("!", msg)
                case .fail(let msg): return ("✗", msg)
                }
            }()
            Swift.print("\(mark) \(c.name): \(label)")
            if let r = c.remediation {
                Swift.print("    → \(r)")
            }
        }
    }

    /// True if no checks are in a hard-fail state. Warnings don't block.
    static func allOK(_ checks: [Check]) -> Bool {
        checks.allSatisfy {
            if case .fail = $0.status { return false }
            return true
        }
    }
}
