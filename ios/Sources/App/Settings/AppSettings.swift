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

    /// At the bottom a garbled encode is still turned down; at 1.0 no lossy encode could pass.
    static let ssimThresholdRange: ClosedRange<Double> = 0.90...0.999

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

    /// No value, or one this build cannot read, gives the defaults. Thresholds stored outside
    /// `ssimThresholdRange` are pulled back into it.
    static func decodePolicy(_ data: Data?) -> VerificationPolicy {
        guard let data, var policy = try? JSONDecoder().decode(VerificationPolicy.self, from: data) else {
            return VerificationPolicy()
        }
        policy.ssimMeanMin = clampThreshold(policy.ssimMeanMin)
        policy.ssimWorstMin = clampThreshold(policy.ssimWorstMin)
        return policy
    }

    static func encodePolicy(_ policy: VerificationPolicy) -> Data? {
        try? JSONEncoder().encode(policy)
    }

    private static var defaults: UserDefaults { .standard }

    private static func clampThreshold(_ value: Double) -> Double {
        min(max(value, ssimThresholdRange.lowerBound), ssimThresholdRange.upperBound)
    }
}
