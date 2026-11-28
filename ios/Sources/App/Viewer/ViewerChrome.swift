import SwiftUI
import GalleryCore

/// The controls shown over the video: the top bar, the playback capsule, the strip and the
/// bottom bar, all in Liquid Glass as in the iOS 26 Photos viewer.
struct ViewerChrome: View {
    struct Actions {
        let close: () -> Void
        let convert: () -> Void
        let compare: () -> Void
        let trash: () -> Void
    }

    @ObservedObject var viewer: ViewerModel
    let layout: ViewerLayout
    let actions: Actions

    var body: some View {
        ZStack {
            controls
                .opacity(viewer.controlsVisible ? max(0, 1 - viewer.dismissProgress * 3) : 0)
                .allowsHitTesting(viewer.controlsVisible)
                .accessibilityHidden(!viewer.controlsVisible)
                .animation(.easeInOut(duration: 0.25), value: viewer.controlsVisible)
            if viewer.isFastForwarding {
                FastForwardBadge()
                    .padding(.top, ViewerLayout.barInset + ViewerLayout.barHeight + 12)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .animation(.easeInOut(duration: 0.2), value: viewer.isFastForwarding)
    }

    private var controls: some View {
        ZStack {
            VStack(spacing: 0) {
                ViewerTopBar(viewer: viewer, close: actions.close)
                    .padding(.top, ViewerLayout.barInset)
                Spacer(minLength: 0)
                if layout.showsStrip {
                    NeighbourStrip(viewer: viewer)
                        .padding(.bottom, ViewerLayout.gap)
                }
                ViewerBottomBar(viewer: viewer, actions: actions)
                    .padding(.bottom, ViewerLayout.barInset)
            }
            if let page = viewer.currentPage {
                PlaybackBarSlot(page: page, viewer: viewer, layout: layout)
                    .id(page.id)
            }
        }
    }
}

/// Follows the page so the capsule moves with the video once its real shape is known.
private struct PlaybackBarSlot: View {
    @ObservedObject var page: PagePlayer
    let viewer: ViewerModel
    let layout: ViewerLayout

    var body: some View {
        let frame = layout.capsuleFrame(aspect: page.aspect)
        PlaybackBar(page: page, viewer: viewer)
            .frame(width: frame.width, height: frame.height)
            // The layout is in full-screen points; this view starts at the safe area.
            .position(x: frame.midX - layout.safe.leading, y: frame.midY - layout.safe.top)
    }
}

struct ViewerTopBar: View {
    @ObservedObject var viewer: ViewerModel
    let close: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                GlassCircleButton(systemImage: "chevron.left", title: "Back", action: close)
                Spacer(minLength: 0)
                DateCapsule(date: viewer.current?.captureDate)
                Spacer(minLength: 0)
                PlaybackSettingsMenu(viewer: viewer)
            }
        }
        .padding(.horizontal, ViewerLayout.edge)
        .frame(height: ViewerLayout.barHeight)
    }
}

struct ViewerBottomBar: View {
    @ObservedObject var viewer: ViewerModel
    let actions: ViewerChrome.Actions

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                if let url = viewer.shareURL {
                    ShareLink(item: url) {
                        GlassGlyph(systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Share")
                } else {
                    placeholder
                }
                Spacer(minLength: 0)
                centre
                Spacer(minLength: 0)
                if viewer.isConverted {
                    GlassCircleButton(systemImage: "trash", title: "Delete", action: actions.trash)
                        .disabled(viewer.currentIsPending)
                } else {
                    placeholder
                }
            }
        }
        .padding(.horizontal, ViewerLayout.edge)
        .frame(height: ViewerLayout.barHeight)
    }

    /// Keeps the centre capsule centred when a side button is not offered.
    private var placeholder: some View {
        Color.clear
            .frame(width: ViewerLayout.buttonSize, height: ViewerLayout.buttonSize)
            .accessibilityHidden(true)
    }

    private var centre: some View {
        HStack(spacing: 2) {
            if let favorite = viewer.favoriteState {
                capsuleButton(favorite ? "heart.fill" : "heart", title: favorite ? "Remove from Favourites" : "Favourite") {
                    viewer.toggleFavorite()
                }
                .disabled(viewer.currentIsPending)
            }
            capsuleButton("info.circle", title: "Info") {
                viewer.showingInfo = true
            }
            if viewer.convertAsset != nil {
                capsuleButton("arrow.triangle.2.circlepath", title: "Convert", action: actions.convert)
            } else if viewer.compareTarget != nil {
                capsuleButton("rectangle.split.2x1", title: "Compare with the original", action: actions.compare)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: ViewerLayout.buttonSize)
        .glassEffect(.regular, in: .capsule)
    }

    private func capsuleButton(_ systemImage: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .medium))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 48, height: ViewerLayout.buttonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

struct GlassCircleButton: View {
    let systemImage: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            GlassGlyph(systemImage: systemImage)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(title)
    }
}

struct GlassGlyph: View {
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 19, weight: .semibold))
            .frame(width: ViewerLayout.buttonSize, height: ViewerLayout.buttonSize)
            .contentShape(Circle())
    }
}

private struct DateCapsule: View {
    let date: Date?

    var body: some View {
        VStack(spacing: 0) {
            Text(day)
                .font(.headline)
            if let date {
                Text(date.formatted(date: .omitted, time: .shortened))
                    .font(.caption)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 24)
        .frame(height: ViewerLayout.barHeight)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .combine)
    }

    private var day: String {
        guard let date else { return "Unknown date" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return "Today"
        }
        if calendar.isDateInYesterday(date) {
            return "Yesterday"
        }
        if calendar.isDate(date, equalTo: Date(), toGranularity: .year) {
            return date.formatted(.dateTime.day().month(.wide))
        }
        return date.formatted(.dateTime.day().month(.wide).year())
    }
}

private struct FastForwardBadge: View {
    var body: some View {
        Label("2×", systemImage: "forward.fill")
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .accessibilityLabel("Playing at double speed")
    }
}
