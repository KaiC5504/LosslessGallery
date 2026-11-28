import Foundation
import Photos
import GalleryCore

enum ConversionResult {
    case committed(Sidecar)
    case rejected(VerificationRecord)
}

/// The one way a converted file reaches the vault: verified first, on the phone.
final class ConversionFinisher: Sendable {
    private let vault: VaultWriter
    private let verifier: Verifier

    init(vault: VaultWriter, verifier: Verifier) {
        self.vault = vault
        self.verifier = verifier
    }

    /// Verifies the staged file against the asset's `role` rendition. Pass: commits it with
    /// level `.looksIdentical`. Fail: deletes the staged file. The staged file is always consumed
    /// and the Photos original is never touched. Does not talk to the helper.
    func finish(stagedFile: URL, asset: PHAsset, role: RenditionRole, codec: String, encoder: String,
                originalSHA256: String, originalSize: Int64, helper: RemoteJobStatus?,
                policy: VerificationPolicy) async throws -> ConversionResult {
        let record: VerificationRecord
        do {
            let original = try await OriginalReader.avAsset(for: asset, role: role)
            record = try await verifier.verify(original: original, result: stagedFile, helper: helper,
                                               encoder: encoder, policy: policy)
            try Task.checkCancellation()
        } catch {
            discard(stagedFile)
            throw error
        }
        guard record.passed else {
            discard(stagedFile)
            return .rejected(record)
        }
        // commit consumes the staged file too, and leaves the vault as it was when it throws.
        let sidecar = try await vault.commit(stagedFile: stagedFile, asset: asset, role: role,
                                             level: .looksIdentical, codec: codec,
                                             originalSHA256: originalSHA256, originalSize: originalSize,
                                             verification: record)
        return .committed(sidecar)
    }

    private func discard(_ stagedFile: URL) {
        try? FileManager.default.removeItem(at: stagedFile)
    }
}
