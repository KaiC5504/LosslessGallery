import SwiftUI
import UIKit
import Photos

enum VaultWarning {
    static let text = "Everything you convert lives only inside this app. Deleting the app deletes your library. There is no cloud backup."
}

/// Shown once: the warning, then the request for Photos access. What follows a refusal is
/// `PhotosAccessView`, which the app shows for as long as access is short of full.
struct OnboardingView: View {
    @ObservedObject var photos: PhotoLibrary
    let onFinish: () -> Void
    @State private var asking = false

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "exclamationmark.lock")
                .font(.system(size: 56))
                .foregroundStyle(.orange)
            Text("Before you start")
                .font(.title.bold())
            Text(VaultWarning.text)
                .font(.body)
                .multilineTextAlignment(.center)
            Spacer()
            Button {
                asking = true
                Task {
                    await photos.requestAccess()
                    onFinish()
                }
            } label: {
                Text("I understand")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(asking)
        }
        .padding(24)
    }
}

struct PhotosAccessView: View {
    static let message = "Lossless Gallery needs full access to show your videos and, when you confirm, remove converted originals."

    @ObservedObject var photos: PhotoLibrary
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(Self.message)
                .multilineTextAlignment(.center)
            if photos.status == .notDetermined {
                Button("Allow Access to Photos") {
                    Task { await photos.requestAccess() }
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
    }
}
