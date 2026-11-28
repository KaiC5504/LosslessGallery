import Foundation

/// How long each stage of one job took, in seconds; nil for a stage not measured or not on its route.
public struct JobTimes: Codable, Equatable, Sendable {
    public var sentSeconds: Double?
    public var pcSeconds: Double?
    public var broughtBackSeconds: Double?
    public var checkedSeconds: Double?

    public init(sentSeconds: Double? = nil, pcSeconds: Double? = nil, broughtBackSeconds: Double? = nil,
                checkedSeconds: Double? = nil) {
        self.sentSeconds = sentSeconds
        self.pcSeconds = pcSeconds
        self.broughtBackSeconds = broughtBackSeconds
        self.checkedSeconds = checkedSeconds
    }

    /// Each time `newer` knows replaces this one's.
    public func merging(_ newer: JobTimes) -> JobTimes {
        JobTimes(sentSeconds: newer.sentSeconds ?? sentSeconds, pcSeconds: newer.pcSeconds ?? pcSeconds,
                 broughtBackSeconds: newer.broughtBackSeconds ?? broughtBackSeconds,
                 checkedSeconds: newer.checkedSeconds ?? checkedSeconds)
    }

    /// "Sent 32 s · PC 2 min 10 s · Back 20 s · Checked 45 s", with only the stages that are known.
    public var caption: String? {
        let parts = [("Sent", sentSeconds), ("PC", pcSeconds), ("Back", broughtBackSeconds),
                     ("Checked", checkedSeconds)]
            .compactMap { name, seconds in seconds.map { "\(name) \(Self.duration($0))" } }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func duration(_ seconds: Double) -> String {
        let whole = seconds.isFinite ? max(Int(seconds.rounded()), 1) : 1
        if whole < 60 { return "\(whole) s" }
        if whole < 3600 {
            let rest = whole % 60
            return rest == 0 ? "\(whole / 60) min" : "\(whole / 60) min \(rest) s"
        }
        let minutes = (whole % 3600) / 60
        return minutes == 0 ? "\(whole / 3600) h" : "\(whole / 3600) h \(minutes) min"
    }
}

/// The stage times of the most recent jobs, oldest first, as kept on the phone.
public enum JobTimesLog {
    public static let limit = 200

    public struct Entry: Codable, Equatable, Sendable {
        public var id: UUID
        public var times: JobTimes

        public init(id: UUID, times: JobTimes) {
            self.id = id
            self.times = times
        }
    }

    /// Merges `times` into the job's entry and makes it the newest; the oldest entries past `limit` go.
    public static func merging(_ times: JobTimes, for id: UUID, into log: [Entry],
                               limit: Int = JobTimesLog.limit) -> [Entry] {
        var kept = log
        var merged = times
        if let index = kept.firstIndex(where: { $0.id == id }) {
            merged = kept[index].times.merging(times)
            kept.remove(at: index)
        }
        kept.append(Entry(id: id, times: merged))
        return Array(kept.suffix(max(limit, 0)))
    }
}
