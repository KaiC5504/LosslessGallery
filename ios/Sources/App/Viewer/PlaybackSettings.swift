import AVKit
import SwiftUI
import GalleryCore

/// The "…" menu: speed, loop, frame step and Picture in Picture.
struct PlaybackSettingsMenu: View {
    @ObservedObject var viewer: ViewerModel

    var body: some View {
        Menu {
            Picker(selection: Binding(get: { viewer.speed }, set: { viewer.setSpeed($0) })) {
                ForEach(PlaybackResume.speeds, id: \.self) { speed in
                    Text(Self.label(for: speed)).tag(speed)
                }
            } label: {
                Label("Speed", systemImage: "gauge.with.dots.needle.67percent")
            }
            .pickerStyle(.menu)
            Toggle(isOn: Binding(get: { viewer.loops }, set: { viewer.setLoops($0) })) {
                Label("Loop", systemImage: "repeat")
            }
            Section {
                Button {
                    viewer.stepFrame(by: -1)
                } label: {
                    Label("Previous Frame", systemImage: "backward.frame")
                }
                Button {
                    viewer.stepFrame(by: 1)
                } label: {
                    Label("Next Frame", systemImage: "forward.frame")
                }
            }
            if AVPictureInPictureController.isPictureInPictureSupported() {
                Button {
                    viewer.startPictureInPicture()
                } label: {
                    Label("Picture in Picture", systemImage: "pip.enter")
                }
            }
        } label: {
            GlassGlyph(systemImage: "ellipsis")
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("More")
    }

    private static func label(for speed: Double) -> String {
        speed == 1 ? "Normal" : speed.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }
}
