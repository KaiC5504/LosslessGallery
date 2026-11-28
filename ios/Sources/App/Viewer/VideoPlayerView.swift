import AVFoundation
import AVKit
import Photos
import SwiftUI

enum PlaybackSource {
    case file(URL)
    case photos(PHAsset)
    case unavailable(String)
}

struct VideoPlayerView: View {
    let source: PlaybackSource

    @State private var player: AVPlayer?
    @State private var failure: String?

    var body: some View {
        ZStack {
            Color.black
            if let player {
                PlayerController(player: player)
            } else if let failure {
                Text(failure)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding()
            } else {
                ProgressView()
                    .tint(.white)
            }
        }
        .task {
            await prepare()
        }
        .onDisappear {
            player?.pause()
        }
    }

    private func prepare() async {
        guard player == nil, failure == nil else { return }
        // Without this the ring/silent switch mutes the video.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        switch source {
        case .file(let url):
            if FileManager.default.fileExists(atPath: url.path) {
                player = AVPlayer(url: url)
            } else {
                failure = "The video file is missing from the vault."
            }
        case .photos(let asset):
            switch await PhotosPlayback.playerItem(for: asset) {
            case .success(let item):
                player = AVPlayer(playerItem: item)
            case .failure(let error):
                failure = error.localizedDescription
            }
        case .unavailable(let reason):
            failure = reason
        }
    }
}

enum PhotosPlaybackError: LocalizedError {
    case notOnDevice
    case unavailable

    var errorDescription: String? {
        switch self {
        case .notOnDevice: return "The original isn't on this iPhone."
        case .unavailable: return "Photos did not hand over this video."
        }
    }
}

enum PhotosPlayback {
    /// Local only: a video that lives in iCloud is reported, never downloaded.
    static func playerItem(for asset: PHAsset) async -> Result<AVPlayerItem, PhotosPlaybackError> {
        let options = PHVideoRequestOptions()
        options.version = .current
        options.deliveryMode = .automatic
        options.isNetworkAccessAllowed = false
        return await withCheckedContinuation { continuation in
            _ = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, info in
                if let item {
                    continuation.resume(returning: .success(item))
                } else if (info?[PHImageResultIsInCloudKey] as? Bool) == true {
                    continuation.resume(returning: .failure(.notOnDevice))
                } else if let error = info?[PHImageErrorKey] as? Error,
                          (OriginalReader.readable(error) as? OriginalReadError) == .notOnDevice {
                    continuation.resume(returning: .failure(.notOnDevice))
                } else {
                    continuation.resume(returning: .failure(.unavailable))
                }
            }
        }
    }
}

private struct PlayerController: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player {
            controller.player = player
        }
    }
}
