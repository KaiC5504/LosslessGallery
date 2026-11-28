import SwiftUI
import UIKit
import GalleryCore

/// Thumbnails of the videos around the current one, which is drawn wider. Tapping one opens
/// it; dragging the strip runs through the list, playing nothing until the finger lifts.
struct NeighbourStrip: View {
    @ObservedObject var viewer: ViewerModel

    private static let width: CGFloat = 20
    private static let currentWidth: CGFloat = 34
    private static let spacing: CGFloat = 2
    private static let currentGap: CGFloat = 6
    private static let reach = 12
    private static let step = width + spacing

    @State private var dragStart: Int?
    @State private var dragOffset: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                ForEach(visible, id: \.entry.id) { item in
                    StripThumbnail(source: viewer.library.thumbnailSource(for: item.entry),
                                   thumbnails: viewer.services.thumbnails)
                        .frame(width: item.index == viewer.index ? Self.currentWidth : Self.width,
                               height: ViewerLayout.stripHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .position(x: proxy.size.width / 2 + Self.offset(item.index - viewer.index) + dragOffset,
                                  y: proxy.size.height / 2)
                        .onTapGesture {
                            viewer.go(to: item.index)
                        }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .gesture(drag)
        }
        .frame(height: ViewerLayout.stripHeight)
        .clipped()
        .animation(dragStart == nil ? Animation.snappy(duration: 0.25) : nil, value: viewer.index)
        .accessibilityElement()
        .accessibilityLabel("Videos")
        .accessibilityValue("\(viewer.index + 1) of \(viewer.entries.count)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                viewer.go(to: viewer.index + 1)
            case .decrement:
                viewer.go(to: viewer.index - 1)
            @unknown default:
                break
            }
        }
    }

    private struct Item {
        let index: Int
        let entry: LibraryEntry
    }

    private var visible: [Item] {
        let entries = viewer.entries
        let low = max(0, viewer.index - Self.reach)
        let high = min(entries.count - 1, viewer.index + Self.reach)
        guard low <= high else { return [] }
        return (low...high).map { Item(index: $0, entry: entries[$0]) }
    }

    private static func offset(_ distance: Int) -> CGFloat {
        guard distance != 0 else { return 0 }
        let first = currentWidth / 2 + currentGap + width / 2
        let magnitude = first + CGFloat(abs(distance) - 1) * step
        return distance > 0 ? magnitude : -magnitude
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                let start = dragStart ?? viewer.index
                if dragStart == nil {
                    dragStart = start
                    viewer.beginBrowsing()
                }
                let wanted = start + Int((-value.translation.width / Self.step).rounded())
                let target = clamped(wanted)
                if target != viewer.index {
                    viewer.go(to: target)
                }
                let residual = value.translation.width + CGFloat(target - start) * Self.step
                // Past either end the strip only gives a little.
                dragOffset = wanted == target ? residual : residual * 0.3
            }
            .onEnded { value in
                let start = dragStart ?? viewer.index
                let target = clamped(start + Int((-value.predictedEndTranslation.width / Self.step).rounded()))
                dragStart = nil
                withAnimation(.snappy(duration: 0.3)) {
                    dragOffset = 0
                    viewer.go(to: target)
                }
                viewer.endBrowsing()
            }
    }

    private func clamped(_ index: Int) -> Int {
        min(max(index, 0), max(viewer.entries.count - 1, 0))
    }
}

private struct StripThumbnail: View {
    private static let pixelSize = CGSize(width: 120, height: 120)

    let source: ThumbnailSource
    let thumbnails: ThumbnailProvider

    @State private var image: UIImage?

    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.15))
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .task(id: source) {
                await load()
            }
    }

    private func load() async {
        switch source {
        case .photo(let asset):
            for await next in thumbnails.photoThumbnails(for: asset, pixelSize: Self.pixelSize) {
                image = next
            }
        case .vault(let itemID, let master, let rendition):
            image = await thumbnails.vaultThumbnail(itemID: itemID, master: master, rendition: rendition)
        case .missing:
            image = nil
        }
    }
}
