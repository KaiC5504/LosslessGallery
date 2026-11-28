import SwiftUI

/// Play, a plain progress bar and mute in one glass capsule. Dragging anywhere on the bar
/// scrubs; the bar thickens and the time shows while it does.
struct PlaybackBar: View {
    @ObservedObject var page: PagePlayer
    @ObservedObject var viewer: ViewerModel

    @State private var scrubFraction: Double?

    var body: some View {
        HStack(spacing: 4) {
            Button {
                viewer.togglePlayback()
            } label: {
                Image(systemName: page.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: ViewerLayout.capsuleHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(page.isPlaying ? "Pause" : "Play")

            track

            Button {
                viewer.setMuted(!viewer.isMuted)
            } label: {
                Image(systemName: viewer.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: ViewerLayout.capsuleHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(viewer.isMuted ? "Unmute" : "Mute")
        }
        .padding(.horizontal, 6)
        .frame(height: ViewerLayout.capsuleHeight)
        .glassEffect(.regular, in: .capsule)
        .overlay(alignment: .top) {
            if let scrubFraction {
                Text("\(DurationText.format(scrubFraction * page.duration)) / \(DurationText.format(page.duration))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(.regular, in: .capsule)
                    .offset(y: -36)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
    }

    private var playedFraction: Double {
        guard page.duration > 0 else { return 0 }
        return min(max(page.time / page.duration, 0), 1)
    }

    private var track: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let fraction = scrubFraction ?? playedFraction
            let thickness: CGFloat = scrubFraction == nil ? 6 : 10
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.3))
                Capsule()
                    .fill(Color.white)
                    .frame(width: width * fraction)
            }
            .frame(height: thickness)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if scrubFraction == nil {
                            page.beginScrubbing()
                        }
                        let fraction = min(max(value.location.x / width, 0), 1)
                        scrubFraction = fraction
                        page.scrub(to: fraction * page.duration)
                    }
                    .onEnded { _ in
                        page.endScrubbing()
                        scrubFraction = nil
                    }
            )
        }
        .frame(height: ViewerLayout.capsuleHeight)
        .animation(.easeOut(duration: 0.15), value: scrubFraction == nil)
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue("\(DurationText.format(page.time)) of \(DurationText.format(page.duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                viewer.skip(by: 10)
            case .decrement:
                viewer.skip(by: -10)
            @unknown default:
                break
            }
        }
    }
}
