import XCTest
import GalleryCore

final class ConversionGateTests: XCTestCase {
    private func gate(
        thermal: ThermalLevel = .nominal,
        battery: Double = 0.8,
        charging: Bool = false,
        lowPower: Bool = false
    ) -> GateDecision {
        ConversionGate.phoneConversion(thermal: thermal, batteryLevel: battery, isCharging: charging, lowPowerMode: lowPower)
    }

    func testNominalOnAHealthyBatteryRuns() {
        XCTAssertEqual(gate(), .run)
    }

    func testFairThermalStateStillRuns() {
        XCTAssertEqual(gate(thermal: .fair), .run)
    }

    func testSeriousAndCriticalThermalStatesPause() {
        XCTAssertEqual(gate(thermal: .serious), .pause("Phone is too warm"))
        XCTAssertEqual(gate(thermal: .critical), .pause("Phone is too warm"))
    }

    func testLowPowerModePauses() {
        XCTAssertEqual(gate(lowPower: true), .pause("Low Power Mode is on"))
    }

    func testLowBatteryOffTheChargerPauses() {
        XCTAssertEqual(gate(battery: 0.19), .pause("Battery below 20%"))
    }

    func testExactlyTwentyPercentRuns() {
        XCTAssertEqual(gate(battery: 0.20), .run)
    }

    func testLowBatteryOnTheChargerRuns() {
        XCTAssertEqual(gate(battery: 0.05, charging: true), .run)
    }

    func testNegativeBatteryLevelOffTheChargerPausesLikeAnyLowLevel() {
        XCTAssertEqual(gate(battery: -1), .pause("Battery below 20%"))
    }

    func testNegativeBatteryLevelOnTheChargerRuns() {
        XCTAssertEqual(gate(battery: -1, charging: true), .run)
    }

    func testThermalReasonComesFirst() {
        XCTAssertEqual(gate(thermal: .critical, battery: 0.01, lowPower: true), .pause("Phone is too warm"))
    }

    func testLowPowerReasonComesBeforeBattery() {
        XCTAssertEqual(gate(battery: 0.01, lowPower: true), .pause("Low Power Mode is on"))
    }

    func testThermalLevelsAreOrdered() {
        XCTAssertLessThan(ThermalLevel.nominal.rawValue, ThermalLevel.fair.rawValue)
        XCTAssertLessThan(ThermalLevel.fair.rawValue, ThermalLevel.serious.rawValue)
        XCTAssertLessThan(ThermalLevel.serious.rawValue, ThermalLevel.critical.rawValue)
    }

    func testALostJobIsRetriedTwiceAtMost() {
        XCTAssertTrue(LostJobPolicy.shouldRetry(attempts: 0))
        XCTAssertTrue(LostJobPolicy.shouldRetry(attempts: 1))
        XCTAssertFalse(LostJobPolicy.shouldRetry(attempts: 2))
        XCTAssertFalse(LostJobPolicy.shouldRetry(attempts: 7))
    }
}
