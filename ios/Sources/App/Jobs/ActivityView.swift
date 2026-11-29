import Photos
import SwiftUI
import UIKit
import GalleryCore

struct ActivityView: View {
    @EnvironmentObject private var environment: AppEnvironment

    init() {}

    var body: some View {
        ActivityList(feed: environment.jobFeed, runner: environment.jobRunner, library: environment.library,
                     thumbnails: environment.thumbnails)
            .navigationTitle("Activity")
    }
}

private struct ActivityList: View {
    @ObservedObject var feed: JobFeed
    let runner: JobRunner
    let library: LibraryModel
    let thumbnails: ThumbnailProvider

    /// Only converted jobs are capped: a failed one stays listed until it is retried.
    private static let convertedShown = 100

    var body: some View {
        if feed.jobs.isEmpty {
            ContentUnavailableView {
                Label("No conversions yet", systemImage: "arrow.triangle.2.circlepath")
            } description: {
                Text("In the Library, touch and hold a video to select it, then tap Convert.")
            }
        } else {
            List {
                if feed.isPaused {
                    Section {
                        Button("Resume") {
                            Task { await runner.resumeAll() }
                        }
                    } header: {
                        Text("Paused")
                    } footer: {
                        Text("Each job carries on from where it stopped.")
                    }
                }
                let active = feed.jobs.filter { !$0.state.isTerminal }
                if !active.isEmpty {
                    Section("In progress") {
                        ForEach(active) { job in
                            row(job)
                        }
                    }
                }
                let notConverted = JobHistory.notConverted(feed.jobs)
                if !notConverted.isEmpty {
                    Section("Not converted") {
                        ForEach(notConverted) { job in
                            row(job)
                        }
                    }
                }
                let converted = feed.jobs.filter { $0.state == .committed }
                    .sorted { $0.updatedAt > $1.updatedAt }
                    .prefix(Self.convertedShown)
                if !converted.isEmpty {
                    Section("Converted") {
                        ForEach(Array(converted)) { job in
                            row(job)
                        }
                    }
                }
            }
        }
    }

    private func row(_ job: Job) -> some View {
        JobRow(job: job, activity: feed.activity[job.id], isRunning: feed.runningID == job.id,
               times: feed.times[job.id], runner: runner, library: library, thumbnails: thumbnails)
    }
}

private struct JobRow: View {
    let job: Job
    let activity: JobActivity?
    let isRunning: Bool
    let times: JobTimes?
    let runner: JobRunner
    let library: LibraryModel
    let thumbnails: ThumbnailProvider

    @Environment(\.displayScale) private var displayScale
    @State private var filename: String?
    @State private var image: UIImage?

    private static let side: CGFloat = 52

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            preview
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(JobWording.state(job.state))
                    .font(.subheadline)
                    .foregroundStyle(stateColor)
                if isRunning {
                    if let fraction = activity?.fraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                } else if job.state == .encodingOnPC, let fraction = activity?.fraction {
                    // The PC works on it between the phone's steps; this is its last reported progress.
                    ProgressView(value: fraction)
                }
                if let bytes = bytesText {
                    Text(bytes)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                // A committed job's activity is cleared when it commits, so a note left on it is
                // one the runner added afterwards about what it could not record.
                if let note = activity?.note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(job.state == .committed ? Color.orange : Color.secondary)
                }
                if job.state == .failed, let error = job.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if job.state.isTerminal, let caption = times?.caption {
                    Text(caption)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                actions
            }
        }
        .padding(.vertical, 2)
        .task(id: job.photosLocalIdentifier) {
            await load()
        }
    }

    private var preview: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color(uiColor: .secondarySystemFill))
            .frame(width: Self.side, height: Self.side)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "video")
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var actions: some View {
        if job.state == .failed || job.state == .cancelled {
            Button("Retry") {
                let id = job.id
                Task { await runner.retry(id) }
            }
            .buttonStyle(.borderless)
            .font(.subheadline.weight(.semibold))
            .padding(.top, 2)
        } else if !job.state.isTerminal {
            Button("Cancel", role: .destructive) {
                let id = job.id
                Task { await runner.cancel(id) }
            }
            .buttonStyle(.borderless)
            .font(.subheadline)
            .padding(.top, 2)
        }
    }

    private var title: String {
        let name = filename ?? "Video"
        return job.role == .edited ? "\(name) (edited)" : name
    }

    private var stateColor: Color {
        switch job.state {
        case .failed: return .red
        case .committed: return .green
        default: return .secondary
        }
    }

    private var bytesText: String? {
        guard job.state == .uploading || job.state == .downloading, job.bytesTotal > 0 else { return nil }
        let done = ByteCountFormatter.string(fromByteCount: min(job.bytesDone, job.bytesTotal), countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: job.bytesTotal, countStyle: .file)
        return "\(done) of \(total)"
    }

    private func load() async {
        guard let asset = library.asset(localIdentifier: job.photosLocalIdentifier) else {
            // Gone from Photos, after Delete Originals say; the vault remembers the name and
            // has the picture.
            filename = library.vaultFilename(photosLocalIdentifier: job.photosLocalIdentifier)
            if case .vault(let itemID, let master, let rendition) =
                library.vaultThumbnailSource(photosLocalIdentifier: job.photosLocalIdentifier) {
                image = await thumbnails.vaultThumbnail(itemID: itemID, master: master, rendition: rendition)
            }
            return
        }
        filename = OriginalReader.resource(for: asset, role: .original)?.originalFilename
        let pixels = CGSize(width: Self.side * displayScale, height: Self.side * displayScale)
        for await next in thumbnails.photoThumbnails(for: asset, pixelSize: pixels) {
            image = next
        }
    }
}

private enum JobWording {
    static func state(_ state: JobState) -> String {
        switch state {
        case .queued: return "Waiting to start"
        case .uploading: return "Sending to your PC"
        case .encodingOnPC: return "Converting to AV1 on your PC"
        case .downloading: return "Bringing the result back"
        case .convertingOnPhone: return "Converting to HEVC on this iPhone"
        case .verifying: return "Checking the result"
        case .committed: return "Converted and in the vault"
        case .failed: return "Not converted. The original is untouched."
        case .cancelled: return "Cancelled. The original is untouched."
        }
    }
}
