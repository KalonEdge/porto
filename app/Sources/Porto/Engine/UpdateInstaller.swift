import Darwin
import Foundation

/// The second half of an update: putting the checked new version where Porto
/// is installed, after Porto has quit.
///
/// It is Porto's own executable, started by the Porto that is quitting with
/// `--apply-update <staged app> <installed app>` (Main hands it here before
/// anything else starts: no menu bar icon, no scanning). It runs where it is
/// installed, so nothing from the staging folder is executed before it has been
/// checked again; a process keeps its executable after the file is moved and
/// removed, so it can replace the bundle it was started from.
///
/// The steps, in order:
///
///   1. Take the lock (one installer at a time) and write the journal.
///   2. Wait until Porto has exited, however long that takes.
///   3. Copy the staged app beside the installed one (same volume).
///   4. Check THAT copy again: the tree, our signature under Porto's bundle id,
///      and a build newer than the one installed and not below the floor.
///   5. Exchange the two in one step (renamex_np, RENAME_SWAP). At every
///      instant the app's path holds a whole Porto: the old one until the
///      exchange, the new one from it on. There is no fallback to two renames:
///      a volume that can't exchange is not updated in place.
///   6. Remove the old version and what was staged, and open Porto again.
///
/// A stop at any step (a kill, a power cut) leaves a whole app at the app's
/// path; the next launch clears what was left beside it (`settle`). A failure
/// is never silent: it is written into Porto's defaults, the next launch says
/// so once, and Porto does not try again until asked.
enum UpdateInstaller {
    /// The first argument that makes Porto's executable the installer.
    static let flag = "--apply-update"

    enum Outcome: Int32 {
        case installed = 0
        case copyFailed = 1, refused = 2, swapFailed = 3, nothingToReplace = 4
        case usage = 64, busy = 75
    }

    enum Step: String, Codable { case waiting, copying, verified, swapped }

    /// What the installer was doing, for the launch after one that never finished.
    struct Journal: Codable, Equatable {
        var build: Int
        var version: String
        var target: String
        var step: Step

        static func read(_ file: URL) -> Journal? {
            guard let data = try? Data(contentsOf: file), data.count < 8192 else { return nil }
            return try? JSONDecoder().decode(Journal.self, from: data)
        }

        func write(to file: URL) {
            try? JSONEncoder().encode(self).write(to: file, options: .atomic)
        }
    }

    struct Request: Equatable {
        var staged: URL
        var target: URL
        var waitFor: pid_t?
        var relaunch = false
    }

    /// `Porto --apply-update <staged app> <installed app> [--wait <pid>] [--relaunch]`
    static func request(from arguments: [String]) -> Request? {
        guard arguments.count >= 4, arguments[1] == flag,
              arguments[2].hasPrefix("/"), arguments[2].hasSuffix(".app"),
              arguments[3].hasPrefix("/"), arguments[3].hasSuffix(".app") else { return nil }
        var request = Request(staged: URL(fileURLWithPath: arguments[2]), target: URL(fileURLWithPath: arguments[3]))
        var rest = arguments.dropFirst(4)
        while let option = rest.popFirst() {
            switch option {
            case "--relaunch": request.relaunch = true
            case "--wait":
                guard let pid = rest.popFirst().flatMap({ pid_t($0) }), pid > 1 else { return nil }
                request.waitFor = pid
            default: return nil
            }
        }
        return request
    }

    /// Never returns.
    static func main(_ arguments: [String]) -> Never {
        guard let request = request(from: arguments), let staging = UpdateStaging.holding(request.staged) else {
            exit(Outcome.usage.rawValue)
        }
        let environment = ProcessInfo.processInfo.environment
        let testing = UpdateSource.testFeed(environment: environment) != nil
        let policy = UpdateSignature.policy(environment: environment, installedIsRelease: UpdateSignature.isRelease(request.target))
        let outcome = run(request, staging: staging, store: .current(environment: environment), policy: policy,
                          hooks: testing ? Hooks(environment: environment) : Hooks())
        // The failure is on record before Porto opens again, so that launch already finds it.
        if request.relaunch, outcome != .busy { open(request.target, environment: testing ? environment : [:]) }
        exit(outcome.rawValue)
    }

    static func run(_ request: Request, staging: UpdateStaging, store: UpdateStore, policy: UpdateSignature.Policy,
                    hooks: Hooks = Hooks(), waitForExit: (pid_t) -> Void = UpdateInstaller.waitForExit) -> Outcome {
        guard let lock = Lock(staging.lock) else { return .busy }
        defer { lock.release() }
        let fm = FileManager.default
        let staged = request.staged, target = request.target
        // Which release this is, for the journal and for a failure's record: from
        // the staged app, or from the release kept beside it if that can't be read.
        let info = UpdateBundleInfo(app: staged)
        let kept = (try? Data(contentsOf: staging.stagedRecord)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        var journal = Journal(build: info?.build ?? kept?["build"] as? Int ?? 0, version: info?.version ?? kept?["version"] as? String ?? "",
                              target: target.path, step: .waiting)

        func reach(_ step: Step) {
            journal.step = step
            journal.write(to: staging.journal)
            note("\(step.rawValue): build \(journal.build) for \(target.path)", in: staging)
            hooks.reached(step)
        }
        func fail(_ reason: UpdateStore.FailedInstall.Reason, _ outcome: Outcome, _ why: String) -> Outcome {
            note("failed (\(reason.rawValue)): \(why)", in: staging)
            store.failedInstall = .init(build: journal.build, version: journal.version, reason: reason)
            try? fm.removeItem(at: staging.journal)
            return outcome
        }

        reach(.waiting)
        if let pid = request.waitFor { waitForExit(pid) }

        guard exists(target) else {
            try? fm.removeItem(at: staging.journal)
            note("nothing at \(target.path) to replace", in: staging)
            return .nothingToReplace
        }
        let candidate = Self.candidate(for: target)
        remove(candidate)   // what an interrupted install left

        reach(.copying)
        do {
            if hooks.fails("copy") { throw CocoaError(.fileWriteUnknown) }
            try fm.copyItem(at: staged, to: candidate)
        } catch {
            remove(candidate)
            return fail(.copy, .copyFailed, "the new version could not be copied beside the app: \(error.localizedDescription)")
        }

        // The second check, on the very copy that is about to become the app.
        do {
            if hooks.fails("verify") { throw UpdateError.notSigned }
            let installed = UpdateBundleInfo(app: target)?.build ?? 0
            try UpdateArchive.checkApp(candidate)
            try UpdateVerifier.check(app: candidate, policy: policy, newerThan: installed, floor: store.floor)
        } catch {
            // Not ours: everything of it goes, the download included.
            remove(candidate)
            staging.clear()
            return fail(.signature, .refused, "the copy of the new version was refused: \(error)")
        }
        reach(.verified)

        guard !hooks.fails("swap"), renamex_np(candidate.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
            let code = errno
            remove(candidate)
            return fail(.swap, .swapFailed, "the exchange failed (\(code)); nothing was changed")
        }
        // From here `candidate` holds the old version, and is only something to remove.
        reach(.swapped)
        if !remove(candidate) { note("the old version waits at \(candidate.path); the next launch removes it", in: staging) }
        staging.clear()
        store.failedInstall = nil
        try? fm.removeItem(at: staging.journal)
        note("installed build \(journal.build)", in: staging)
        return .installed
    }

    // MARK: - What an interrupted install left

    /// Where the new version is copied before the exchange, and where the old
    /// one sits after it: a hidden neighbour of the app, on its volume.
    static func candidate(for app: URL) -> URL {
        app.deletingLastPathComponent().appendingPathComponent("." + app.lastPathComponent + ".update", isDirectory: true)
    }

    /// At launch, when no installer is at work: removes what one left beside
    /// the app (a copy that never went in, or the old version after an
    /// exchange), and reads the journal of one that never finished. Since the
    /// exchange is one step, the app this runs from is whole either way: the
    /// journal's build when it happened, the old one when it did not, and then
    /// that is put on record as a failed install like any other.
    static func settle(app: URL, runningBuild: Int, staging: UpdateStaging, store: UpdateStore) {
        let fm = FileManager.default
        let candidate = Self.candidate(for: app)
        guard fm.fileExists(atPath: staging.dir.path) else {
            remove(candidate)
            return
        }
        guard let lock = Lock(staging.lock) else { return }
        defer { lock.release() }
        remove(candidate)
        guard let journal = Journal.read(staging.journal) else { return }
        try? fm.removeItem(at: staging.journal)
        if journal.build == runningBuild {
            staging.clear()
            store.failedInstall = nil
        } else if journal.step != .waiting, journal.target == app.path, store.failedInstall == nil {
            store.failedInstall = .init(build: journal.build, version: journal.version, reason: .interrupted)
        }
    }

    /// Removes one of the installer's own leftovers; true when it is gone. An
    /// old version whose folders were read-only or locked can't be removed as
    /// it is, so on a first failure its folders are made writable and its
    /// locks taken off. Links are never followed.
    @discardableResult
    static func remove(_ leftover: URL) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: leftover)
        guard exists(leftover) else { return true }
        unlock(leftover.path)
        try? fm.removeItem(at: leftover)
        return !exists(leftover)
    }

    private static func unlock(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        if info.st_flags & locks != 0 { _ = lchflags(path, info.st_flags & ~locks) }
        guard info.st_mode & S_IFMT == S_IFDIR else { return }
        if info.st_mode & 0o700 != 0o700 { _ = fchmodat(AT_FDCWD, path, (info.st_mode & 0o7777) | 0o700, AT_SYMLINK_NOFOLLOW) }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] { unlock(path + "/" + name) }
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// One installer at a time: an advisory lock on a file in the staging
    /// folder. Gone with the process, whatever ends it.
    struct Lock {
        private let descriptor: Int32

        init?(_ file: URL) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let descriptor = Darwin.open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return nil }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                return nil
            }
            self.descriptor = descriptor
        }

        func release() { close(descriptor) }
    }

    // MARK: - The steps

    /// Returns once `pid` has exited (or was never there). No time limit, and
    /// no polling of a number another process could be given meanwhile: the
    /// kernel reports this process's exit.
    static func waitForExit(_ pid: pid_t) {
        let queue = kqueue()
        defer { if queue >= 0 { close(queue) } }
        var change = Darwin.kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                                   fflags: NOTE_EXIT, data: 0, udata: nil)
        if queue >= 0, kevent(queue, &change, 1, nil, 0, nil) == 0 {
            var event = Darwin.kevent()
            while kevent(queue, nil, 0, &event, 1, nil) < 0 && errno == EINTR {}
            return
        }
        if queue >= 0, errno == ESRCH { return }
        while kill(pid, 0) == 0 || errno == EPERM { usleep(200_000) }
    }

    /// Opens the app again as a new instance. A test's variables go with it,
    /// so the Porto that comes back still reads the test's feed and folder.
    private static func open(_ app: URL, environment: [String: String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        var arguments = ["-n"]
        for name in [UpdateSource.Variable.feed, UpdateSource.Variable.folder, UpdateSource.Variable.allowAdHoc] {
            if let value = environment[name] { arguments += ["--env", "\(name)=\(value)"] }
        }
        process.arguments = arguments + [app.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
    }

    /// A line in the staging folder's install.log, for whoever looks afterwards.
    private static func note(_ what: String, in staging: UpdateStaging) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(what)\n"
        if let handle = try? FileHandle(forWritingTo: staging.log) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: staging.log)
        }
    }

    /// For testing an install against a feed on this Mac; empty otherwise.
    struct Hooks {
        private var failing: String?
        private var hold: (step: String, file: String)?

        init() {}

        init(environment: [String: String]) {
            failing = environment[UpdateSource.Variable.fail]
            if let raw = environment[UpdateSource.Variable.hold], let cut = raw.firstIndex(of: "=") {
                hold = (String(raw[..<cut]), String(raw[raw.index(after: cut)...]))
            }
        }

        init(failing: String) { self.failing = failing }

        func fails(_ step: String) -> Bool { failing == step }

        /// On reaching the held step: write the file and stop there for good,
        /// so a test can end the installer at exactly that point.
        func reached(_ step: Step) {
            guard let hold, hold.step == step.rawValue else { return }
            FileManager.default.createFile(atPath: hold.file, contents: Data())
            while true { pause() }
        }
    }
}
