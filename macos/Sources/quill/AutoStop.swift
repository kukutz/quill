import Foundation

/// Guards against recordings nobody is attending: a manual recording left
/// running after the meeting until it fills the disk, and
/// a disk about to run out mid-recording (writes then fail and the session
/// ends up incomplete).
enum AutoStop {
    enum Reason: Equatable {
        case silence(minutes: Int)
        case tooLong(hours: Double)
        case diskFull(freeMB: Int)

        var message: String {
            switch self {
            case .silence(let minutes):
                tr(
                    "\(minutes) min of silence with no call — stopped the recording. If it was still needed, start it again.",
                    "\(minutes) мин тишины без звонка — запись остановлена. Если она ещё нужна, начните снова.")
            case .tooLong(let hours):
                tr(
                    "Manual recording ran for \(Self.hours(hours)) h — stopped it. If it was still needed, start it again.",
                    "Ручная запись шла \(Self.hours(hours)) ч — остановлена. Если она ещё нужна, начните снова.")
            case .diskFull(let freeMB):
                tr(
                    "Only \(freeMB) MB free on disk — stopped the recording cleanly before writes start failing.",
                    "На диске осталось \(freeMB) МБ — запись остановлена, чтобы не испортить файл.")
            }
        }

        private static func hours(_ value: Double) -> String {
            value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
        }
    }

    /// Pure decision, evaluated once a second while recording.
    /// - manual: the user started this session (automatic ones stop when the call ends).
    /// - inCall: a supported call app currently holds the mic.
    /// - freeMB: free space on the recordings volume, nil if unknown.
    static func reason(
        manual: Bool, inCall: Bool, elapsedS: Double, quietS: Double, freeMB: Double?,
        silenceMinutes: Double, maxHours: Double, stopBelowMB: Double
    ) -> Reason? {
        if let freeMB, stopBelowMB > 0, freeMB < stopBelowMB {
            return .diskFull(freeMB: Int(freeMB))
        }
        guard manual else { return nil }
        if maxHours > 0, elapsedS >= maxHours * 3600 {
            return .tooLong(hours: maxHours)
        }
        if silenceMinutes > 0, !inCall, quietS >= silenceMinutes * 60 {
            return .silence(minutes: Int(silenceMinutes))
        }
        return nil
    }

    /// Free space on the volume holding `url`, in MB ("important usage"
    /// counts purgeable space the system would free for a recording).
    static func freeMB(at url: URL) -> Double? {
        guard
            let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
            let bytes = values.volumeAvailableCapacityForImportantUsage
        else { return nil }
        return Double(bytes) / 1_048_576
    }
}
