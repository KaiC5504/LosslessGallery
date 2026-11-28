import Foundation

public enum ThermalLevel: Int, Sendable {
    case nominal, fair, serious, critical
}

public enum GateDecision: Equatable, Sendable {
    case run
    /// The reason is shown to the owner.
    case pause(String)
}

public enum ConversionGate {
    private static let lowBatteryLevel = 0.20

    /// UIDevice reports -1 until battery monitoring is on; that counts as low so the omission shows up.
    public static func phoneConversion(thermal: ThermalLevel, batteryLevel: Double,
                                       isCharging: Bool, lowPowerMode: Bool) -> GateDecision {
        if thermal.rawValue >= ThermalLevel.serious.rawValue {
            return .pause("Phone is too warm")
        }
        if lowPowerMode {
            return .pause("Low Power Mode is on")
        }
        if !isCharging && batteryLevel < lowBatteryLevel {
            return .pause("Battery below 20%")
        }
        return .run
    }
}

public enum LostJobPolicy {
    public static let maxAttempts = 2

    public static func shouldRetry(attempts: Int) -> Bool {
        attempts < maxAttempts
    }
}
