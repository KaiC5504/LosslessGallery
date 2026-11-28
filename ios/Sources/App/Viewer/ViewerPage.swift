import AVFoundation
import Combine
import UIKit

/// One video: its poster, and the player over it once that has a picture. The content is
/// always laid out for full screen and only ever moved by a transform, so showing the
/// controls and zooming animate on the render server and the video never jumps or re-lays out
/// mid-animation.
final class ViewerPageView: UIView {
    private static let cornerRadius: CGFloat = 28
    private static let maxZoom: CGFloat = 6

    let page: PagePlayer

    private let content = UIView()
    private let posterView = UIImageView()
    private let videoView = VideoLayerView()
    private let message = UILabel()
    private let spinner = UIActivityIndicatorView(style: .large)
    private var subscriptions: Set<AnyCancellable> = []

    private var aspect: CGFloat
    /// Where the video sits while the controls show; nil when it fills the screen.
    private var inset: CGRect?
    private var zoomScale: CGFloat = 1
    private var zoomOffset: CGPoint = .zero
    private var laidOutSize: CGSize?
    private var laidOutAspect: CGFloat?

    var playerLayer: AVPlayerLayer {
        videoView.playerLayer
    }

    var isZoomed: Bool {
        zoomScale > 1.01
    }

    init(page: PagePlayer) {
        self.page = page
        aspect = page.aspect
        super.init(frame: .zero)
        isUserInteractionEnabled = false

        content.backgroundColor = .black
        posterView.contentMode = .scaleAspectFill
        posterView.clipsToBounds = true
        content.addSubview(posterView)
        content.addSubview(videoView)
        addSubview(content)

        message.textColor = .white
        message.font = .preferredFont(forTextStyle: .body)
        message.adjustsFontForContentSizeCategory = true
        message.numberOfLines = 0
        message.textAlignment = .center
        message.isHidden = true
        addSubview(message)
        spinner.color = .white
        spinner.hidesWhenStopped = true
        addSubview(spinner)

        // HDR stays HDR: nothing here sets a video composition or tone maps the layer.
        videoView.playerLayer.videoGravity = .resizeAspect
        videoView.playerLayer.player = page.player

        page.$poster.sink { [weak self] image in
            self?.posterView.image = image
            self?.showStatus(page.status, hasPoster: image != nil)
        }.store(in: &subscriptions)
        page.$status.sink { [weak self] status in
            self?.showStatus(status, hasPoster: self?.posterView.image != nil)
        }.store(in: &subscriptions)
        page.$aspect.sink { [weak self] aspect in
            self?.aspect = aspect
            self?.setNeedsLayout()
        }.store(in: &subscriptions)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        message.frame = bounds.insetBy(dx: 32, dy: 0)
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        guard laidOutSize != bounds.size || laidOutAspect != aspect else { return }
        laidOutSize = bounds.size
        laidOutAspect = aspect
        let fitted = ViewerLayout.fit(aspect: aspect, in: bounds)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.bounds = CGRect(origin: .zero, size: fitted.size)
        content.center = CGPoint(x: fitted.midX, y: fitted.midY)
        posterView.frame = content.bounds
        videoView.frame = content.bounds
        zoomOffset = clamped(zoomOffset)
        content.transform = targetTransform()
        content.layer.cornerRadius = targetRadius()
        content.layer.masksToBounds = inset != nil
        CATransaction.commit()
    }

    /// Showing the controls also undoes any zoom, so the inset video is always the whole frame.
    func setInset(_ rect: CGRect?, animated: Bool) {
        guard rect != inset else { return }
        inset = rect
        if rect != nil {
            zoomScale = 1
            zoomOffset = .zero
        }
        applyTransform(animated: animated)
    }

    func resetZoom(animated: Bool) {
        guard zoomScale != 1 || zoomOffset != .zero else { return }
        zoomScale = 1
        zoomOffset = .zero
        applyTransform(animated: animated)
    }

    func zoom(to scale: CGFloat, around anchor: CGPoint) {
        rescale(by: scale / zoomScale, around: anchor, shift: .zero)
        applyTransform(animated: true)
    }

    func pinch(by factor: CGFloat, around anchor: CGPoint, shift: CGPoint) {
        rescale(by: factor, around: anchor, shift: shift)
        applyTransform(animated: false)
    }

    func pan(by translation: CGPoint) {
        guard isZoomed else { return }
        zoomOffset = clamped(CGPoint(x: zoomOffset.x + translation.x, y: zoomOffset.y + translation.y))
        applyTransform(animated: false)
    }

    /// A pinch that ends barely zoomed snaps back rather than leaving paging locked.
    func settleZoom() {
        if zoomScale < 1.05 {
            resetZoom(animated: true)
        }
    }

    private func showStatus(_ status: PagePlayer.Status, hasPoster: Bool) {
        switch status {
        case .failed(let text):
            message.text = text
            message.isHidden = false
            posterView.alpha = 0.3
            spinner.stopAnimating()
        case .loading where !hasPoster:
            message.isHidden = true
            posterView.alpha = 1
            spinner.startAnimating()
        default:
            message.isHidden = true
            posterView.alpha = 1
            spinner.stopAnimating()
        }
    }

    /// Keeps the content under `anchor` under it while scaling, then moves it by `shift`.
    private func rescale(by factor: CGFloat, around anchor: CGPoint, shift: CGPoint) {
        let newScale = min(max(zoomScale * factor, 1), Self.maxZoom)
        let applied = newScale / zoomScale
        let fromCenter = CGPoint(x: anchor.x - bounds.midX, y: anchor.y - bounds.midY)
        zoomScale = newScale
        zoomOffset = clamped(CGPoint(x: fromCenter.x - (fromCenter.x - zoomOffset.x) * applied + shift.x,
                                     y: fromCenter.y - (fromCenter.y - zoomOffset.y) * applied + shift.y))
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        let fitted = ViewerLayout.fit(aspect: aspect, in: bounds)
        let maxX = max(0, (fitted.width * zoomScale - bounds.width) / 2)
        let maxY = max(0, (fitted.height * zoomScale - bounds.height) / 2)
        return CGPoint(x: min(max(point.x, -maxX), maxX), y: min(max(point.y, -maxY), maxY))
    }

    private func insetGeometry(_ rect: CGRect) -> (scale: CGFloat, shift: CGPoint) {
        let full = ViewerLayout.fit(aspect: aspect, in: bounds)
        let target = ViewerLayout.fit(aspect: aspect, in: rect)
        guard full.width > 0 else { return (1, .zero) }
        return (target.width / full.width, CGPoint(x: target.midX - full.midX, y: target.midY - full.midY))
    }

    private func targetTransform() -> CGAffineTransform {
        if let inset {
            let geometry = insetGeometry(inset)
            return CGAffineTransform(translationX: geometry.shift.x, y: geometry.shift.y)
                .scaledBy(x: geometry.scale, y: geometry.scale)
        }
        return CGAffineTransform(translationX: zoomOffset.x, y: zoomOffset.y).scaledBy(x: zoomScale, y: zoomScale)
    }

    /// The layer is scaled down with the content, so its radius is scaled up to look the same.
    private func targetRadius() -> CGFloat {
        guard let inset else { return 0 }
        let scale = insetGeometry(inset).scale
        return scale > 0 ? Self.cornerRadius / scale : 0
    }

    private func applyTransform(animated: Bool) {
        let transform = targetTransform()
        let radius = targetRadius()
        let rounded = inset != nil
        if rounded {
            content.layer.masksToBounds = true
        }
        guard animated, window != nil else {
            content.transform = transform
            content.layer.cornerRadius = radius
            content.layer.masksToBounds = rounded
            return
        }
        UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.content.transform = transform
            self.content.layer.cornerRadius = radius
        } completion: { _ in
            // Clipping is only needed for the rounded corners.
            if self.inset == nil {
                self.content.layer.masksToBounds = false
            }
        }
    }
}

private final class VideoLayerView: UIView {
    override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    var playerLayer: AVPlayerLayer {
        // layerClass above makes this cast always succeed.
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        return nil
    }
}
