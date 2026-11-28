import AVFoundation
import BackgroundTasks
import Foundation
import Photos
import UIKit
import os
import GalleryCore
import GalleryStore

struct SkippedVideo: Identifiable, Sendable {
    let id: String
    let filename: String
    let reason: String
}

struct EnqueueOutcome: Sendable {
    /// Conversions, not videos: an edited video can be two.
    var added = 0
    /// Videos whose every current rendition already has a verified conversion in the vault.
    var alreadyConverted = 0
    var skipped: [SkippedVideo] = []
}

enum JobRunnerError: LocalizedError {
    case notInPhotos
    case notEnoughSpace(needed: Int64)
    case leftUntouched(String)
    case pcFailed(String)
    case backupFailed(String)
    case originalChanged
    case resultMissing
    case sizeChanged(expected: Int64, read: Int64)
    case impossibleResultSize
    /// `enqueue` stopped part way; the first `added` jobs are in the queue and running.
    case partlyQueued(added: Int, reason: String)

    var errorDescription: String? {
        switch self {
        case .partlyQueued(let added, let reason):
            // An edited video is two jobs, so the count is of conversions, not videos.
            let queued = added == 1 ? "1 conversion was" : "\(added) conversions were"
            return "\(queued) added to Activity, then adding stopped: \(reason)"
        case .notInPhotos:
            return "This video is no longer in Photos."
        case .notEnoughSpace(let needed):
            return "Not enough free space: need \(Self.format(needed))"
        case .leftUntouched(let reason):
            return "left untouched: \(reason)"
        case .pcFailed(let reason):
            return "The PC could not convert this video: \(reason)"
        case .backupFailed(let reason):
            return "The PC could not back up the original, so it did not convert it: \(reason)"
        case .originalChanged:
            return "The video changed in Photos while it was being converted. Retry to convert the new version."
        case .resultMissing:
            return "The converted file was gone before it could be checked. Retry to convert it again."
        case .sizeChanged(let expected, let read):
            return "Photos handed over \(Self.format(read)) of a \(Self.format(expected)) video, so it was not converted."
        case .impossibleResultSize:
            return "The PC reported a size for the converted video that cannot be right, so it was not brought back."
        }
    }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Takes a conversion from "selected in the grid" to "verified and in the vault", one job at a
/// time, oldest first. Every state change goes through `GalleryDatabase.apply`, so after a
/// force-quit, lost Wi-Fi or a restarted helper each job carries on from the state it was in.
/// Nothing here writes to Photos.
actor JobRunner {
    private static let log = Logger(subsystem: "com.kaichuan.losslessgallery", category: "jobs")
    private static let pollInterval: UInt64 = 5_000_000_000
    private static let holdSeconds: TimeInterval = 30
    private static let batchPrefix = "com.kaichuan.losslessgallery.batch."
    private static let batchTitle = "Converting videos"
    private static let liveStates = Set(JobState.allCases.filter { !$0.isTerminal })
    private static let phonePreset = "phone"
    /// Error codes for a job whose work the helper lost. It answers 404 only once a job is
    /// deleted, so these mean a lost job too.
    private static let lostWorkCodes: Set<String> = ["restarted", "result_gone"]
    /// The same, for a helper from before error codes: the sentences it writes into such a job.
    private static let helperLostWork: Set<String> = [
        "The helper restarted during this job.",
        "The converted video is no longer on this PC.",
    ]

    private enum Pause {
        case expired, background
    }

    private struct Hold {
        var until: Date
        var reason: String
    }

    private struct Original: Sendable {
        var sha256: String
        var size: Int64
    }

    /// A job status with the name of the PC that sent it, which a pairing made since may not share.
    private struct Report: Sendable {
        var status: RemoteJobStatus
        var pcName: String
    }

    private struct Batch {
        let identifier: String
        let submittedAt: Date
        var task: BGContinuedProcessingTask?
        var jobIDs: Set<UUID>
    }

    private let database: GalleryDatabase
    private let finisher: ConversionFinisher
    private let pairing: PairingStore
    private let feed: JobFeed
    private let staging: URL
    private let jobsFolder: URL
    private let vault: VaultWriter?
    private let photos: PhotoLibrary?

    private var launching = false
    private var launched = false
    private var loop: Task<Void, Never>?
    private var loopToken = 0
    private var stoppers = 0
    private var pauses: Set<Pause> = []
    /// The job a step is running for.
    private var running: UUID?
    private var napWaiter: CheckedContinuation<Void, Never>?
    private var napTimer: Task<Void, Never>?
    private var wakePending = false

    private var inForeground = true
    private var backgroundCount = 0
    private var lifecycleSeen = 0
    private var pcHold: Hold?
    /// A step that the lock screen may have spoiled; it is run again with the app open.
    private var waitingForForeground: Set<UUID> = []
    private var pcName = "the PC"

    /// Read in this run of the app; a stored hash from an earlier run is never passed on.
    private var originals: [UUID: Original] = [:]
    private var reports: [UUID: Report] = [:]
    private var phoneEncoders: [UUID: String] = [:]
    private var converting: Set<UUID> = []

    private var jobs: [Job] = []
    private var activity: [UUID: JobActivity] = [:]
    private var sequence = 0
    private var progressStoredAt: [UUID: TimeInterval] = [:]

    private var batch: Batch?
    private var batchSubtitle: String?
    private var pendingDeletes: [UUID: Task<Void, Never>] = [:]

    /// `staging` is the app's Staging folder; each job's files go in `staging/jobs/<job id>/`.
    /// Without `vault` and `photos` nothing is sent or noted about albums and PC backups.
    init(database: GalleryDatabase, finisher: ConversionFinisher, pairing: PairingStore, feed: JobFeed,
         staging: URL, vault: VaultWriter? = nil, photos: PhotoLibrary? = nil) {
        self.database = database
        self.finisher = finisher
        self.pairing = pairing
        self.feed = feed
        self.staging = staging
        self.vault = vault
        self.photos = photos
        jobsFolder = staging.appendingPathComponent("jobs", isDirectory: true)
    }

    /// Call once at start-up. Safe to call again.
    func launch() async {
        guard !launching else { return }
        launching = true
        try? FileManager.default.createDirectory(at: jobsFolder, withIntermediateDirectories: true)
        inForeground = await SystemSignals.isInForeground()
        await SystemSignals.observe(self)
        do {
            _ = try database.recoverInterruptedJobs()
        } catch {
            Self.log.error("Could not recover interrupted jobs: \(error.localizedDescription, privacy: .public)")
        }
        removeOrphanedStaging()
        // Only now may the loop start: before recovery it would pick up states from the last run.
        launched = true
        if inForeground {
            await resumeAll()
        } else {
            pauses.insert(.background)
            refreshJobs()
            publish()
        }
    }

    /// `enqueueCounting` without the counts.
    @discardableResult
    func enqueue(assets: [PHAsset], route: JobRoute, preset: String) async throws -> [SkippedVideo] {
        try await enqueueCounting(assets: assets, route: route, preset: preset).skipped
    }

    /// Skips special videos, renditions that already have a live job, and renditions the vault
    /// already holds a current verified conversion of (`ConversionCoverage`); an edited video gets
    /// two jobs, the original first. If it stops part way, what was added still runs and the
    /// error is `JobRunnerError.partlyQueued`.
    func enqueueCounting(assets: [PHAsset], route: JobRoute, preset: String) async throws -> EnqueueOutcome {
        // The phone's encoder has one setting; no PC preset name is stored for it.
        let storedPreset = route == .phoneHEVC ? Self.phonePreset : preset
        var outcome = EnqueueOutcome()
        var stoppedBy: Error?
        do {
            for asset in assets {
                let filename = OriginalReader.resource(for: asset, role: .original)?.originalFilename ?? "Video"
                let photos = PhotosVersion(hasEdit: OriginalReader.resource(for: asset, role: .edited) != nil,
                                           modifiedAt: asset.modificationDate)
                let sidecar = try database.item(photosLocalIdentifier: asset.localIdentifier)?.sidecar
                let roles = ConversionCoverage.rolesToConvert(sidecar: sidecar, photos: photos)
                if roles.isEmpty {
                    outcome.alreadyConverted += 1
                    continue
                }
                for role in roles {
                    let id = "\(asset.localIdentifier)|\(role.rawValue)"
                    let label = role == .edited ? "\(filename) (edited)" : filename
                    if try hasLiveJob(asset.localIdentifier, role) {
                        outcome.skipped.append(SkippedVideo(id: id, filename: label, reason: "already in the queue"))
                        continue
                    }
                    if let reason = await Self.reasonToSkip(asset, role: role) {
                        outcome.skipped.append(SkippedVideo(id: id, filename: label, reason: reason))
                        continue
                    }
                    // Checked again: another enqueue may have added it while this one read the video.
                    guard try !hasLiveJob(asset.localIdentifier, role) else {
                        outcome.skipped.append(SkippedVideo(id: id, filename: label, reason: "already in the queue"))
                        continue
                    }
                    let size = OriginalReader.resource(for: asset, role: role)
                        .flatMap(OriginalReader.fileSize(of:)) ?? 0
                    let now = Date()
                    try database.enqueue(Job(id: UUID(), photosLocalIdentifier: asset.localIdentifier, role: role,
                                             route: route, preset: storedPreset, bytesTotal: size,
                                             createdAt: now, updatedAt: now))
                    outcome.added += 1
                }
            }
        } catch {
            stoppedBy = error
        }
        refreshJobs()
        publish()
        if outcome.added > 0 {
            ownerAskedForWork()
        }
        if let stoppedBy {
            guard outcome.added > 0 else { throw stoppedBy }
            throw JobRunnerError.partlyQueued(added: outcome.added,
                                              reason: (stoppedBy as? LocalizedError)?.errorDescription
                                                  ?? stoppedBy.localizedDescription)
        }
        return outcome
    }

    func resumeAll() async {
        pauses.removeAll()
        pcHold = nil
        refreshJobs()
        publish()
        drive()
        wakeNap()
    }

    /// Stops the job's upload, download or conversion if it is the one running, and removes its
    /// staged files and the helper's copy.
    func cancel(_ id: UUID) async {
        if running == id {
            _ = await stopLoop()
            await cancelNow(id)
            releaseLoop()
        } else {
            await cancelNow(id)
        }
    }

    /// Refused, with a note on the job, while another live job exists for the same asset and role.
    func retry(_ id: UUID) async {
        // The helper reuses the job id; a DELETE still on its way would hit the new upload. The
        // entry stays while it is awaited, so a second tap meanwhile waits for it too.
        while let pending = pendingDeletes[id] {
            await pending.value
            if pendingDeletes[id] == pending {
                pendingDeletes[id] = nil
            }
        }
        do {
            let job = try stored(id)
            if job.state.isTerminal, try hasLiveJob(job.photosLocalIdentifier, job.role) {
                setNote(id, "Not retried: this video is already in the queue again.")
                publish()
                return
            }
            _ = try database.apply(.retry, toJob: id)
        } catch {
            refreshJobs()
            publish()
            return
        }
        forget(id)
        removeStaging(id)
        refreshJobs()
        publish()
        ownerAskedForWork()
    }

    fileprivate func appMoved(toForeground foreground: Bool, count: Int) async {
        guard count > lifecycleSeen else { return }
        lifecycleSeen = count
        inForeground = foreground
        if foreground {
            await resumeAll()
            return
        }
        backgroundCount += 1
        // A continued-processing task keeps the batch going; without one the app is about to be
        // suspended, so it stops where everything can be picked up again.
        guard batch?.task == nil else { return }
        pauses.insert(.background)
        let stopped = await stopLoop()
        requeueIfConverting(stopped)
        releaseLoop()
        publish()
    }

    fileprivate func conditionsChanged() async {
        guard let id = running, converting.contains(id) else {
            wakeNap()
            return
        }
        guard case .pause(let reason) = await currentGate() else { return }
        // The conversion may have finished, and a PC job started, while the gate was read.
        guard let current = running, current == id, converting.contains(current) else { return }
        let stopped = await stopLoop()
        requeueIfConverting(stopped)
        if let stopped {
            setNote(stopped, "Paused: \(reason).")
        }
        releaseLoop()
        publish()
    }

    private func ownerAskedForWork() {
        // The owner asked for this in the app, so a stop the system imposed earlier no longer holds.
        if inForeground {
            pauses.remove(.expired)
        }
        beginBatchIfNeeded()
        drive()
        wakeNap()
    }

    private func drive() {
        guard launched, loop == nil, stoppers == 0, pauses.isEmpty else { return }
        loopToken += 1
        let token = loopToken
        loop = Task {
            await self.runLoop(token)
        }
    }

    /// Stops the loop and keeps it stopped until `releaseLoop`. Returns the job a step was running for.
    private func stopLoop() async -> UUID? {
        stoppers += 1
        let stopped = running
        if let task = loop {
            task.cancel()
            wakeNap()
            await task.value
        }
        return stopped
    }

    private func releaseLoop() {
        stoppers -= 1
        drive()
    }

    private func runLoop(_ token: Int) async {
        while !Task.isCancelled {
            refreshJobs()
            let live = jobs.filter { !$0.state.isTerminal }
            if live.isEmpty { break }
            guard let job = await pickNext(live) else {
                if Task.isCancelled { break }
                if !inForeground, live.allSatisfy({ waitingForForeground.contains($0.id) }) {
                    // Nothing can move until the app is open; hand the background time back.
                    finishBatch(success: true)
                }
                await nap(napSeconds())
                continue
            }
            if Task.isCancelled { break }
            running = job.id
            publish()
            await run(job)
            running = nil
            publish()
            updateBatchProgress()
            if Task.isCancelled { break }
            if let after = jobs.first(where: { $0.id == job.id }), !after.state.isTerminal,
               after.state == job.state, after.updatedAt == job.updatedAt, !isHeld(after) {
                // Nothing moved and nothing explains why; keep a fault from spinning.
                await nap(5)
            }
        }
        // No await between the empty check above and this, so an enqueue either is seen by the
        // loop or finds it gone and starts a new one.
        if loopToken == token {
            loop = nil
        }
        running = nil
        if jobs.allSatisfy({ $0.state.isTerminal }) {
            finishBatch(success: true)
        }
        publish()
    }

    private func pickNext(_ live: [Job]) async -> Job? {
        let now = Date()
        if let hold = pcHold, hold.until <= now {
            pcHold = nil
        }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            for job in live {
                setNote(job.id, "Waiting for full access to Photos.")
            }
            publish()
            return nil
        }
        var gate: GateDecision?
        var picked: Job?
        for job in live {
            var hold: String?
            if waitingForForeground.contains(job.id), !inForeground {
                hold = "Carries on when Lossless Gallery is open."
            } else if job.route == .pcAV1, job.state != .verifying, let pcHold {
                hold = pcHold.reason
            } else if job.route == .phoneHEVC, job.state == .queued {
                if gate == nil {
                    gate = await currentGate()
                }
                if case .pause(let reason)? = gate {
                    hold = "Paused: \(reason)."
                }
            }
            if let hold {
                setNote(job.id, hold)
            } else if picked == nil {
                picked = job
            } else {
                setNote(job.id, nil)
            }
        }
        publish()
        return picked
    }

    private func isHeld(_ job: Job) -> Bool {
        if waitingForForeground.contains(job.id), !inForeground { return true }
        if job.route == .pcAV1, job.state != .verifying, let pcHold, pcHold.until > Date() { return true }
        return false
    }

    private func napSeconds() -> TimeInterval {
        guard let pcHold else { return Self.holdSeconds }
        return min(Self.holdSeconds, max(1, pcHold.until.timeIntervalSinceNow))
    }

    /// Ends early on `wakeNap`; a wake that comes while nobody naps cuts the next nap short.
    private func nap(_ seconds: TimeInterval) async {
        if wakePending || Task.isCancelled {
            wakePending = false
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            napWaiter = continuation
            napTimer = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(seconds, 0.5) * 1_000_000_000))
                if !Task.isCancelled {
                    await self.wakeNap()
                }
            }
        }
    }

    private func wakeNap() {
        napTimer?.cancel()
        napTimer = nil
        if let waiter = napWaiter {
            napWaiter = nil
            waiter.resume()
        } else {
            wakePending = true
        }
    }

    private func run(_ job: Job) async {
        do {
            switch job.route {
            case .pcAV1:
                try await runOnPC(job.id)
            case .phoneHEVC:
                try await runOnPhone(job.id)
            }
        } catch {
            await handle(error, jobID: job.id)
        }
    }

    private func runOnPC(_ id: UUID) async throws {
        var job = try stored(id)
        guard !job.state.isTerminal else { return }
        let paired = await pairing.client()
        if let paired {
            pcName = paired.pairing.name
        }
        guard let asset = Self.asset(for: job) else { throw JobRunnerError.notInPhotos }
        if job.state == .verifying {
            // Only the advisory VMAF numbers come from the PC here; the check runs without them.
            var report = reports[id]
            if report == nil, let paired, let status = try? await paired.jobStatus(id) {
                report = Report(status: status, pcName: paired.pairing.name)
            }
            try await verify(job, asset: asset, staged: stagedResult(id, fileExtension: "mp4"), codec: "av1",
                             encoder: Self.encoderName(report?.status), helper: report)
            return
        }
        guard let client = paired else {
            let hold = Hold(until: Date().addingTimeInterval(Self.holdSeconds),
                            reason: "Waiting for a paired PC. Pair one in Settings.")
            pcHold = hold
            setNote(id, hold.reason)
            publish()
            return
        }

        if job.state == .queued {
            job = try transition(.start, id)
        }
        if job.state == .uploading {
            setStep(id, "Sending to \(pcName)")
            let albums = albumTitles(of: asset)
            let sent = try await PCTransfer.upload(asset: asset, role: job.role, job: job, client: client,
                                                   progress: Self.bytesReporter(self, id), albums: albums)
            originals[id] = Original(sha256: sent.sha256, size: sent.size)
            // Stored before the state moves on, so a restart past this point knows what was sent.
            try database.setOriginalHash(job: id, sha256: sent.sha256)
            try? database.updateProgress(job: id, bytesDone: sent.size, bytesTotal: sent.size)
            job = try transition(.uploadFinished, id)
        }
        if job.state == .encodingOnPC {
            setStep(id, "Converting on \(pcName)")
            let status = try await waitForResult(id, client: client)
            reports[id] = Report(status: status, pcName: client.pairing.name)
            job = try transition(.encodeFinished, id)
        }
        if job.state == .downloading {
            let status = try await waitForResult(id, client: client)
            reports[id] = Report(status: status, pcName: client.pairing.name)
            try await download(id, status: status, client: client)
            job = try transition(.downloadFinished, id)
        }
        if job.state == .verifying {
            let report = reports[id]
            try await verify(job, asset: asset, staged: stagedResult(id, fileExtension: "mp4"), codec: "av1",
                             encoder: Self.encoderName(report?.status), helper: report)
        }
    }

    /// Polls until the helper has the result. A short drop is waited out; a longer one gives the
    /// slot to other jobs until the PC is back (see `handle`).
    private func waitForResult(_ id: UUID, client: HelperClient) async throws -> RemoteJobStatus {
        var misses = 0
        while true {
            do {
                let status = try await client.jobStatus(id)
                misses = 0
                if status.isDone { return status }
                if status.state == "failed" { throw Self.failure(of: status) }
                setActivity(id, fraction: status.progress, note: Self.remoteNote(status, pcName: pcName))
            } catch HelperError.unreachable where misses < 2 {
                misses += 1
                setNote(id, HelperError.unreachable.message(pcName: pcName))
                publish()
            }
            try await Task.sleep(nanoseconds: Self.pollInterval)
        }
    }

    private func download(_ id: UUID, status: RemoteJobStatus, client: HelperClient) async throws {
        let url = stagedResult(id, fileExtension: "mp4")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var current = status
        var restarted = false
        while true {
            // A size past the ceiling would overflow the sums below, and the job would resume into
            // the same trap at every launch.
            guard let expected = SpaceCheck.plausibleResultSize(current.resultSize) else {
                throw JobRunnerError.impossibleResultSize
            }
            let onDisk = min(max(Self.fileSize(at: url), 0), SpaceCheck.largestResult)
            let needed = max(expected - onDisk, 0)
            if let free = freeBytes(),
               !SpaceCheck.canFit(resultBytes: needed, freeBytes: free, reserve: VaultWriter.freeSpaceReserve) {
                throw JobRunnerError.notEnoughSpace(needed: needed + VaultWriter.freeSpaceReserve)
            }
            setStep(id, "Bringing the result back from \(pcName)")
            do {
                try await client.downloadResult(jobID: id, to: url, resumeFrom: onDisk,
                                                progress: Self.downloadReporter(self, id, total: expected))
                try? database.updateProgress(job: id, bytesDone: expected, bytesTotal: expected)
                return
            } catch HelperError.notReady {
                current = try await waitForResult(id, client: client)
                reports[id] = Report(status: current, pcName: client.pairing.name)
            } catch let error as HelperError where (error == .badRange || error == .resultMismatch) && !restarted {
                // The client has deleted what it had; one fresh start is worth a try.
                restarted = true
            }
        }
    }

    private func runOnPhone(_ id: UUID) async throws {
        var job = try stored(id)
        guard !job.state.isTerminal else { return }
        guard let asset = Self.asset(for: job) else { throw JobRunnerError.notInPhotos }

        if job.state == .queued {
            job = try transition(.start, id)
        }
        if job.state == .convertingOnPhone {
            setStep(id, "Reading the original")
            let original = try await Self.readOriginal(asset: asset, role: job.role,
                                                       progress: Self.bytesReporter(self, id))
            originals[id] = original
            try database.setOriginalHash(job: id, sha256: original.sha256)
            let source = try await OriginalReader.avAsset(for: asset, role: job.role)
            let output = stagedResult(id, fileExtension: "mov")
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            // AVAssetWriter will not write over a file, and an earlier attempt may have left one.
            try? FileManager.default.removeItem(at: output)
            // Without this the encoder fills the disk and fails with AVFoundation's own words.
            let estimate = SpaceCheck.phoneResultEstimate(originalBytes: original.size)
            if let free = freeBytes(),
               !SpaceCheck.canFit(resultBytes: estimate, freeBytes: free, reserve: VaultWriter.freeSpaceReserve) {
                throw JobRunnerError.notEnoughSpace(needed: estimate + VaultWriter.freeSpaceReserve)
            }

            let converter = HEVCConverter()
            let progress = Self.fractionReporter(self, id)
            let startedInBackground = !inForeground
            let backgroundBefore = backgroundCount
            converting.insert(id)
            setStep(id, "Converting on this iPhone")
            do {
                let made = try await withTaskCancellationHandler {
                    try await converter.convert(asset: source, to: output, progress: progress)
                } onCancel: {
                    converter.cancel()
                }
                converting.remove(id)
                phoneEncoders[id] = made.encoder
            } catch {
                converting.remove(id)
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                if startedInBackground || backgroundCount != backgroundBefore {
                    // The hardware encoder is not always there behind the lock screen; that is a
                    // pause, not a verdict on the video.
                    try? FileManager.default.removeItem(at: output)
                    try transition(.interrupted, id)
                    waitingForForeground.insert(id)
                    return
                }
                throw error
            }
            job = try transition(.conversionFinished, id)
        }
        if job.state == .verifying {
            try await verify(job, asset: asset, staged: stagedResult(id, fileExtension: "mov"), codec: "hevc",
                             encoder: phoneEncoders[id] ?? HEVCConverter.encoderName, helper: nil)
        }
    }

    private func verify(_ job: Job, asset: PHAsset, staged: URL, codec: String, encoder: String,
                        helper: Report?) async throws {
        let original = try await originalOfThisRun(job, asset: asset)
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: staged.path) else {
            // The app may have stopped between the commit and recording it.
            guard isInVault(job, codec: codec, sha256: original.sha256) else { throw JobRunnerError.resultMissing }
            try transition(.verificationPassed, job.id)
            wrapUp(job)
            if let itemID = try? database.item(photosLocalIdentifier: job.photosLocalIdentifier)?.sidecar.itemID {
                recordDetails(of: job, itemID: itemID, asset: asset, helper: helper,
                              originalSHA256: original.sha256)
            }
            return
        }
        // The finisher consumes the file it is handed, even when it is stopped half way. A second
        // name for the same bytes keeps the download for the next attempt at no cost in space.
        let second = staged.deletingLastPathComponent().appendingPathComponent("checking.\(staged.pathExtension)")
        try? fileManager.removeItem(at: second)
        let handed: URL
        do {
            try fileManager.linkItem(at: staged, to: second)
            handed = second
        } catch {
            handed = staged
        }

        let startedInBackground = !inForeground
        let backgroundBefore = backgroundCount
        setStep(job.id, "Checking the result frame by frame")
        let outcome: ConversionResult
        do {
            outcome = try await finisher.finish(stagedFile: handed, asset: asset, role: job.role, codec: codec,
                                                encoder: encoder, originalSHA256: original.sha256,
                                                originalSize: original.size, helper: helper?.status,
                                                policy: AppSettings.verificationPolicy)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if startedInBackground || backgroundCount != backgroundBefore {
                waitingForForeground.insert(job.id)
                return
            }
            // A throw says nothing about the converted file (the original could not be read, the
            // vault refused it), so the helper keeps it and a retry only fetches it again.
            Self.log.error("Checking \(job.id.uuidString, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            await fail(job, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                       keepHelperJob: true)
            return
        }
        switch outcome {
        case .committed(let sidecar):
            try transition(.verificationPassed, job.id)
            wrapUp(job)
            recordDetails(of: job, itemID: sidecar.itemID, asset: asset, helper: helper,
                          originalSHA256: original.sha256)
        case .rejected(let record):
            // A check cut short by a cancel or by the lock screen says nothing about the result.
            if Task.isCancelled { throw CancellationError() }
            if startedInBackground || backgroundCount != backgroundBefore {
                waitingForForeground.insert(job.id)
                return
            }
            try transition(.verificationFailed(record.failureReason ?? "The result did not pass the check."), job.id)
            wrapUp(job)
        }
    }

    /// The hash and size of the bytes read in this run of the app. A job picked up after a restart
    /// reads its original again instead of trusting what an earlier run stored, and stops if the
    /// two differ: the result was made from other bytes.
    private func originalOfThisRun(_ job: Job, asset: PHAsset) async throws -> Original {
        if let known = originals[job.id] { return known }
        setStep(job.id, "Reading the original again")
        let read = try await Self.readOriginal(asset: asset, role: job.role, progress: Self.bytesReporter(self, job.id))
        if let stored = job.originalSHA256, stored != read.sha256 {
            throw JobRunnerError.originalChanged
        }
        try database.setOriginalHash(job: job.id, sha256: read.sha256)
        originals[job.id] = read
        return read
    }

    /// Whether this job's own result is in the vault: its route's codec, its original, and checked
    /// after the job was created, so an earlier conversion of the same video does not count.
    private func isInVault(_ job: Job, codec: String, sha256: String) -> Bool {
        guard let record = try? database.item(photosLocalIdentifier: job.photosLocalIdentifier) else { return false }
        // The sidecar keeps whole seconds and the job keeps milliseconds.
        let created = Date(timeIntervalSince1970: job.createdAt.timeIntervalSince1970.rounded(.down))
        return record.sidecar.renditions.contains { rendition in
            guard let verification = rendition.verification else { return false }
            return rendition.role == job.role && rendition.level == .looksIdentical && rendition.codec == codec
                && rendition.originalSHA256 == sha256 && verification.passed
                && verification.verifiedAt >= created
        }
    }

    /// Notes the item's albums, and on the PC route its backup when the PC reports one of the
    /// bytes hashed in this run. The video is in the vault whatever happens here, so a failure
    /// leaves a note on the job and nothing else.
    private func recordDetails(of job: Job, itemID: UUID, asset: PHAsset, helper: Report?,
                               originalSHA256: String) {
        guard let vault else { return }
        var missed: [String] = []
        if job.route == .pcAV1, let helper, !helper.pcName.trimmingCharacters(in: .whitespaces).isEmpty,
           let backup = BackupCheck.record(for: helper.status, originalSHA256: originalSHA256,
                                           pcName: helper.pcName, now: Date()) {
            do {
                try vault.recordBackup(itemID: itemID, role: job.role, backup)
            } catch {
                Self.log.error("Could not record the backup of \(job.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                missed.append("its backup on \(backup.pcName)")
            }
        }
        // An empty answer looks the same as a failed fetch, so it never replaces stored titles.
        if let albums = albumTitles(of: asset), !albums.isEmpty {
            do {
                try vault.setAlbums(itemID: itemID, albums)
            } catch {
                Self.log.error("Could not record the albums of \(job.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                missed.append("its albums")
            }
        }
        guard !missed.isEmpty else { return }
        setNote(job.id, "In the vault, but noting \(missed.joined(separator: " and ")) failed.")
        publish()
    }

    private func albumTitles(of asset: PHAsset) -> [String]? {
        photos?.albumTitles(for: asset)
    }

    private func handle(_ error: Error, jobID id: UUID) async {
        if Task.isCancelled || error is CancellationError { return }
        // The job changed underneath the step, a cancel say; the new state stands.
        if error is JobTransitionError || error is GalleryDatabaseError {
            refreshJobs()
            publish()
            return
        }
        guard let job = try? stored(id), !job.state.isTerminal else { return }
        if let error = error as? HelperError {
            switch error {
            case .unreachable, .untrusted:
                // Not the job's fault: it waits in its state, and the queue moves on to what it can do.
                let hold = Hold(until: Date().addingTimeInterval(Self.holdSeconds), reason: error.message(pcName: pcName))
                pcHold = hold
                setNote(id, hold.reason)
                publish()
            case .unknownJob where [.uploading, .encodingOnPC, .downloading].contains(job.state):
                await lost(job)
            default:
                await fail(job, error.message(pcName: pcName))
            }
            return
        }
        var outOfSpace = error is ResultDownloadError
        if case JobRunnerError.notEnoughSpace = error {
            outOfSpace = true
        }
        if outOfSpace {
            // The helper keeps the result, so a retry after freeing space only downloads it.
            await fail(job, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                       keepHelperJob: true)
            return
        }
        Self.log.error("Job \(id.uuidString, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        await fail(job, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
    }

    private func fail(_ job: Job, _ message: String, keepHelperJob: Bool = false) async {
        do {
            _ = try database.apply(.error(message), toJob: job.id)
        } catch {
            Self.log.error("Could not record a failure: \(error.localizedDescription, privacy: .public)")
        }
        forget(job.id)
        removeStaging(job.id)
        if job.route == .pcAV1, !keepHelperJob {
            discardOnHelper(job.id)
        }
        refreshJobs()
        publish()
        updateBatchProgress()
    }

    /// The helper restarted or the PC lost the job: start again from the upload, as often as
    /// `LostJobPolicy` allows.
    private func lost(_ job: Job) async {
        // A failed job may still be on the helper, and an upload under the same id would find it.
        if let client = await pairing.client() {
            try? await client.deleteJob(job.id)
        }
        forget(job.id)
        removeStaging(job.id)
        do {
            let failed = try database.apply(.error("PC lost the job"), toJob: job.id)
            if LostJobPolicy.shouldRetry(attempts: failed.attempts) {
                _ = try database.apply(.retry, toJob: job.id)
            }
        } catch {
            Self.log.error("Could not requeue a lost job: \(error.localizedDescription, privacy: .public)")
        }
        refreshJobs()
        publish()
        updateBatchProgress()
    }

    private func cancelNow(_ id: UUID) async {
        let cancelled: Job
        do {
            cancelled = try database.apply(.cancel, toJob: id)
        } catch {
            refreshJobs()
            publish()
            return
        }
        forget(id)
        removeStaging(id)
        if cancelled.route == .pcAV1 {
            discardOnHelper(id)
        }
        refreshJobs()
        publish()
        updateBatchProgress()
    }

    private func wrapUp(_ job: Job) {
        forget(job.id)
        removeStaging(job.id)
        if job.route == .pcAV1 {
            discardOnHelper(job.id)
        }
        refreshJobs()
        publish()
        updateBatchProgress()
    }

    /// A conversion on the phone cannot be resumed, so a stopped one goes back to the queue.
    private func requeueIfConverting(_ id: UUID?) {
        guard let id, let job = try? stored(id), job.state == .convertingOnPhone else { return }
        try? FileManager.default.removeItem(at: stagedResult(id, fileExtension: "mov"))
        _ = try? transition(.interrupted, id)
    }

    /// Not waited for here, but `retry` waits for it before the id is used again; it is recorded
    /// before this returns, with no suspension after the terminal state was written. The helper
    /// removes jobs older than a week by itself if this never arrives.
    private func discardOnHelper(_ id: UUID) {
        let pairing = self.pairing
        pendingDeletes[id] = Task.detached {
            guard let client = await pairing.client() else { return }
            try? await client.deleteJob(id)
        }
    }

    /// Submitted only from the owner's own action in the foreground, as the API requires. If the
    /// system says no, the batch runs while the app is open.
    private func beginBatchIfNeeded() {
        let live = Set(jobs.filter { !$0.state.isTerminal }.map(\.id))
        guard inForeground, !live.isEmpty else { return }
        if var current = batch {
            if current.task != nil || Date().timeIntervalSince(current.submittedAt) < 10 {
                current.jobIDs.formUnion(live)
                batch = current
                updateBatchProgress()
                return
            }
            // Submitted but never started: the system turned it down.
            finishBatch(success: false)
        }
        let identifier = Self.batchPrefix + UUID().uuidString
        let scheduler = BGTaskScheduler.shared
        guard scheduler.register(forTaskWithIdentifier: identifier, using: nil,
                                 launchHandler: Self.launchHandler(self, identifier: identifier)) else {
            Self.log.notice("Continued processing is not available; converting while the app is open.")
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: Self.batchTitle,
                                                       subtitle: "Starting")
        request.strategy = .fail
        do {
            try scheduler.submit(request)
        } catch {
            Self.log.notice("Continued processing was refused: \(error.localizedDescription, privacy: .public)")
            return
        }
        batch = Batch(identifier: identifier, submittedAt: Date(), task: nil, jobIDs: live)
        batchSubtitle = nil
    }

    private func batchLaunched(_ box: ContinuedTask, identifier: String) {
        guard var current = batch, current.identifier == identifier else {
            box.task.setTaskCompleted(success: true)
            return
        }
        box.task.expirationHandler = Self.expirationHandler(self, identifier: identifier)
        current.task = box.task
        batch = current
        batchSubtitle = nil
        updateBatchProgress()
        if !jobs.contains(where: { !$0.state.isTerminal }) {
            finishBatch(success: true)
        }
    }

    /// The owner stopped it in the Live Activity, or the system needed the time back.
    private func batchExpired(_ identifier: String) async {
        guard batch?.identifier == identifier else { return }
        finishBatch(success: false)
        pauses.insert(.expired)
        let stopped = await stopLoop()
        requeueIfConverting(stopped)
        releaseLoop()
        publish()
    }

    private func finishBatch(success: Bool) {
        guard let current = batch else { return }
        batch = nil
        batchSubtitle = nil
        if let task = current.task {
            task.expirationHandler = nil
            task.setTaskCompleted(success: success)
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: current.identifier)
        }
    }

    private func updateBatchProgress() {
        guard let current = batch, let task = current.task else { return }
        let members = jobs.filter { current.jobIDs.contains($0.id) }
        guard !members.isEmpty else { return }
        let total = Int64(members.count) * 100
        let done = members.reduce(Int64(0)) { sum, job in sum + Int64(overallFraction(job) * 100) }
        task.progress.totalUnitCount = total
        task.progress.completedUnitCount = min(done, total)

        let finished = members.filter { $0.state.isTerminal }.count
        var subtitle = "\(min(finished + 1, members.count)) of \(members.count)"
        if let id = running, let job = members.first(where: { $0.id == id }) {
            subtitle += ": \(Self.stepName(job.state))"
        }
        if subtitle != batchSubtitle {
            batchSubtitle = subtitle
            task.updateTitle(Self.batchTitle, subtitle: subtitle)
        }
    }

    /// How far a job is through its whole route, for the system's progress bar.
    private func overallFraction(_ job: Job) -> Double {
        let step = min(max(activity[job.id]?.fraction ?? 0, 0), 1)
        let range: (start: Double, span: Double)
        switch job.state {
        case .queued: return 0
        case .committed, .failed, .cancelled: return 1
        case .uploading: range = (0, 0.3)
        case .encodingOnPC: range = (0.3, 0.5)
        case .downloading: range = (0.8, 0.1)
        case .convertingOnPhone: range = converting.contains(job.id) ? (0.1, 0.8) : (0, 0.1)
        case .verifying: range = (0.9, 0.1)
        }
        return range.start + range.span * step
    }

    private static func stepName(_ state: JobState) -> String {
        switch state {
        case .queued: return "waiting"
        case .uploading: return "sending to the PC"
        case .encodingOnPC: return "converting on the PC"
        case .downloading: return "bringing it back"
        case .convertingOnPhone: return "converting"
        case .verifying: return "checking"
        case .committed, .failed, .cancelled: return "done"
        }
    }

    @discardableResult
    private func transition(_ event: JobEvent, _ id: UUID) throws -> Job {
        let job = try database.apply(event, toJob: id)
        refreshJobs()
        publish()
        updateBatchProgress()
        return job
    }

    private func refreshJobs() {
        do {
            jobs = try database.jobs()
        } catch {
            Self.log.error("Could not read the job queue: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func publish() {
        sequence += 1
        let snapshot = JobFeedSnapshot(sequence: sequence, jobs: jobs, activity: activity, runningID: running,
                                       isPaused: !pauses.isEmpty && jobs.contains { !$0.state.isTerminal })
        let feed = self.feed
        Task { @MainActor in
            feed.apply(snapshot)
        }
    }

    private func setStep(_ id: UUID, _ note: String) {
        activity[id] = JobActivity(fraction: nil, note: note)
        publish()
        updateBatchProgress()
    }

    private func setActivity(_ id: UUID, fraction: Double?, note: String?) {
        let next = JobActivity(fraction: fraction, note: note)
        guard activity[id] != next else { return }
        activity[id] = next
        publish()
        updateBatchProgress()
    }

    /// Changes only the note; the caller publishes.
    private func setNote(_ id: UUID, _ note: String?) {
        guard activity[id]?.note != note else { return }
        activity[id, default: JobActivity()].note = note
    }

    private func collect(_ id: UUID, from mailbox: ProgressMailbox) {
        guard running == id else { return }
        let reading = mailbox.latest()
        var entry = activity[id] ?? JobActivity()
        if let done = reading.done, let total = reading.total {
            entry.fraction = total > 0 ? min(Double(done) / Double(total), 1) : nil
            if let index = jobs.firstIndex(where: { $0.id == id }) {
                jobs[index].bytesDone = done
                jobs[index].bytesTotal = total
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - (progressStoredAt[id] ?? 0) >= 1 {
                progressStoredAt[id] = now
                try? database.updateProgress(job: id, bytesDone: done, bytesTotal: total)
            }
        } else if let fraction = reading.fraction {
            entry.fraction = min(max(fraction, 0), 1)
        }
        activity[id] = entry
        publish()
        updateBatchProgress()
    }

    // The closures below are built outside the actor so that nothing in them is isolated to it:
    // PhotoKit, the link and the encoder call them on their own queues.

    private static func bytesReporter(_ runner: JobRunner, _ id: UUID) -> @Sendable (Int64, Int64) -> Void {
        let mailbox = ProgressMailbox()
        return { done, total in
            if mailbox.post(done: done, total: total) {
                Task { await runner.collect(id, from: mailbox) }
            }
        }
    }

    private static func downloadReporter(_ runner: JobRunner, _ id: UUID, total: Int64) -> @Sendable (Int64) -> Void {
        let mailbox = ProgressMailbox()
        return { done in
            if mailbox.post(done: done, total: total) {
                Task { await runner.collect(id, from: mailbox) }
            }
        }
    }

    private static func fractionReporter(_ runner: JobRunner, _ id: UUID) -> @Sendable (Double) -> Void {
        let mailbox = ProgressMailbox()
        return { fraction in
            if mailbox.post(fraction: fraction) {
                Task { await runner.collect(id, from: mailbox) }
            }
        }
    }

    private static func launchHandler(_ runner: JobRunner, identifier: String) -> @Sendable (BGTask) -> Void {
        { task in
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let box = ContinuedTask(continued)
            Task { await runner.batchLaunched(box, identifier: identifier) }
        }
    }

    private static func expirationHandler(_ runner: JobRunner, identifier: String) -> @Sendable () -> Void {
        {
            Task { await runner.batchExpired(identifier) }
        }
    }

    private func stored(_ id: UUID) throws -> Job {
        guard let job = try database.jobs().first(where: { $0.id == id }) else {
            throw GalleryDatabaseError.jobNotFound(id)
        }
        return job
    }

    private func hasLiveJob(_ localIdentifier: String, _ role: RenditionRole) throws -> Bool {
        try database.jobs(in: Self.liveStates).contains { $0.photosLocalIdentifier == localIdentifier && $0.role == role }
    }

    private func forget(_ id: UUID) {
        originals[id] = nil
        reports[id] = nil
        phoneEncoders[id] = nil
        converting.remove(id)
        waitingForForeground.remove(id)
        activity[id] = nil
        progressStoredAt[id] = nil
    }

    private func stagedResult(_ id: UUID, fileExtension: String) -> URL {
        jobsFolder.appendingPathComponent(id.uuidString, isDirectory: true)
            .appendingPathComponent("result.\(fileExtension)")
    }

    private func removeStaging(_ id: UUID) {
        try? FileManager.default.removeItem(at: jobsFolder.appendingPathComponent(id.uuidString, isDirectory: true))
    }

    /// Folders of jobs that are finished or gone. A live job's folder may hold a resumable download.
    private func removeOrphanedStaging() {
        let fileManager = FileManager.default
        guard let live = try? database.jobs(in: Self.liveStates),
              let folders = try? fileManager.contentsOfDirectory(at: jobsFolder, includingPropertiesForKeys: nil)
        else { return }
        let keep = Set(live.map(\.id))
        for folder in folders {
            if let id = UUID(uuidString: folder.lastPathComponent), keep.contains(id) { continue }
            try? fileManager.removeItem(at: folder)
        }
    }

    private func freeBytes() -> Int64? {
        // Resource values are cached on the URL, and nothing clears the cache on the actor's threads.
        var folder = URL(fileURLWithPath: staging.path, isDirectory: true)
        folder.removeAllCachedResourceValues()
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private func currentGate() async -> GateDecision {
        let inputs = await SystemSignals.gateInputs()
        return ConversionGate.phoneConversion(thermal: inputs.thermal, batteryLevel: inputs.batteryLevel,
                                              isCharging: inputs.isCharging, lowPowerMode: inputs.lowPowerMode)
    }

    private static func asset(for job: Job) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [job.photosLocalIdentifier], options: nil).firstObject
    }

    private static func reasonToSkip(_ asset: PHAsset, role: RenditionRole) async -> String? {
        do {
            let video = try await OriginalReader.avAsset(for: asset, role: role)
            let tracks = try await OriginalReader.tracks(of: video)
            let verdict = ConvertibilityRule.evaluate(subtypes: OriginalReader.subtypes(of: asset), tracks: tracks)
            if case .special(let reason) = verdict { return reason }
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Hashes every byte Photos hands over, off the actor.
    private static func readOriginal(asset: PHAsset, role: RenditionRole,
                                     progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> Original {
        guard let resource = OriginalReader.resource(for: asset, role: role) else {
            throw OriginalReadError.noResource
        }
        let expected = OriginalReader.fileSize(of: resource) ?? 0
        var hasher = SHA256Stream()
        var read: Int64 = 0
        for try await piece in OriginalReader.chunks(of: resource) {
            try Task.checkCancellation()
            hasher.update(piece)
            read += Int64(piece.count)
            progress(read, max(expected, read))
        }
        try Task.checkCancellation()
        guard read > 0 else { throw OriginalReadError.unavailable }
        if expected > 0, read != expected {
            throw JobRunnerError.sizeChanged(expected: expected, read: read)
        }
        return Original(sha256: hasher.finalizeHex(), size: read)
    }

    private static func fileSize(at url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func encoderName(_ report: RemoteJobStatus?) -> String {
        guard let encoder = report?.encoder, !encoder.isEmpty else { return "PC AV1" }
        guard let quality = report?.quality else { return encoder }
        return "\(encoder) q=\(quality)"
    }

    private static func remoteNote(_ status: RemoteJobStatus, pcName: String) -> String {
        switch status.state {
        case "receiving", "queued": return "Waiting its turn on \(pcName)"
        case "scoring": return "\(pcName) is checking the quality"
        default: return "Converting on \(pcName)"
        }
    }

    private static func failure(of status: RemoteJobStatus) -> Error {
        let reason = (status.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let code = status.errorCode {
            if lostWorkCodes.contains(code) {
                return HelperError.unknownJob
            }
            if code == "backup_failed" {
                return JobRunnerError.backupFailed(reason.isEmpty ? "no reason given" : reason)
            }
        }
        if status.isUnsupported {
            // With the error code the message may not carry the old "unsupported:" prefix.
            let prefix = "unsupported:"
            let detail = (reason.hasPrefix(prefix) ? String(reason.dropFirst(prefix.count)) : reason)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return JobRunnerError.leftUntouched(detail.isEmpty ? "the PC cannot convert this video" : detail)
        }
        if status.errorCode == nil, helperLostWork.contains(reason) {
            return HelperError.unknownJob
        }
        return JobRunnerError.pcFailed(reason.isEmpty ? "no reason given" : reason)
    }
}

/// Takes progress from whatever thread reports it and lets a report through a few times a second.
/// The runner reads only the latest values, so a late or reordered delivery does no harm.
private final class ProgressMailbox: @unchecked Sendable {
    struct Reading {
        var done: Int64?
        var total: Int64?
        var fraction: Double?
    }

    private static let interval: TimeInterval = 0.3

    private let lock = NSLock()
    private var reading = Reading()
    private var lastPassed: TimeInterval = 0

    func post(done: Int64, total: Int64) -> Bool {
        update { reading in
            reading.done = done
            reading.total = total
        }
    }

    func post(fraction: Double) -> Bool {
        update { reading in
            reading.fraction = fraction
        }
    }

    func latest() -> Reading {
        lock.lock()
        defer { lock.unlock() }
        return reading
    }

    private func update(_ change: (inout Reading) -> Void) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        change(&reading)
        guard now - lastPassed >= Self.interval else { return false }
        lastPassed = now
        return true
    }
}

/// Carries the system's task object to the runner; BackgroundTasks does not mark it Sendable.
private final class ContinuedTask: @unchecked Sendable {
    let task: BGContinuedProcessingTask

    init(_ task: BGContinuedProcessingTask) {
        self.task = task
    }
}

private struct GateInputs: Sendable {
    var thermal: ThermalLevel
    var batteryLevel: Double
    var isCharging: Bool
    var lowPowerMode: Bool
}

/// UIKit's side of the runner: app lifecycle, heat and power. All of it on the main actor.
@MainActor
private enum SystemSignals {
    private static var observers: [NSObjectProtocol] = []
    private static var lifecycleCount = 0

    static func isInForeground() -> Bool {
        UIApplication.shared.applicationState != .background
    }

    static func observe(_ runner: JobRunner) {
        guard observers.isEmpty else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                            queue: .main, using: lifecycle(runner, foreground: false)))
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                            queue: .main, using: lifecycle(runner, foreground: true)))
        let conditions: [Notification.Name] = [
            ProcessInfo.thermalStateDidChangeNotification,
            .NSProcessInfoPowerStateDidChange,
            UIDevice.batteryStateDidChangeNotification,
            UIDevice.batteryLevelDidChangeNotification,
        ]
        for name in conditions {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main,
                                                using: conditionsChanged(runner)))
        }
    }

    static func gateInputs() -> GateInputs {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let thermal: ThermalLevel
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .serious
        }
        return GateInputs(thermal: thermal, batteryLevel: Double(device.batteryLevel),
                          isCharging: device.batteryState == .charging || device.batteryState == .full,
                          lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    /// Numbered on the main queue, where they arrive in order, because the hops to the runner may not.
    private static func lifecycle(_ runner: JobRunner, foreground: Bool) -> @Sendable (Notification) -> Void {
        { _ in
            let count = MainActor.assumeIsolated { () -> Int in
                lifecycleCount += 1
                return lifecycleCount
            }
            Task { await runner.appMoved(toForeground: foreground, count: count) }
        }
    }

    private static func conditionsChanged(_ runner: JobRunner) -> @Sendable (Notification) -> Void {
        { _ in
            Task { await runner.conditionsChanged() }
        }
    }
}
