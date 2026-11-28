import AVFoundation
import Combine
import Photos
import SwiftUI
import UIKit
import GalleryCore

/// The original from Photos and the converted master on one clock, split by a divider the owner
/// drags. Zoom and pan move both pictures together, so the divider always splits the same pixels.
struct CompareView: View {
    private let asset: PHAsset
    private let rendition: Rendition
    private let master: URL

    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = CompareSession()
    @State private var zoom: CGFloat = 1
    @State private var zoomResets = 0

    init(asset: PHAsset, rendition: Rendition, master: URL) {
        self.asset = asset
        self.rendition = rendition
        self.master = master
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(.white)
        .tint(.white)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        // Pushed onto a navigation stack, the close button below is the only way back, as it is
        // when presented on its own.
        .toolbar(.hidden, for: .navigationBar)
        .task {
            await session.load(asset: asset, rendition: rendition, master: master)
        }
        .onDisappear {
            session.stop()
        }
    }

    private var topBar: some View {
        ZStack {
            Text("Compare")
                .font(.headline)
            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close")
                Spacer()
            }
        }
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private var content: some View {
        switch session.status {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text("Opening both videos…")
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            Text(message)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        case .ready:
            comparison
        }
    }

    private var comparison: some View {
        VStack(spacing: 12) {
            SizeHeader(rendition: rendition)
                .padding(.horizontal)
            CompareCanvas(original: session.original, converted: session.converted,
                          zoomResets: zoomResets) { zoom = $0 }
                .aspectRatio(session.displayAspect ?? renditionAspect, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            PlaybackControls(session: session, zoom: zoom) {
                zoom = 1
                zoomResets += 1
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }

    private var renditionAspect: CGFloat {
        guard rendition.pixelWidth > 0, rendition.pixelHeight > 0 else { return 9.0 / 16.0 }
        return CGFloat(rendition.pixelWidth) / CGFloat(rendition.pixelHeight)
    }
}

private struct SizeHeader: View {
    let rendition: Rendition

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Original")
                    .font(.subheadline.weight(.semibold))
                Text(CompareFormat.bytes(rendition.originalSize))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("Converted")
                    .font(.subheadline.weight(.semibold))
                Text(convertedSize)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    private var convertedSize: String {
        let size = CompareFormat.bytes(rendition.masterSize)
        guard rendition.originalSize > 0 else { return size }
        let share = Double(rendition.masterSize) / Double(rendition.originalSize)
        return "\(size) (\(share.formatted(.percent.precision(.fractionLength(0)))))"
    }
}

private struct PlaybackControls: View {
    @ObservedObject var session: CompareSession
    let zoom: CGFloat
    let resetZoom: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Slider(value: Binding(get: { session.time }, set: { session.scrub(to: $0) }),
                   in: 0...max(session.duration, 0.001),
                   onEditingChanged: { editing in
                       if editing {
                           session.beginScrubbing()
                       } else {
                           session.endScrubbing()
                       }
                   })
                .accessibilityLabel("Position")
            HStack {
                Text(CompareFormat.time(session.time))
                Spacer()
                Text(DurationText.format(session.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            if let notice = session.notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.yellow)
                    .multilineTextAlignment(.center)
            }
            HStack {
                soundButton
                Spacer()
                transport
                Spacer()
                zoomButton
            }
        }
    }

    private var soundButton: some View {
        Button {
            session.soundOn.toggle()
        } label: {
            Image(systemName: session.soundOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(session.soundOn ? "Mute" : "Play the original's sound")
    }

    private var transport: some View {
        HStack(spacing: 32) {
            Button {
                session.step(by: -1)
            } label: {
                Image(systemName: "backward.frame.fill")
            }
            .accessibilityLabel("Previous frame")
            Button {
                session.togglePlayback()
            } label: {
                Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                    .font(.largeTitle)
                    .frame(width: 48, height: 48)
            }
            .accessibilityLabel(session.isPlaying ? "Pause" : "Play")
            Button {
                session.step(by: 1)
            } label: {
                Image(systemName: "forward.frame.fill")
            }
            .accessibilityLabel("Next frame")
        }
        .font(.title2)
    }

    private var zoomButton: some View {
        Button(action: resetZoom) {
            Text(String(format: "%.1f×", zoom))
                .font(.callout.monospacedDigit())
                .frame(minWidth: 44, minHeight: 44)
        }
        .disabled(zoom <= 1)
        .accessibilityLabel(zoom > 1 ? "Reset zoom" : "Not zoomed")
    }
}

private enum CompareFormat {
    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    static func time(_ seconds: Double) -> String {
        let hundredths = seconds.isFinite ? max(0, Int((seconds * 100).rounded(.down))) : 0
        return String(format: "%d:%05.2f", hundredths / 6000, Double(hundredths % 6000) / 100)
    }
}

private struct CompareFailure: Error {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}

/// Frames on a grid from the original's first frame. Seeks aim at the middle of a frame, so a
/// timestamp that differs by a fraction of a millisecond between the two files still puts both
/// players on the same picture.
private struct FrameTimeline {
    var origin: Double
    var step: Double
    /// The shorter of the two videos.
    var end: Double

    var lastFrame: Int {
        // The epsilon keeps a length that is an exact multiple of the step, which floating point
        // lands a hair above, from counting one frame too many.
        max(0, Int(((end - origin) / step - 0.001).rounded(.up)) - 1)
    }

    func frame(at seconds: Double) -> Int {
        guard seconds.isFinite else { return 0 }
        let index = Int(((seconds - origin) / step + 0.001).rounded(.down))
        return min(max(index, 0), lastFrame)
    }

    func seconds(ofFrame index: Int) -> Double {
        origin + Double(index) * step
    }

    func time(ofFrame index: Int) -> CMTime {
        let middle = min(origin + (Double(index) + 0.5) * step, end)
        return CMTime(seconds: max(middle, 0), preferredTimescale: 90_000)
    }
}

/// Two players that only ever start, stop and seek together. Both run on the host clock and start
/// at one shared host time, so neither can drift from the other while they play.
@MainActor
private final class CompareSession: ObservableObject {
    enum Status: Equatable {
        case loading
        case ready
        case failed(String)
    }

    let original = AVPlayer()
    let converted = AVPlayer()

    @Published private(set) var status = Status.loading
    @Published private(set) var isPlaying = false
    @Published private(set) var time: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var displayAspect: CGFloat?
    @Published private(set) var notice: String?
    /// Only the original is ever audible: the same track from both would echo.
    @Published var soundOn = false {
        didSet {
            if soundOn {
                // Without this the ring/silent switch mutes the video.
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            }
            original.isMuted = !soundOn
        }
    }

    private static let maxResyncs = 3

    private var timeline = FrameTimeline(origin: 0, step: 1.0 / 30, end: 0)
    private var resyncs = 0
    private var frame = 0
    private var pendingSeek: CMTime?
    private var seeking = false
    private var playAfterSeek = false
    private var running = false
    private var watchFrom: Double = 0
    private var startGeneration = 0
    private var scrubbing = false
    private var playingBeforeScrub = false
    private var started = false
    private var stopped = false
    private var timeObserver: Any?
    private var endObservers: [NSObjectProtocol] = []

    init() {
        for player in [original, converted] {
            // setRate(_:time:atHostTime:) is refused while the player decides on its own when
            // to start.
            player.automaticallyWaitsToMinimizeStalling = false
            player.sourceClock = CMClockGetHostTimeClock()
            // AirPlay would take one side off this screen and onto another clock.
            player.allowsExternalPlayback = false
            player.actionAtItemEnd = .pause
            player.isMuted = true
        }
    }

    func load(asset: PHAsset, rendition: Rendition, master: URL) async {
        guard !started else { return }
        started = true
        do {
            try await prepare(asset: asset, rendition: rendition, master: master)
        } catch let failure as CompareFailure {
            fail(failure.message)
        } catch {
            fail("The two videos could not be opened.")
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        startGeneration += 1
        isPlaying = false
        running = false
        original.pause()
        converted.pause()
        if let timeObserver {
            original.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        for token in endObservers {
            NotificationCenter.default.removeObserver(token)
        }
        endObservers = []
        original.replaceCurrentItem(with: nil)
        converted.replaceCurrentItem(with: nil)
    }

    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard status == .ready, !stopped, !isPlaying else { return }
        isPlaying = true
        if frame >= timeline.lastFrame {
            seek(toFrame: 0)
        }
        if seeking {
            playAfterSeek = true
        } else {
            start()
        }
    }

    func pause() {
        let wasRunning = running
        isPlaying = false
        running = false
        playAfterSeek = false
        startGeneration += 1
        original.pause()
        converted.pause()
        if wasRunning {
            // The two stop a moment apart; settling both on one frame puts them back together.
            seek(toFrame: timeline.frame(at: original.currentTime().seconds))
        }
    }

    func step(by count: Int) {
        guard status == .ready, !stopped else { return }
        pause()
        seek(toFrame: frame + count)
    }

    func beginScrubbing() {
        guard status == .ready, !stopped, !scrubbing else { return }
        playingBeforeScrub = isPlaying
        pause()
        scrubbing = true
    }

    /// Also reached without beginScrubbing, when VoiceOver adjusts the slider.
    func scrub(to seconds: Double) {
        guard status == .ready, !stopped else { return }
        if isPlaying {
            pause()
        }
        time = seconds
        seek(toFrame: timeline.frame(at: seconds))
    }

    func endScrubbing() {
        guard scrubbing else { return }
        scrubbing = false
        time = timeline.seconds(ofFrame: frame)
        if playingBeforeScrub {
            playingBeforeScrub = false
            play()
        }
    }

    private func prepare(asset: PHAsset, rendition: Rendition, master: URL) async throws {
        guard FileManager.default.fileExists(atPath: master.path) else {
            throw CompareFailure("The converted file is missing from the vault.")
        }
        guard PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: nil).count > 0 else {
            throw CompareFailure("The original is no longer in Photos, so there is nothing to compare it with.")
        }
        let originalAsset: AVAsset
        do {
            originalAsset = try await OriginalReader.avAsset(for: asset, role: rendition.role)
        } catch OriginalReadError.notOnDevice {
            throw CompareFailure("The original is in iCloud, not on this iPhone. Lossless Gallery never downloads, so it can't be compared here.")
        } catch {
            throw CompareFailure("Photos did not hand over the original.")
        }
        let convertedAsset = AVURLAsset(url: master)
        guard !stopped else { return }

        guard let track = try await originalAsset.loadTracks(withMediaType: .video).first else {
            throw CompareFailure("The original has no picture to compare.")
        }
        let (minFrame, nominalRate, range) = try await track.load(.minFrameDuration, .nominalFrameRate, .timeRange)
        let (naturalSize, transform) = try await track.load(.naturalSize, .preferredTransform)
        let originalLength = try await originalAsset.load(.duration).seconds
        let convertedLength: Double
        do {
            convertedLength = try await convertedAsset.load(.duration).seconds
        } catch {
            throw CompareFailure("The converted file can't be read.")
        }
        let end = min(originalLength, convertedLength)
        guard end.isFinite, end > 0 else {
            throw CompareFailure("One of the two videos reports no length.")
        }
        guard !stopped else { return }

        let originalItem = AVPlayerItem(asset: originalAsset)
        let convertedItem = AVPlayerItem(asset: convertedAsset)
        original.replaceCurrentItem(with: originalItem)
        converted.replaceCurrentItem(with: convertedItem)
        guard await Self.becomesReady(originalItem) else {
            throw CompareFailure("The original can't be played on this iPhone.")
        }
        guard await Self.becomesReady(convertedItem) else {
            throw CompareFailure("The converted file can't be played on this iPhone.")
        }
        guard !stopped else { return }

        let firstFrame = range.start.seconds
        timeline = FrameTimeline(origin: firstFrame.isFinite ? max(firstFrame, 0) : 0,
                                 step: Self.frameStep(minimum: minFrame, nominalRate: nominalRate),
                                 end: end)
        duration = end
        let shown = CGRect(origin: .zero, size: naturalSize).applying(transform)
        if shown.width > 0, shown.height > 0 {
            displayAspect = shown.width / shown.height
        }
        await seekBoth(to: timeline.time(ofFrame: 0))
        guard !stopped else { return }
        observe(originalItem, convertedItem)
        status = .ready
    }

    private func fail(_ message: String) {
        guard !stopped else { return }
        original.replaceCurrentItem(with: nil)
        converted.replaceCurrentItem(with: nil)
        status = .failed(message)
    }

    /// The shortest frame, so in variable frame rate video a step never skips a picture; at worst
    /// it shows the same one twice. A tiny minimum from one stray frame falls back to the average
    /// rate instead, and then a step can skip a picture where frames are shorter than average.
    private static func frameStep(minimum: CMTime, nominalRate: Float) -> Double {
        let shortest = minimum.isValid ? minimum.seconds : 0
        if shortest.isFinite, shortest >= 1.0 / 240 {
            return shortest
        }
        if nominalRate > 0 {
            return 1 / Double(nominalRate)
        }
        return 1.0 / 30
    }

    /// Polled rather than observed, so a screen closed while loading leaves nothing waiting.
    private static func becomesReady(_ item: AVPlayerItem) async -> Bool {
        while !Task.isCancelled {
            switch item.status {
            case .readyToPlay:
                return true
            case .failed:
                return false
            default:
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return false
    }

    private func observe(_ items: AVPlayerItem...) {
        timeObserver = original.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30),
                                                        queue: .main) { [weak self] now in
            MainActor.assumeIsolated {
                self?.tick(now)
            }
        }
        for item in items {
            let token = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isPlaying else { return }
                    self.pause()
                }
            }
            endObservers.append(token)
        }
    }

    private func tick(_ now: CMTime) {
        guard running, !stopped else { return }
        if now.seconds.isFinite {
            time = now.seconds
        }
        guard CMClockGetTime(CMClockGetHostTimeClock()).seconds >= watchFrom else { return }
        // The system pauses a player by itself for an interruption or the app leaving the
        // screen, and the other one must not run on alone.
        if original.rate == 0 || converted.rate == 0 {
            pause()
            return
        }
        let drift = abs(original.currentTime().seconds - converted.currentTime().seconds)
        guard drift > timeline.step, now.seconds < timeline.end - 0.5 else { return }
        pause()
        // A decoder that cannot keep up would otherwise restart forever.
        if resyncs < Self.maxResyncs {
            resyncs += 1
            play()
        } else {
            notice = "Playback can't keep up, use the frame controls."
        }
    }

    private func start() {
        startGeneration += 1
        let generation = startGeneration
        let group = DispatchGroup()
        for player in [original, converted] where Self.canPlay(player) {
            group.enter()
            player.preroll(atRate: 1) { _ in
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                self?.startClock(generation)
            }
        }
        // A preroll that never reports back must not leave the screen showing a pause button
        // over a still picture.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                self?.startClock(generation)
            }
        }
    }

    private func startClock(_ generation: Int) {
        guard generation == startGeneration, isPlaying, !running, !stopped else { return }
        guard Self.canPlay(original), Self.canPlay(converted) else {
            isPlaying = false
            return
        }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        // A moment ahead, so both calls are made before the shared start arrives.
        let startAt = CMTimeAdd(now, CMTime(value: 1, timescale: 20))
        original.setRate(1, time: .invalid, atHostTime: startAt)
        converted.setRate(1, time: .invalid, atHostTime: startAt)
        running = true
        watchFrom = startAt.seconds + 0.25
    }

    /// Preroll raises an exception on a player that is not ready, and setRate is held to the same
    /// rule. The player's own status can stay ready after its item is gone, so the item is
    /// checked too.
    private static func canPlay(_ player: AVPlayer) -> Bool {
        player.status == .readyToPlay && player.currentItem?.status == .readyToPlay
    }

    /// A seek asked for while one is in flight replaces the waiting one instead of queueing
    /// behind it, so scrubbing never falls behind the finger.
    private func seek(toFrame index: Int) {
        frame = min(max(index, 0), timeline.lastFrame)
        if !scrubbing {
            time = timeline.seconds(ofFrame: frame)
        }
        pendingSeek = timeline.time(ofFrame: frame)
        guard !seeking else { return }
        seeking = true
        Task {
            await drainSeeks()
        }
    }

    private func drainSeeks() async {
        while let target = pendingSeek, !stopped {
            pendingSeek = nil
            await seekBoth(to: target)
        }
        seeking = false
        if playAfterSeek {
            playAfterSeek = false
            if isPlaying {
                start()
            }
        }
    }

    /// Zero tolerance on both: the nearest keyframe differs between the two files, so any slack
    /// would show two different pictures.
    private func seekBoth(to target: CMTime) async {
        let group = DispatchGroup()
        for player in [original, converted] {
            group.enter()
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                group.leave()
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: .main) {
                continuation.resume()
            }
        }
    }
}

private struct CompareCanvas: UIViewRepresentable {
    let original: AVPlayer
    let converted: AVPlayer
    let zoomResets: Int
    let onZoomChange: (CGFloat) -> Void

    func makeUIView(context: Context) -> CompareCanvasView {
        let view = CompareCanvasView(original: original, converted: converted)
        view.zoomResets = zoomResets
        view.onZoomChange = onZoomChange
        return view
    }

    func updateUIView(_ view: CompareCanvasView, context: Context) {
        view.onZoomChange = onZoomChange
        if view.zoomResets != zoomResets {
            view.zoomResets = zoomResets
            view.resetZoom()
        }
    }
}

/// The converted picture underneath, the original on top clipped at the divider. Both player
/// views always get the same bounds and transform, which is what keeps the split honest.
private final class CompareCanvasView: UIView {
    private static let maxZoom: CGFloat = 8
    /// How near the divider a drag must start, once zoomed, to move it rather than the picture.
    private static let dividerGrab: CGFloat = 44

    var onZoomChange: ((CGFloat) -> Void)?
    var zoomResets = 0

    private let convertedView: PlayerLayerView
    private let originalClip = UIView()
    private let originalView: PlayerLayerView
    private let dividerLine = UIView()
    private let knob = DividerKnob(frame: CGRect(x: 0, y: 0, width: 36, height: 36))
    private let originalChip = PictureChip(text: "Original")
    private let convertedChip = PictureChip(text: "Converted")

    private var divider: CGFloat = 0.5
    private var zoomScale: CGFloat = 1
    private var offset: CGPoint = .zero
    private var reportedZoom: CGFloat = 1
    private var dragMovesDivider = true
    private var lastPinchCentroid: CGPoint?

    init(original: AVPlayer, converted: AVPlayer) {
        originalView = PlayerLayerView(player: original)
        convertedView = PlayerLayerView(player: converted)
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true

        originalClip.clipsToBounds = true
        originalClip.isUserInteractionEnabled = false
        dividerLine.backgroundColor = .white
        dividerLine.isUserInteractionEnabled = false
        dividerLine.layer.shadowColor = UIColor.black.cgColor
        dividerLine.layer.shadowOpacity = 0.5
        dividerLine.layer.shadowRadius = 2
        dividerLine.layer.shadowOffset = .zero

        addSubview(convertedView)
        addSubview(originalClip)
        originalClip.addSubview(originalView)
        addSubview(originalChip)
        addSubview(convertedChip)
        addSubview(dividerLine)
        addSubview(knob)
        knob.onAdjust = { [weak self] change in
            guard let self else { return }
            self.moveDivider(to: self.divider + change)
        }
        updateKnobValue()

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        for recognizer in [pinch, pan, doubleTap] as [UIGestureRecognizer] {
            addGestureRecognizer(recognizer)
        }
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Otherwise the player layers' own sublayers animate to a new size.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyGeometry()
        CATransaction.commit()
    }

    func resetZoom() {
        zoomScale = 1
        offset = .zero
        reportedZoom = 1
        UIView.animate(withDuration: 0.25) {
            self.applyGeometry()
        }
    }

    private func applyGeometry() {
        let size = bounds.size
        offset = clamped(offset)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let transform = CGAffineTransform(translationX: offset.x, y: offset.y)
            .scaledBy(x: zoomScale, y: zoomScale)
        // The clip view sits at the canvas origin, so the same numbers place both pictures.
        for view in [convertedView, originalView] {
            view.bounds = CGRect(origin: .zero, size: size)
            view.center = center
            view.transform = transform
        }
        let pixel = max(traitCollection.displayScale, 1)
        let x = (divider * size.width * pixel).rounded() / pixel
        originalClip.frame = CGRect(x: 0, y: 0, width: x, height: size.height)
        dividerLine.frame = CGRect(x: x - 1, y: 0, width: 2, height: size.height)
        dividerLine.layer.shadowPath = UIBezierPath(rect: dividerLine.bounds).cgPath
        knob.center = CGPoint(x: x, y: size.height / 2)

        // With the divider at an edge the picture alone would not say which version it is.
        let inset: CGFloat = 8
        let originalSize = originalChip.sizeThatFits(.zero)
        let convertedSize = convertedChip.sizeThatFits(.zero)
        originalChip.frame = CGRect(origin: CGPoint(x: inset, y: inset), size: originalSize)
        convertedChip.frame = CGRect(origin: CGPoint(x: size.width - inset - convertedSize.width, y: inset),
                                     size: convertedSize)
        originalChip.isHidden = x < originalSize.width + inset * 2
        convertedChip.isHidden = size.width - x < convertedSize.width + inset * 2
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        let maxX = (zoomScale - 1) * bounds.width / 2
        let maxY = (zoomScale - 1) * bounds.height / 2
        return CGPoint(x: min(max(point.x, -maxX), maxX), y: min(max(point.y, -maxY), maxY))
    }

    /// Keeps the content under `anchor` under it while scaling, then moves it by `shift`.
    private func scaleContent(by factor: CGFloat, around anchor: CGPoint, shift: CGPoint) {
        let newScale = min(max(zoomScale * factor, 1), Self.maxZoom)
        let applied = newScale / zoomScale
        let fromCenter = CGPoint(x: anchor.x - bounds.midX, y: anchor.y - bounds.midY)
        zoomScale = newScale
        offset = clamped(CGPoint(x: fromCenter.x - (fromCenter.x - offset.x) * applied + shift.x,
                                 y: fromCenter.y - (fromCenter.y - offset.y) * applied + shift.y))
    }

    private func moveDivider(to fraction: CGFloat) {
        divider = min(max(fraction, 0), 1)
        updateKnobValue()
        applyGeometry()
    }

    private func updateKnobValue() {
        knob.accessibilityValue = "\(Int((divider * 100).rounded())) percent original"
    }

    private func reportZoom() {
        // Up, so a slight zoom never reads as 1.0× with its reset button disabled.
        let rounded = (zoomScale * 10).rounded(.up) / 10
        guard rounded != reportedZoom else { return }
        reportedZoom = rounded
        onZoomChange?(rounded)
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began, .changed:
            let factor = pinch.scale
            pinch.scale = 1
            // With one finger lifted the centroid jumps to the other finger.
            guard pinch.numberOfTouches >= 2 else {
                lastPinchCentroid = nil
                return
            }
            let centroid = pinch.location(in: self)
            let previous = lastPinchCentroid ?? centroid
            lastPinchCentroid = centroid
            scaleContent(by: factor, around: previous,
                         shift: CGPoint(x: centroid.x - previous.x, y: centroid.y - previous.y))
            applyGeometry()
            reportZoom()
        default:
            lastPinchCentroid = nil
        }
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            let startX = pan.location(in: self).x - pan.translation(in: self).x
            dragMovesDivider = zoomScale <= 1 || abs(startX - divider * bounds.width) <= Self.dividerGrab
            followDrag(pan)
        case .changed:
            followDrag(pan)
        default:
            break
        }
    }

    private func followDrag(_ pan: UIPanGestureRecognizer) {
        if dragMovesDivider {
            guard bounds.width > 0 else { return }
            moveDivider(to: pan.location(in: self).x / bounds.width)
        } else {
            let travelled = pan.translation(in: self)
            pan.setTranslation(.zero, in: self)
            offset = CGPoint(x: offset.x + travelled.x, y: offset.y + travelled.y)
            applyGeometry()
        }
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        if zoomScale > 1 {
            zoomScale = 1
            offset = .zero
        } else {
            scaleContent(by: 3, around: tap.location(in: self), shift: .zero)
        }
        UIView.animate(withDuration: 0.25) {
            self.applyGeometry()
        }
        reportZoom()
    }
}

private final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    init(player: AVPlayer) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        guard let playerLayer = layer as? AVPlayerLayer else { return }
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        return nil
    }
}

private final class PictureChip: UIView {
    private static let padding = UIEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)

    private let label = UILabel()

    init(text: String) {
        super.init(frame: .zero)
        backgroundColor = UIColor.black.withAlphaComponent(0.55)
        layer.cornerRadius = 6
        isUserInteractionEnabled = false
        label.text = text
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .caption1)
        addSubview(label)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let text = label.intrinsicContentSize
        return CGSize(width: ceil(text.width) + Self.padding.left + Self.padding.right,
                      height: ceil(text.height) + Self.padding.top + Self.padding.bottom)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.inset(by: Self.padding)
    }
}

private final class DividerKnob: UIView {
    var onAdjust: ((CGFloat) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .white
        layer.cornerRadius = frame.height / 2
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 4
        layer.shadowOffset = .zero
        layer.shadowPath = UIBezierPath(ovalIn: bounds).cgPath

        let icon = UIImageView(image: UIImage(systemName: "arrow.left.and.right",
                                              withConfiguration: UIImage.SymbolConfiguration(weight: .semibold)))
        icon.tintColor = .black
        icon.contentMode = .scaleAspectFit
        icon.frame = bounds.insetBy(dx: 9, dy: 9)
        addSubview(icon)

        isAccessibilityElement = true
        accessibilityLabel = "Divider"
        accessibilityHint = "The original is left of it, the converted file right of it."
        accessibilityTraits = .adjustable
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func accessibilityIncrement() {
        onAdjust?(0.1)
    }

    override func accessibilityDecrement() {
        onAdjust?(-0.1)
    }
}
