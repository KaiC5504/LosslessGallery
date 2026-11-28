import SwiftUI

struct RootView: View {
    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    }

    var body: some View {
        VStack(spacing: 8) {
            Text("Lossless Gallery")
                .font(.largeTitle.bold())
            Text("Build \(build)")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}
