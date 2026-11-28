import SwiftUI
import Photos

struct RootView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @AppStorage("onboardingComplete") private var onboardingComplete = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if onboardingComplete {
                MainTabs()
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

private struct MainTabs: View {
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        TabView {
            Tab("Library", systemImage: "square.grid.3x3") {
                NavigationStack {
                    LibraryTab(photos: environment.photos, library: environment.library,
                               thumbnails: environment.thumbnails)
                }
            }
            Tab("Activity", systemImage: "arrow.triangle.2.circlepath") {
                NavigationStack {
                    PlaceholderView(text: "No conversions yet.")
                        .navigationTitle("Activity")
                }
            }
            Tab("Storage", systemImage: "internaldrive") {
                NavigationStack {
                    PlaceholderView(text: "Nothing converted yet.")
                        .navigationTitle("Storage")
                }
            }
            Tab("Settings", systemImage: "gearshape") {
                NavigationStack {
                    SettingsView()
                }
            }
        }
    }
}

private struct LibraryTab: View {
    @ObservedObject var photos: PhotoLibrary
    let library: LibraryModel
    let thumbnails: ThumbnailProvider

    var body: some View {
        if photos.status == .authorized {
            LibraryGridView(model: library, thumbnails: thumbnails)
        } else {
            PhotosAccessView(photos: photos)
                .navigationTitle("Library")
        }
    }
}

private struct PlaceholderView: View {
    let text: String

    var body: some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
