import Foundation

/// The one step the queue takes next. Only one step runs at a time.
public enum PipelineStep: Equatable, Sendable {
    case check(UUID)
    /// Brings a finished result back; a job still in `encodingOnPC` is moved on first.
    case download(UUID)
    /// Starts or resumes sending an original.
    case upload(UUID)
    case convertOnPhone(UUID)
    /// Asks the helper once about every job in `encodingOnPC` that is not held.
    case pollPC
    case idle
}

public struct PipelineInputs: Sendable {
    /// Live jobs, oldest first. Anything finished is ignored.
    public var jobs: [Job]
    /// Jobs that may not take a step now, for whatever reason the caller has.
    public var held: Set<UUID>
    /// The PC cannot be used now; only checks of results already on the phone go on.
    public var pcHeld: Bool
    /// Jobs in `encodingOnPC` whose result the helper has reported done.
    public var readyOnPC: Set<UUID>
    /// The heat and battery gate for conversions on the phone.
    public var phoneGateOpen: Bool
    public var maxOnPC: Int
    /// The last poll is old enough that asking the PC again goes before sending or converting.
    public var pollDue: Bool

    public init(jobs: [Job], held: Set<UUID>, pcHeld: Bool, readyOnPC: Set<UUID>, phoneGateOpen: Bool,
                maxOnPC: Int = 3, pollDue: Bool = false) {
        self.jobs = jobs
        self.held = held
        self.pcHeld = pcHeld
        self.readyOnPC = readyOnPC
        self.phoneGateOpen = phoneGateOpen
        self.maxOnPC = maxOnPC
        self.pollDue = pollDue
    }
}

public enum PipelineScheduler {
    /// Besides the one being checked, at most one more result waits on the phone.
    static let maxResultsAwaitingCheck = 2

    private static let onPC: Set<JobState> = [.uploading, .encodingOnPC, .downloading]

    /// Check a result, then bring one back, then ask the PC if a poll is due, then send one while
    /// fewer than `maxOnPC` jobs are on the PC, then convert on the phone, then ask the PC; oldest
    /// first within each. The PC is asked only about jobs whose result is not known to be ready.
    public static func next(_ inputs: PipelineInputs) -> PipelineStep {
        let live = inputs.jobs.filter { !$0.state.isTerminal }
        let free = live.filter { !inputs.held.contains($0.id) }
        let pc = free.filter { $0.route == .pcAV1 }
        let somethingToLearn = !inputs.pcHeld
            && pc.contains { $0.state == .encodingOnPC && !inputs.readyOnPC.contains($0.id) }

        if let job = free.first(where: { $0.state == .verifying }) {
            return .check(job.id)
        }

        if !inputs.pcHeld {
            let awaitingCheck = live.filter { $0.state == .verifying }.count
            if awaitingCheck < maxResultsAwaitingCheck,
               let job = pc.first(where: {
                   $0.state == .downloading || ($0.state == .encodingOnPC && inputs.readyOnPC.contains($0.id))
               }) {
                return .download(job.id)
            }
            if inputs.pollDue, somethingToLearn {
                return .pollPC
            }
            // A job already sending counts once: it is the one being resumed. So when the cap stops
            // the oldest queued job, a younger one already sending may still go on.
            let candidates = pc.filter { candidate in
                guard candidate.state == .queued || candidate.state == .uploading else { return false }
                let others = live.filter {
                    $0.id != candidate.id && $0.route == .pcAV1 && onPC.contains($0.state)
                }.count
                return others < inputs.maxOnPC
            }
            // Bytes already on the PC go first: until they are finished they hold room that a
            // "PC is full" answer to a newer job may be waiting for.
            if let job = candidates.first(where: holdsBytesOnPC) ?? candidates.first {
                return .upload(job.id)
            }
        }

        // A conversion left running is started again from the beginning, so the gate applies to it too.
        if inputs.phoneGateOpen,
           let job = free.first(where: {
               $0.route == .phoneHEVC && ($0.state == .queued || $0.state == .convertingOnPhone)
           }) {
            return .convertOnPhone(job.id)
        }

        if somethingToLearn {
            return .pollPC
        }
        return .idle
    }

    /// Whether another PC job holds room on the helper, so a "PC is full" answer means wait. A job
    /// still uploading counts only once the helper holds some of its bytes: one whose own create was
    /// refused holds nothing.
    public static func othersHoldRoomOnPC(_ jobs: [Job], besides id: UUID) -> Bool {
        jobs.contains { job in
            guard job.id != id, job.route == .pcAV1 else { return false }
            switch job.state {
            case .encodingOnPC, .downloading, .verifying: return true
            case .uploading: return holdsBytesOnPC(job)
            default: return false
            }
        }
    }

    /// The jobs a "PC is full" answer holds back: those that still need the helper to accept them.
    /// An upload whose bytes the helper already holds was accepted, so it may go on.
    public static func waitsForRoomOnPC(_ job: Job) -> Bool {
        job.route == .pcAV1 && (job.state == .queued || (job.state == .uploading && !holdsBytesOnPC(job)))
    }

    private static func holdsBytesOnPC(_ job: Job) -> Bool {
        job.state == .uploading && job.bytesDone > 0
    }
}
