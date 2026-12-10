import AppKit
import Combine

/// One updater for the app's lifetime: when to look, what to say, and what the
/// person asked for. What gets installed is decided by the pieces it drives
/// (UpdateManifest, UpdateStager, UpdateSignature, UpdateInstaller).
///
/// A check reads update.json. An offer is downloaded and checked in the
/// background when automatic updates are on, or when Download is pressed, and
/// then waits: it goes in with Install & Relaunch, or as Porto quits. Skip This
/// Version holds until a newer release, whatever the switches say.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        /// A newer release is known; nothing of it is ready.
        case available
        case downloading(received: Int64, total: Int64)
        /// The download is whole; it is being unpacked and checked.
        case verifying
        /// Checked and waiting in the staging folder.
        case ready
        /// The installer has been started and Porto is about to quit.
        case installing
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// The release on offer, with its notes.
    @Published private(set) var offer: UpdateManifest?
    /// An install that did not happen. Settings says so until it goes in, is skipped or is superseded.
    @Published private(set) var failedInstall: UpdateStore.FailedInstall?
    @Published private(set) var skippedBuild: Int?
    @Published private(set) var lastChecked: Date?
    @Published var automaticallyChecks = true {
        didSet { if isAvailable, automaticallyChecks != oldValue { store.automaticallyChecks = automaticallyChecks } }
    }
    @Published var automaticallyDownloads = true {
        didSet { if isAvailable, automaticallyDownloads != oldValue { store.automaticallyDownloads = automaticallyDownloads } }
    }
    /// Why this copy can't update at all, when it can't.
    let unavailableReason: String?

    private let environment: [String: String]
    private let feed: UpdateSource.Feed?
    private let store: UpdateStore
    private let staging: UpdateStaging
    private let runningBuild = Int(AppInfo.build ?? "") ?? 0
    /// Signed by our Developer ID. Only a release, or a test against a feed on
    /// this Mac, looks and installs without being asked: a development build
    /// would otherwise be replaced by any newer release.
    private var isRelease = false
    private var policy = UpdateSignature.Policy.developerID

    private var loop: Task<Void, Never>?
    private var work: Task<Void, Never>?
    /// The last cancelled download or clearing of the staging folder. The next
    /// download waits for it instead of working in the folder beside it.
    private var ending: Task<Void, Never>?
    /// Counts downloads started and cancelled: a task changes the updater's
    /// state only while the number it started with is still this one.
    private var attempt = 0
    /// The checked new version, waiting in the staging folder.
    private var staged: URL?
    private var helper: Process?
    private var installsAfterCheck = false

    private var isAvailable: Bool { unavailableReason == nil }
    private var actsByItself: Bool { isRelease || feed?.isTest == true }

    private init() {
        let environment = ProcessInfo.processInfo.environment
        let feed = UpdateSource.feed(configured: Bundle.main.object(forInfoDictionaryKey: UpdateSource.feedKey) as? String, environment: environment)
        let store = UpdateStore.current(environment: environment)
        self.environment = environment
        self.feed = feed
        self.store = store
        staging = .current(environment: environment)
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--snapshot") }) || Bundle.main.bundleURL.pathExtension != "app" {
            unavailableReason = L10n.text("Updates are available in the installed app.")
        } else if feed == nil {
            unavailableReason = L10n.text("Automatic updates aren’t configured for this build.")
        } else {
            unavailableReason = nil
            automaticallyChecks = store.automaticallyChecks
            automaticallyDownloads = store.automaticallyDownloads
            lastChecked = store.lastCheck
            skippedBuild = store.skippedBuild
        }
    }

    var canCheckForUpdates: Bool {
        guard isAvailable else { return false }
        switch phase {
        case .checking, .downloading, .verifying, .installing: return false
        default: return true
        }
    }

    /// Where Porto runs from, if it can replace itself there. Not when macOS
    /// runs it from a randomised read-only copy (opened straight from
    /// Downloads), from the disk image, from a folder this user can't write
    /// to, from an app another user owns, or on a volume that can't exchange
    /// two folders in one step. A notarized app reports itself as not
    /// writable (macOS protects app bundles), yet its own installer, signed
    /// by the same team, may still exchange it; so ownership is asked, not
    /// write access to the bundle.
    var installLocation: URL? {
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let owner = (try? FileManager.default.attributesOfItem(atPath: app.path))?[.ownerAccountID] as? NSNumber
        guard app.pathExtension == "app", !app.path.contains("/AppTranslocation/"),
              FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path),
              owner?.uint32Value == getuid() || FileManager.default.isWritableFile(atPath: app.path),
              let volume = try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeSupportsSwapRenamingKey]),
              volume.volumeIsReadOnly != true, volume.volumeSupportsSwapRenaming == true else { return nil }
        return app
    }

    // MARK: - When

    /// Called once at launch. Nothing happens during the launch itself; then
    /// what the last run left is read, and the feed is looked at once a day
    /// for as long as Porto stays open.
    func start() {
        guard isAvailable, loop == nil, let feed else { return }
        loop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(feed.isTest ? 1 : 3))
            await self?.resume()
            try? await Task.sleep(for: .seconds(feed.isTest ? 2 : 20))
            while !Task.isCancelled {
                guard let self else { return }
                if self.automaticallyChecks, self.actsByItself,
                   feed.isTest || Date().timeIntervalSince(self.lastChecked ?? .distantPast) >= 24 * 60 * 60 {
                    await self.check(userInitiated: false)
                }
                try? await Task.sleep(for: .seconds(feed.isTest ? 30 : 60 * 60))
            }
        }
    }

    /// From what is on this Mac alone, with no request made: who signed this
    /// copy, what an interrupted install left beside it, the floor, an install
    /// that failed (said once), and a checked update that never went in, which
    /// is ready again after every check again.
    private func resume() async {
        guard let feed else { return }
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let (environment, staging, store, build) = (environment, staging, store, runningBuild)
        struct Found: Sendable {
            var isRelease: Bool
            var policy: UpdateSignature.Policy
            var failed: UpdateStore.FailedInstall?
            var kept: UpdateManifest?
            var staged: URL?
        }
        let found = try? await UpdateStager.offPool { () -> Found in
            let isRelease = UpdateSignature.isRelease(app)
            let policy = UpdateSignature.policy(environment: environment, installedIsRelease: isRelease)
            UpdateInstaller.settle(app: app, runningBuild: build, staging: staging, store: store)
            // The build a release runs as is accepted: nothing below it is installed from now on.
            if isRelease || feed.isTest, UpdatePolicy.raised(store.floor, to: build) != store.floor {
                store.floor = UpdatePolicy.raised(store.floor, to: build)
            }
            var failed = store.failedInstall
            if let record = failed, record.build <= build {
                store.failedInstall = nil
                failed = nil
            }
            guard let kept = staging.stagedManifest(feed: feed) else { return Found(isRelease: isRelease, policy: policy, failed: failed) }
            guard let staged = try? UpdateVerifier.check(unpacked: staging.unpacked, policy: policy, expecting: kept, newerThan: build, floor: store.floor) else {
                staging.dropUnpacked()
                return Found(isRelease: isRelease, policy: policy, failed: failed)
            }
            return Found(isRelease: isRelease, policy: policy, failed: failed, kept: kept, staged: staged)
        }
        guard let found else { return }

        isRelease = found.isRelease
        policy = found.policy
        failedInstall = found.failed
        if let kept = found.kept, phase == .idle {
            offer = kept
            staged = found.staged
            // After a failed install it waits to be asked: quitting would only fail the same way.
            phase = found.failed?.build == kept.build ? .available : .ready
        }
        if var failed = found.failed, !failed.shown {
            failed.shown = true
            failedInstall = failed
            store.failedInstall = failed
            showInSettings()
        }
    }

    // MARK: - Checking

    func checkForUpdates() {
        Task { await check(userInitiated: true) }
    }

    /// Reads update.json. A check the person started always ends with
    /// something to read (an offer, "up to date", or why it failed); an
    /// automatic one is silent unless there is news.
    func check(userInitiated: Bool) async {
        guard let feed, canCheckForUpdates else { return }
        let before = phase
        let wasInstalling = installsAfterCheck
        installsAfterCheck = false
        phase = .checking
        do {
            let manifest = try await UpdateFeed.fetch(feed)
            lastChecked = Date()
            store.lastCheck = lastChecked
            switch UpdatePolicy.decide(manifest, runningBuild: runningBuild, floor: store.floor, system: ProcessInfo.processInfo.operatingSystemVersion) {
            case .upToDate:
                forget()
                phase = userInitiated ? .upToDate : .idle
                return
            case .replay:
                forget()
                phase = userInitiated ? .failed(UpdateError.replay.message) : .idle
                return
            case .offer:
                break
            }
            // The release already here, checked and waiting: nothing changes.
            if manifest == offer, staged != nil, before == .ready || before == .available, !wasInstalling {
                phase = before
                return
            }
            if manifest != offer { staged = nil }
            offer = manifest
            if let failed = failedInstall, failed.build != manifest.build {
                failedInstall = nil
                store.failedInstall = nil
            }
            if store.refusedSHA256 != nil, store.refusedSHA256 != manifest.sha256 { store.refusedSHA256 = nil }
            phase = .available
            if userInitiated {
                if wasInstalling { install() }
                return
            }
            switch UpdatePolicy.automatic(manifest, skippedBuild: skippedBuild, failedBuild: failedInstall?.build,
                                          refusedSHA256: store.refusedSHA256, downloads: automaticallyDownloads,
                                          canInstall: installLocation != nil) {
            case .hold: break
            case .announce: announce(manifest, ready: false)
            case .download: startDownload(thenInstall: false, userInitiated: false)
            }
        } catch {
            phase = userInitiated ? .failed(UpdateError.describe(error)) : (before == .upToDate ? .idle : before)
        }
    }

    /// Nothing newer is on offer: what was kept of an older offer goes. A
    /// development build shares the staging folder with the installed Porto
    /// and leaves it alone.
    private func forget() {
        offer = nil
        staged = nil
        if failedInstall != nil {
            failedInstall = nil
            store.failedInstall = nil
        }
        if actsByItself { clearStaging() }
    }

    // MARK: - What the person asks for

    /// Download: fetch and check the offer now. Asking for a skipped or a
    /// refused release takes it off those lists.
    func download() {
        guard let offer, work == nil, phase == .available || isFailed else { return }
        if skippedBuild == offer.build {
            skippedBuild = nil
            store.skippedBuild = nil
        }
        startDownload(thenInstall: false, userInitiated: true)
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    /// Cancel: the download stops here and now, and what it fetched is removed.
    func cancel() {
        guard endWork() else { return }
        phase = offer == nil ? .idle : .available
    }

    /// Skip This Version: not offered, fetched or installed again until a
    /// newer release, or until the person asks for it. What was already
    /// fetched of it goes too, the checked app included, so nothing installs
    /// when Porto quits and nothing is waiting at the next launch.
    func skipThisVersion() {
        guard phase != .installing, let build = offer?.build ?? failedInstall?.build else { return }
        skippedBuild = build
        store.skippedBuild = build
        endWork()
        staged = nil
        failedInstall = nil
        store.failedInstall = nil
        clearStaging()
        phase = offer == nil ? .idle : .available
    }

    /// Install & Relaunch: the staged copy is checked once more, the installer
    /// is started, and Porto quits; the installer opens the new version.
    func installAndRelaunch() {
        guard phase == .ready, let feed, let offer, let staged, let target = installLocation else { return }
        phase = .installing
        let context = UpdateStager.Context(feed: feed, staging: staging, policy: policy, installedBuild: runningBuild, floor: store.floor)
        Task {
            // It has sat in a folder this user can write to since it was checked.
            guard (try? await UpdateStager.check(offer, context: context)) != nil else {
                self.staged = nil
                clearStaging()
                phase = .failed(UpdateError.notSigned.message)
                return
            }
            guard startHelper(staged: staged, target: target, relaunch: true) else {
                phase = .ready
                return
            }
            NSApp.terminate(nil)
            // Still here: the quit was refused. The installer waits for as long
            // as Porto runs, so it is stopped (it has changed nothing yet) and
            // the update stays ready.
            helper?.terminate()
            helper = nil
            phase = .ready
        }
    }

    /// Install Again, after an install that failed: the copy already checked
    /// goes in (after every check again); when it is no longer there, the
    /// release is fetched as usual and installed when it is ready.
    func installAgain() {
        guard let failed = failedInstall, work == nil, canCheckForUpdates else { return }
        guard let offer, offer.build >= failed.build else {
            installsAfterCheck = true
            checkForUpdates()
            return
        }
        install()
    }

    private func install() {
        if staged != nil {
            phase = .ready
            installAndRelaunch()
        } else {
            startDownload(thenInstall: true, userInitiated: true)
        }
    }

    func openDownloadPage() {
        NSWorkspace.shared.open(AppInfo.repository.appendingPathComponent("releases/latest"))
    }

    /// From applicationWillTerminate: a checked update that is waiting goes in
    /// now, and Porto stays closed. A download under way keeps what it has, so
    /// the next launch goes on from there.
    func willTerminate() {
        guard helper == nil, phase == .ready, automaticallyDownloads, actsByItself, failedInstall == nil,
              let staged, let target = installLocation else { return }
        startHelper(staged: staged, target: target, relaunch: false)
    }

    // MARK: - Download, check, stage

    private func startDownload(thenInstall: Bool, userInitiated: Bool) {
        guard let offer, let feed, work == nil else { return }
        phase = .downloading(received: 0, total: Int64(offer.size))
        attempt += 1
        let mine = attempt
        let previous = ending
        ending = nil
        let target = installLocation
        let otherVolume = target.flatMap { Self.volume(of: $0) != Self.volume(of: staging.dir) ? $0 : nil }
        let context = UpdateStager.Context(feed: feed, staging: staging, policy: policy, installedBuild: runningBuild,
                                           floor: store.floor, installed: otherVolume)
        let pace = Pace()
        work = Task { [weak self] in
            await previous?.value
            do {
                let app = try await UpdateStager.stage(offer, context: context) { stage in
                    if case .downloading(let received, let total) = stage, received < total, !pace.isDue() { return }
                    Task { @MainActor in
                        guard let self, self.attempt == mine else { return }
                        switch (stage, self.phase) {
                        case (.downloading(let received, let total), .downloading): self.phase = .downloading(received: received, total: total)
                        case (.verifying, .downloading): self.phase = .verifying
                        default: break
                        }
                    }
                }
                guard let self, self.attempt == mine else { return }
                self.work = nil
                self.staged = app
                self.store.refusedSHA256 = nil
                self.phase = .ready
                if thenInstall {
                    self.installAndRelaunch()
                } else if !userInitiated {
                    self.announce(offer, ready: true)
                }
            } catch {
                // A cancelled attempt's end says nothing: the state is already a newer one's.
                guard let self, self.attempt == mine else { return }
                self.work = nil
                if let refusal = error as? UpdateError, refusal.isRefusal { self.store.refusedSHA256 = offer.sha256 }
                self.phase = userInitiated ? .failed(UpdateError.describe(error)) : .available
            }
        }
    }

    /// Cancels the download under way. Its task may run on for a moment
    /// (unpacking can't be stopped part-way); from here it is no longer the
    /// current one, and it removes what it fetched as it ends.
    @discardableResult
    private func endWork() -> Bool {
        guard let work else { return false }
        work.cancel()
        let previous = ending
        ending = Task.detached {
            await previous?.value
            await work.value
        }
        self.work = nil
        attempt += 1
        return true
    }

    private func clearStaging() {
        let previous = ending
        let staging = staging
        ending = Task.detached(priority: .utility) {
            await previous?.value
            staging.clear()
        }
    }

    private static func volume(of url: URL) -> URL? {
        var at = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: at.path), at.path != "/" { at.deleteLastPathComponent() }
        return (try? at.resourceValues(forKeys: [.volumeURLKey]))?.volume
    }

    /// Lets a progress report through ten times a second.
    private final class Pace: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date.distantPast

        func isDue() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard Date().timeIntervalSince(last) >= 0.1 else { return false }
            last = Date()
            return true
        }
    }

    // MARK: - The installer

    /// Starts Porto's own executable as the installer (UpdateInstaller). It
    /// waits for this process to exit and outlives it: a child is handed on,
    /// not ended, when its parent quits.
    @discardableResult
    private func startHelper(staged: URL, target: URL, relaunch: Bool) -> Bool {
        guard helper == nil, let executable = Bundle.main.executableURL else { return false }
        let process = Process()
        process.executableURL = executable
        process.arguments = [UpdateInstaller.flag, staged.path, target.path, "--wait", String(getpid())] + (relaunch ? ["--relaunch"] : [])
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // It only ends while Porto still runs when it could not begin.
        process.terminationHandler = { [weak self] ended in
            Task { @MainActor in
                guard let self, self.helper === ended else { return }
                self.helper = nil
                if self.phase == .installing { self.phase = .ready }
            }
        }
        guard (try? process.run()) != nil else { return false }
        helper = process
        return true
    }

    // MARK: - Saying so

    /// One notification per release: it is ready, or it is there to download.
    private func announce(_ manifest: UpdateManifest, ready: Bool) {
        guard store.announcedBuild != manifest.build else { return }
        store.announcedBuild = manifest.build
        if ready {
            AlertCenter.shared.postUpdate(title: L10n.format("Porto %@ is ready to install", manifest.version),
                                          body: L10n.text("It installs when you quit Porto. To install it now, open Settings, then About."))
        } else {
            AlertCenter.shared.postUpdate(title: L10n.format("Porto %@ is available", manifest.version),
                                          body: L10n.text("Open Settings, then About, to download it."))
        }
    }

    /// Opens Settings on About, once the menu bar icon has given the app a way to open windows.
    func showInSettings() {
        SettingsRoute.shared.pane = .about
        Task {
            for _ in 0..<60 where AppDelegate.openSettings == nil { try? await Task.sleep(for: .milliseconds(500)) }
            AppDelegate.openSettings?()
        }
    }
}

/// Reading update.json: over https from the release host, or from this Mac's
/// own address in a test, and never sent on to anywhere else.
enum UpdateFeed {
    static func fetch(_ feed: UpdateSource.Feed, configuration: URLSessionConfiguration = .ephemeral) async throws -> UpdateManifest {
        var request = URLRequest(url: feed.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Porto/\(AppInfo.version) (macOS)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: configuration, delegate: RedirectGuard(feed: feed), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var data = Data()
        let response: URLResponse
        do {
            let (bytes, answer) = try await session.bytes(for: request)
            response = answer
            for try await byte in bytes {
                data.append(byte)
                if data.count > UpdateManifest.largestManifest { throw UpdateError.unreadable }
            }
        } catch let error as UpdateError {
            throw error
        } catch {
            throw UpdateError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw UpdateError.unreadable }
        guard http.statusCode == 200 else { throw UpdateError.server(http.statusCode) }
        return try UpdateManifest.parse(data, feed: feed)
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let feed: UpdateSource.Feed

        init(feed: UpdateSource.Feed) { self.feed = feed }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map { UpdateSource.allowsRedirect(to: $0, feed: feed) } == true ? request : nil)
        }
    }
}
