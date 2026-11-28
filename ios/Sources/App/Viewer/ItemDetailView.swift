import Photos
import SwiftUI
import GalleryCore

struct ItemDetailView: View {
    let entry: LibraryEntry
    let model: LibraryModel

    @State private var comparison: CompareTarget? = nil

    init(entry: LibraryEntry, model: LibraryModel) {
        self.entry = entry
        self.model = model
    }

    var body: some View {
        VStack(spacing: 0) {
            VideoPlayerView(source: playbackSource)
                .aspectRatio(aspectRatio, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: 440)
                .background(Color.black)
            List {
                switch entry {
                case .inPhotos(let photo):
                    PhotosItemDetails(asset: model.asset(localIdentifier: photo.localIdentifier))
                case .converted(let sidecar, let originalStillInPhotos):
                    if let target = compareTarget {
                        Section {
                            Button {
                                comparison = target
                            } label: {
                                Label("Compare with the original", systemImage: "rectangle.split.2x1")
                            }
                        }
                    }
                    VaultItemDetails(sidecar: sidecar, originalStillInPhotos: originalStillInPhotos)
                }
            }
        }
        .navigationTitle(DetailFormat.date(entry.captureDate))
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $comparison) { target in
            CompareView(asset: target.asset, rendition: target.rendition, master: target.master)
        }
    }

    /// Only while the original is still in Photos, and not for a copy stored untouched: the same
    /// bytes have nothing to compare.
    private var compareTarget: CompareTarget? {
        guard case .converted(let sidecar, true) = entry,
              let identifier = sidecar.photosLocalIdentifier,
              let asset = model.asset(localIdentifier: identifier),
              let master = model.playableMaster(of: sidecar),
              master.rendition.masterSHA256 != master.rendition.originalSHA256
        else { return nil }
        return CompareTarget(asset: asset, rendition: master.rendition, master: master.url)
    }

    private var playbackSource: PlaybackSource {
        switch entry {
        case .inPhotos(let photo):
            guard let asset = model.asset(localIdentifier: photo.localIdentifier) else {
                return .unavailable("This video is no longer in Photos.")
            }
            return .photos(asset)
        case .converted(let sidecar, _):
            guard let master = model.playableMaster(of: sidecar) else {
                return .unavailable("This item has no playable file in the vault.")
            }
            return .file(master.url)
        }
    }

    private var aspectRatio: CGFloat {
        var width = 0
        var height = 0
        switch entry {
        case .inPhotos(let photo):
            if let asset = model.asset(localIdentifier: photo.localIdentifier) {
                width = asset.pixelWidth
                height = asset.pixelHeight
            }
        case .converted(let sidecar, _):
            if let rendition = sidecar.playableRendition {
                width = rendition.pixelWidth
                height = rendition.pixelHeight
            }
        }
        guard width > 0, height > 0 else { return 16.0 / 9.0 }
        return CGFloat(width) / CGFloat(height)
    }
}

private struct CompareTarget: Identifiable {
    let asset: PHAsset
    let rendition: Rendition
    let master: URL

    var id: String { asset.localIdentifier }
}

private struct PhotosItemDetails: View {
    let asset: PHAsset?

    @State private var filename = "…"
    @State private var size = "…"
    @State private var codec = "…"

    var body: some View {
        Section("In Photos") {
            if let asset {
                LabeledContent("Filename", value: filename)
                LabeledContent("Date", value: DetailFormat.date(asset.creationDate))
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
        if let resource, let bytes = OriginalReader.fileSize(of: resource) {
            size = DetailFormat.bytes(bytes)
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
            LabeledContent("Date", value: DetailFormat.date(sidecar.captureDate))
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
            LabeledContent("Size", value: DetailFormat.bytes(rendition.masterSize))
            if rendition.originalSize != rendition.masterSize {
                LabeledContent("Size in Photos", value: DetailFormat.bytes(rendition.originalSize))
            }
            LabeledContent("Codec", value: rendition.codec)
            LabeledContent("Resolution", value: "\(rendition.pixelWidth) × \(rendition.pixelHeight)")
            LabeledContent("Duration", value: DurationText.format(rendition.durationSeconds))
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

private enum DetailFormat {
    static func date(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown date"
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
