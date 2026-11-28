import XCTest
import GalleryCore

final class JobTransitionTests: XCTestCase {
    private func next(_ from: JobState, _ event: JobEvent, route: JobRoute = .pcAV1) throws -> JobState {
        try JobTransition.next(from: from, route: route, on: event)
    }

    func testQueuedStartPicksTheFirstStateOfTheRoute() throws {
        XCTAssertEqual(try next(.queued, .start, route: .pcAV1), .uploading)
        XCTAssertEqual(try next(.queued, .start, route: .phoneHEVC), .convertingOnPhone)
    }

    func testHappyPathOnThePC() throws {
        XCTAssertEqual(try next(.uploading, .uploadFinished), .encodingOnPC)
        XCTAssertEqual(try next(.encodingOnPC, .encodeFinished), .downloading)
        XCTAssertEqual(try next(.downloading, .downloadFinished), .verifying)
    }

    func testHappyPathOnThePhone() throws {
        XCTAssertEqual(try next(.convertingOnPhone, .conversionFinished, route: .phoneHEVC), .verifying)
    }

    func testVerificationOutcomes() throws {
        XCTAssertEqual(try next(.verifying, .verificationPassed), .committed)
        XCTAssertEqual(try next(.verifying, .verificationFailed("ssim")), .failed)
    }

    func testErrorFailsAnyNonTerminalState() throws {
        let live: [JobState] = [.queued, .uploading, .encodingOnPC, .downloading,
                                .convertingOnPhone, .verifying]
        for state in live {
            XCTAssertEqual(try next(state, .error("boom")), .failed, "\(state)")
        }
    }

    func testCancelCancelsAnyNonTerminalState() throws {
        let live: [JobState] = [.queued, .uploading, .encodingOnPC, .downloading,
                                .convertingOnPhone, .verifying]
        for state in live {
            XCTAssertEqual(try next(state, .cancel), .cancelled, "\(state)")
        }
    }

    func testTerminalStatesRejectErrorAndCancel() {
        for state in [JobState.committed, .failed, .cancelled] {
            XCTAssertThrowsError(try next(state, .error("late")), "\(state)")
            XCTAssertThrowsError(try next(state, .cancel), "\(state)")
        }
    }

    func testRetryRequeuesFailedAndCancelledOnly() throws {
        XCTAssertEqual(try next(.failed, .retry), .queued)
        XCTAssertEqual(try next(.cancelled, .retry), .queued)
        for state in [JobState.queued, .uploading, .encodingOnPC, .downloading,
                      .convertingOnPhone, .verifying, .committed] {
            XCTAssertThrowsError(try next(state, .retry), "\(state)")
        }
    }

    func testInterruptedRequeuesPhoneConversion() throws {
        XCTAssertEqual(try next(.convertingOnPhone, .interrupted, route: .phoneHEVC), .queued)
    }

    func testInterruptedLeavesTheOtherLiveStatesUnchanged() throws {
        for state in [JobState.queued, .uploading, .encodingOnPC, .downloading, .verifying] {
            XCTAssertEqual(try next(state, .interrupted), state)
        }
    }

    func testInterruptedIsIllegalOnTerminalStates() {
        for state in [JobState.committed, .failed, .cancelled] {
            XCTAssertThrowsError(try next(state, .interrupted), "\(state)")
        }
    }

    func testIllegalPairsThrowTheIllegalError() {
        let illegal: [(JobState, JobRoute, JobEvent)] = [
            (.committed, .pcAV1, .start),
            (.queued, .pcAV1, .uploadFinished),
            (.uploading, .pcAV1, .conversionFinished),
        ]
        for (state, route, event) in illegal {
            XCTAssertThrowsError(try JobTransition.next(from: state, route: route, on: event)) { error in
                XCTAssertEqual(error as? JobTransitionError, .illegal(from: state, event: event))
            }
        }
    }

    func testNoEventOtherThanTheTableMovesAStateElsewhere() {
        let events: [JobEvent] = [.start, .uploadFinished, .encodeFinished, .downloadFinished,
                                  .conversionFinished, .verificationPassed, .verificationFailed("x"),
                                  .error("x"), .cancel, .retry, .interrupted]
        let allowed: [JobState: Set<String>] = [
            .queued: ["start", "error", "cancel", "interrupted"],
            .uploading: ["uploadFinished", "error", "cancel", "interrupted"],
            .encodingOnPC: ["encodeFinished", "error", "cancel", "interrupted"],
            .downloading: ["downloadFinished", "error", "cancel", "interrupted"],
            .convertingOnPhone: ["conversionFinished", "error", "cancel", "interrupted"],
            .verifying: ["verificationPassed", "verificationFailed", "error", "cancel", "interrupted"],
            .committed: [],
            .failed: ["retry"],
            .cancelled: ["retry"],
        ]
        for (state, names) in allowed {
            for event in events {
                let name = String("\(event)".prefix { $0 != "(" })
                let result = try? JobTransition.next(from: state, route: .pcAV1, on: event)
                XCTAssertEqual(result != nil, names.contains(name), "\(state) + \(event)")
            }
        }
    }
}
