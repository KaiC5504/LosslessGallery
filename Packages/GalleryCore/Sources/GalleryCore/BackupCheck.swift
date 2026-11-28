import Foundation

public enum BackupCheck {
    /// The record to store, or nil unless the helper reports a backup whose checksum equals the phone's own.
    public static func record(for status: RemoteJobStatus, originalSHA256: String, pcName: String, now: Date) -> OriginalBackup? {
        guard let backup = status.backup, !originalSHA256.isEmpty,
              backup.sha256.lowercased() == originalSHA256.lowercased() else { return nil }
        // The PC's clock is not the phone's: a backup cannot have been made later than now.
        return OriginalBackup(pcName: pcName, sha256: originalSHA256.lowercased(),
                              backedUpAt: min(backup.backedUpAt, now))
    }
}
