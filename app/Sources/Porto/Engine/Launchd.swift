import Darwin
import Foundation

/// Where a launchd job lives.
enum LaunchdDomain: Hashable {
    /// The login session's agents: ~/Library/LaunchAgents and /Library/LaunchAgents.
    case gui(uid_t)
    /// Agents loaded outside a login session, e.g. over SSH.
    case user(uid_t)
    /// Daemons from /Library/LaunchDaemons. Only root can change these.
    case system

    var target: String {
        switch self {
        case .gui(let uid): return "gui/\(uid)"
        case .user(let uid): return "user/\(uid)"
        case .system: return "system"
        }
    }

    init?(target: String) {
        let parts = target.split(separator: "/")
        switch (parts.first, parts.count) {
        case ("system", 1): self = .system
        case ("gui", 2): guard let uid = uid_t(parts[1]) else { return nil }; self = .gui(uid)
        case ("user", 2): guard let uid = uid_t(parts[1]) else { return nil }; self = .user(uid)
        default: return nil
        }
    }

    func service(_ label: String) -> String { "\(target)/\(label)" }

    /// Porto only ever runs launchctl against the user's own jobs. It never
    /// asks for a password, so daemons get a command to copy instead.
    var needsRoot: Bool { self == .system }
}

/// What a job's plist says about restarting it.
struct LaunchdPlist: Equatable {
    var label: String?
    var keepAlive = false
    var runAtLoad = false
    var throttleInterval: Int?
    /// The command line, for telling a watchdog from the thing it watches.
    var program: String?
}

struct LaunchdJob: Equatable, Identifiable {
    var label: String
    var domain: LaunchdDomain
    var plistPath: String?
    var keepAlive = false
    var runAtLoad = false
    var throttleInterval: Int?
    var program: String?

    var id: String { domain.service(label) }
    var isWatchdog: Bool { Launchd.isWatchdog(label: label, program: program) }
    /// Started by `brew services`.
    var isHomebrew: Bool { label.hasPrefix("homebrew.mxcl.") }
}

/// Whatever starts a server again after it's stopped.
enum Supervisor: Equatable {
    /// A launchd job, with the loaded jobs that share its label prefix, watchdogs first.
    case launchd(job: LaunchdJob, siblings: [LaunchdJob])
    /// pm2's daemon, with the process's pm2 id or name when it's known.
    case pm2(process: String?)
    case docker

    /// Killing the process is pointless: something brings it straight back.
    var restartsAutomatically: Bool {
        switch self {
        case .launchd(let job, let siblings): return job.keepAlive || siblings.contains(where: \.isWatchdog)
        case .pm2: return true
        case .docker: return false
        }
    }

    var name: String {
        switch self {
        case .launchd(let job, _): return job.label
        case .pm2: return "pm2"
        case .docker: return "Docker Desktop"
        }
    }

    var job: LaunchdJob? {
        if case .launchd(let job, _) = self { return job }
        return nil
    }

    var siblings: [LaunchdJob] {
        if case .launchd(_, let siblings) = self { return siblings }
        return []
    }

    /// What to type to stop a pm2 process for good.
    var pm2Command: String? {
        guard case .pm2(let process) = self else { return nil }
        return process.map { "pm2 stop \(ProcessControl.shellQuote($0))" } ?? "pm2 stop all"
    }
}

/// One line of a domain's service list.
struct LaunchdService: Equatable {
    /// nil while the job is loaded but not running.
    var pid: pid_t?
    var label: String
}

enum LaunchdCommand: Equatable {
    case bootout(LaunchdDomain, String)
    case disable(LaunchdDomain, String)
    case enable(LaunchdDomain, String)
    case bootstrap(LaunchdDomain, plist: String)
    case kickstart(LaunchdDomain, String)

    var domain: LaunchdDomain {
        switch self {
        case .bootout(let domain, _), .disable(let domain, _), .enable(let domain, _), .bootstrap(let domain, _), .kickstart(let domain, _):
            return domain
        }
    }

    /// The label the command acts on; nil for bootstrap, which takes a plist.
    var label: String? {
        switch self {
        case .bootout(_, let label), .disable(_, let label), .enable(_, let label), .kickstart(_, let label): return label
        case .bootstrap: return nil
        }
    }

    var arguments: [String] {
        switch self {
        case .bootout(let domain, let label): return ["bootout", domain.service(label)]
        case .disable(let domain, let label): return ["disable", domain.service(label)]
        case .enable(let domain, let label): return ["enable", domain.service(label)]
        case .bootstrap(let domain, let plist): return ["bootstrap", domain.target, plist]
        case .kickstart(let domain, let label): return ["kickstart", "-k", domain.service(label)]
        }
    }

    /// The command as someone would type it, with sudo where launchd demands it.
    var shell: String {
        (domain.needsRoot ? ["sudo", "launchctl"] : ["launchctl"]).joined(separator: " ") + " "
            + arguments.map(ProcessControl.shellQuote).joined(separator: " ")
    }
}

struct LaunchdStep: Equatable {
    let command: LaunchdCommand
    let status: Int32
    let output: String

    /// Booting out a job that's already gone counts: the point is that it's not loaded.
    var succeeded: Bool {
        if status == 0 { return true }
        if case .bootout = command { return Launchd.alreadyGone.contains(status) }
        return false
    }
}

/// What happened to the port after its job was stopped.
enum StopVerdict: Equatable {
    case stayedFree(seconds: Int)
    /// Something else is listening on it again; `label` is the launchd job behind it, when there is one.
    case cameBack(process: String?, pid: pid_t?, label: String?)
    /// The original process never let go of it.
    case stillRunning
}

/// Everything launchd-related that touches the Mac, so tests can stand in for it.
struct LaunchdSystem: @unchecked Sendable {
    var uid: uid_t = getuid()
    var launchctl: ([String]) -> (status: Int32, output: String) = Launchd.runLaunchctl
    var agentDirectories: [String] = [NSHomeDirectory() + "/Library/LaunchAgents", "/Library/LaunchAgents"]
    var daemonDirectories: [String] = ["/Library/LaunchDaemons"]
    var contents: (String) -> Data? = { FileManager.default.contents(atPath: $0) }
    var files: (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }

    func directories(for domain: LaunchdDomain) -> [String] {
        domain == .system ? daemonDirectories : agentDirectories
    }
}

/// Reading launchd: which job a process belongs to, what its plist says, and
/// the commands that stop, start and restart it. Nothing here edits a plist.
enum Launchd {
    /// `launchctl bootout` exit codes for a job that isn't loaded: ESRCH, and
    /// "could not find service".
    static let alreadyGone: Set<Int32> = [3, 113]
    private static let watchdogMarkers = ["guard", "watch", "supervis", "monitor"]

    // MARK: - Process chain

    /// The process and its ancestors, nearest first, ending with the one
    /// directly under launchd. nil when the chain doesn't reach pid 1.
    static func ancestors(of pid: pid_t, in processes: [pid_t: ProcSnapshot]) -> [ProcSnapshot]? {
        guard var current = processes[pid] else { return nil }
        var chain = [current]
        while current.ppid != 1 {
            // A parent that exited mid-scan, or a loop from a reused pid.
            guard current.ppid > 1, let parent = processes[current.ppid], chain.count < 64,
                  !chain.contains(where: { $0.pid == parent.pid }) else { return nil }
            chain.append(parent)
            current = parent
        }
        return chain
    }

    /// pm2 runs everything under a daemon that renames itself "PM2 v5.3.0: God Daemon (~/.pm2)".
    static func isPM2(comm: String, title: String?) -> Bool {
        if comm.hasPrefix("PM2") { return true }
        guard let title else { return false }
        return title.hasPrefix("PM2 ") || title.contains("God Daemon")
    }

    // MARK: - Reading launchctl

    /// `launchctl list`: a PID, Status, Label table.
    static func parseList(_ output: String) -> [LaunchdService] {
        output.split(separator: "\n").dropFirst().compactMap { line in
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count >= 3, !columns[2].isEmpty else { return nil }
            return LaunchdService(pid: pid_t(columns[0]).flatMap { $0 > 0 ? $0 : nil }, label: String(columns[2]))
        }
    }

    /// The `services = { … }` block of `launchctl print <domain>`: pid, last exit
    /// status and label per line, with 0 for a job that isn't running.
    static func parseDomain(_ output: String) -> [LaunchdService] {
        var services: [LaunchdService] = []
        var inside = false
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if !inside {
                if line == "\tservices = {" { inside = true }
                continue
            }
            if line == "\t}" { break }
            let columns = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard columns.count >= 3, let pid = pid_t(columns[0]) else { continue }
            services.append(LaunchdService(pid: pid > 0 ? pid : nil, label: String(columns[columns.count - 1])))
        }
        return services
    }

    /// The plist path and pid from `launchctl print <domain>/<label>`.
    static func parseService(_ output: String) -> (path: String?, pid: pid_t?) {
        var path: String?
        var pid: pid_t?
        for line in output.split(separator: "\n") where line.hasPrefix("\t") && !line.hasPrefix("\t\t") {
            let trimmed = line.dropFirst()
            if path == nil, trimmed.hasPrefix("path = ") { path = String(trimmed.dropFirst("path = ".count)) }
            if pid == nil, trimmed.hasPrefix("pid = ") { pid = pid_t(trimmed.dropFirst("pid = ".count)) }
        }
        return (path, pid)
    }

    static func readPlist(_ data: Data) -> LaunchdPlist? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        var result = LaunchdPlist(label: plist["Label"] as? String)
        // true, or a dictionary of conditions under which launchd restarts it.
        if let always = plist["KeepAlive"] as? Bool { result.keepAlive = always }
        if let conditions = plist["KeepAlive"] as? [String: Any] { result.keepAlive = !conditions.isEmpty }
        result.runAtLoad = plist["RunAtLoad"] as? Bool ?? false
        result.throttleInterval = (plist["ThrottleInterval"] as? NSNumber)?.intValue
        if let arguments = plist["ProgramArguments"] as? [String], !arguments.isEmpty {
            result.program = arguments.joined(separator: " ")
        } else {
            result.program = plist["Program"] as? String
        }
        return result
    }

    // MARK: - Groups

    /// "com.skrybe.dev" for "com.skrybe.dev.web": what a stack's jobs share. nil
    /// for shorter labels, whose prefix is a whole vendor ("com.google") or
    /// every Homebrew service ("homebrew.mxcl") rather than one stack.
    static func groupPrefix(of label: String) -> String? {
        let parts = label.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 4, !parts.contains(where: \.isEmpty) else { return nil }
        return parts.dropLast().joined(separator: ".")
    }

    static func siblingLabels(of label: String, among labels: [String]) -> [String] {
        guard let prefix = groupPrefix(of: label) else { return [] }
        return Array(Set(labels.filter { $0 != label && $0.hasPrefix(prefix + ".") })).sorted()
    }

    /// A job that exists to restart others: named, or running something named,
    /// like a guard, watcher, supervisor or monitor.
    static func isWatchdog(label: String, program: String?) -> Bool {
        var names = [label.split(separator: ".").last.map(String.init) ?? label]
        names += (program ?? "").split(separator: " ").map { ($0 as NSString).lastPathComponent }
        return names.contains { name in watchdogMarkers.contains { name.lowercased().contains($0) } }
    }

    /// Watchdogs first, so nothing is left to restart the job; then the job; then the rest.
    static func stopOrder(job: LaunchdJob, siblings: [LaunchdJob]) -> [LaunchdJob] {
        let others = siblings.filter { $0.id != job.id }.sorted { $0.label < $1.label }
        return others.filter(\.isWatchdog) + [job] + others.filter { !$0.isWatchdog }
    }

    // MARK: - Commands

    /// Stop for now is bootout alone, which lasts until the next login. With
    /// `disable`, each job is disabled first, so neither a login nor a watchdog
    /// can load it again in between.
    static func stopCommands(job: LaunchdJob, siblings: [LaunchdJob], disable: Bool) -> [LaunchdCommand] {
        stopOrder(job: job, siblings: siblings).filter { !$0.domain.needsRoot }.flatMap { job -> [LaunchdCommand] in
            (disable ? [.disable(job.domain, job.label)] : []) + [.bootout(job.domain, job.label)]
        }
    }

    static func startCommands(for stopped: StoppedJob) -> [LaunchdCommand] {
        guard let domain = LaunchdDomain(target: stopped.domain), !domain.needsRoot, let plist = stopped.plistPath else { return [] }
        return (stopped.disabled ? [.enable(domain, stopped.label)] : []) + [.bootstrap(domain, plist: plist)]
    }

    static func restartCommand(for job: LaunchdJob) -> LaunchdCommand { .kickstart(job.domain, job.label) }

    /// Runs the commands in order. Anything aimed at the system domain is
    /// refused rather than run: Porto never escalates.
    static func run(_ commands: [LaunchdCommand], system: LaunchdSystem = LaunchdSystem()) -> [LaunchdStep] {
        commands.map { command in
            guard !command.domain.needsRoot else { return LaunchdStep(command: command, status: -1, output: "") }
            let result = system.launchctl(command.arguments)
            return LaunchdStep(command: command, status: result.status, output: result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    static func runLaunchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func isLoaded(_ label: String, in domain: LaunchdDomain, system: LaunchdSystem = LaunchdSystem()) -> Bool {
        system.launchctl(["print", domain.service(label)]).status == 0
    }

    static func loadedLabels(in domain: LaunchdDomain, system: LaunchdSystem = LaunchdSystem()) -> Set<String> {
        let result = system.launchctl(["print", domain.target])
        return result.status == 0 ? Set(parseDomain(result.output).map(\.label)) : []
    }

    // MARK: - Verifying a stop

    /// How long the port has to stay free: comfortably longer than launchd
    /// waits before starting a job again.
    static func verifyWindow(throttleInterval: Int?) -> TimeInterval {
        TimeInterval(max(10, (throttleInterval ?? 0) + 3))
    }

    /// Watches the port after a stop. Success means it was free for the whole
    /// window, counted from the moment the old process let go of it; a new
    /// process listening on it at any point ends the watch at once.
    static func verifyStopped(port: Int, original: Set<pid_t>, window: TimeInterval, interval: TimeInterval = 0.5,
                              exitGrace: TimeInterval = 10,
                              isFree: (Int) -> Bool = ProcessControl.isPortFree,
                              listener: (Int) -> (pid: pid_t, name: String)? = Launchd.listener(on:),
                              sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> StopVerdict {
        var elapsed: TimeInterval = 0
        var freeSince: TimeInterval?
        while true {
            if isFree(port) {
                if freeSince == nil { freeSince = elapsed }
            } else if let owner = listener(port), !original.contains(owner.pid) {
                return .cameBack(process: owner.name, pid: owner.pid, label: nil)
            } else if freeSince != nil {
                // In use again, by something that can't be inspected.
                return .cameBack(process: nil, pid: nil, label: nil)
            } else if elapsed >= exitGrace {
                return .stillRunning
            }
            if let freeSince, elapsed - freeSince >= window { return .stayedFree(seconds: Int(window)) }
            sleep(interval)
            elapsed += interval
        }
    }

    /// Whichever of the user's processes is listening on the port.
    static func listener(on port: Int) -> (pid: pid_t, name: String)? {
        for process in ProcessTable.all().values.sorted(by: { $0.pid < $1.pid }) where process.pid > 1 {
            if ProcessTable.tcpSockets(process.pid).contains(where: { $0.state == .listening && $0.localPort == port }) {
                return (process.pid, process.comm)
            }
        }
        return nil
    }
}

/// Works out what supervises a server, and remembers the answer per process.
/// The walk up the parent chain is dictionary lookups; launchctl only runs the
/// first time a process directly under launchd turns out not to be an app.
/// Use from one serial queue.
final class LaunchdResolver {
    static let listingLifetime: TimeInterval = 15

    private let system: LaunchdSystem
    private var cache: [pid_t: (start: Date, supervisor: Supervisor?)] = [:]
    private var listings: [LaunchdDomain: (at: Date, services: [LaunchdService])] = [:]
    /// How many times launchctl has run, for tests of the caching.
    private(set) var launchctlRuns = 0

    init(system: LaunchdSystem = LaunchdSystem()) {
        self.system = system
    }

    /// `chain` is the server's root process and its ancestors, as `Launchd.ancestors` returns them.
    func supervisor(chain: [ProcSnapshot], arguments: (ProcSnapshot) -> ProcArgs?,
                    executablePath: (pid_t) -> String? = ProcessTable.executablePath, now: Date = Date()) -> Supervisor? {
        guard let top = chain.last, top.ppid == 1 else { return nil }
        if let cached = cache[top.pid], cached.start == top.startTime { return cached.supervisor }
        let supervisor = resolve(chain: chain, top: top, arguments: arguments, executablePath: executablePath, now: now)
        cache[top.pid] = (top.startTime, supervisor)
        return supervisor
    }

    func prune(keeping processes: [pid_t: ProcSnapshot]) {
        cache = cache.filter { processes[$0.key]?.startTime == $0.value.start }
    }

    private func resolve(chain: [ProcSnapshot], top: ProcSnapshot, arguments: (ProcSnapshot) -> ProcArgs?,
                         executablePath: (pid_t) -> String?, now: Date) -> Supervisor? {
        if chain.contains(where: { Launchd.isPM2(comm: $0.comm, title: arguments($0)?.arguments.first) }) { return .pm2(process: nil) }
        let launch = arguments(top)
        let path = launch?.executablePath ?? executablePath(top.pid) ?? ""
        // launchd names the job in its environment; apps opened from the Dock or Finder are "application.<bundle id>.…".
        let hint = launch?.environment["XPC_SERVICE_NAME"] ?? ""
        if path.contains("/Docker.app/") || hint.hasPrefix("com.docker.") { return .docker }
        // An ordinary app or terminal: whatever it started is stopped by stopping it.
        // A job that happens to live inside an app bundle names itself instead.
        if hint.hasPrefix("application.") { return nil }
        if hint.isEmpty || hint == "0", path.contains(".app/Contents/") { return nil }

        for domain in [LaunchdDomain.gui(system.uid), .user(system.uid), .system] {
            let services = services(in: domain, now: now)
            guard let label = services.first(where: { $0.pid == top.pid })?.label else { continue }
            if label.hasPrefix("com.docker.") { return .docker }
            if label.hasPrefix("application.") { return nil }
            let siblings = Launchd.siblingLabels(of: label, among: services.map(\.label)).map { describe($0, in: domain) }
            return .launchd(job: describe(label, in: domain),
                            siblings: siblings.filter(\.isWatchdog) + siblings.filter { !$0.isWatchdog })
        }
        return nil
    }

    /// The job with a fresh look at its group, for the moment before acting on it.
    func refreshed(_ job: LaunchdJob) -> (job: LaunchdJob, siblings: [LaunchdJob]) {
        listings[job.domain] = nil
        let labels = services(in: job.domain, now: Date()).map(\.label)
        let siblings = Launchd.siblingLabels(of: job.label, among: labels).map { describe($0, in: job.domain) }
        return (describe(job.label, in: job.domain), siblings.filter(\.isWatchdog) + siblings.filter { !$0.isWatchdog })
    }

    private func services(in domain: LaunchdDomain, now: Date) -> [LaunchdService] {
        if let listing = listings[domain], now.timeIntervalSince(listing.at) < Self.listingLifetime { return listing.services }
        let result = launchctl(["print", domain.target])
        let services = result.status == 0 ? Launchd.parseDomain(result.output) : []
        listings[domain] = (now, services)
        return services
    }

    /// launchd knows which plist a loaded job came from; the usual folders are the fallback.
    private func describe(_ label: String, in domain: LaunchdDomain) -> LaunchdJob {
        var job = LaunchdJob(label: label, domain: domain)
        let printed = launchctl(["print", domain.service(label)])
        job.plistPath = (printed.status == 0 ? Launchd.parseService(printed.output).path : nil) ?? findPlist(label, in: domain)
        if let path = job.plistPath, let data = system.contents(path), let plist = Launchd.readPlist(data) {
            job.keepAlive = plist.keepAlive
            job.runAtLoad = plist.runAtLoad
            job.throttleInterval = plist.throttleInterval
            job.program = plist.program
        }
        return job
    }

    private func findPlist(_ label: String, in domain: LaunchdDomain) -> String? {
        let directories = system.directories(for: domain)
        for directory in directories {
            let path = directory + "/\(label).plist"
            if let data = system.contents(path), Launchd.readPlist(data)?.label ?? label == label { return path }
        }
        // A plist doesn't have to be named after its label.
        for directory in directories {
            for file in system.files(directory).sorted() where file.hasSuffix(".plist") {
                let path = directory + "/" + file
                if let data = system.contents(path), Launchd.readPlist(data)?.label == label { return path }
            }
        }
        return nil
    }

    private func launchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        launchctlRuns += 1
        return system.launchctl(arguments)
    }
}

/// A job Porto stopped, kept so it can be started again.
struct StoppedJob: Codable, Equatable, Identifiable {
    var label: String
    /// "gui/501", as launchctl takes it.
    var domain: String
    var plistPath: String?
    /// Also told not to start at login.
    var disabled: Bool
    var stoppedAt: Date
    /// The server it was stopped for.
    var port: Int?
    var name: String?

    var id: String { domain + "/" + label }

    init(job: LaunchdJob, disabled: Bool, stoppedAt: Date, port: Int? = nil, name: String? = nil) {
        label = job.label
        domain = job.domain.target
        plistPath = job.plistPath
        self.disabled = disabled
        self.stoppedAt = stoppedAt
        self.port = port
        self.name = name
    }
}

/// The jobs Porto stopped, in UserDefaults.
struct StoppedJobStore: @unchecked Sendable {
    var defaults: UserDefaults = .standard

    func all() -> [StoppedJob] {
        guard let data = defaults.data(forKey: Preferences.launchdStopped),
              let jobs = try? JSONDecoder().decode([StoppedJob].self, from: data) else { return [] }
        return jobs
    }

    /// Newest first; stopping a job again replaces its entry.
    func record(_ jobs: [StoppedJob]) {
        let ids = Set(jobs.map(\.id))
        save(jobs.sorted { $0.label < $1.label } + all().filter { !ids.contains($0.id) })
    }

    func remove(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        save(all().filter { !ids.contains($0.id) })
    }

    private func save(_ jobs: [StoppedJob]) {
        guard !jobs.isEmpty, let data = try? JSONEncoder().encode(jobs) else { return defaults.removeObject(forKey: Preferences.launchdStopped) }
        defaults.set(data, forKey: Preferences.launchdStopped)
    }
}

/// Stopping, starting and restarting the user's own jobs, with the record of
/// what was stopped. Blocking: call it off the main thread.
struct LaunchdActions: @unchecked Sendable {
    var system = LaunchdSystem()
    var store = StoppedJobStore()

    /// Unloads the job and the given siblings, and remembers each one that went.
    /// A job that was disabled but then wouldn't unload is enabled again, so
    /// nothing is left half done.
    @discardableResult
    func stop(job: LaunchdJob, siblings: [LaunchdJob], disable: Bool, port: Int? = nil, name: String? = nil,
              now: Date = Date()) -> [LaunchdStep] {
        var steps = Launchd.run(Launchd.stopCommands(job: job, siblings: siblings, disable: disable), system: system)
        var unloaded = Set<String>(), disabled = Set<String>()
        for step in steps where step.succeeded {
            if case .bootout(_, let label) = step.command { unloaded.insert(label) }
            if case .disable(_, let label) = step.command { disabled.insert(label) }
        }
        let jobs = Launchd.stopOrder(job: job, siblings: siblings)
        steps += Launchd.run(jobs.filter { disabled.contains($0.label) && !unloaded.contains($0.label) }.map { .enable($0.domain, $0.label) },
                             system: system)
        store.record(jobs.filter { unloaded.contains($0.label) }.map {
            StoppedJob(job: $0, disabled: disabled.contains($0.label), stoppedAt: now, port: port, name: name)
        })
        return steps
    }

    /// Whether the stop unloaded the job it was for.
    static func stopped(_ job: LaunchdJob, in steps: [LaunchdStep]) -> Bool {
        steps.contains { $0.command == .bootout(job.domain, job.label) && $0.succeeded }
    }

    /// Enables the job if Porto disabled it, loads it, and forgets it. Returns
    /// the step that failed, if one did.
    @discardableResult
    func start(_ stopped: StoppedJob) -> LaunchdStep? {
        guard let domain = LaunchdDomain(target: stopped.domain), !domain.needsRoot else { return nil }
        for command in Launchd.startCommands(for: stopped) {
            // Something else may have loaded it since; loading it twice is an error.
            if case .bootstrap = command, Launchd.isLoaded(stopped.label, in: domain, system: system) { break }
            if let step = Launchd.run([command], system: system).first, !step.succeeded { return step }
        }
        guard Launchd.isLoaded(stopped.label, in: domain, system: system) else {
            return LaunchdStep(command: .bootstrap(domain, plist: stopped.plistPath ?? ""), status: -1, output: "")
        }
        store.remove([stopped.id])
        return nil
    }

    func restart(_ job: LaunchdJob) -> LaunchdStep? {
        Launchd.run([Launchd.restartCommand(for: job)], system: system).first
    }

    /// Forgets every stopped job that is loaded again, whoever loaded it.
    @discardableResult
    func reconcile() -> [StoppedJob] {
        let jobs = store.all()
        guard !jobs.isEmpty else { return [] }
        var loaded: [String: Set<String>] = [:]
        for target in Set(jobs.map(\.domain)) {
            if let domain = LaunchdDomain(target: target) { loaded[target] = Launchd.loadedLabels(in: domain, system: system) }
        }
        store.remove(Set(jobs.filter { loaded[$0.domain]?.contains($0.label) == true }.map(\.id)))
        return store.all()
    }
}
