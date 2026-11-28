import Photos
import SwiftUI
import GalleryCore

/// Everything known about the video: its file, its renditions and their verification, the
/// albums it belongs to and whether the original is backed up on the PC.
struct InfoPanel: View {
    let entry: LibraryEntry
    let library: LibraryModel
    let photos: PhotoLibrary

    @Environment(\.dismiss) private var dismiss
    @State private var albums: [String] = []

    var body: some View {
        NavigationStack {
            List {
                switch entry {
                case .inPhotos(let photo):
                    PhotosItemDetails(asset: library.asset(localIdentifier: photo.localIdentifier),
                                      knownSize: library.byteSize(of: entry))
                case .converted(let sidecar, let originalStillInPhotos):
                    VaultItemDetails(sidecar: sidecar, originalStillInPhotos: originalStillInPhotos)
                }
                if !albums.isEmpty {
                    Section("Albums") {
                        ForEach(albums, id: \.self) { title in
                            Text(title)
                        }
                    }
                }
            }
            .navigationTitle(InfoFormat.date(entry.captureDate))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .task(id: entry.id) {
            albums = albumTitles()
        }
    }

    /// A converted video keeps the albums its original was in, even after the original is gone.
    private func albumTitles() -> [String] {
        var titles: [String] = []
        var identifier: String?
        switch entry {
        case .inPhotos(let photo):
            identifier = photo.localIdentifier
        case .converted(let sidecar, let originalStillInPhotos):
            titles += sidecar.albums ?? []
            if originalStillInPhotos {
                identifier = sidecar.photosLocalIdentifier
            }
        }
        if let identifier, let asset = library.asset(localIdentifier: identifier) {
            titles += photos.albumTitles(for: asset)
        }
        var seen = Set<String>()
        return titles
            .filter { seen.insert($0).inserted }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

private struct PhotosItemDetails: View {
    let asset: PHAsset?
    let knownSize: Int64?

    @State private var filename = "…"
    @State private var size = "…"
    @State private var codec = "…"

    var body: some View {
        Section("In Photos") {
            if let asset {
                LabeledContent("Filename", value: filename)
                LabeledContent("Date", value: InfoFormat.date(asset.creationDate))
                LabeledContent("Size", value: size)
                LabeledContent("Codec", value: codec)
                LabeledContent("Resolution", value: "\(asset.pixelWidth) × \(asset.pixelHeight)")
                LabeledContent("Duration", value: DurationText.format(asset.duration))
            } else {
                Text("This video is no longer in Photos.")
            }
        }
        .task(id: asset?.localIdentifier) {
            await load()
        }
    }

    private func load() async {
        guard let asset else { return }
        let resource = OriginalReader.resource(for: asset, role: .original)
        filename = resource?.originalFilename ?? "Unknown"
        if let bytes = knownSize ?? resource.flatMap(OriginalReader.fileSize(of:)) {
            size = InfoFormat.bytes(bytes)
        } else {
            size = "Unknown"
        }
        do {
            let video = try await OriginalReader.avAsset(for: asset, role: .original)
            let tracks = try await OriginalReader.tracks(of: video)
            codec = tracks.videoCodecs.first.map { TrackInventory.codecName(videoCode: $0) } ?? "None"
        } catch OriginalReadError.notOnDevice {
            codec = "Not on this iPhone"
        } catch {
            codec = "Unknown"
        }
    }
}

private struct VaultItemDetails: View {
    let sidecar: Sidecar
    let originalStillInPhotos: Bool

    var body: some View {
        Section("In the vault") {
            LabeledContent("Filename", value: sidecar.originalFilename)
            LabeledContent("Date", value: InfoFormat.date(sidecar.captureDate))
            LabeledContent("Original in Photos", value: originalStillInPhotos ? "Yes" : "No")
        }
        ForEach(renditions, id: \.role) { rendition in
            RenditionSection(rendition: rendition)
        }
    }

    /// The one that plays comes first.
    private var renditions: [Rendition] {
        [RenditionRole.edited, .original].compactMap { role in
            sidecar.renditions.first { $0.role == role }
        }
    }
}

private struct RenditionSection: View {
    let rendition: Rendition

    var body: some View {
        Section(rendition.role == .edited ? "Edited" : "Original") {
            LabeledContent("Size", value: InfoFormat.bytes(rendition.masterSize))
            if rendition.originalSize != rendition.masterSize {
                LabeledContent("Size in Photos", value: InfoFormat.bytes(rendition.originalSize))
            }
            LabeledContent("Codec", value: rendition.codec)
            LabeledContent("Resolution", value: "\(rendition.pixelWidth) × \(rendition.pixelHeight)")
            LabeledContent("Duration", value: DurationText.format(rendition.durationSeconds))
            if let backup = rendition.originalBackup {
                LabeledContent("PC backup", value: "Original backed up on \(backup.pcName)")
            } else {
                LabeledContent("PC backup", value: "None")
            }
            if let record = rendition.verification {
                VerificationRows(record: record)
            } else if rendition.level == .untouched {
                Text("Stored untouched")
            } else {
                Text("No verification record")
            }
        }
    }
}

private struct VerificationRows: View {
    private static let worstVMAFTitle = "VMAF worst 1%"

    let record: VerificationRecord

    var body: some View {
        LabeledContent("Verification", value: record.passed ? "Passed" : "Failed")
        if let reason = record.failureReason {
            LabeledContent("Reason", value: reason)
        }
        LabeledContent("SSIM mean", value: "\(ssim(record.ssimMean)) (needs \(ssim(record.ssimMeanThreshold)))")
        LabeledContent("SSIM worst", value: "\(ssim(record.ssimWorst)) (needs \(ssim(record.ssimWorstThreshold)))")
        LabeledContent("Encoder", value: record.encoder)
        if let mean = record.helperVMAFMean {
            LabeledContent("VMAF mean", value: String(format: "%.2f", mean))
        }
        if let worst = record.helperVMAFWorst1Percent {
            // A String, not a literal: a "%" in a localized key reads as a format specifier.
            LabeledContent(Self.worstVMAFTitle, value: String(format: "%.2f", worst))
        }
    }

    private func ssim(_ value: Double) -> String {
        String(format: "%.4f", value)
    }
}

private enum InfoFormat {
    static func date(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown date"
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
