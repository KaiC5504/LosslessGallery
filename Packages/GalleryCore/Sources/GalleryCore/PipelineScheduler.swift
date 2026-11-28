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

    public init(jobs: [Job], held: Set<UUID>, pcHeld: Bool, readyOnPC: Set<UUID>, phoneGateOpen: Bool,
                maxOnPC: Int = 3) {
        self.jobs = jobs
        self.held = held
        self.pcHeld = pcHeld
        self.readyOnPC = readyOnPC
        self.phoneGateOpen = phoneGateOpen
        self.maxOnPC = maxOnPC
    }
}

public enum PipelineScheduler {
    /// Besides the one being checked, at most one more result waits on the phone.
    static let maxResultsAwaitingCheck = 2

    private static let onPC: Set<JobState> = [.uploading, .encodingOnPC, .downloading]

    /// Check a result, then bring one back, then send one while fewer than `maxOnPC` jobs are on
    /// the PC, then convert on the phone, then ask the PC; oldest first within each.
    public static func next(_ inputs: PipelineInputs) -> PipelineStep {
        let live = inputs.jobs.filter { !$0.state.isTerminal }
        let free = live.filter { !inputs.held.contains($0.id) }
        let pc = free.filter { $0.route == .pcAV1 }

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
            if let job = pc.first(where: { $0.state == .queued || $0.state == .uploading }) {
                // A job already sending counts once: it is the one being resumed.
                let others = live.filter { $0.id != job.id && $0.route == .pcAV1 && onPC.contains($0.state) }.count
                if others < inputs.maxOnPC {
                    return .upload(job.id)
                }
            }
        }

        // A conversion left running is started again from the beginning, so the gate applies to it too.
        if inputs.phoneGateOpen,
           let job = free.first(where: {
               $0.route == .phoneHEVC && ($0.state == .queued || $0.state == .convertingOnPhone)
           }) {
            return .convertOnPhone(job.id)
        }

        if !inputs.pcHeld, pc.contains(where: { $0.state == .encodingOnPC }) {
            return .pollPC
        }
        return .idle
    }
}
