import AVFoundation
import AVKit
import SwiftUI
import UIKit
import GalleryCore

/// The pages and every gesture on them. All recognizers live on one UIKit view so their
/// priorities are explicit: a single tap waits for a double tap to fail, a hold excludes both,
/// and a drag picks paging, closing or panning a zoomed video from its first movement.
struct PlayerSurface: UIViewRepresentable {
    let viewer: ViewerModel
    let slots: [PageSlot]
    let stage: CGRect
    let controlsVisible: Bool

    func makeUIView(context: Context) -> ViewerCanvas {
        ViewerCanvas(viewer: viewer)
    }

    func updateUIView(_ canvas: ViewerCanvas, context: Context) {
        canvas.update(slots: slots, stage: stage, controlsVisible: controlsVisible)
    }
}

final class ViewerCanvas: UIView, UIGestureRecognizerDelegate {
    private enum DragMode {
        case none, paging, dismissing, panningZoom, revealingInfo
    }

    private static let pageGap: CGFloat = 20

    private let viewer: ViewerModel
    private var pageViews: [LibraryEntry.ID: ViewerPageView] = [:]
    private var slots: [PageSlot] = []
    private var stage: CGRect = .zero
    private var controlsVisible = false
    private var pagingOffset: CGFloat = 0
    private var pagingDirection = 0
    private var mode = DragMode.none
    /// Set while a page turn has finished animating and the model has not yet moved.
    private var awaitingPage = false
    private var pinchIgnored = false
    private var lastPinchCentroid: CGPoint?

    private let skipBadge = UIImageView()
    private let singleTap = UITapGestureRecognizer(target: nil, action: nil)
    private let doubleTap = UITapGestureRecognizer(target: nil, action: nil)
    private let pinch = UIPinchGestureRecognizer(target: nil, action: nil)
    private let pan = UIPanGestureRecognizer(target: nil, action: nil)
    private let hold = UILongPressGestureRecognizer(target: nil, action: nil)

    init(viewer: ViewerModel) {
        self.viewer = viewer
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true

        skipBadge.tintColor = .white
        skipBadge.alpha = 0
        skipBadge.layer.shadowColor = UIColor.black.cgColor
        skipBadge.layer.shadowOpacity = 0.45
        skipBadge.layer.shadowRadius = 6
        skipBadge.layer.shadowOffset = .zero
        addSubview(skipBadge)

        singleTap.addTarget(self, action: #selector(tapped(_:)))
        doubleTap.addTarget(self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        singleTap.require(toFail: doubleTap)
        pinch.addTarget(self, action: #selector(pinched(_:)))
        pinch.delegate = self
        pan.addTarget(self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        hold.addTarget(self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.35
        for recognizer in [singleTap, doubleTap, pinch, pan, hold] as [UIGestureRecognizer] {
            addGestureRecognizer(recognizer)
        }
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutPages()
        CATransaction.commit()
    }

    func update(slots: [PageSlot], stage: CGRect, controlsVisible: Bool) {
        let oldCurrent = currentSlot?.page
        let controlsChanged = controlsVisible != self.controlsVisible
        let stageChanged = stage != self.stage
        self.stage = stage
        self.controlsVisible = controlsVisible

        if slots != self.slots {
            self.slots = slots
            let wanted = Set(slots.map(\.page.id))
            for (id, view) in pageViews where !wanted.contains(id) {
                view.removeFromSuperview()
                pageViews[id] = nil
            }
            for slot in slots where pageViews[slot.page.id] == nil {
                let view = ViewerPageView(page: slot.page)
                view.setInset(controlsVisible ? stage : nil, animated: false)
                insertSubview(view, at: 0)
                pageViews[slot.page.id] = view
            }
            let newCurrent = currentSlot?.page
            if oldCurrent !== newCurrent {
                pagingOffset = 0
                awaitingPage = false
                for (id, view) in pageViews where id != newCurrent?.id {
                    view.resetZoom(animated: false)
                }
                viewer.pictureInPicture.bind(to: currentView?.playerLayer)
            }
            layoutPages()
        }

        if controlsChanged || stageChanged {
            for view in pageViews.values {
                view.setInset(controlsVisible ? stage : nil, animated: controlsChanged && window != nil)
            }
        }
    }

    private var currentSlot: PageSlot? {
        slots.first { $0.offset == 0 }
    }

    private var currentView: ViewerPageView? {
        currentSlot.flatMap { pageViews[$0.page.id] }
    }

    private func hasPage(at offset: Int) -> Bool {
        slots.contains { $0.offset == offset }
    }

    private func layoutPages() {
        let step = bounds.width + Self.pageGap
        for slot in slots {
            guard let view = pageViews[slot.page.id] else { continue }
            view.bounds = CGRect(origin: .zero, size: bounds.size)
            view.center = CGPoint(x: bounds.midX + CGFloat(slot.offset) * step + pagingOffset, y: bounds.midY)
        }
    }

    /// Applied here at once rather than waiting for the model's round trip, so a zoom that
    /// starts in the same moment animates from the right place.
    private func hideControlsNow() {
        guard controlsVisible else { return }
        controlsVisible = false
        for view in pageViews.values {
            view.setInset(nil, animated: true)
        }
        viewer.setControls(false)
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        viewer.toggleControls()
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        let x = tap.location(in: self).x
        let third = bounds.width / 3
        if x < third {
            if viewer.skip(by: -10) {
                flashSkip(forward: false)
            }
        } else if x > bounds.width - third {
            if viewer.skip(by: 10) {
                flashSkip(forward: true)
            }
        } else if let view = currentView {
            if view.isZoomed {
                view.resetZoom(animated: true)
            } else {
                hideControlsNow()
                view.zoom(to: 2.5, around: tap.location(in: view))
            }
        }
    }

    @objc private func held(_ press: UILongPressGestureRecognizer) {
        switch press.state {
        case .began:
            viewer.beginFastPlayback()
        case .ended, .cancelled, .failed:
            viewer.endFastPlayback()
        default:
            break
        }
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        guard let view = currentView else { return }
        switch pinch.state {
        case .began, .changed:
            if pinch.state == .began {
                pinchIgnored = mode == .paging || mode == .dismissing || awaitingPage
                if !pinchIgnored {
                    hideControlsNow()
                }
            }
            guard !pinchIgnored else { return }
            let factor = pinch.scale
            pinch.scale = 1
            // With one finger lifted the centroid jumps to the other finger.
            guard pinch.numberOfTouches >= 2 else {
                lastPinchCentroid = nil
                return
            }
            let centroid = pinch.location(in: view)
            let previous = lastPinchCentroid ?? centroid
            lastPinchCentroid = centroid
            view.pinch(by: factor, around: previous,
                       shift: CGPoint(x: centroid.x - previous.x, y: centroid.y - previous.y))
        default:
            lastPinchCentroid = nil
            if !pinchIgnored {
                view.settleZoom()
            }
            pinchIgnored = false
        }
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        let translation = pan.translation(in: self)
        let velocity = pan.velocity(in: self)
        switch pan.state {
        case .began:
            mode = beginMode(velocity: velocity)
            pagingDirection = 0
            if mode == .panningZoom {
                pan.setTranslation(.zero, in: self)
            }
        case .changed:
            switch mode {
            case .paging:
                followPaging(translation.x)
            case .dismissing:
                followDismiss(translation)
            case .panningZoom:
                currentView?.pan(by: translation)
                pan.setTranslation(.zero, in: self)
            case .revealingInfo, .none:
                break
            }
        case .ended, .cancelled, .failed:
            let ended = pan.state == .ended
            switch mode {
            case .paging:
                finishPaging(translation: translation.x, velocity: velocity.x, ended: ended)
            case .dismissing:
                finishDismiss(translation: translation, velocity: velocity, ended: ended)
            case .revealingInfo:
                if ended, translation.y < -50 || velocity.y < -500 {
                    viewer.showingInfo = true
                }
            case .panningZoom, .none:
                break
            }
            mode = .none
        default:
            break
        }
    }

    private func beginMode(velocity: CGPoint) -> DragMode {
        guard !awaitingPage, let view = currentView else { return .none }
        if view.isZoomed {
            return .panningZoom
        }
        if abs(velocity.x) > abs(velocity.y) {
            return .paging
        }
        return velocity.y > 0 ? .dismissing : .revealingInfo
    }

    private func followPaging(_ x: CGFloat) {
        let direction = x < 0 ? 1 : -1
        if x != 0, direction != pagingDirection {
            pagingDirection = direction
            viewer.willPage(toward: direction)
        }
        pagingOffset = hasPage(at: direction) ? x : x * 0.3
        layoutPages()
    }

    private func finishPaging(translation: CGFloat, velocity: CGFloat, ended: Bool) {
        let step = bounds.width + Self.pageGap
        var delta = 0
        if ended {
            if translation < -step * 0.25 || (velocity < -500 && translation < 0), hasPage(at: 1) {
                delta = 1
            } else if translation > step * 0.25 || (velocity > 500 && translation > 0), hasPage(at: -1) {
                delta = -1
            }
        }
        let target = -CGFloat(delta) * step
        let distance = abs(target - pagingOffset)
        let springVelocity = distance > 1 ? min(abs(velocity) / distance, 8) : 0
        if delta != 0 {
            awaitingPage = true
        }
        UIView.animate(withDuration: 0.38, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: springVelocity,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.pagingOffset = target
            self.layoutPages()
        } completion: { _ in
            guard delta != 0 else { return }
            let before = self.viewer.index
            self.viewer.go(to: before + delta)
            if self.viewer.index == before {
                self.awaitingPage = false
                self.pagingOffset = 0
                self.layoutPages()
            }
        }
    }

    private func followDismiss(_ translation: CGPoint) {
        guard let view = currentView, bounds.height > 0 else { return }
        let progress = min(max(translation.y, 0) / (bounds.height * 0.5), 1)
        let scale = 1 - 0.3 * progress
        view.transform = CGAffineTransform(translationX: translation.x, y: translation.y).scaledBy(x: scale, y: scale)
        backgroundColor = UIColor.black.withAlphaComponent(1 - progress)
        viewer.setDismissProgress(progress)
    }

    private func finishDismiss(translation: CGPoint, velocity: CGPoint, ended: Bool) {
        guard let view = currentView else { return }
        if ended, translation.y > 110 || velocity.y > 900 {
            viewer.setDismissProgress(1)
            let away = bounds.height
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseIn]) {
                view.transform = CGAffineTransform(translationX: translation.x, y: away).scaledBy(x: 0.6, y: 0.6)
                self.backgroundColor = .clear
            } completion: { _ in
                self.viewer.close()
            }
        } else {
            viewer.setDismissProgress(0)
            UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                view.transform = .identity
                self.backgroundColor = .black
            }
        }
    }

    private func flashSkip(forward: Bool) {
        let configuration = UIImage.SymbolConfiguration(pointSize: 34, weight: .semibold)
        skipBadge.image = UIImage(systemName: forward ? "goforward.10" : "gobackward.10", withConfiguration: configuration)
        skipBadge.sizeToFit()
        skipBadge.center = CGPoint(x: forward ? bounds.width * 5 / 6 : bounds.width / 6, y: bounds.midY)
        skipBadge.layer.removeAllAnimations()
        skipBadge.alpha = 1
        UIView.animate(withDuration: 0.4, delay: 0.45, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.skipBadge.alpha = 0
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // A zoomed video is panned with one finger while the other is still pinching.
        (gestureRecognizer === pinch && otherGestureRecognizer === pan)
            || (gestureRecognizer === pan && otherGestureRecognizer === pinch)
    }
}

/// Picture in Picture for whichever page is on screen. It needs the audio background mode in
/// the Info.plist to start.
@MainActor
final class PictureInPictureHost: NSObject, AVPictureInPictureControllerDelegate {
    private var controller: AVPictureInPictureController?
    private weak var layer: AVPlayerLayer?

    var isActive: Bool {
        controller?.isPictureInPictureActive ?? false
    }

    func bind(to layer: AVPlayerLayer?) {
        guard layer !== self.layer || (layer == nil && controller != nil) else { return }
        stop()
        self.layer = layer
        guard let layer, AVPictureInPictureController.isPictureInPictureSupported() else {
            controller = nil
            return
        }
        let controller = AVPictureInPictureController(playerLayer: layer)
        controller?.delegate = self
        self.controller = controller
    }

    func start() {
        guard let controller, controller.isPictureInPicturePossible, !controller.isPictureInPictureActive else { return }
        controller.startPictureInPicture()
    }

    func stop() {
        if isActive {
            controller?.stopPictureInPicture()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        // The viewer stays on screen underneath, so there is nothing to restore.
        completionHandler(true)
    }
}
