import Foundation

// Porto's updates.
//
// A release carries Porto.dmg for people, Porto-<build>.zip for this updater and
// update.json, which says what the zip is (release.sh writes all three). Porto
// reads update.json from the latest release, and when it names a newer build
// that runs on this Mac it downloads the zip, checks it and keeps it ready.
//
// What gets installed is decided on this Mac, not by where the files came from:
// the zip must match the size and SHA-256 update.json gives, unpack to nothing
// but a Porto.app, and that app must be signed with our Developer ID under
// Porto's bundle id (UpdateSignature). The swap happens after Porto has quit
// (UpdateInstaller).

/// Where updates come from, and who must have signed them.
enum UpdateSource {
    /// The Developer ID team every release is signed by.
    static let teamID = "7WL33ZY7R2"
    static let bundleID = "com.porto.app"
    static let appName = "Porto.app"
    /// The Info.plist key that holds the address of update.json.
    static let feedKey = "PortoUpdateFeed"

    /// Environment variables for testing an update against a server on this Mac.
    /// None of them does anything unless `feed` names 127.0.0.1.
    enum Variable {
        /// http://127.0.0.1:<port>/…/update.json
        static let feed = "PORTO_UPDATE_TEST_FEED"
        /// "1" accepts an ad-hoc signed Porto, from a copy that is not a release itself.
        static let allowAdHoc = "PORTO_UPDATE_TEST_ALLOW_ADHOC"
        /// A scratch folder for the download and the updater's memory.
        static let folder = "PORTO_UPDATE_TEST_DIR"
        /// "copy", "verify" or "swap": the installer fails at that step.
        static let fail = "PORTO_UPDATE_TEST_FAIL"
        /// "<step>=<file>": the installer writes the file at that step and stops there.
        static let hold = "PORTO_UPDATE_TEST_HOLD"
    }

    struct Feed: Equatable, Sendable {
        let url: URL
        /// A server on this Mac, named by `Variable.feed`.
        let isTest: Bool
    }

    /// The test feed, when the variable names this Mac's own address and nothing else.
    static func testFeed(environment: [String: String]) -> Feed? {
        guard let raw = environment[Variable.feed], let url = URL(string: raw), isLocal(url) else { return nil }
        return Feed(url: url, isTest: true)
    }

    /// The feed this copy reads: the test one, or the one its Info.plist names
    /// when that is an update.json among a GitHub repository's releases.
    static func feed(configured: String?, environment: [String: String]) -> Feed? {
        if let test = testFeed(environment: environment) { return test }
        guard let configured, let url = URL(string: configured), isOnReleaseHost(url),
              url.path.contains("/releases/"), url.lastPathComponent == "update.json" else { return nil }
        return Feed(url: url, isTest: false)
    }

    private static func isLocal(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host == "127.0.0.1" && url.user == nil && url.password == nil
    }

    /// https://github.com/…, with nothing in the address that could point elsewhere.
    private static func isOnReleaseHost(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == "github.com" && url.port == nil
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil && hasPlainPath(url)
    }

    private static func hasPlainPath(_ url: URL) -> Bool {
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains("..") && !parts.contains(".")
    }

    /// Where a request for one of the feed's files may be sent on to: GitHub
    /// hands release files to its own storage hosts. A test feed stays on its server.
    static func allowsRedirect(to url: URL, feed: Feed) -> Bool {
        if feed.isTest { return isLocal(url) && url.port == feed.url.port }
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), url.user == nil, url.password == nil else { return false }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }

    /// Whether `url` is a file of the releases `feed` belongs to: the same
    /// repository's release downloads, or anything on a test feed's own server.
    static func isReleaseFile(_ url: URL, feed: Feed) -> Bool {
        if feed.isTest {
            return isLocal(url) && url.scheme?.lowercased() == feed.url.scheme?.lowercased() && url.port == feed.url.port && hasPlainPath(url)
        }
        guard isOnReleaseHost(url), let releases = feed.url.path.range(of: "/releases/") else { return false }
        let downloads = feed.url.path[..<releases.upperBound] + "download/"
        return url.path.lowercased().hasPrefix(downloads.lowercased())
    }
}

/// A release, as update.json describes it.
struct UpdateManifest: Equatable, Sendable {
    /// "1.1.0", for people.
    let version: String
    /// The build number, which is what releases are ordered by.
    let build: Int
    /// The zip, and the SHA-256 and size in bytes a download of it has to match.
    let url: URL
    let sha256: String
    let size: Int
    let minimumSystemVersion: String?
    let notes: String

    /// No update.json is bigger than this, and no update is.
    static let largestManifest = 64 << 10
    static let largestArchive = 256 << 20

    /// One update.json. Anything that is not a whole, well-formed release is
    /// refused, and so is one whose zip is not among the feed's own releases:
    /// nothing Porto fetches is steered elsewhere by the file that describes it.
    static func parse(_ data: Data, feed: UpdateSource.Feed) throws -> UpdateManifest {
        guard data.count <= largestManifest,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["version"] as? String, isVersion(version),
              let build = (json["build"] as? Int) ?? (json["build"] as? String).flatMap(Int.init), build > 0,
              let sha256 = (json["sha256"] as? String)?.lowercased(), sha256.utf8.count == 64, sha256.allSatisfy(\.isHexDigit),
              let size = json["size"] as? Int, size > 0, size <= largestArchive,
              let url = (json["url"] as? String).flatMap(URL.init(string:))
        else { throw UpdateError.unreadable }
        guard UpdateSource.isReleaseFile(url, feed: feed) else { throw UpdateError.foreignDownload }
        let minimum = json["minimumSystemVersion"] as? String
        if let minimum, !isVersion(minimum) { throw UpdateError.unreadable }
        return UpdateManifest(version: version, build: build, url: url, sha256: sha256, size: size, minimumSystemVersion: minimum,
                              notes: (json["notes"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The same shape update.json has, so a release kept on disk is read back
    /// by the same parser and held to the same rules.
    var data: Data {
        var json: [String: Any] = ["version": version, "build": build, "url": url.absoluteString, "sha256": sha256, "size": size, "notes": notes]
        if let minimumSystemVersion { json["minimumSystemVersion"] = minimumSystemVersion }
        return (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data()
    }

    /// One to four numbers with dots between them.
    static func isVersion(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return (1...4).contains(parts.count) && parts.allSatisfy { !$0.isEmpty && $0.count <= 9 && $0.allSatisfy(\.isASCII) && Int($0) != nil }
    }

    /// A release that needs a newer macOS than this Mac has isn't offered here.
    func runs(on system: OperatingSystemVersion) -> Bool {
        guard let minimumSystemVersion else { return true }
        let wanted = minimumSystemVersion.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
        let have = [system.majorVersion, system.minorVersion, system.patchVersion]
        for (a, b) in zip(have, wanted) where a != b { return a > b }
        return true
    }
}

/// What a check makes of a release, and what Porto does about one without
/// being asked. Pure, so the rules can be tested as they are applied.
enum UpdatePolicy {
    enum Decision: Equatable {
        /// Nothing newer than this copy, or not for this macOS.
        case upToDate
        /// Newer than this copy but older than a build this Mac already ran:
        /// a superseded release handed out again. Never installed.
        case replay(floor: Int)
        case offer
    }

    static func decide(_ manifest: UpdateManifest, runningBuild: Int, floor: Int?, system: OperatingSystemVersion) -> Decision {
        guard manifest.build > runningBuild, manifest.runs(on: system) else { return .upToDate }
        if let floor, manifest.build < floor { return .replay(floor: floor) }
        return .offer
    }

    /// The floor after `build` ran here: the highest build accepted, never lowered.
    static func raised(_ floor: Int?, to build: Int) -> Int { max(floor ?? build, build) }

    enum Automatic: Equatable {
        /// Leave it alone: skipped, refused before, or its install failed and
        /// is waiting for the person to ask again.
        case hold
        /// Say it is available; downloading is up to the person.
        case announce
        case download
    }

    /// What an automatic check does with an offer. Skip This Version holds
    /// whatever the automatic switches say.
    static func automatic(_ manifest: UpdateManifest, skippedBuild: Int?, failedBuild: Int?, refusedSHA256: String?,
                          downloads: Bool, canInstall: Bool) -> Automatic {
        if skippedBuild == manifest.build || failedBuild == manifest.build || refusedSHA256 == manifest.sha256 { return .hold }
        return downloads && canInstall ? .download : .announce
    }
}

/// Why an update stopped, in words for the person.
enum UpdateError: Error, Equatable {
    case unreachable
    case server(Int)
    case unreadable
    case foreignDownload
    case noSpace(needed: Int64, free: Int64)
    case mismatch
    case unsafeArchive
    case notSigned
    case replay

    /// The whole download arrived and is not the release it was described as.
    /// Fetching it again gives the same file, so automatic checks leave it alone.
    var isRefusal: Bool {
        switch self {
        case .mismatch, .unsafeArchive, .notSigned: return true
        default: return false
        }
    }

    var message: String {
        switch self {
        case .unreachable: return L10n.text("Couldn’t reach the update server. Try again in a moment.")
        case .server(let code): return L10n.format("The update server answered with an error (%@).", String(code))
        case .unreadable, .foreignDownload: return L10n.text("The update server sent something Porto doesn’t recognise.")
        case .noSpace(let needed, let free): return UpdateSpace.message(needed: needed, free: free)
        case .mismatch: return L10n.text("The download didn’t match the release, so Porto didn’t use it.")
        case .unsafeArchive: return L10n.text("The update couldn’t be unpacked safely, so Porto didn’t use it.")
        case .notSigned: return L10n.text("The update isn’t signed by Porto’s developer, so Porto didn’t install it.")
        case .replay: return L10n.text("The update server offered a version older than one this Mac already had, so Porto didn’t take it.")
        }
    }

    static func describe(_ error: Error) -> String {
        ((error as? UpdateError) ?? .unreachable).message
    }
}

/// Room for an update, asked before anything is downloaded.
enum UpdateSpace {
    static let margin: Int64 = 64 << 20

    /// The unpacked size isn't known before the download; Porto's is about
    /// twice its zip, so three times is taken.
    static func unpackedEstimate(archive: Int) -> Int64 { Int64(archive) * 3 }

    /// What is still to fetch, the app unpacked from it, and a margin.
    static func needed(archive: Int, alreadyFetched: Int64) -> Int64 {
        max(Int64(archive) - max(alreadyFetched, 0), 0) + unpackedEstimate(archive: archive) + margin
    }

    /// Nil when there is room. A volume that doesn't say how much it has free
    /// is not held against the update.
    static func shortfall(needed: Int64, free: Int64?) -> UpdateError? {
        guard let free, free < needed else { return nil }
        return .noSpace(needed: needed, free: free)
    }

    static func message(needed: Int64, free: Int64) -> String {
        L10n.format("Porto needs %@ free to update, and this Mac has %@ free. Free up some space and try again.",
                    ByteCountFormatter.string(fromByteCount: needed, countStyle: .file),
                    ByteCountFormatter.string(fromByteCount: free, countStyle: .file))
    }

    /// What is free for something the person asked for, at the nearest folder
    /// that exists (the staging folder may not yet).
    static func free(at folder: URL) -> Int64? {
        var at = folder.standardizedFileURL
        while !FileManager.default.fileExists(atPath: at.path), at.path != "/" { at.deleteLastPathComponent() }
        let values = try? at.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }
}
