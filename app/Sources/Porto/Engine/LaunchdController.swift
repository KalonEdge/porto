import Foundation

/// Carries out what the popover asks of a supervised server: unloading its
/// launchd job, checking the port stays free, restarting it, and starting
/// stopped jobs again. launchctl and the wait both run off the main thread.
@MainActor
final class LaunchdController: ObservableObject {
    static let shared = LaunchdController()
    /// How long after a stop a scan may still show the server it stopped.
    static let settleTime: TimeInterval = 15

    enum Phase: Equatable {
        case stopping
        /// Watching the port for this many seconds.
        case verifying(seconds: Int)
        case restarting
        case finished(StopVerdict)
        case restarted
        /// launchctl refused; its own words.
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .stopping, .verifying, .restarting: return true
            default: return false
            }
        }
    }

    /// The jobs Porto stopped that haven't been started since.
    @Published private(set) var stopped: [StoppedJob]
    /// What's happening to a server's job, by port.
    @Published private(set) var phases: [Int: Phase] = [:]
    /// Why a job couldn't be started again, by its id.
    @Published private(set) var startErrors: [String: String] = [:]
    /// Jobs being started right now.
    @Published private(set) var starting: Set<String> = []

    weak var monitor: ServerMonitor?
    private let actions: LaunchdActions
    private let queue = DispatchQueue(label: "com.porto.launchd", qos: .userInitiated)

    init(actions: LaunchdActions = LaunchdActions()) {
        self.actions = actions
        stopped = actions.store.all()
    }

    // MARK: - Stopping

    /// The job and its group as they are right now, for the confirmation.
    func group(for job: LaunchdJob) async -> (job: LaunchdJob, siblings: [LaunchdJob]) {
        let system = actions.system
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: LaunchdResolver(system: system).refreshed(job)) }
        }
    }

    func stop(_ server: Server, job: LaunchdJob, siblings: [LaunchdJob], disable: Bool) {
        guard !job.domain.needsRoot, phases[server.port]?.isBusy != true else { return }
        let port = server.port
        let name = server.project.name
        let original = Set(server.processStarts.keys)
        let window = Launchd.verifyWindow(throttleInterval: ([job] + siblings).compactMap(\.throttleInterval).max())
        let actions = actions
        phases[port] = .stopping
        queue.async {
            let steps = actions.stop(job: job, siblings: siblings, disable: disable, port: port, name: name)
            guard LaunchdActions.stopped(job, in: steps) else {
                let output = steps.first { !$0.succeeded }?.output ?? ""
                return self.finish(port, .failed(output), stopped: actions.store.all())
            }
            self.report(port, .verifying(seconds: Int(window)))
            var verdict = Launchd.verifyStopped(port: port, original: original, window: window)
            if case .cameBack(let process, let pid?, _) = verdict {
                // Name the job that brought it back, so the next stop can include it.
                let processes = ProcessTable.all()
                let supervisor = Launchd.ancestors(of: pid, in: processes).flatMap {
                    LaunchdResolver(system: actions.system).supervisor(chain: $0, arguments: { ProcessTable.arguments($0.pid) })
                }
                verdict = .cameBack(process: process, pid: pid, label: supervisor?.name)
            }
            self.finish(port, .finished(verdict), stopped: actions.reconcile())
        }
    }

    /// `launchctl kickstart -k`: launchd stops the job and starts it again itself.
    /// The result is kept for the stop page to show; other callers pass false.
    func restart(_ server: Server, job: LaunchdJob, showsResult: Bool = true) {
        guard !job.domain.needsRoot, phases[server.port]?.isBusy != true else { return }
        let port = server.port
        let actions = actions
        phases[port] = .restarting
        queue.async {
            let step = actions.restart(job)
            let phase: Phase? = step?.succeeded == true ? .restarted : .failed(step?.output ?? "")
            self.finish(port, showsResult ? phase : nil, stopped: actions.store.all())
        }
    }

    /// Clears a finished result once its page closes.
    func dismiss(port: Int) {
        if phases[port]?.isBusy == false { phases[port] = nil }
    }

    private nonisolated func report(_ port: Int, _ phase: Phase) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.phases[port] = phase } }
    }

    private nonisolated func finish(_ port: Int, _ phase: Phase?, stopped: [StoppedJob]) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.phases[port] = phase
                self.stopped = stopped
                self.monitor?.scan()
            }
        }
    }

    // MARK: - Stopped by Porto

    func startAgain(_ job: StoppedJob) {
        guard !starting.contains(job.id) else { return }
        starting.insert(job.id)
        startErrors[job.id] = nil
        let actions = actions
        queue.async {
            let failure = actions.start(job)
            let stopped = actions.store.all()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.starting.remove(job.id)
                    if let failure {
                        self.startErrors[job.id] = failure.output.isEmpty ? L10n.text("Its service file is missing.") : failure.output
                    }
                    self.stopped = stopped
                    self.monitor?.scan()
                }
            }
        }
    }

    /// Drops jobs that are loaded again. One launchctl call per domain, and
    /// only when there is something to check.
    func refresh() {
        guard !stopped.isEmpty else { return }
        let actions = actions
        queue.async {
            let stopped = actions.reconcile()
            DispatchQueue.main.async { MainActor.assumeIsolated { self.stopped = stopped } }
        }
    }

    /// Called after every scan: a stopped job whose server is listening again
    /// has been started by someone, so it no longer belongs on the list.
    func observe(_ servers: [Server], now: Date = Date()) {
        guard !stopped.isEmpty else { return }
        let running = Set(servers.compactMap { $0.supervisor?.job?.id })
        // A scan that began before the job was unloaded can still list its server.
        let settled = stopped.filter { now.timeIntervalSince($0.stoppedAt) > Self.settleTime }
        let back = Set(settled.map(\.id)).intersection(running)
        guard !back.isEmpty else { return }
        actions.store.remove(back)
        stopped = actions.store.all()
    }
}
