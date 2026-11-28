import AVFoundation
import Combine
import Photos
import UIKit
import GalleryCore

/// One page's player. It can hold a loaded item (attached) or only its poster (detached), and
/// remembers where the owner stopped so a detached page comes back at the same frame.
@MainActor
final class PagePlayer: ObservableObject {
    enum Status: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    let id: LibraryEntry.ID
    let player = AVPlayer()

    @Published private(set) var status = Status.idle
    @Published private(set) var poster: UIImage?
    @Published private(set) var aspect: CGFloat
    @Published private(set) var time: Double = 0
    @Published private(set) var duration: Double
    @Published private(set) var isPlaying = false

    var speed: Double = 1 {
        didSet {
            player.defaultRate = Float(speed)
            if isPlaying, !fast, player.rate != 0 {
                player.rate = Float(speed)
            }
        }
    }
    var loops = false
    var isMuted = false {
        didSet { player.isMuted = isMuted }
    }
    var onEnded: (() -> Void)?

    private static let fastRate: Float = 2

    private let source: PlaybackSource
    private var video: ResolvedVideo?
    /// Bumped by every attach and detach, so a load that finishes late can tell it is stale.
    private var generation = 0
    private var wantsItem = false
    private var playWhenReady = false
    private var resumeAt: Double?
    private var pendingSeek: CMTime?
    private var seeking = false
    private var scrubbing = false
    private var playingBeforeScrub = false
    private var fast = false
    private var playingBeforeFast = false
    private var lastStored: Double = 0
    private var released = false
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var posterTask: Task<Void, Never>?

    init(id: LibraryEntry.ID, source: PlaybackSource, aspect: CGFloat, duration: Double) {
        self.id = id
        self.source = source
        self.aspect = aspect
        self.duration = duration
        // AirPlay would send the video to a device that is not the paired PC.
        player.allowsExternalPlayback = false
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30),
                                                      queue: .main) { [weak self] now in
            MainActor.assumeIsolated {
                self?.tick(now)
            }
        }
    }

    func loadPoster(from thumbnails: ThumbnailProvider, source: ThumbnailSource, pixelSize: CGSize) {
        posterTask?.cancel()
        posterTask = Task { [weak self] in
            switch source {
            case .photo(let asset):
                for await image in thumbnails.photoThumbnails(for: asset, pixelSize: pixelSize) {
                    self?.poster = image
                }
            case .vault(let itemID, let master, let rendition):
                if let image = await thumbnails.vaultThumbnail(itemID: itemID, master: master, rendition: rendition) {
                    self?.poster = image
                }
            case .missing:
                break
            }
        }
    }

    /// Loads the item if it is not loaded yet. `playing: false` never pauses a page that plays.
    func attach(playing: Bool) {
        guard !released else { return }
        if playing {
            playWhenReady = true
        }
        if wantsItem {
            if playing, status == .ready, !isPlaying {
                play()
            }
            return
        }
        if case .failed = status { return }
        wantsItem = true
        generation += 1
        let current = generation
        Task { [weak self] in
            await self?.load(current)
        }
    }

    /// Frees the decoder; the poster shows until the page is attached again.
    func detach() {
        guard wantsItem || player.currentItem != nil else { return }
        if status == .ready, player.currentItem != nil {
            resumeAt = currentSeconds()
            storeResume()
        }
        generation += 1
        wantsItem = false
        playWhenReady = false
        isPlaying = false
        fast = false
        scrubbing = false
        pendingSeek = nil
        player.pause()
        removeEndObserver()
        player.replaceCurrentItem(with: nil)
        if status == .ready || status == .loading {
            status = .idle
        }
    }

    func release() {
        detach()
        released = true
        posterTask?.cancel()
        posterTask = nil
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        video = nil
        onEnded = nil
    }

    func play() {
        guard !released else { return }
        guard status == .ready, player.currentItem != nil else {
            attach(playing: true)
            return
        }
        if duration > 0, currentSeconds() >= duration - 0.05 {
            seek(to: 0)
        }
        isPlaying = true
        fast = false
        player.defaultRate = Float(speed)
        player.play()
    }

    func pause() {
        playWhenReady = false
        player.pause()
        let wasPlaying = isPlaying
        isPlaying = false
        fast = false
        if wasPlaying {
            storeResume()
        }
    }

    /// Frame-accurate. A seek asked for while one is in flight replaces the waiting one rather
    /// than queueing behind it, so the picture keeps up with a scrubbing finger.
    func seek(to seconds: Double) {
        guard status == .ready else { return }
        let target = min(max(seconds, 0), max(duration, 0))
        time = target
        pendingSeek = CMTime(seconds: target, preferredTimescale: 90_000)
        guard !seeking else { return }
        seeking = true
        Task { [weak self] in
            await self?.drainSeeks()
        }
    }

    func beginScrubbing() {
        guard status == .ready, !scrubbing else { return }
        scrubbing = true
        playingBeforeScrub = isPlaying
        player.pause()
    }

    func scrub(to seconds: Double) {
        guard scrubbing else { return }
        seek(to: seconds)
    }

    func endScrubbing() {
        guard scrubbing else { return }
        scrubbing = false
        if playingBeforeScrub, player.currentItem != nil {
            player.play()
        } else {
            storeResume()
        }
    }

    func step(by count: Int) {
        guard status == .ready, let item = player.currentItem else { return }
        pause()
        guard count > 0 ? item.canStepForward : item.canStepBackward else { return }
        item.step(byCount: count)
    }

    /// Press and hold: twice the speed until released, then back to what it was doing.
    func beginFast() {
        guard status == .ready, !fast else { return }
        playingBeforeFast = isPlaying
        fast = true
        isPlaying = true
        player.rate = Self.fastRate
    }

    func endFast() {
        guard fast else { return }
        fast = false
        if playingBeforeFast {
            player.rate = Float(speed)
        } else {
            pause()
        }
    }

    /// Kept per entry so a long video opens where the owner stopped, on any later visit.
    func storeResume() {
        guard status == .ready, duration > 0 else { return }
        let position = currentSeconds()
        lastStored = position
        if let value = PlaybackResume.positionToStore(position: position, duration: duration) {
            UserDefaults.standard.set(value, forKey: resumeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: resumeKey)
        }
    }

    private var resumeKey: String {
        "viewer.resume.\(id)"
    }

    private func load(_ attempt: Int) async {
        if video == nil {
            status = .loading
            let result = await VideoLoader.resolve(source)
            guard !released else { return }
            // Kept even when the page was detached meanwhile: the next attach needs it too.
            switch result {
            case .failure(let failure):
                status = .failed(failure.message)
                wantsItem = false
                return
            case .success(let resolved):
                video = resolved
                if let shape = resolved.aspect {
                    aspect = shape
                }
                if let length = resolved.duration {
                    duration = length
                }
            }
        }
        guard attempt == generation, wantsItem, let video else { return }
        status = .loading
        let item = AVPlayerItem(asset: video.asset)
        item.audioMix = video.audioMix
        player.replaceCurrentItem(with: item)
        observeEnd(of: item)
        let ready = await becomesReady(item)
        guard attempt == generation, player.currentItem === item else { return }
        guard ready else {
            status = .failed("This video can't be played on this iPhone.")
            wantsItem = false
            return
        }
        let length = item.duration.seconds
        if length.isFinite, length > 0 {
            duration = length
        }
        let start = resumeAt ?? UserDefaults.standard.object(forKey: resumeKey) as? Double
        if let start, start > 0, start < duration {
            time = start
            await seekNow(to: CMTime(seconds: start, preferredTimescale: 90_000))
            guard attempt == generation else { return }
        }
        status = .ready
        if playWhenReady {
            playWhenReady = false
            play()
        }
    }

    /// Polled rather than observed, so a page released while loading leaves nothing waiting.
    private func becomesReady(_ item: AVPlayerItem) async -> Bool {
        while !Task.isCancelled, player.currentItem === item {
            switch item.status {
            case .readyToPlay:
                return true
            case .failed:
                return false
            default:
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        return false
    }

    private func drainSeeks() async {
        while let target = pendingSeek, !released, player.currentItem != nil {
            pendingSeek = nil
            await seekNow(to: target)
        }
        pendingSeek = nil
        seeking = false
    }

    private func seekNow(to target: CMTime) async {
        let player = self.player
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                continuation.resume()
            }
        }
    }

    private func tick(_ now: CMTime) {
        guard player.currentItem != nil, !scrubbing, !seeking else { return }
        let seconds = now.seconds
        if seconds.isFinite {
            time = seconds
        }
        // The system pauses by itself for a call, another app's audio or headphones pulled out.
        if isPlaying, player.timeControlStatus == .paused {
            isPlaying = false
            fast = false
            storeResume()
        } else if isPlaying, abs(time - lastStored) >= 5 {
            storeResume()
        }
    }

    private func observeEnd(of item: AVPlayerItem) {
        removeEndObserver()
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reachedEnd()
            }
        }
    }

    private func removeEndObserver() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    private func reachedEnd() {
        if loops {
            seek(to: 0)
            isPlaying = true
            player.play()
            return
        }
        isPlaying = false
        fast = false
        resumeAt = nil
        UserDefaults.standard.removeObject(forKey: resumeKey)
        onEnded?()
    }

    private func currentSeconds() -> Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : time
    }
}

private struct ResolvedVideo {
    let asset: AVAsset
    let audioMix: AVAudioMix?
    let aspect: CGFloat?
    let duration: Double?
}

private struct ViewerFailure: Error {
    let message: String
}

private enum VideoLoader {
    static func resolve(_ source: PlaybackSource) async -> Result<ResolvedVideo, ViewerFailure> {
        let asset: AVAsset
        var audioMix: AVAudioMix?
        switch source {
        case .file(let url):
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failure(ViewerFailure(message: "The video file is missing from the vault."))
            }
            asset = AVURLAsset(url: url)
        case .photos(let photo):
            switch await photosVideo(photo) {
            case .success(let found):
                asset = found.asset
                audioMix = found.audioMix
            case .failure(let failure):
                return .failure(failure)
            }
        case .unavailable(let reason):
            return .failure(ViewerFailure(message: reason))
        }

        var aspect: CGFloat?
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let shape = try? await track.load(.naturalSize, .preferredTransform) {
            let shown = CGRect(origin: .zero, size: shape.0).applying(shape.1)
            if shown.width > 0, shown.height > 0 {
                aspect = abs(shown.width / shown.height)
            }
        }
        var duration: Double?
        if let length = try? await asset.load(.duration), length.seconds.isFinite, length.seconds > 0 {
            duration = length.seconds
        }
        return .success(ResolvedVideo(asset: asset, audioMix: audioMix, aspect: aspect, duration: duration))
    }

    /// The current version, as Photos shows it (edits and slow motion included), and never from
    /// iCloud: the audio mix carries slow motion's volume ramps.
    private static func photosVideo(_ photo: PHAsset) async -> Result<(asset: AVAsset, audioMix: AVAudioMix?), ViewerFailure> {
        let options = PHVideoRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = false
        return await withCheckedContinuation { continuation in
            _ = PHImageManager.default().requestAVAsset(forVideo: photo, options: options) { video, audioMix, info in
                if let video {
                    continuation.resume(returning: .success((asset: video, audioMix: audioMix)))
                } else if (info?[PHImageResultIsInCloudKey] as? Bool) == true || needsDownload(info?[PHImageErrorKey] as? Error) {
                    continuation.resume(returning: .failure(ViewerFailure(
                        message: "This video is in iCloud, not on this iPhone. Lossless Gallery never downloads.")))
                } else {
                    continuation.resume(returning: .failure(ViewerFailure(message: "Photos did not hand over this video.")))
                }
            }
        }
    }

    private static func needsDownload(_ error: Error?) -> Bool {
        guard let error else { return false }
        return (OriginalReader.readable(error) as? OriginalReadError) == .notOnDevice
    }
}
