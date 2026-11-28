import SwiftUI
import os

@main
struct LosslessGalleryApp: App {
    init() {
        writeReadMeIfMissing()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

// Documents is shown in the Files app, so this is what the owner finds if the vault is
// ever opened without the app. The Created line also proves a reinstall kept the data.
private func writeReadMeIfMissing() {
    let fileManager = FileManager.default
    guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
        return
    }
    let url = documents.appendingPathComponent("READ ME.txt")
    guard !fileManager.fileExists(atPath: url.path) else { return }

    let created = ISO8601DateFormatter().string(from: Date())
    let text = """
        This folder is your Lossless Gallery vault. Do not delete or rename files here.
        Created: \(created)

        """
    do {
        try text.write(to: url, atomically: true, encoding: .utf8)
    } catch {
        Logger(subsystem: "com.kaichuan.losslessgallery", category: "vault")
            .error("Could not write READ ME.txt: \(error.localizedDescription)")
    }
}
