import Photos
import SwiftUI
import UIKit
import GalleryCore

/// The full-screen viewer. A tap switches between the video alone on black and the controls
/// laid out as in Photos.
struct ViewerScreen: View {
    private let entries: [LibraryEntry]
    private let start: LibraryEntry.ID
    private let model: LibraryModel

    @EnvironmentObject private var environment: AppEnvironment

    init(entries: [LibraryEntry], start: LibraryEntry.ID, model: LibraryModel) {
        self.entries = entries
        self.start = start
        self.model = model
    }

    var body: some View {
        ViewerContent(entries: entries, start: start, library: model,
                      services: ViewerModel.Services(vault: environment.vault, thumbnails: environment.thumbnails,
                                                     photos: environment.photos))
    }
}

private struct ViewerContent: View {
    @StateObject private var viewer: ViewerModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var converting: ConvertTarget?
    @State private var comparing: CompareTarget?
    @State private var trashPrompt: TrashPrompt?

    init(entries: [LibraryEntry], start: LibraryEntry.ID, library: LibraryModel, services: ViewerModel.Services) {
        _viewer = StateObject(wrappedValue: ViewerModel(entries: entries, start: start, library: library,
                                                        services: services))
    }

    var body: some View {
        GeometryReader { proxy in
            let layout = ViewerLayout(size: proxy.size, safe: proxy.safeAreaInsets)
            ZStack {
                PlayerSurface(viewer: viewer, slots: viewer.window, stage: layout.stage,
                              controlsVisible: viewer.controlsVisible)
                    .ignoresSafeArea()
                    .accessibilityElement()
                    .accessibilityLabel("Video")
                    .accessibilityHint("Shows or hides the controls.")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { viewer.toggleControls() }
                    .accessibilityAction(named: "Close") { viewer.close() }
                ViewerChrome(viewer: viewer, layout: layout, actions: actions)
            }
        }
        .preferredColorScheme(.dark)
        // Lets the library show through while a swipe down fades the viewer out.
        .presentationBackground(.clear)
        .statusBarHidden(!viewer.controlsVisible)
        .persistentSystemOverlays(viewer.controlsVisible ? .automatic : .hidden)
        .sheet(isPresented: $viewer.showingInfo) {
            if let entry = viewer.current {
                InfoPanel(entry: entry, library: viewer.library, photos: viewer.services.photos)
                    .presentationDetents([.medium, .large])
            }
        }
        .sheet(item: $converting) { target in
            ConvertSheet(assets: [target.asset])
        }
        .fullScreenCover(item: $comparing, onDismiss: { viewer.endCompare() }) { target in
            CompareView(asset: target.asset, rendition: target.rendition, master: target.master)
        }
        .confirmationDialog("Delete this video?",
                            isPresented: Binding(get: { trashPrompt != nil },
                                                 set: { if !$0 { trashPrompt = nil } }),
                            titleVisibility: .visible, presenting: trashPrompt) { _ in
            Button("Delete Video", role: .destructive) {
                viewer.trashCurrent()
            }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text(prompt.message)
        }
        .alert("Something went wrong",
               isPresented: Binding(get: { viewer.problem != nil }, set: { if !$0 { viewer.problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(viewer.problem ?? "")
        }
        .onAppear {
            viewer.onClose = { dismiss() }
            viewer.start()
            ViewerOrientation.allowLandscape(true)
        }
        .onDisappear {
            viewer.stop()
            ViewerOrientation.allowLandscape(false)
        }
        .onChange(of: scenePhase) { _, phase in
            viewer.sceneDidChange(phase)
        }
    }

    private var actions: ViewerChrome.Actions {
        ViewerChrome.Actions(
            close: { viewer.close() },
            convert: {
                guard let asset = viewer.convertAsset else { return }
                viewer.pause()
                converting = ConvertTarget(asset: asset)
            },
            compare: {
                guard let target = viewer.compareTarget else { return }
                // Compare decodes two videos of its own, the most this phone runs at once.
                viewer.beginCompare()
                comparing = target
            },
            trash: {
                trashPrompt = viewer.trashPrompt()
            })
    }
}

/// Where the chrome sits and where the video goes while the controls show. Rects are in the
/// full-screen space the player surface draws in.
struct ViewerLayout: Equatable {
    static let barHeight: CGFloat = 48
    static let buttonSize: CGFloat = 44
    static let barInset: CGFloat = 6
    static let edge: CGFloat = 16
    static let gap: CGFloat = 10
    static let stripHeight: CGFloat = 30
    static let capsuleHeight: CGFloat = 44
    static let capsuleEdge: CGFloat = 24

    let bounds: CGRect
    let safe: EdgeInsets
    /// In landscape there is no height to spare for it.
    let showsStrip: Bool

    init(size: CGSize, safe: EdgeInsets) {
        bounds = CGRect(x: 0, y: 0, width: size.width + safe.leading + safe.trailing,
                        height: size.height + safe.top + safe.bottom)
        self.safe = safe
        showsStrip = size.height > size.width
    }

    var stage: CGRect {
        let top = safe.top + Self.barInset + Self.barHeight + Self.gap
        var bottom = bounds.height - safe.bottom - Self.barInset - Self.barHeight - Self.gap
        if showsStrip {
            bottom -= Self.stripHeight + Self.gap
        }
        let left = safe.leading + Self.gap
        let right = bounds.width - safe.trailing - Self.gap
        return CGRect(x: left, y: top, width: max(right - left, 1), height: max(bottom - top, 1))
    }

    /// The playback capsule rests just inside the video's lower edge and runs wider than it.
    func capsuleFrame(aspect: CGFloat) -> CGRect {
        let video = Self.fit(aspect: aspect, in: stage)
        let width = bounds.width - safe.leading - safe.trailing - 2 * Self.capsuleEdge
        return CGRect(x: safe.leading + Self.capsuleEdge, y: video.maxY - 4 - Self.capsuleHeight,
                      width: max(width, 1), height: Self.capsuleHeight)
    }

    static func fit(aspect: CGFloat, in rect: CGRect) -> CGRect {
        guard aspect > 0, rect.width > 0, rect.height > 0 else { return rect }
        var width = rect.width
        var height = width / aspect
        if height > rect.height {
            height = rect.height
            width = height * aspect
        }
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }
}

/// Landscape is allowed only while the viewer is open. For it to have any effect the app
/// delegate must answer `application(_:supportedInterfaceOrientationsFor:)` with `mask` and the
/// Info.plist must list the landscape orientations.
@MainActor
enum ViewerOrientation {
    private(set) static var mask: UIInterfaceOrientationMask = .portrait

    static func allowLandscape(_ allowed: Bool) {
        mask = allowed ? .allButUpsideDown : .portrait
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                var controller = window.rootViewController
                while let current = controller {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = current.presentedViewController
                }
            }
            if !allowed {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            }
        }
    }
}
