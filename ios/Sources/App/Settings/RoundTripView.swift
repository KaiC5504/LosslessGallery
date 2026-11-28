import Combine
import Photos
import SwiftUI
import GalleryCore

/// Device test of the whole PC link: send the smallest convertible video, wait for the encode,
/// download the result into Staging and play it. Nothing goes into the vault or back to Photos.
struct RoundTripView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = RoundTripModel()
    @State private var playing = false

    var body: some View {
        List {
            Section {
                if model.isRunning {
                    Button("Cancel", role: .destructive) { model.cancel() }
                } else if model.wanted {
                    Button("Resume") { model.resume() }
                    Button("Cancel", role: .destructive) { model.cancel() }
                } else if model.hasJob {
                    if model.resultURL == nil {
                        Button("Delete job on PC", role: .destructive) { model.cancel() }
                    }
                } else {
                    Button("Start") { model.start(pairing: environment.pairing, photos: environment.photos.videos,
                                                  staging: environment.staging) }
                }
            } footer: {
                Text("Leaving for another screen pauses the round trip. Going back to Developer cancels it "
                     + "and deletes the job on the PC.")
            }

            Section("Progress") {
                LabeledContent("Step", value: model.step)
                if let state = model.remote?.state {
                    LabeledContent("PC state", value: state)
                }
                if model.bytesTotal > 0 {
                    ProgressView(value: Double(min(model.bytesDone, model.bytesTotal)), total: Double(model.bytesTotal))
                    Text("\(model.bytesLabel): \(Self.format(model.bytesDone)) of \(Self.format(model.bytesTotal))")
                        .font(.footnote.monospacedDigit())
                }
            }

            if !model.report.isEmpty {
                Section("Helper's report") {
                    ForEach(model.report, id: \.label) { row in
                        LabeledContent(row.label, value: row.value)
                    }
                }
            }

            if let problem = model.problem {
                Section("Problem") {
                    Text(problem)
                        .textSelection(.enabled)
                }
            }

            if model.resultURL != nil {
                Section {
                    Button("Play result") { playing = true }
                    Button("Delete job on PC", role: .destructive) { model.cancel() }
                }
            }
        }
        .navigationTitle("Round trip")
        .onAppear { model.resume() }
        .onDisappear { model.pause() }
        .onChange(of: scenePhase) { _, phase in
            model.appActive = phase == .active
        }
        .sheet(isPresented: $playing) {
            if let url = model.resultURL {
                VideoPlayerView(source: .file(url))
            }
        }
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

@MainActor
final class RoundTripModel: ObservableObject {
    struct ReportRow {
        var label: String
        var value: String
    }

    @Published private(set) var step = "Not started."
    @Published private(set) var bytesLabel = "Uploaded"
    @Published private(set) var bytesDone: Int64 = 0
    @Published private(set) var bytesTotal: Int64 = 0
    @Published private(set) var remote: RemoteJobStatus?
    @Published private(set) var report: [ReportRow] = []
    @Published private(set) var problem: String?
    @Published private(set) var resultURL: URL?
    @Published private(set) var isRunning = false
    /// Set from Start until the round trip ends, so a paused or interrupted one can go on.
    @Published private(set) var wanted = false
    var appActive = true

    private static let pollInterval: UInt64 = 5_000_000_000

    private var client: HelperClient?
    private var pcName = "the PC"
    private var staging: URL?
    private var asset: PHAsset?
    private var originalSize: Int64 = 0
    private var job: Job?
    private var uploaded = false
    private var candidates: [PHAsset] = []
    private var runTask: Task<Void, Never>?
    private var runID = 0
    /// Not tied to the main actor, so the job is removed from the PC even when this model goes
    /// away mid-run.
    private let leftovers = Leftovers()

    var hasJob: Bool { job != nil || asset != nil }

    func start(pairing: PairingStore, photos: [PHAsset], staging: URL) {
        guard let client = pairing.client(), let paired = pairing.pairing else {
            problem = "Pair with a PC in Settings first."
            return
        }
        self.client = client
        pcName = paired.name
        self.staging = staging
        problem = nil
        candidates = photos
        wanted = true
        resume()
    }

    func resume() {
        guard wanted, runTask == nil else { return }
        runID += 1
        let id = runID
        runTask = Task {
            await self.advance()
            if self.runID == id {
                self.runTask = nil
                self.isRunning = false
            }
        }
    }

    func pause() {
        runTask?.cancel()
        runTask = nil
        isRunning = false
        if wanted, resultURL == nil {
            step = "Paused."
        }
    }

    /// Stops, deletes the job on the PC and the staged download.
    func cancel() {
        pause()
        let left = leftovers.take()
        wanted = false
        asset = nil
        job = nil
        uploaded = false
        remote = nil
        report = []
        resultURL = nil
        bytesDone = 0
        bytesTotal = 0
        problem = nil
        if let folder = left.folder {
            try? FileManager.default.removeItem(at: folder)
        }
        guard let client = left.client, let jobID = left.jobID else {
            step = "Cancelled."
            return
        }
        step = "Cancelled. Deleting the job on \(pcName)…"
        let name = pcName
        Task {
            do {
                try await client.deleteJob(jobID)
                step = "Cancelled. \(name) deleted the job and the download was removed."
            } catch HelperError.unknownJob {
                step = "Cancelled. \(name) no longer had the job; the download was removed."
            } catch {
                let reason = (error as? HelperError)?.message(pcName: name) ?? error.localizedDescription
                step = "Cancelled, but the job could not be deleted on \(name): \(reason) "
                    + "The helper removes old jobs by itself after 7 days."
            }
        }
    }

    private func advance() async {
        guard let client, let staging else { return }
        isRunning = true
        problem = nil
        do {
            if asset == nil {
                step = "Finding the smallest convertible video…"
                let pick = try await SmallestConvertible.find(in: candidates)
                guard let found = pick.asset else {
                    wanted = false
                    step = "No convertible video on this iPhone."
                    return
                }
                try Self.checkFreeSpace(at: staging, for: pick.size)
                asset = found
                originalSize = pick.size
            }
            guard let asset else { return }
            if job == nil {
                let now = Date()
                let created = Job(id: UUID(), photosLocalIdentifier: asset.localIdentifier, role: .original,
                                  route: .pcAV1, preset: "balanced", bytesTotal: originalSize,
                                  createdAt: now, updatedAt: now)
                job = created
                leftovers.track(client: client,
                                jobID: created.id,
                                folder: staging.appendingPathComponent("jobs/\(created.id.uuidString)", isDirectory: true))
            }
            guard let job else { return }

            if !uploaded {
                step = "Uploading to \(pcName)…"
                bytesLabel = "Confirmed by the PC"
                let result = try await PCTransfer.upload(asset: asset, role: .original, job: job,
                                                         client: client) { done, total in
                    Task { @MainActor in
                        guard self.job?.id == job.id else { return }
                        self.bytesDone = done
                        self.bytesTotal = total
                    }
                }
                uploaded = true
                bytesDone = result.size
                bytesTotal = result.size
            }

            let status = try await waitUntilFinished(job.id, client: client)
            showReport(status)
            if status.state == "failed" {
                wanted = false
                step = "The PC could not convert this video."
                problem = status.isUnsupported
                    ? "\(pcName) cannot handle this video. \(status.error ?? "")"
                    : (status.error ?? "No reason given.")
                return
            }

            step = "Downloading the result…"
            bytesLabel = "Downloaded"
            let url = staging.appendingPathComponent("jobs/\(job.id.uuidString)/result.mp4")
            let onDisk = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
                .int64Value ?? 0
            bytesDone = onDisk
            bytesTotal = status.resultSize ?? 0
            try await client.downloadResult(jobID: job.id, to: url, resumeFrom: onDisk) { done in
                Task { @MainActor in
                    guard self.job?.id == job.id else { return }
                    self.bytesDone = done
                }
            }
            resultURL = url
            wanted = false
            step = "Done. The result is in Staging only; nothing was added to the vault."
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            step = "Stopped."
            if let error = error as? HelperError {
                problem = error.message(pcName: pcName)
            } else {
                problem = error.localizedDescription
            }
        }
    }

    /// Polls every 5 s while the app is in front; a PC that is briefly unreachable is waited for.
    private func waitUntilFinished(_ id: UUID, client: HelperClient) async throws -> RemoteJobStatus {
        while true {
            if appActive {
                do {
                    let status = try await client.jobStatus(id)
                    remote = status
                    problem = nil
                    if status.isFinished { return status }
                    let percent = Int((status.progress * 100).rounded())
                    step = "\(pcName) is \(status.state) (\(percent) %)…"
                } catch HelperError.unreachable {
                    problem = HelperError.unreachable.message(pcName: pcName)
                }
            }
            try await Task.sleep(nanoseconds: Self.pollInterval)
        }
    }

    private func showReport(_ status: RemoteJobStatus) {
        var rows: [ReportRow] = []
        if let encoder = status.encoder { rows.append(ReportRow(label: "Encoder", value: encoder)) }
        if let quality = status.quality { rows.append(ReportRow(label: "Quality setting", value: "\(quality)")) }
        if let met = status.metTarget { rows.append(ReportRow(label: "Met target", value: met ? "Yes" : "No")) }
        if let mean = status.vmafMean { rows.append(ReportRow(label: "VMAF mean", value: String(format: "%.2f", mean))) }
        if let worst = status.vmafP1 {
            rows.append(ReportRow(label: "VMAF worst 1 %", value: String(format: "%.2f", worst)))
        }
        if let size = status.resultSize {
            var value = RoundTripView.format(size)
            if originalSize > 0 {
                value += String(format: " (%.1f %% of %@)", Double(size) / Double(originalSize) * 100,
                                RoundTripView.format(originalSize))
            }
            rows.append(ReportRow(label: "Result size", value: value))
        }
        report = rows
    }

    /// The result is expected to be no bigger than the original, which is checked before sending.
    private static func checkFreeSpace(at folder: URL, for size: Int64) throws {
        let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values.volumeAvailableCapacityForImportantUsage else { return }
        if available < size + VaultWriter.freeSpaceReserve {
            throw VaultWriterError.notEnoughSpace(needed: size, available: available)
        }
    }
}

/// The PC job and staged folder of the current round trip, removed when asked or when the round
/// trip is abandoned.
private final class Leftovers: @unchecked Sendable {
    private let lock = NSLock()
    private var client: HelperClient?
    private var jobID: UUID?
    private var folder: URL?

    func track(client: HelperClient, jobID: UUID, folder: URL) {
        lock.lock()
        defer { lock.unlock() }
        self.client = client
        self.jobID = jobID
        self.folder = folder
    }

    /// Hands over what is tracked, so the caller removes it and deinit does not.
    func take() -> (client: HelperClient?, jobID: UUID?, folder: URL?) {
        lock.lock()
        defer { lock.unlock() }
        let taken = (client, jobID, folder)
        client = nil
        jobID = nil
        folder = nil
        return taken
    }

    deinit {
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
        if let client, let jobID {
            Task.detached {
                try? await client.deleteJob(jobID)
            }
        }
    }
}
