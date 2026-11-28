import Foundation
import GalleryCore

/// The stage times of the last jobs, in a file of their own so that the database needs no
/// migration and an older build still reads it. Losing the file loses nothing but the times.
struct JobTimesStore: Sendable {
    let url: URL

    init(folder: URL) {
        url = folder.appendingPathComponent("JobTimes.json")
    }

    /// Empty when the file is missing or cannot be read.
    func load() -> [JobTimesLog.Entry] {
        guard let data = try? Data(contentsOf: url),
              let log = try? JSONDecoder().decode([JobTimesLog.Entry].self, from: data) else { return [] }
        return Array(log.suffix(JobTimesLog.limit))
    }

    func save(_ log: [JobTimesLog.Entry]) {
        guard let data = try? JSONEncoder().encode(log) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
