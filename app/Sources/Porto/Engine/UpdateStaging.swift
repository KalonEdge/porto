import Foundation

/// What the updater remembers between launches: Porto's defaults, or, while
/// testing against a feed on this Mac, a property list in the test's own
/// folder, so a test never touches the installed Porto's settings.
struct UpdateStore: @unchecked Sendable {
    private let file: URL?
    private let defaults: UserDefaults?

    init(file: URL) {
        self.file = file
        defaults = nil
    }

    init(defaults: UserDefaults) {
        file = nil
        self.defaults = defaults
    }

    /// The store for this run. The installer may run outside the app bundle,
    /// where the standard defaults would be somebody else's.
    static func current(environment: [String: String]) -> UpdateStore {
        if UpdateSource.testFeed(environment: environment) != nil {
            return UpdateStore(file: UpdateStaging.testFolder(environment: environment).appendingPathComponent("state.plist"))
        }
        if Bundle.main.bundleIdentifier == UpdateSource.bundleID { return UpdateStore(defaults: .standard) }
        return UpdateStore(defaults: UserDefaults(suiteName: UpdateSource.bundleID) ?? .standard)
    }

    private enum Key {
        static let floor = "updates.floor"
        static let skipped = "updates.skippedBuild"
        static let lastCheck = "updates.lastCheck"
        static let announced = "updates.announcedBuild"
        static let refused = "updates.refusedSHA256"
        static let failed = "updates.failedInstall"
        static let autoCheck = "updates.autoCheck"
        static let autoDownload = "updates.autoDownload"
    }

    private func object(_ key: String) -> Any? {
        if let defaults { return defaults.object(forKey: key) }
        return file.flatMap { NSDictionary(contentsOf: $0) }?[key]
    }

    private func set(_ value: Any?, _ key: String) {
        if let defaults {
            defaults.set(value, forKey: key)
            defaults.synchronize()
            return
        }
        guard let file else { return }
        let all = NSMutableDictionary(dictionary: NSDictionary(contentsOf: file) ?? [:])
        all[key] = value
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        all.write(to: file, atomically: true)
    }

    /// The highest build this Mac has run as a release. Nothing below it is installed.
    var floor: Int? {
        get { object(Key.floor) as? Int }
        nonmutating set { set(newValue, Key.floor) }
    }

    /// The one build the person asked not to be offered.
    var skippedBuild: Int? {
        get { object(Key.skipped) as? Int }
        nonmutating set { set(newValue, Key.skipped) }
    }

    var lastCheck: Date? {
        get { object(Key.lastCheck) as? Date }
        nonmutating set { set(newValue, Key.lastCheck) }
    }

    /// The build a notification was last posted for: said once per release.
    var announcedBuild: Int? {
        get { object(Key.announced) as? Int }
        nonmutating set { set(newValue, Key.announced) }
    }

    /// The archive whose download was refused, so it isn't fetched at every check.
    var refusedSHA256: String? {
        get { object(Key.refused) as? String }
        nonmutating set { set(newValue, Key.refused) }
    }

    /// On unless switched off; a copy updated from 1.0 keeps what was chosen there.
    var automaticallyChecks: Bool {
        get { (object(Key.autoCheck) ?? defaults?.object(forKey: "SUEnableAutomaticChecks")) as? Bool ?? true }
        nonmutating set { set(newValue, Key.autoCheck) }
    }

    var automaticallyDownloads: Bool {
        get { (object(Key.autoDownload) ?? defaults?.object(forKey: "SUAutomaticallyUpdate")) as? Bool ?? true }
        nonmutating set { set(newValue, Key.autoDownload) }
    }

    /// An install that did not happen, written by the installer after Porto
    /// quit, when nobody was looking. The next launch says so once (`shown`)
    /// and offers to try again; Porto does not try again by itself.
    struct FailedInstall: Equatable, Sendable {
        enum Reason: String, Sendable { case copy, signature, swap, interrupted }
        var build: Int
        var version: String
        var reason: Reason
        var shown = false
    }

    var failedInstall: FailedInstall? {
        get {
            guard let record = object(Key.failed) as? [String: Any], let build = record["build"] as? Int,
                  let version = record["version"] as? String,
                  let reason = (record["reason"] as? String).flatMap(FailedInstall.Reason.init(rawValue:)) else { return nil }
            return FailedInstall(build: build, version: version, reason: reason, shown: record["shown"] as? Bool ?? false)
        }
        nonmutating set {
            set(newValue.map { ["build": $0.build, "version": $0.version, "reason": $0.reason.rawValue, "shown": $0.shown] as [String: Any] }, Key.failed)
        }
    }
}

/// The folder a download and the checked new version are kept in between
/// attempts and between launches. Nothing in it is trusted: a kept download is
/// checked against the release when it completes, and a kept app goes through
/// every check again before it is used.
///
///   Porto.zip.partial + partial.json   a download that stopped, and which release and server answer it is of
///   Porto.zip                          the finished download, until it is unpacked
///   unpacked/Porto.app + staged.json   the checked new version, and the release it is
///   install.json                       the installer's journal while it works (UpdateInstaller)
///   install.lock                       held by the installer, so there is one at a time
struct UpdateStaging: Sendable {
    let dir: URL

    var partial: URL { dir.appendingPathComponent("Porto.zip.partial") }
    var partialRecord: URL { dir.appendingPathComponent("partial.json") }
    var archive: URL { dir.appendingPathComponent("Porto.zip") }
    var unpacked: URL { dir.appendingPathComponent("unpacked", isDirectory: true) }
    var app: URL { unpacked.appendingPathComponent(UpdateSource.appName, isDirectory: true) }
    var stagedRecord: URL { dir.appendingPathComponent("staged.json") }
    var journal: URL { dir.appendingPathComponent("install.json") }
    var lock: URL { dir.appendingPathComponent("install.lock") }
    var log: URL { dir.appendingPathComponent("install.log") }

    static func testFolder(environment: [String: String]) -> URL {
        if let named = environment[UpdateSource.Variable.folder], named.hasPrefix("/") { return URL(fileURLWithPath: named, isDirectory: true) }
        return FileManager.default.temporaryDirectory.appendingPathComponent("porto-update-test", isDirectory: true)
    }

    /// Porto's caches, or the test's folder with a test feed.
    static func current(environment: [String: String]) -> UpdateStaging {
        if UpdateSource.testFeed(environment: environment) != nil {
            return UpdateStaging(dir: testFolder(environment: environment).appendingPathComponent("Update", isDirectory: true))
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return UpdateStaging(dir: caches.appendingPathComponent(UpdateSource.bundleID, isDirectory: true).appendingPathComponent("Update", isDirectory: true))
    }

    /// The staging folder a staged app sits in, and only a path of exactly
    /// that shape: `…/Update/unpacked/Porto.app`.
    static func holding(_ staged: URL) -> UpdateStaging? {
        let unpacked = staged.deletingLastPathComponent(), dir = unpacked.deletingLastPathComponent()
        guard staged.lastPathComponent == UpdateSource.appName, unpacked.lastPathComponent == "unpacked", dir.lastPathComponent == "Update" else { return nil }
        return UpdateStaging(dir: dir)
    }

    /// The release whose checked app is waiting here, when all its files are
    /// the feed's own. To be checked again before it is used.
    func stagedManifest(feed: UpdateSource.Feed) -> UpdateManifest? {
        guard FileManager.default.fileExists(atPath: app.path), let data = try? Data(contentsOf: stagedRecord) else { return nil }
        return try? UpdateManifest.parse(data, feed: feed)
    }

    func markStaged(_ manifest: UpdateManifest) throws {
        try manifest.data.write(to: stagedRecord, options: .atomic)
    }

    /// How much of `manifest`'s archive an earlier attempt left here.
    func fetched(of manifest: UpdateManifest) -> Int64 {
        guard UpdateDownload.Record.read(partialRecord)?.matches(manifest) == true else { return 0 }
        return Self.size(of: partial)
    }

    static func size(of file: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    func dropDownload() {
        for item in [partial, partialRecord, archive] { try? FileManager.default.removeItem(at: item) }
    }

    func dropUnpacked() {
        for item in [stagedRecord, unpacked] { try? FileManager.default.removeItem(at: item) }
    }

    /// Everything of an update: the download and the unpacked app.
    func clear() {
        dropDownload()
        dropUnpacked()
    }
}

/// Download, verify, unpack, verify: from a release's description to a checked
/// Porto.app in the staging folder.
enum UpdateStager {
    enum Stage: Sendable {
        case downloading(received: Int64, total: Int64)
        case verifying
    }

    struct Context: Sendable {
        var feed: UpdateSource.Feed
        var staging: UpdateStaging
        var policy: UpdateSignature.Policy
        var installedBuild: Int
        var floor: Int?
        /// The installed app, when it sits on another volume than the staging folder.
        var installed: URL?
        var configuration: URLSessionConfiguration = .ephemeral
    }

    /// Runs work that blocks on a thread of its own: hashing and unpacking,
    /// and above all the signature check, which waits on queues of macOS's
    /// own. Swift's small pool of threads is never the one left waiting.
    static func offPool<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread { continuation.resume(with: Result { try work() }) }
        }
    }

    /// Every check on what is unpacked in the staging folder, for `manifest`.
    static func check(_ manifest: UpdateManifest, context: Context) async throws -> URL {
        try await offPool {
            try UpdateVerifier.check(unpacked: context.staging.unpacked, policy: context.policy, expecting: manifest,
                                     newerThan: context.installedBuild, floor: context.floor)
        }
    }

    /// Returns the staged Porto.app. What an earlier attempt for this release
    /// left is used: the checked app, after every check again, or a download
    /// that stopped, which goes on from where it stopped. Anything of another
    /// release is removed first. A failure of the checks, or a cancel, leaves
    /// nothing behind; a dropped connection keeps what it fetched.
    static func stage(_ manifest: UpdateManifest, context: Context, progress: @escaping @Sendable (Stage) -> Void) async throws -> URL {
        let fm = FileManager.default
        let staging = context.staging
        try fm.createDirectory(at: staging.dir, withIntermediateDirectories: true)

        if staging.stagedManifest(feed: context.feed) == manifest, let app = try? await check(manifest, context: context) {
            return app
        }
        staging.dropUnpacked()
        try? fm.removeItem(at: staging.archive)
        let fetched = staging.fetched(of: manifest)
        if fetched == 0 { staging.dropDownload() }

        // Room for all of it, before the first byte.
        let needed = UpdateSpace.needed(archive: manifest.size, alreadyFetched: fetched)
        if let short = UpdateSpace.shortfall(needed: needed, free: UpdateSpace.free(at: staging.dir)) { throw short }
        if let installed = context.installed,
           let short = UpdateSpace.shortfall(needed: UpdateSpace.unpackedEstimate(archive: manifest.size) + UpdateSpace.margin,
                                             free: UpdateSpace.free(at: installed.deletingLastPathComponent())) { throw short }

        do {
            var startedOver = false
            while true {
                let resumed = staging.fetched(of: manifest) > 0
                do {
                    try await UpdateDownload.fetch(manifest, feed: context.feed, staging: staging, configuration: context.configuration) {
                        progress(.downloading(received: $0, total: $1))
                    }
                    try Task.checkCancellation()
                    progress(.verifying)
                    // The size and the SHA-256 update.json gave, on the whole file.
                    guard UpdateStaging.size(of: staging.partial) == Int64(manifest.size),
                          try await offPool({ try UpdateArchive.sha256(of: staging.partial) }) == manifest.sha256 else { throw UpdateError.mismatch }
                    break
                } catch let error as UpdateError where error == .mismatch {
                    // A continued download that is not the release: once more, from the start.
                    staging.dropDownload()
                    guard resumed, !startedOver else { throw error }
                    startedOver = true
                } catch is UpdateDownload.StartOver {
                    staging.dropDownload()
                    guard resumed, !startedOver else { throw UpdateError.unreachable }
                    startedOver = true
                }
            }
            try fm.moveItem(at: staging.partial, to: staging.archive)
            try? fm.removeItem(at: staging.partialRecord)

            try await offPool { try UpdateArchive.unpack(staging.archive, into: staging.unpacked) }
            let app = try await check(manifest, context: context)
            try Task.checkCancellation()
            try fm.removeItem(at: staging.archive)
            try staging.markStaged(manifest)
            return app
        } catch let error as UpdateError where error.isRefusal || error == .replay {
            staging.clear()
            throw error
        } catch is CancellationError {
            staging.clear()
            throw CancellationError()
        } catch let error as URLError {
            // The connection: what was fetched stays, for the next attempt.
            throw error
        } catch let error as UpdateError {
            throw error
        } catch {
            staging.dropUnpacked()
            try? fm.removeItem(at: staging.archive)
            throw error
        }
    }
}
