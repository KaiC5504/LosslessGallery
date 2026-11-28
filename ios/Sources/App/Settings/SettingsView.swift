import SwiftUI
import UIKit
import Photos

struct SettingsView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var pairingSheet = false

    var body: some View {
        List {
            Section("Photos") {
                PhotosAccessRow(photos: environment.photos)
            }
            Section("PC helper") {
                PairingView(store: environment.pairing) {
                    pairingSheet = true
                }
            }
            ConversionSettingsSection()
            Section {
                NavigationLink("Developer") {
                    DeveloperView()
                }
            }
            AboutSection()
        }
        .navigationTitle("Settings")
        .sheet(isPresented: $pairingSheet) {
            PairingScanSheet(store: environment.pairing)
        }
    }
}

private struct PhotosAccessRow: View {
    @ObservedObject var photos: PhotoLibrary
    @Environment(\.openURL) private var openURL

    var body: some View {
        LabeledContent("Access", value: accessName)
        if photos.status != .authorized {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            }
        }
    }

    private var accessName: String {
        switch photos.status {
        case .authorized: return "Full"
        case .limited: return "Limited"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        case .notDetermined: return "Not asked yet"
        @unknown default: return "Unknown"
        }
    }
}
