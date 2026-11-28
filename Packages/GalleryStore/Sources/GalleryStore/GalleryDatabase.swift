import Foundation
import GRDB
import GalleryCore

public struct ItemRecord: Equatable, Sendable {
    public var sidecar: Sidecar
    public var sidecarRelativePath: String

    public init(sidecar: Sidecar, sidecarRelativePath: String) {
        self.sidecar = sidecar
        self.sidecarRelativePath = sidecarRelativePath
    }
}

public enum GalleryDatabaseError: Error, Equatable {
    case jobNotFound(UUID)
    case invalidValue(column: String, value: String)
}

/// An index over the vault's sidecars plus the conversion job queue. The sidecars stay the
/// record of truth: everything in `item` can be dropped and rebuilt from them.
public final class GalleryDatabase: Sendable {
    private let writer: any DatabaseWriter

    private init(writer: any DatabaseWriter) throws {
        try Self.migrate(writer)
        self.writer = writer
    }

    /// Opens or creates the database in WAL mode and brings its schema up to date.
    public convenience init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try self.init(writer: DatabasePool(path: url.path))
    }

    public static func inMemory() throws -> GalleryDatabase {
        try GalleryDatabase(writer: DatabaseQueue())
    }

    public func upsert(_ sidecar: Sidecar, sidecarRelativePath: String) throws {
        try writer.write { db in
            try Self.upsert(sidecar, sidecarRelativePath: sidecarRelativePath, in: db)
        }
    }

    public func rebuildIndex(from scanned: [ScannedSidecar]) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM item")
            for entry in scanned {
                try Self.upsert(entry.sidecar, sidecarRelativePath: entry.relativePath, in: db)
            }
        }
    }

    /// Adds or refreshes a row for every scanned sidecar and removes nothing, so a row whose
    /// sidecar is gone or unreadable keeps the only remaining copy of its metadata.
    public func mergeIndex(from scanned: [ScannedSidecar]) throws {
        try writer.write { db in
            for entry in scanned {
                try Self.upsert(entry.sidecar, sidecarRelativePath: entry.relativePath, in: db)
            }
        }
    }

    /// Rows `items()` leaves out because their stored sidecar cannot be decoded, for example one
    /// written by a newer version of the app.
    public func undecodableItemCount() throws -> Int {
        try writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT sidecarJSON, sidecarRelativePath FROM item")
            return rows.filter { (try? Self.itemRecord(from: $0)) == nil }.count
        }
    }

    public func delete(itemID: UUID) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [itemID.uuidString])
        }
    }

    /// Skips rows whose stored sidecar cannot be decoded (see `undecodableItemCount()`), so one bad
    /// row does not hide the rest of the library.
    public func items() throws -> [ItemRecord] {
        try writer.read { db in try Self.fetchItems(db, skippingUndecodable: true) }
    }

    /// Unlike `items()`, an undecodable match throws: reporting "not found" would let the caller
    /// create a second item for the same asset.
    public func item(photosLocalIdentifier: String) throws -> ItemRecord? {
        try writer.read { db in
            try Self.fetchItems(db, where: "photosLocalIdentifier = ?",
                                arguments: [photosLocalIdentifier]).first
        }
    }

    /// Skips undecodable rows the same way `items()` does.
    public func observeItems() -> AsyncStream<[ItemRecord]> {
        let observation = ValueObservation.tracking { db in
            try GalleryDatabase.fetchItems(db, skippingUndecodable: true)
        }
        let writer = self.writer
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await records in observation.values(in: writer) {
                        continuation.yield(records)
                    }
                } catch {
                    // An AsyncStream cannot carry an error; ending it is the only signal.
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func enqueue(_ job: Job) throws {
        try writer.write { db in
            let arguments: StatementArguments = [
                job.id.uuidString, job.photosLocalIdentifier, job.role.rawValue, job.route.rawValue,
                job.preset, job.state.rawValue, job.bytesDone, job.bytesTotal, job.originalSHA256,
                job.attempts, job.lastError, job.createdAt, job.updatedAt,
            ]
            try db.execute(sql: """
                INSERT INTO job (\(Self.jobColumns))
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: arguments)
        }
    }

    public func jobs(in states: Set<JobState>? = nil) throws -> [Job] {
        try writer.read { db in try Self.fetchJobs(db, in: states) }
    }

    /// Reads the job, runs the transition, and writes the result in one transaction. An illegal
    /// event throws and leaves the row as it was.
    public func apply(_ event: JobEvent, toJob id: UUID) throws -> Job {
        try writer.write { db -> Job in
            guard let job = try Self.fetchJob(db, id: id) else {
                throw GalleryDatabaseError.jobNotFound(id)
            }
            return try Self.apply(event, to: job, in: db)
        }
    }

    public func updateProgress(job id: UUID, bytesDone: Int64, bytesTotal: Int64) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE job SET bytesDone = ?, bytesTotal = ? WHERE id = ?",
                           arguments: [bytesDone, bytesTotal, id.uuidString])
            guard db.changesCount > 0 else { throw GalleryDatabaseError.jobNotFound(id) }
        }
    }

    public func setOriginalHash(job id: UUID, sha256: String) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE job SET originalSHA256 = ? WHERE id = ?",
                           arguments: [sha256, id.uuidString])
            guard db.changesCount > 0 else { throw GalleryDatabaseError.jobNotFound(id) }
        }
    }

    /// Meant for launch: applies `.interrupted` to every job that had not finished when the app
    /// last stopped and returns them as they are now.
    public func recoverInterruptedJobs() throws -> [Job] {
        try writer.write { db -> [Job] in
            let live = Set(JobState.allCases.filter { !$0.isTerminal })
            return try Self.fetchJobs(db, in: live).map { try Self.apply(.interrupted, to: $0, in: db) }
        }
    }
}

extension GalleryDatabase {
    private static func migrate(_ writer: any DatabaseWriter) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE item (
                    id TEXT NOT NULL PRIMARY KEY,
                    photosLocalIdentifier TEXT,
                    captureDate DATETIME,
                    sidecarRelativePath TEXT NOT NULL,
                    sidecarJSON BLOB NOT NULL
                )
                """)
            try db.execute(sql: "CREATE INDEX item_photosLocalIdentifier ON item (photosLocalIdentifier)")
            try db.execute(sql: "CREATE INDEX item_captureDate ON item (captureDate)")
            try db.execute(sql: """
                CREATE TABLE job (
                    id TEXT NOT NULL PRIMARY KEY,
                    photosLocalIdentifier TEXT NOT NULL,
                    role TEXT NOT NULL,
                    route TEXT NOT NULL,
                    preset TEXT NOT NULL,
                    state TEXT NOT NULL,
                    bytesDone INTEGER NOT NULL,
                    bytesTotal INTEGER NOT NULL,
                    originalSHA256 TEXT,
                    attempts INTEGER NOT NULL,
                    lastError TEXT,
                    createdAt DATETIME NOT NULL,
                    updatedAt DATETIME NOT NULL
                )
                """)
            try db.execute(sql: "CREATE INDEX job_state ON job (state)")
        }
        try migrator.migrate(writer)
    }
}

extension GalleryDatabase {
    private static let jobColumns = """
        id, photosLocalIdentifier, role, route, preset, state, bytesDone, bytesTotal, \
        originalSHA256, attempts, lastError, createdAt, updatedAt
        """

    private static func upsert(_ sidecar: Sidecar, sidecarRelativePath: String, in db: Database) throws {
        let json = try SidecarCodec.encode(sidecar)
        try db.execute(sql: """
            INSERT INTO item (id, photosLocalIdentifier, captureDate, sidecarRelativePath, sidecarJSON)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET
                photosLocalIdentifier = excluded.photosLocalIdentifier,
                captureDate = excluded.captureDate,
                sidecarRelativePath = excluded.sidecarRelativePath,
                sidecarJSON = excluded.sidecarJSON
            """,
            arguments: [sidecar.itemID.uuidString, sidecar.photosLocalIdentifier, sidecar.captureDate,
                        sidecarRelativePath, json])
    }

    private static func fetchItems(
        _ db: Database,
        where condition: String = "1",
        arguments: StatementArguments = StatementArguments(),
        skippingUndecodable: Bool = false
    ) throws -> [ItemRecord] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT sidecarJSON, sidecarRelativePath FROM item
            WHERE \(condition)
            ORDER BY captureDate IS NULL, captureDate DESC, id
            """, arguments: arguments)
        if skippingUndecodable {
            return rows.compactMap { try? itemRecord(from: $0) }
        }
        return try rows.map(itemRecord(from:))
    }

    private static func itemRecord(from row: Row) throws -> ItemRecord {
        let json = try row.decode(Data.self, forColumn: "sidecarJSON")
        let path = try row.decode(String.self, forColumn: "sidecarRelativePath")
        return ItemRecord(sidecar: try SidecarCodec.decode(json), sidecarRelativePath: path)
    }

    private static func fetchJobs(_ db: Database, in states: Set<JobState>?) throws -> [Job] {
        var condition = "1"
        var arguments = StatementArguments()
        if let states {
            guard !states.isEmpty else { return [] }
            let placeholders = states.map { _ in "?" }.joined(separator: ", ")
            condition = "state IN (\(placeholders))"
            arguments = StatementArguments(states.map(\.rawValue))
        }
        // rowid breaks ties between jobs created within the same stored millisecond.
        let rows = try Row.fetchAll(db, sql: """
            SELECT \(jobColumns) FROM job WHERE \(condition) ORDER BY createdAt, rowid
            """, arguments: arguments)
        return try rows.map(job(from:))
    }

    private static func fetchJob(_ db: Database, id: UUID) throws -> Job? {
        let row = try Row.fetchOne(db, sql: "SELECT \(jobColumns) FROM job WHERE id = ?",
                                   arguments: [id.uuidString])
        return try row.map(job(from:))
    }

    private static func apply(_ event: JobEvent, to job: Job, in db: Database) throws -> Job {
        var updated = job
        updated.state = try JobTransition.next(from: job.state, route: job.route, on: event)
        switch event {
        case .error(let message), .verificationFailed(let message):
            updated.lastError = message
        case .retry:
            updated.attempts += 1
            updated.lastError = nil
        default:
            break
        }
        updated.updatedAt = Date()
        try db.execute(
            sql: "UPDATE job SET state = ?, attempts = ?, lastError = ?, updatedAt = ? WHERE id = ?",
            arguments: [updated.state.rawValue, updated.attempts, updated.lastError, updated.updatedAt,
                        job.id.uuidString])
        // Re-read so the caller sees what was stored: dates are kept to the millisecond.
        guard let stored = try fetchJob(db, id: job.id) else {
            throw GalleryDatabaseError.jobNotFound(job.id)
        }
        return stored
    }

    private static func job(from row: Row) throws -> Job {
        func text(_ column: String) throws -> String {
            try row.decode(String.self, forColumn: column)
        }
        func enumValue<T: RawRepresentable>(_ column: String, _ type: T.Type) throws -> T
        where T.RawValue == String {
            let raw = try text(column)
            guard let parsed = T(rawValue: raw) else {
                throw GalleryDatabaseError.invalidValue(column: column, value: raw)
            }
            return parsed
        }
        let rawID = try text("id")
        guard let id = UUID(uuidString: rawID) else {
            throw GalleryDatabaseError.invalidValue(column: "id", value: rawID)
        }
        return Job(
            id: id,
            photosLocalIdentifier: try text("photosLocalIdentifier"),
            role: try enumValue("role", RenditionRole.self),
            route: try enumValue("route", JobRoute.self),
            preset: try text("preset"),
            state: try enumValue("state", JobState.self),
            bytesDone: try row.decode(Int64.self, forColumn: "bytesDone"),
            bytesTotal: try row.decode(Int64.self, forColumn: "bytesTotal"),
            originalSHA256: try row.decode(String?.self, forColumn: "originalSHA256"),
            attempts: try row.decode(Int.self, forColumn: "attempts"),
            lastError: try row.decode(String?.self, forColumn: "lastError"),
            createdAt: try row.decode(Date.self, forColumn: "createdAt"),
            updatedAt: try row.decode(Date.self, forColumn: "updatedAt"))
    }
}
