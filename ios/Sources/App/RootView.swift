import SwiftUI
import Photos

struct RootView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @AppStorage("onboardingComplete") private var onboardingComplete = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if onboardingComplete {
                NavigationStack {
                    LibraryStatusView(photos: environment.photos)
                        .navigationTitle("Lossless Gallery")
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                NavigationLink {
                                    SettingsView()
                                } label: {
                                    Label("Settings", systemImage: "gearshape")
                                }
                            }
                        }
                }
            } else {
                OnboardingView(photos: environment.photos) {
                    onboardingComplete = true
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                environment.photos.refreshStatus()
            }
        }
    }
}

private struct LibraryStatusView: View {
    @ObservedObject var photos: PhotoLibrary

    var body: some View {
        if photos.status == .authorized {
            VStack(spacing: 8) {
                Text("\(photos.videos.count) videos in Photos")
                    .font(.title2)
                Text("Build \(SettingsView.build)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        } else {
            PhotosAccessView(photos: photos)
        }
    }
}
