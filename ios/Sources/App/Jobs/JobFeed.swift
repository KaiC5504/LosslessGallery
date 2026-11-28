import Combine
import Foundation
import UIKit
import GalleryCore

/// What a job is doing at this moment. Never stored: after a restart only the job's state is known.
struct JobActivity: Equatable, Sendable {
    /// Of the current step, 0...1; nil while it cannot be measured.
    var fraction: Double?
    var note: String?
}

struct JobFeedSnapshot: Sendable {
    var sequence: Int
    var jobs: [Job]
    var activity: [UUID: JobActivity]
    var runningID: UUID?
    var isPaused: Bool
    var times: [UUID: JobTimes]
    /// Some live job is not held, so the queue is at work even between steps.
    var isWorking: Bool
}

/// The queue as the UI sees it. Only `JobRunner` writes to it.
@MainActor
final class JobFeed: ObservableObject {
    /// Oldest first, finished ones included.
    @Published private(set) var jobs: [Job] = []
    @Published private(set) var activity: [UUID: JobActivity] = [:]
    /// The job a step is running for; nil while the runner is idle or waiting.
    @Published private(set) var runningID: UUID?
    /// Stopped by the system or by the app going to the background; jobs wait where they are.
    @Published private(set) var isPaused = false
    /// Stage times of recent jobs, finished ones included.
    @Published private(set) var times: [UUID: JobTimes] = [:]

    private var sequence = -1
    private var isWorking = false

    init() {}

    /// Snapshots are sent without waiting and may arrive out of order; an older one is dropped.
    func apply(_ snapshot: JobFeedSnapshot) {
        guard snapshot.sequence > sequence else { return }
        sequence = snapshot.sequence
        if jobs != snapshot.jobs { jobs = snapshot.jobs }
        if activity != snapshot.activity { activity = snapshot.activity }
        if isPaused != snapshot.isPaused { isPaused = snapshot.isPaused }
        if runningID != snapshot.runningID { runningID = snapshot.runningID }
        if times != snapshot.times { times = snapshot.times }
        if isWorking != snapshot.isWorking {
            isWorking = snapshot.isWorking
            // Uploads and conversions take minutes, and the PC goes on between the phone's steps;
            // the screen must not lock under them. The system ignores this in the background.
            UIApplication.shared.isIdleTimerDisabled = snapshot.isWorking
        }
    }
}
