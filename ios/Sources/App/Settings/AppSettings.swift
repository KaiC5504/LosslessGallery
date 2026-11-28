import Foundation
import GalleryCore

/// Backed by `UserDefaults.standard`, which is thread-safe, so the job actors read these
/// directly rather than going through the main actor.
enum AppSettings {
    enum Keys {
        static let verificationPolicy = "verificationPolicy"
        static let defaultRoute = "defaultRoute"
        static let defaultPreset = "defaultPreset"
        static let pendingReclaimBytes = "pendingReclaimBytes"
    }

    static let presets = ["balanced", "smaller"]

    /// The floors sit above the calibration's deliberately bad encode (CRF 58: mean 0.9710,
    /// worst 0.9537, docs/ssim-calibration.md), so no setting lets it pass; at 1.0 no lossy
    /// encode could.
    static let ssimMeanRange: ClosedRange<Double> = 0.975...0.999
    static let ssimWorstRange: ClosedRange<Double> = 0.960...0.999

    static var verificationPolicy: VerificationPolicy {
        get { decodePolicy(defaults.data(forKey: Keys.verificationPolicy)) }
        set { defaults.set(encodePolicy(newValue), forKey: Keys.verificationPolicy) }
    }

    static var defaultRoute: JobRoute {
        get { defaults.string(forKey: Keys.defaultRoute).flatMap(JobRoute.init(rawValue:)) ?? .pcAV1 }
        set { defaults.set(newValue.rawValue, forKey: Keys.defaultRoute) }
    }

    static var defaultPreset: String {
        get {
            guard let stored = defaults.string(forKey: Keys.defaultPreset), presets.contains(stored) else {
                return "balanced"
            }
            return stored
        }
        set { defaults.set(newValue, forKey: Keys.defaultPreset) }
    }

    static var pendingReclaimBytes: Int64 {
        get { Int64(max(0, defaults.integer(forKey: Keys.pendingReclaimBytes))) }
        set { defaults.set(Int(max(0, newValue)), forKey: Keys.pendingReclaimBytes) }
    }

    /// No value, or one this build cannot read, gives the defaults. Thresholds stored outside their
    /// range are pulled back into it; every other field is left as decoded.
    static func decodePolicy(_ data: Data?) -> VerificationPolicy {
        guard let data, var policy = try? JSONDecoder().decode(VerificationPolicy.self, from: data) else {
            return VerificationPolicy()
        }
        policy.ssimMeanMin = clamp(policy.ssimMeanMin, to: ssimMeanRange)
        policy.ssimWorstMin = clamp(policy.ssimWorstMin, to: ssimWorstRange)
        return policy
    }

    static func encodePolicy(_ policy: VerificationPolicy) -> Data? {
        try? JSONEncoder().encode(policy)
    }

    private static var defaults: UserDefaults { .standard }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
