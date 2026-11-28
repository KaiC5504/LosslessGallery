import Foundation

public enum BackupCheck {
    /// The record to store, or nil unless the helper reports a backup whose checksum equals the phone's own.
    /// Both must be real SHA-256 digests: two equal non-hashes prove nothing.
    public static func record(for status: RemoteJobStatus, originalSHA256: String, pcName: String, now: Date) -> OriginalBackup? {
        guard let backup = status.backup else { return nil }
        let theirs = backup.sha256.lowercased()
        let ours = originalSHA256.lowercased()
        guard isSHA256(ours), theirs == ours else { return nil }
        // The PC's clock is not the phone's: a backup cannot have been made later than now.
        return OriginalBackup(pcName: pcName, sha256: ours, backedUpAt: min(backup.backedUpAt, now))
    }

    private static func isSHA256(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}
