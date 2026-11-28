import XCTest
import GalleryCore

final class PipelineSchedulerTests: XCTestCase {
    private var made = 0

    /// Each call is one second younger than the last, so the order of calls is the age order.
    private func job(_ state: JobState, _ route: JobRoute = .pcAV1) -> Job {
        made += 1
        let created = Date(timeIntervalSince1970: 1_800_000_000 + TimeInterval(made))
        return Job(id: UUID(), photosLocalIdentifier: "asset-\(made)", role: .original, route: route,
                   preset: route == .pcAV1 ? "balanced" : "phone", state: state, createdAt: created,
                   updatedAt: created)
    }

    private func next(_ jobs: [Job], held: Set<UUID> = [], pcHeld: Bool = false, ready: Set<UUID> = [],
                      gateOpen: Bool = true, maxOnPC: Int = 3, pollDue: Bool = false) -> PipelineStep {
        PipelineScheduler.next(PipelineInputs(jobs: jobs, held: held, pcHeld: pcHeld, readyOnPC: ready,
                                              phoneGateOpen: gateOpen, maxOnPC: maxOnPC, pollDue: pollDue))
    }

    func testADuePollComesAfterChecksAndDownloadsButBeforeUploadsAndPhoneWork() {
        let encoding = job(.encodingOnPC)
        let queued = job(.queued)
        let phone = job(.queued, .phoneHEVC)
        XCTAssertEqual(next([encoding, queued, phone], pollDue: true), .pollPC)
        XCTAssertEqual(next([encoding, phone], pollDue: true), .pollPC)
        let verifying = job(.verifying)
        XCTAssertEqual(next([encoding, queued, verifying], pollDue: true), .check(verifying.id))
        let downloading = job(.downloading)
        XCTAssertEqual(next([encoding, queued, downloading], pollDue: true), .download(downloading.id))
    }

    func testAPollThatIsNotDueKeepsTodaysOrder() {
        let encoding = job(.encodingOnPC)
        let queued = job(.queued)
        let phone = job(.queued, .phoneHEVC)
        XCTAssertEqual(next([encoding, queued, phone]), .upload(queued.id))
        XCTAssertEqual(next([encoding, phone]), .convertOnPhone(phone.id))
        XCTAssertEqual(PipelineInputs(jobs: [], held: [], pcHeld: false, readyOnPC: [], phoneGateOpen: true).pollDue,
                       false)
    }

    func testADuePollNeedsSomethingToLearn() {
        let ready = job(.encodingOnPC)
        let queued = job(.queued)
        XCTAssertEqual(next([ready, queued], ready: [ready.id], pollDue: true), .download(ready.id))
        let held = job(.encodingOnPC)
        XCTAssertEqual(next([held, queued], held: [held.id], pollDue: true), .upload(queued.id))
        XCTAssertEqual(next([queued], pollDue: true), .upload(queued.id))
        XCTAssertEqual(next([held, queued], pcHeld: true, pollDue: true), .idle)
    }

    func testNoPollWhenEveryJobOnThePCIsReadyAndDownloadsWait() {
        let first = job(.verifying)
        let second = job(.verifying)
        let ready = job(.encodingOnPC)
        let jobs = [first, second, ready]
        XCTAssertEqual(next(jobs, held: [first.id, second.id], ready: [ready.id]), .idle)
        XCTAssertEqual(next(jobs, held: [first.id, second.id], ready: [ready.id], pollDue: true), .idle)
        let converting = job(.encodingOnPC)
        XCTAssertEqual(next(jobs + [converting], held: [first.id, second.id], ready: [ready.id]), .pollPC)
    }

    func testAYoungerUploadAlreadyUnderWayGoesWhenTheCapStopsAnOlderOne() {
        let queued = job(.queued)
        let onPC = [job(.encodingOnPC), job(.encodingOnPC)]
        let uploading = job(.uploading)
        // Two on the PC plus the one sending is three: the queued job may not start, the sending one may go on.
        XCTAssertEqual(next([queued] + onPC + [uploading], held: Set(onPC.map(\.id))), .upload(uploading.id))
    }

    private func partial(_ bytes: Int64 = 4096) -> Job {
        var sending = job(.uploading)
        sending.bytesDone = bytes
        return sending
    }

    func testAnUploadWithBytesOnThePCGoesBeforeOlderOnes() {
        let queued = job(.queued)
        let refused = job(.uploading)
        let sending = partial()
        XCTAssertEqual(next([queued, refused, sending]), .upload(sending.id))
    }

    func testPartialUploadsGoOldestFirst() {
        let queued = job(.queued)
        let first = partial()
        let second = partial()
        XCTAssertEqual(next([queued, first, second]), .upload(first.id))
    }

    func testWithoutPartialUploadsTheOrderIsOldestFirst() {
        let queued = job(.queued)
        let refused = job(.uploading)
        XCTAssertEqual(next([queued, refused]), .upload(queued.id))
        XCTAssertEqual(next([refused, queued]), .upload(refused.id))
    }

    func testAPartialUploadStillObeysTheCapAndHolds() {
        let onPC = [job(.encodingOnPC), job(.encodingOnPC), job(.encodingOnPC)]
        let queued = job(.queued)
        let sending = partial()
        XCTAssertEqual(next(onPC + [queued, sending], held: Set(onPC.map(\.id))), .idle)
        XCTAssertEqual(next([queued, sending], held: [sending.id]), .upload(queued.id))
        XCTAssertEqual(next([queued, sending], pcHeld: true), .idle)
    }

    func testAfterARefusalOnlyUploadsThatHoldNoBytesWaitForRoom() {
        let refused = job(.uploading)
        let queued = job(.queued)
        let sending = partial()
        let phone = job(.queued, .phoneHEVC)
        XCTAssertTrue(PipelineScheduler.waitsForRoomOnPC(refused))
        XCTAssertTrue(PipelineScheduler.waitsForRoomOnPC(queued))
        XCTAssertFalse(PipelineScheduler.waitsForRoomOnPC(sending))
        XCTAssertFalse(PipelineScheduler.waitsForRoomOnPC(phone))
        XCTAssertFalse(PipelineScheduler.waitsForRoomOnPC(job(.encodingOnPC)))
        // The caller holds the jobs that wait for room; the one with bytes on the PC still goes on.
        let jobs = [refused, queued, sending]
        let held = Set(jobs.filter(PipelineScheduler.waitsForRoomOnPC).map(\.id))
        XCTAssertEqual(next(jobs, held: held), .upload(sending.id))
    }

    func testRoomOnThePCIsHeldByJobsThatHaveSentSomething() {
        var refused = job(.uploading)
        refused.bytesDone = 0
        var sending = job(.uploading)
        sending.bytesDone = 4096
        let phoneChecking = job(.verifying, .phoneHEVC)
        XCTAssertFalse(PipelineScheduler.othersHoldRoomOnPC([refused, phoneChecking], besides: refused.id))
        let otherRefused = job(.uploading)
        XCTAssertFalse(PipelineScheduler.othersHoldRoomOnPC([refused, otherRefused], besides: refused.id))
        XCTAssertTrue(PipelineScheduler.othersHoldRoomOnPC([refused, sending], besides: refused.id))
        XCTAssertFalse(PipelineScheduler.othersHoldRoomOnPC([sending], besides: sending.id))
        for state in [JobState.encodingOnPC, .downloading, .verifying] {
            let other = job(state)
            XCTAssertTrue(PipelineScheduler.othersHoldRoomOnPC([refused, other], besides: refused.id), "\(state)")
        }
        for state in [JobState.queued, .committed, .failed, .cancelled] {
            let other = job(state)
            XCTAssertFalse(PipelineScheduler.othersHoldRoomOnPC([refused, other], besides: refused.id), "\(state)")
        }
    }

    func testAVerifyingJobIsCheckedBeforeAnythingElse() {
        let queued = job(.queued)
        let phone = job(.queued, .phoneHEVC)
        let downloading = job(.downloading)
        let encoding = job(.encodingOnPC)
        let verifying = job(.verifying)
        let jobs = [queued, phone, downloading, encoding, verifying]
        XCTAssertEqual(next(jobs, ready: [encoding.id]), .check(verifying.id))
    }

    func testAPhoneResultIsCheckedToo() {
        let verifying = job(.verifying, .phoneHEVC)
        XCTAssertEqual(next([job(.queued), verifying]), .check(verifying.id))
    }

    func testTheOldestVerifyingJobIsCheckedFirst() {
        let first = job(.verifying)
        let second = job(.verifying, .phoneHEVC)
        XCTAssertEqual(next([first, second]), .check(first.id))
    }

    func testADownloadingJobIsDownloadedBeforeUploads() {
        let queued = job(.queued)
        let downloading = job(.downloading)
        XCTAssertEqual(next([queued, downloading]), .download(downloading.id))
    }

    func testAJobReadyOnThePCIsDownloadedBeforeUploadsAndPhoneWork() {
        let queued = job(.queued)
        let phone = job(.queued, .phoneHEVC)
        let encoding = job(.encodingOnPC)
        XCTAssertEqual(next([queued, phone, encoding], ready: [encoding.id]), .download(encoding.id))
    }

    func testAJobStillConvertingOnThePCIsNotDownloaded() {
        let encoding = job(.encodingOnPC)
        XCTAssertEqual(next([encoding]), .pollPC)
    }

    func testDownloadsGoOldestFirst() {
        let older = job(.encodingOnPC)
        let downloading = job(.downloading)
        let younger = job(.encodingOnPC)
        XCTAssertEqual(next([older, downloading, younger], ready: [older.id, younger.id]), .download(older.id))
        XCTAssertEqual(next([older, downloading, younger], ready: [younger.id]), .download(downloading.id))
    }

    func testNoMoreThanOneResultWaitsBesidesTheOneBeingChecked() {
        let first = job(.verifying)
        let second = job(.verifying)
        let downloading = job(.downloading)
        let encoding = job(.encodingOnPC)
        let queued = job(.queued)
        let jobs = [first, second, downloading, encoding, queued]
        // Both checks wait (behind the lock screen, say): no third result comes back meanwhile.
        XCTAssertEqual(next(jobs, held: [first.id, second.id], ready: [encoding.id]), .upload(queued.id))
        XCTAssertEqual(next([first, downloading, encoding, queued], held: [first.id], ready: [encoding.id]),
                       .download(downloading.id))
    }

    func testTheOldestQueuedPCJobIsUploaded() {
        let first = job(.queued)
        let second = job(.queued)
        XCTAssertEqual(next([first, second]), .upload(first.id))
    }

    func testAnInterruptedUploadIsPickedUpInAgeOrder() {
        let uploading = job(.uploading)
        let queued = job(.queued)
        XCTAssertEqual(next([uploading, queued]), .upload(uploading.id))
        let olderFirst = [job(.queued), job(.uploading)]
        XCTAssertEqual(next(olderFirst), .upload(olderFirst[0].id))
    }

    func testUploadsStopAtThreeJobsOnThePC() {
        let onPC = [job(.uploading), job(.encodingOnPC), job(.downloading)]
        let queued = job(.queued)
        // The uploading job is the oldest, so it is the one sent; nothing new starts beside it.
        XCTAssertEqual(next(onPC + [queued], held: [onPC[2].id]), .upload(onPC[0].id))
        let full = [job(.encodingOnPC), job(.encodingOnPC), job(.downloading), job(.queued)]
        XCTAssertEqual(next(full, held: [full[2].id]), .pollPC)
        let room = [job(.encodingOnPC), job(.encodingOnPC), job(.queued)]
        XCTAssertEqual(next(room), .upload(room[2].id))
    }

    func testAJobAlreadyUploadingCountsOnceAgainstTheCap() {
        let encoding = [job(.encodingOnPC), job(.encodingOnPC)]
        let uploading = job(.uploading)
        XCTAssertEqual(next(encoding + [uploading]), .upload(uploading.id))
        let full = [job(.encodingOnPC), job(.encodingOnPC), job(.encodingOnPC), job(.uploading)]
        XCTAssertEqual(next(full), .pollPC)
    }

    func testTheCapCanBeChanged() {
        let jobs = [job(.encodingOnPC), job(.queued)]
        XCTAssertEqual(next(jobs, maxOnPC: 1), .pollPC)
        XCTAssertEqual(next(jobs, maxOnPC: 2), .upload(jobs[1].id))
        XCTAssertEqual(PipelineInputs(jobs: [], held: [], pcHeld: false, readyOnPC: [], phoneGateOpen: true).maxOnPC, 3)
    }

    func testResultsWaitingForTheirCheckDoNotCountAsOnThePC() {
        let jobs = [job(.verifying), job(.encodingOnPC), job(.encodingOnPC), job(.queued)]
        XCTAssertEqual(next(jobs, held: [jobs[0].id]), .upload(jobs[3].id))
    }

    func testAPhoneJobRunsWhenTheGateIsOpen() {
        let phone = job(.queued, .phoneHEVC)
        XCTAssertEqual(next([phone]), .convertOnPhone(phone.id))
        XCTAssertEqual(next([phone], gateOpen: false), .idle)
    }

    func testUploadsComeBeforePhoneConversions() {
        let phone = job(.queued, .phoneHEVC)
        let queued = job(.queued)
        XCTAssertEqual(next([phone, queued]), .upload(queued.id))
    }

    func testAPhoneConversionLeftRunningIsTakenUpAgainUnderTheGate() {
        let converting = job(.convertingOnPhone, .phoneHEVC)
        let queued = job(.queued, .phoneHEVC)
        XCTAssertEqual(next([converting, queued]), .convertOnPhone(converting.id))
        XCTAssertEqual(next([converting, queued], gateOpen: false), .idle)
    }

    func testPhoneJobsGoOldestFirst() {
        let first = job(.queued, .phoneHEVC)
        let second = job(.queued, .phoneHEVC)
        XCTAssertEqual(next([first, second]), .convertOnPhone(first.id))
    }

    func testThePCIsPolledWhenNothingElseCanMove() {
        let encoding = job(.encodingOnPC)
        let phone = job(.queued, .phoneHEVC)
        XCTAssertEqual(next([encoding, phone], gateOpen: false), .pollPC)
        let full = [job(.encodingOnPC), job(.encodingOnPC), job(.encodingOnPC), job(.queued)]
        XCTAssertEqual(next(full), .pollPC)
    }

    func testIdleWithNothingToDo() {
        XCTAssertEqual(next([]), .idle)
        XCTAssertEqual(next([job(.committed), job(.failed), job(.cancelled)]), .idle)
    }

    func testHeldJobsAreSkippedInEveryKind() {
        let verifying = job(.verifying)
        let downloading = job(.downloading)
        let encoding = job(.encodingOnPC)
        let queued = job(.queued)
        let phone = job(.queued, .phoneHEVC)
        let jobs = [verifying, downloading, encoding, queued, phone]
        var held: Set<UUID> = [verifying.id]
        XCTAssertEqual(next(jobs, held: held, ready: [encoding.id]), .download(downloading.id))
        held.insert(downloading.id)
        XCTAssertEqual(next(jobs, held: held, ready: [encoding.id]), .download(encoding.id))
        held.insert(encoding.id)
        XCTAssertEqual(next(jobs, held: held, ready: [encoding.id]), .upload(queued.id))
        held.insert(queued.id)
        XCTAssertEqual(next(jobs, held: held, ready: [encoding.id]), .convertOnPhone(phone.id))
        held.insert(phone.id)
        XCTAssertEqual(next(jobs, held: held, ready: [encoding.id]), .idle)
    }

    func testAHeldJobIsPassedOverForAYoungerOne() {
        let older = job(.queued)
        let younger = job(.queued)
        XCTAssertEqual(next([older, younger], held: [older.id]), .upload(younger.id))
    }

    func testOnlyUnheldJobsOnThePCArePolled() {
        let encoding = job(.encodingOnPC)
        XCTAssertEqual(next([encoding], held: [encoding.id]), .idle)
        let other = job(.encodingOnPC)
        XCTAssertEqual(next([encoding, other], held: [encoding.id]), .pollPC)
    }

    func testHeldJobsStillCountAgainstTheCap() {
        let onPC = [job(.encodingOnPC), job(.encodingOnPC), job(.encodingOnPC)]
        let queued = job(.queued)
        XCTAssertEqual(next(onPC + [queued], held: Set(onPC.map(\.id))), .idle)
    }

    func testAHeldPCSkipsEveryPCStepButTheCheck() {
        let verifying = job(.verifying)
        let downloading = job(.downloading)
        let encoding = job(.encodingOnPC)
        let queued = job(.queued)
        let uploading = job(.uploading)
        let jobs = [verifying, downloading, encoding, queued, uploading]
        XCTAssertEqual(next(jobs, pcHeld: true, ready: [encoding.id]), .check(verifying.id))
        XCTAssertEqual(next(jobs, held: [verifying.id], pcHeld: true, ready: [encoding.id]), .idle)
        XCTAssertEqual(next([encoding], pcHeld: true), .idle)
    }

    func testPhoneWorkGoesOnWhileThePCIsHeld() {
        let queued = job(.queued)
        let phone = job(.queued, .phoneHEVC)
        XCTAssertEqual(next([queued, phone], pcHeld: true), .convertOnPhone(phone.id))
    }

    func testTheSameInputsGiveTheSameStep() {
        let jobs = [job(.encodingOnPC), job(.queued), job(.queued, .phoneHEVC), job(.downloading),
                    job(.encodingOnPC), job(.verifying)]
        let held: Set<UUID> = [jobs[5].id]
        let ready: Set<UUID> = [jobs[4].id, jobs[0].id]
        let first = next(jobs, held: held, ready: ready)
        for _ in 0..<20 {
            XCTAssertEqual(next(jobs, held: held, ready: ready), first)
        }
        XCTAssertEqual(first, .download(jobs[0].id))
    }

    func testReadyIdsOfJobsNoLongerOnThePCAreIgnored() {
        let queued = job(.queued)
        let verifying = job(.verifying)
        XCTAssertEqual(next([queued, verifying], held: [verifying.id], ready: [queued.id, verifying.id]),
                       .upload(queued.id))
    }
}
