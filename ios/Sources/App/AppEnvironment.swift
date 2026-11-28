import Combine
import Foundation
import GalleryCore
import GalleryStore

@MainActor
final class AppEnvironment: ObservableObject {
    let layout: VaultLayout
    let database: GalleryDatabase
    let photos: PhotoLibrary
    let vault: VaultWriter
    let thumbnails: ThumbnailProvider
    let library: LibraryModel
    let pairing: PairingStore
    let staging: URL
    let verifier: Verifier
    let finisher: ConversionFinisher
    let jobFeed: JobFeed
    let jobRunner: JobRunner
    let vaultHealth: VaultHealth

    private var started = false

    init() throws {
        let folders = try AppFolders.prepare()
        let layout = VaultLayout(root: folders.vault)
        let database = try GalleryDatabase(url: folders.database)
        let photos = PhotoLibrary()
        let vault = VaultWriter(layout: layout, database: database, stagingRoot: folders.staging,
                                importStaging: folders.importStaging)
        let pairing = PairingStore()
        let verifier = Verifier()
        let finisher = ConversionFinisher(vault: vault, verifier: verifier)
        let jobFeed = JobFeed()
        self.layout = layout
        self.database = database
        self.photos = photos
        self.vault = vault
        thumbnails = ThumbnailProvider(folder: folders.thumbnails)
        library = LibraryModel(photos: photos, database: database, layout: layout)
        self.pairing = pairing
        staging = folders.staging
        self.verifier = verifier
        self.finisher = finisher
        self.jobFeed = jobFeed
        jobRunner = JobRunner(database: database, finisher: finisher, pairing: pairing, feed: jobFeed,
                              staging: folders.staging)
        vaultHealth = VaultHealth(layout: layout, database: database)
    }

    /// Resumes the job queue and checks the vault. Safe to call from every window that appears;
    /// only the first call does anything.
    func start() {
        guard !started else { return }
        started = true
        let runner = jobRunner
        let health = vaultHealth
        Task {
            await runner.launch()
        }
        Task {
            await health.scan()
        }
    }
}

/// The vault is the owner's data and the backup is copying it by hand; the index and staging
/// can be rebuilt or thrown away. None of the three belongs in an iCloud or computer backup.
struct AppFolders {
    let vault: URL
    let staging: URL
    /// Imports are never resumed, so whatever a crash left here is deleted on launch. The rest of
    /// Staging is not: it can hold resumable downloads and a master set aside mid-replace.
    let importStaging: URL
    let database: URL
    /// Created on first write: the system may empty Caches at any time.
    let thumbnails: URL

    static func prepare() throws -> AppFolders {
        let fileManager = FileManager.default
        let documents = try fileManager.url(for: .documentDirectory, in: .userDomainMask,
                                            appropriateFor: nil, create: true)
        let support = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                          appropriateFor: nil, create: true)
        let caches = try fileManager.url(for: .cachesDirectory, in: .userDomainMask,
                                         appropriateFor: nil, create: true)
        let index = support.appendingPathComponent("Index", isDirectory: true)
        let staging = support.appendingPathComponent("Staging", isDirectory: true)
        let folders = AppFolders(
            vault: documents.appendingPathComponent("Vault", isDirectory: true),
            staging: staging,
            importStaging: staging.appendingPathComponent("import", isDirectory: true),
            database: index.appendingPathComponent("gallery.sqlite"),
            thumbnails: caches.appendingPathComponent("Thumbnails", isDirectory: true))
        try makeDirectoryExcludedFromBackup(folders.vault)
        try makeDirectoryExcludedFromBackup(folders.staging)
        try makeDirectoryExcludedFromBackup(index)
        try fileManager.createDirectory(at: folders.importStaging, withIntermediateDirectories: true)
        // A leftover that cannot be deleted must not keep the app from opening.
        let leftovers = (try? fileManager.contentsOfDirectory(at: folders.importStaging,
                                                              includingPropertiesForKeys: nil)) ?? []
        for leftover in leftovers {
            try? fileManager.removeItem(at: leftover)
        }
        return folders
    }

    /// Creates the folder if it is missing (the owner can delete it in Files) and marks it, which
    /// covers everything inside it.
    static func makeDirectoryExcludedFromBackup(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}
