import CryptoKit
import Foundation
import Testing
@testable import Porto

// Everything here stays on this Mac: requests are answered by a stub inside
// the test process, apps are throwaway bundles signed ad hoc in a temporary
// folder, and the updater's memory is a property list beside them.

// One test at a time: a signature check waits on queues of macOS's own, and a
// pool's worth of tests all waiting at once leaves nothing to run them.
@Suite(.serialized)
struct UpdaterTests {
    // MARK: - The feed and update.json

    private let production = UpdateSource.Feed(url: URL(string: "https://github.com/KalonEdge/porto/releases/latest/download/update.json")!, isTest: false)

    private func json(_ changes: [String: Any?] = [:]) -> Data {
        var fields: [String: Any] = [
            "version": "1.1.0", "build": 2, "minimumSystemVersion": "14.0", "size": 1_234_567,
            "sha256": String(repeating: "ab", count: 32), "notes": "### New\n- One thing\n",
            "url": "https://github.com/KalonEdge/porto/releases/download/v1.1.0/Porto-2.zip",
        ]
        for (key, value) in changes { fields[key] = value }
        return try! JSONSerialization.data(withJSONObject: fields)
    }

    @Test func readsAWholeManifest() throws {
        let manifest = try UpdateManifest.parse(json(), feed: production)
        #expect(manifest.version == "1.1.0")
        #expect(manifest.build == 2)
        #expect(manifest.size == 1_234_567)
        #expect(manifest.sha256 == String(repeating: "ab", count: 32))
        #expect(manifest.minimumSystemVersion == "14.0")
        #expect(manifest.notes == "### New\n- One thing")
        #expect(manifest.url.absoluteString == "https://github.com/KalonEdge/porto/releases/download/v1.1.0/Porto-2.zip")
        // What is kept on disk reads back as the same release.
        #expect(try UpdateManifest.parse(manifest.data, feed: production) == manifest)
        #expect(try UpdateManifest.parse(json(["build": "7"]), feed: production).build == 7)
        #expect(try UpdateManifest.parse(json(["sha256": String(repeating: "AB", count: 32)]), feed: production).sha256 == manifest.sha256)
    }

    @Test func refusesManifestsThatAreNotAWholeRelease() {
        let broken: [[String: Any?]] = [
            ["version": nil], ["version": "1.1-beta"], ["version": "v1.1"], ["build": nil], ["build": 0], ["build": -3], ["build": "two"],
            ["sha256": nil], ["sha256": "abc"], ["sha256": String(repeating: "zz", count: 32)],
            ["size": nil], ["size": 0], ["size": "12"], ["size": UpdateManifest.largestArchive + 1],
            ["url": nil], ["url": 7], ["minimumSystemVersion": "sonoma"],
        ]
        for change in broken {
            #expect(throws: UpdateError.unreadable, "\(change)") { try UpdateManifest.parse(json(change), feed: production) }
        }
        #expect(throws: UpdateError.unreadable) { try UpdateManifest.parse(Data("[1, 2]".utf8), feed: production) }
        #expect(throws: UpdateError.unreadable) { try UpdateManifest.parse(Data(count: UpdateManifest.largestManifest + 1), feed: production) }
    }

    @Test func theArchiveMustBeAmongTheFeedsOwnReleases() {
        let elsewhere = [
            "http://github.com/KalonEdge/porto/releases/download/v1.1.0/Porto-2.zip",
            "https://github.com.evil.example/KalonEdge/porto/releases/download/v1.1.0/Porto-2.zip",
            "https://evil.example/KalonEdge/porto/releases/download/v1.1.0/Porto-2.zip",
            "https://github.com/Someone/else/releases/download/v1.1.0/Porto-2.zip",
            "https://github.com/KalonEdge/porto/releases/download/../../../Someone/else/Porto-2.zip",
            "https://user:secret@github.com/KalonEdge/porto/releases/download/v1.1.0/Porto-2.zip",
            "https://github.com:8443/KalonEdge/porto/releases/download/v1.1.0/Porto-2.zip",
            "https://github.com/KalonEdge/porto/releases/download/v1.1.0/Porto-2.zip?to=elsewhere",
            "http://127.0.0.1:8000/Porto-2.zip",
            "file:///tmp/Porto-2.zip",
        ]
        for url in elsewhere {
            #expect(throws: UpdateError.foreignDownload, "\(url)") { try UpdateManifest.parse(json(["url": url]), feed: production) }
        }
        #expect((try? UpdateManifest.parse(json(["url": "https://github.com/kalonedge/Porto/releases/download/v1.1.0/Porto-2.zip"]), feed: production)) != nil)
    }

    @Test func plainHTTPIsOnlyForThisMacsAddressInATest() throws {
        let configured = production.url.absoluteString
        // Without the variable, only the https feed on the release host.
        #expect(UpdateSource.feed(configured: configured, environment: [:]) == production)
        for bad in ["http://github.com/KalonEdge/porto/releases/latest/download/update.json",
                    "https://example.com/KalonEdge/porto/releases/latest/download/update.json",
                    "https://github.com/KalonEdge/porto/releases/latest/download/appcast.xml",
                    "https://github.com/KalonEdge/porto/update.json",
                    "https://github.com/KalonEdge/porto/releases/latest/download/update.json?x=1", "", "update.json"] {
            #expect(UpdateSource.feed(configured: bad, environment: [:]) == nil, "\(bad)")
        }
        #expect(UpdateSource.feed(configured: nil, environment: [:]) == nil)

        // The variable counts for 127.0.0.1 and nothing else.
        let local = "http://127.0.0.1:8765/feed/update.json"
        let test = try #require(UpdateSource.feed(configured: configured, environment: [UpdateSource.Variable.feed: local]))
        #expect(test.isTest && test.url.absoluteString == local)
        for other in ["http://localhost:8765/update.json", "http://192.168.1.20:8765/update.json", "http://example.com/update.json",
                      "http://127.0.0.1.example.com/update.json", "http://user@127.0.0.1:8765/update.json", "ftp://127.0.0.1/update.json"] {
            #expect(UpdateSource.feed(configured: configured, environment: [UpdateSource.Variable.feed: other]) == production, "\(other)")
            #expect(UpdateSource.testFeed(environment: [UpdateSource.Variable.feed: other]) == nil)
        }

        // A test feed's files are on its own server; a release feed never takes http.
        #expect((try? UpdateManifest.parse(json(["url": "http://127.0.0.1:8765/feed/Porto-2.zip"]), feed: test)) != nil)
        #expect(throws: UpdateError.foreignDownload) { try UpdateManifest.parse(json(["url": "http://127.0.0.1:9999/Porto-2.zip"]), feed: test) }
        #expect(throws: UpdateError.foreignDownload) { try UpdateManifest.parse(json(["url": "http://10.0.0.1:8765/Porto-2.zip"]), feed: test) }
        #expect(throws: UpdateError.foreignDownload) { try UpdateManifest.parse(json(), feed: test) }
    }

    @Test func requestsOnlyFollowTheReleaseHostsOwnStorage() {
        let allowed = ["https://objects.githubusercontent.com/github-production-release-asset/1/abc",
                       "https://release-assets.githubusercontent.com/x", "https://github.com/KalonEdge/porto/releases/download/v1.1.0/update.json"]
        for url in allowed { #expect(UpdateSource.allowsRedirect(to: URL(string: url)!, feed: production), "\(url)") }
        let refused = ["http://objects.githubusercontent.com/x", "https://githubusercontent.com.evil.example/x", "https://evil.example/x",
                       "http://127.0.0.1:8000/x", "https://user@github.com/x"]
        for url in refused { #expect(!UpdateSource.allowsRedirect(to: URL(string: url)!, feed: production), "\(url)") }
        let test = UpdateSource.Feed(url: URL(string: "http://127.0.0.1:8765/update.json")!, isTest: true)
        #expect(UpdateSource.allowsRedirect(to: URL(string: "http://127.0.0.1:8765/other.zip")!, feed: test))
        #expect(!UpdateSource.allowsRedirect(to: URL(string: "http://127.0.0.1:1/other.zip")!, feed: test))
        #expect(!UpdateSource.allowsRedirect(to: URL(string: "https://github.com/x")!, feed: test))
    }

    @Test func fetchesTheManifestAndSaysWhatWentWrong() async throws {
        let server = Stub()
        let feed = server.feed
        server.serve("update.json", Stub.File(data: json(["url": server.url("Porto-2.zip").absoluteString])))
        #expect(try await UpdateFeed.fetch(feed, configuration: server.configuration).build == 2)

        server.serve("update.json", Stub.File(data: json()))   // names a download on another host
        await #expect(throws: UpdateError.foreignDownload) { try await UpdateFeed.fetch(feed, configuration: server.configuration) }
        server.serve("update.json", Stub.File(data: Data("<html>".utf8)))
        await #expect(throws: UpdateError.unreadable) { try await UpdateFeed.fetch(feed, configuration: server.configuration) }
        server.serve("update.json", Stub.File(data: Data(count: UpdateManifest.largestManifest + 10)))
        await #expect(throws: UpdateError.unreadable) { try await UpdateFeed.fetch(feed, configuration: server.configuration) }
        server.serve("update.json", nil)
        await #expect(throws: UpdateError.server(404)) { try await UpdateFeed.fetch(feed, configuration: server.configuration) }
    }

    // MARK: - The floor and Skip This Version

    private func manifest(build: Int, minimum: String? = nil) -> UpdateManifest {
        UpdateManifest(version: "1.\(build).0", build: build, url: URL(string: "https://github.com/KalonEdge/porto/releases/download/v1/Porto.zip")!,
                       sha256: String(repeating: "0\(build % 10)", count: 32), size: 1000, minimumSystemVersion: minimum, notes: "")
    }

    @Test func neverOffersABuildAtOrBelowTheRunningOneOrBelowTheFloor() {
        let system = OperatingSystemVersion(majorVersion: 14, minorVersion: 5, patchVersion: 0)
        #expect(UpdatePolicy.decide(manifest(build: 5), runningBuild: 5, floor: nil, system: system) == .upToDate)
        #expect(UpdatePolicy.decide(manifest(build: 4), runningBuild: 5, floor: nil, system: system) == .upToDate)
        #expect(UpdatePolicy.decide(manifest(build: 6), runningBuild: 5, floor: nil, system: system) == .offer)
        #expect(UpdatePolicy.decide(manifest(build: 6), runningBuild: 5, floor: 5, system: system) == .offer)
        // Rolled back to 3 on a Mac that already ran 8: 6 is a replay, 8 and 9 are not.
        #expect(UpdatePolicy.decide(manifest(build: 6), runningBuild: 3, floor: 8, system: system) == .replay(floor: 8))
        #expect(UpdatePolicy.decide(manifest(build: 8), runningBuild: 3, floor: 8, system: system) == .offer)
        #expect(UpdatePolicy.decide(manifest(build: 9), runningBuild: 3, floor: 8, system: system) == .offer)
        // A release for a newer macOS isn't offered here.
        #expect(UpdatePolicy.decide(manifest(build: 6, minimum: "15.0"), runningBuild: 5, floor: nil, system: system) == .upToDate)
        #expect(UpdatePolicy.decide(manifest(build: 6, minimum: "14.5"), runningBuild: 5, floor: nil, system: system) == .offer)
        #expect(UpdatePolicy.decide(manifest(build: 6, minimum: "14.5.1"), runningBuild: 5, floor: nil, system: system) == .upToDate)

        #expect(UpdatePolicy.raised(nil, to: 4) == 4)
        #expect(UpdatePolicy.raised(3, to: 4) == 4)
        #expect(UpdatePolicy.raised(9, to: 4) == 9)
    }

    @Test func skipHoldsWhateverTheAutomaticSwitchesSay() {
        let offer = manifest(build: 6)
        for downloads in [true, false] {
            #expect(UpdatePolicy.automatic(offer, skippedBuild: 6, failedBuild: nil, refusedSHA256: nil, downloads: downloads, canInstall: true) == .hold)
        }
        // Only that version: a newer release is offered as usual.
        #expect(UpdatePolicy.automatic(manifest(build: 7), skippedBuild: 6, failedBuild: nil, refusedSHA256: nil, downloads: true, canInstall: true) == .download)
        #expect(UpdatePolicy.automatic(offer, skippedBuild: nil, failedBuild: nil, refusedSHA256: nil, downloads: true, canInstall: true) == .download)
        #expect(UpdatePolicy.automatic(offer, skippedBuild: nil, failedBuild: nil, refusedSHA256: nil, downloads: false, canInstall: true) == .announce)
        #expect(UpdatePolicy.automatic(offer, skippedBuild: nil, failedBuild: nil, refusedSHA256: nil, downloads: true, canInstall: false) == .announce)
        // An install that failed, or a download that was refused, is not tried again unasked.
        #expect(UpdatePolicy.automatic(offer, skippedBuild: nil, failedBuild: 6, refusedSHA256: nil, downloads: true, canInstall: true) == .hold)
        #expect(UpdatePolicy.automatic(offer, skippedBuild: nil, failedBuild: nil, refusedSHA256: offer.sha256, downloads: true, canInstall: true) == .hold)
    }

    @Test func theStoreRemembersBetweenLaunches() throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("state.plist")
        let store = UpdateStore(file: file)
        #expect(store.floor == nil && store.skippedBuild == nil && store.failedInstall == nil)
        #expect(store.automaticallyChecks && store.automaticallyDownloads)
        store.floor = 7
        store.skippedBuild = 9
        store.automaticallyDownloads = false
        store.failedInstall = .init(build: 9, version: "1.9.0", reason: .swap)

        let again = UpdateStore(file: file)
        #expect(again.floor == 7)
        #expect(again.skippedBuild == 9)
        #expect(again.automaticallyChecks && !again.automaticallyDownloads)
        #expect(again.failedInstall == .init(build: 9, version: "1.9.0", reason: .swap, shown: false))
        again.skippedBuild = nil
        again.failedInstall = nil
        #expect(store.skippedBuild == nil && store.failedInstall == nil && store.floor == 7)

        // A test's memory is a file in its own folder, never Porto's defaults.
        let environment = [UpdateSource.Variable.feed: "http://127.0.0.1:1/update.json", UpdateSource.Variable.folder: scratch.url.path]
        #expect(UpdateStaging.current(environment: environment).dir.path == scratch.url.appendingPathComponent("Update").path)
        UpdateStore.current(environment: environment).floor = 11
        #expect(store.floor == 11)
    }

    // MARK: - Room

    @Test func asksForRoomBeforeDownloading() {
        let archive = 10 << 20
        let whole = UpdateSpace.needed(archive: archive, alreadyFetched: 0)
        #expect(whole == Int64(archive) + UpdateSpace.unpackedEstimate(archive: archive) + UpdateSpace.margin)
        // What is still to fetch, not what is already here.
        #expect(UpdateSpace.needed(archive: archive, alreadyFetched: 4 << 20) == whole - (4 << 20))
        #expect(UpdateSpace.needed(archive: archive, alreadyFetched: Int64(archive) * 2) == whole - Int64(archive))

        #expect(UpdateSpace.shortfall(needed: whole, free: whole) == nil)
        #expect(UpdateSpace.shortfall(needed: whole, free: nil) == nil)
        #expect(UpdateSpace.shortfall(needed: whole, free: whole - 1) == .noSpace(needed: whole, free: whole - 1))

        let message = UpdateError.noSpace(needed: 380_000_000, free: 12_500_000).message
        #expect(message.contains(ByteCountFormatter.string(fromByteCount: 380_000_000, countStyle: .file)))
        #expect(message.contains(ByteCountFormatter.string(fromByteCount: 12_500_000, countStyle: .file)))
        #expect(UpdateSpace.free(at: FileManager.default.temporaryDirectory.appendingPathComponent("not/there/yet")) ?? 0 > 0)
    }

    // MARK: - Who signed it

    @Test func theRequirementNamesOurTeamAndPortosBundleID() {
        let text = UpdateSignature.requirementText()
        #expect(text.hasPrefix(#"anchor apple generic and certificate leaf[subject.OU] = "7WL33ZY7R2" and identifier "com.porto.app""#))
        // Issued by the Developer ID authority, to a Developer ID Application certificate.
        #expect(text.contains("certificate 1[field.1.2.840.113635.100.6.2.6] exists"))
        #expect(text.contains("certificate leaf[field.1.2.840.113635.100.6.1.13] exists"))
        #expect(UpdateSignature.requirementText(team: "ABCDE12345", bundleID: "com.example.app").contains(#"subject.OU] = "ABCDE12345" and identifier "com.example.app""#))
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess)
    }

    @Test func refusesAppsThatAreNotSignedByUs() throws {
        let scratch = try Scratch()
        let adHoc = try Fixture.app(in: scratch.folder("adhoc"), build: 2)
        let other = try Fixture.app(in: scratch.folder("other"), build: 2, bundleID: "com.example.other")
        let unsigned = try Fixture.app(in: scratch.folder("unsigned"), build: 2, sign: false)

        // The release rule: an ad-hoc signature is nobody's, whatever it calls itself.
        #expect(UpdateSignature.refusal(of: adHoc) != nil)
        #expect(UpdateSignature.refusal(of: other) != nil)
        #expect(UpdateSignature.refusal(of: unsigned) != nil)
        #expect(!UpdateSignature.isRelease(adHoc))
        #expect(throws: UpdateError.notSigned) { try UpdateVerifier.check(app: adHoc, policy: .developerID, newerThan: 1, floor: nil) }

        // The test rule still wants a whole signature under Porto's bundle id.
        #expect(UpdateSignature.refusal(of: adHoc, policy: .testAdHoc) == nil)
        #expect(UpdateSignature.refusal(of: other, policy: .testAdHoc) != nil)
        #expect(UpdateSignature.refusal(of: unsigned, policy: .testAdHoc) != nil)

        // Changed after signing: the seal no longer holds.
        let tampered = try Fixture.app(in: scratch.folder("tampered"), build: 2)
        try Data("changed".utf8).write(to: tampered.appendingPathComponent("Contents/Resources/notes.txt"))
        #expect(UpdateSignature.refusal(of: tampered, policy: .testAdHoc) != nil)
        let added = try Fixture.app(in: scratch.folder("added"), build: 2)
        try Data("extra".utf8).write(to: added.appendingPathComponent("Contents/Resources/extra.txt"))
        #expect(UpdateSignature.refusal(of: added, policy: .testAdHoc) != nil)
    }

    @Test func theAdHocRuleNeedsTheLocalTestFeedAndACopyThatIsNotARelease() {
        let feed = UpdateSource.Variable.feed, allow = UpdateSource.Variable.allowAdHoc
        let local = "http://127.0.0.1:8765/update.json"
        #expect(UpdateSignature.policy(environment: [feed: local, allow: "1"], installedIsRelease: false) == .testAdHoc)
        // Any one of the three missing, and the release rule stands.
        #expect(UpdateSignature.policy(environment: [allow: "1"], installedIsRelease: false) == .developerID)
        #expect(UpdateSignature.policy(environment: [feed: local], installedIsRelease: false) == .developerID)
        #expect(UpdateSignature.policy(environment: [feed: local, allow: "0"], installedIsRelease: false) == .developerID)
        #expect(UpdateSignature.policy(environment: [feed: local, allow: "1"], installedIsRelease: true) == .developerID)
        #expect(UpdateSignature.policy(environment: [feed: "http://example.com/update.json", allow: "1"], installedIsRelease: false) == .developerID)
        #expect(UpdateSignature.policy(environment: [feed: "https://github.com/KalonEdge/porto/releases/latest/download/update.json", allow: "1"],
                                       installedIsRelease: false) == .developerID)
        #expect(UpdateSignature.policy(environment: [:], installedIsRelease: false) == .developerID)
    }

    @Test func aCandidateMustBeTheReleaseDescribedAndNewer() throws {
        let scratch = try Scratch()
        let app = try Fixture.app(in: scratch.folder("unpacked"), build: 5, version: "1.5.0")
        let unpacked = app.deletingLastPathComponent()
        let described = UpdateManifest(version: "1.5.0", build: 5, url: URL(string: "http://127.0.0.1:1/Porto.zip")!,
                                       sha256: String(repeating: "0", count: 64), size: 1, minimumSystemVersion: nil, notes: "")
        #expect(try UpdateVerifier.check(unpacked: unpacked, policy: .testAdHoc, expecting: described, newerThan: 4, floor: nil).path == app.path)
        #expect(try UpdateVerifier.check(unpacked: unpacked, policy: .testAdHoc, expecting: described, newerThan: 4, floor: 5).path == app.path)
        // Not newer than what is installed, or below the floor.
        #expect(throws: UpdateError.mismatch) { try UpdateVerifier.check(unpacked: unpacked, policy: .testAdHoc, newerThan: 5, floor: nil) }
        #expect(throws: UpdateError.mismatch) { try UpdateVerifier.check(unpacked: unpacked, policy: .testAdHoc, newerThan: 9, floor: nil) }
        #expect(throws: UpdateError.replay) { try UpdateVerifier.check(unpacked: unpacked, policy: .testAdHoc, newerThan: 4, floor: 6) }
        // Not the build or version update.json named.
        for (version, build) in [("1.5.0", 6), ("1.6.0", 5)] {
            let other = UpdateManifest(version: version, build: build, url: described.url, sha256: described.sha256, size: 1, minimumSystemVersion: nil, notes: "")
            #expect(throws: UpdateError.mismatch) { try UpdateVerifier.check(unpacked: unpacked, policy: .testAdHoc, expecting: other, newerThan: 4, floor: nil) }
        }
        // Something beside the app in the unpacked folder.
        try Data().write(to: unpacked.appendingPathComponent("stray"))
        #expect(throws: UpdateError.unsafeArchive) { try UpdateVerifier.check(unpacked: unpacked, policy: .testAdHoc, newerThan: 4, floor: nil) }
    }

    // MARK: - Unpacking

    @Test func unpacksARealArchiveAsItWasSigned() throws {
        let scratch = try Scratch()
        let app = try Fixture.app(in: scratch.folder("source"), build: 2, sign: false)
        // An executable, and a link that stays inside the app.
        try FileManager.default.createSymbolicLink(atPath: app.appendingPathComponent("Contents/Resources/current").path, withDestinationPath: "../MacOS/Porto")
        try Fixture.sign(app)
        let zip = scratch.url.appendingPathComponent("Porto.zip")
        try Fixture.zip(app, to: zip)

        let root = scratch.url.appendingPathComponent("unpacked")
        try UpdateArchive.unpack(zip, into: root)
        let unpacked = root.appendingPathComponent("Porto.app")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["Porto.app"])
        #expect(FileManager.default.isExecutableFile(atPath: unpacked.appendingPathComponent("Contents/MacOS/Porto").path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: unpacked.appendingPathComponent("Contents/Resources/current").path) == "../MacOS/Porto")
        #expect(try Data(contentsOf: unpacked.appendingPathComponent("Contents/MacOS/Porto")) == Data(contentsOf: app.appendingPathComponent("Contents/MacOS/Porto")))
        // Byte for byte what was signed: the seal still holds.
        #expect(UpdateSignature.refusal(of: unpacked, policy: .testAdHoc) == nil)
        try UpdateArchive.checkTree(root)
        // Never over something that is already there.
        #expect(throws: UpdateError.unsafeArchive) { try UpdateArchive.unpack(zip, into: root) }
    }

    /// With PORTO_UPDATE_TEST_ARCHIVE naming a Porto-<build>.zip (ad-hoc
    /// signed, as scripts/update-test-feed.sh makes it): the packaged app, with
    /// its fonts and its signed translations bundle, unpacks with its seal whole.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PORTO_UPDATE_TEST_ARCHIVE"] != nil))
    func unpacksAPackagedPorto() throws {
        let zip = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PORTO_UPDATE_TEST_ARCHIVE"]))
        let scratch = try Scratch()
        let root = scratch.url.appendingPathComponent("unpacked")
        try UpdateArchive.unpack(zip, into: root)
        let app = root.appendingPathComponent("Porto.app")
        #expect(UpdateSignature.refusal(of: app, policy: .testAdHoc) == nil)
        #expect(UpdateBundleInfo(app: app)?.identifier == UpdateSource.bundleID)
        #expect(FileManager.default.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/Porto").path))
    }

    @Test func refusesArchivesThatReachOutsideTheApp() throws {
        let scratch = try Scratch()
        let inside = Zip.Entry("Porto.app/Contents/Info.plist", Data("x".utf8))
        let hostile: [(String, [Zip.Entry])] = [
            ("climbs out", [inside, Zip.Entry("Porto.app/../../escaped.txt", Data("x".utf8))]),
            ("climbs out at the start", [Zip.Entry("../escaped.txt", Data("x".utf8))]),
            ("absolute path", [inside, Zip.Entry("/tmp/porto-update-escaped.txt", Data("x".utf8))]),
            ("backslashes", [inside, Zip.Entry("Porto.app\\..\\escaped.txt", Data("x".utf8))]),
            ("empty part", [inside, Zip.Entry("Porto.app//escaped.txt", Data("x".utf8))]),
            ("dot part", [inside, Zip.Entry("Porto.app/./escaped.txt", Data("x".utf8))]),
            ("beside the app", [inside, Zip.Entry("Other.app/Contents/Info.plist", Data("x".utf8))]),
            ("no app at all", [Zip.Entry("readme.txt", Data("x".utf8))]),
            ("link to an absolute path", [inside, Zip.Entry("Porto.app/Contents/link", Data("/etc".utf8), mode: 0o120755)]),
            ("link that climbs out", [inside, Zip.Entry("Porto.app/Contents/link", Data("../../outside".utf8), mode: 0o120755)]),
            ("link out, then a file through it", [Zip.Entry("Porto.app/out", Data("..".utf8), mode: 0o120755), Zip.Entry("Porto.app/out/escaped.txt", Data("x".utf8))]),
            ("a file through a link", [inside, Zip.Entry("Porto.app/in", Data("Contents".utf8), mode: 0o120755), Zip.Entry("Porto.app/in/through.txt", Data("x".utf8))]),
            ("the app itself is a link", [Zip.Entry("Porto.app", Data("/Applications".utf8), mode: 0o120755)]),
            ("the same file twice", [inside, inside]),
            ("a device", [inside, Zip.Entry("Porto.app/Contents/null", Data(), mode: 0o020666)]),
            ("says less than it holds", [inside, Zip.Entry("Porto.app/Contents/bomb", Data(count: 1 << 20), deflate: true, claims: 10)]),
            ("says more than it holds", [inside, Zip.Entry("Porto.app/Contents/short", Data(count: 100), deflate: true, claims: 5000)]),
        ]
        for (index, (what, entries)) in hostile.enumerated() {
            let zip = scratch.url.appendingPathComponent("hostile-\(index).zip")
            try Zip.data(entries).write(to: zip)
            let root = scratch.url.appendingPathComponent("out-\(index)")
            #expect(throws: UpdateError.unsafeArchive, "\(what)") { try UpdateArchive.unpack(zip, into: root) }
        }
        // Nothing was written outside the folders unpacked into.
        let left = try FileManager.default.subpathsOfDirectory(atPath: scratch.url.path).filter { $0.contains("escaped") }
        #expect(left.isEmpty, "\(left)")
        #expect(!FileManager.default.fileExists(atPath: "/tmp/porto-update-escaped.txt"))
        #expect(!FileManager.default.fileExists(atPath: scratch.url.deletingLastPathComponent().appendingPathComponent("escaped.txt").path))

        // The same entries, harmless, unpack.
        let fine = scratch.url.appendingPathComponent("fine.zip")
        try Zip.data([inside, Zip.Entry("Porto.app/Contents/Resources/", Data(), mode: 0o040755),
                      Zip.Entry("Porto.app/Contents/Resources/packed.txt", Data(repeating: 7, count: 300_000), deflate: true),
                      Zip.Entry("Porto.app/Contents/link", Data("Resources/packed.txt".utf8), mode: 0o120755),
                      Zip.Entry("__MACOSX/Porto.app/._Info.plist", Data("ignored".utf8))]).write(to: fine)
        let root = scratch.url.appendingPathComponent("fine")
        try UpdateArchive.unpack(fine, into: root)
        #expect(try Data(contentsOf: root.appendingPathComponent("Porto.app/Contents/link")) == Data(repeating: 7, count: 300_000))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("__MACOSX").path))
    }

    @Test func capsWhatAnArchiveMayUnpackTo() throws {
        let scratch = try Scratch()
        let big = scratch.url.appendingPathComponent("big.zip")
        try Zip.data([Zip.Entry("Porto.app/a", Data(count: 600_000), deflate: true), Zip.Entry("Porto.app/b", Data(count: 600_000), deflate: true)]).write(to: big)
        #expect(throws: UpdateError.unsafeArchive) {
            try UpdateArchive.unpack(big, into: scratch.url.appendingPathComponent("big"), limits: .init(bytes: 1_000_000))
        }
        try UpdateArchive.unpack(big, into: scratch.url.appendingPathComponent("room"), limits: .init(bytes: 1_200_000))

        let many = scratch.url.appendingPathComponent("many.zip")
        try Zip.data((0..<40).map { Zip.Entry("Porto.app/file-\($0)", Data("x".utf8)) }).write(to: many)
        #expect(throws: UpdateError.unsafeArchive) {
            try UpdateArchive.unpack(many, into: scratch.url.appendingPathComponent("many"), limits: .init(entries: 39))
        }
        #expect(UpdateArchive.Limits().bytes == 512 << 20)

        for junk in [Data(), Data("not a zip at all, just some text that is long enough".utf8), Data(count: 4096)] {
            let file = scratch.url.appendingPathComponent("junk.zip")
            try junk.write(to: file)
            #expect(throws: UpdateError.unsafeArchive) { try UpdateArchive.unpack(file, into: scratch.url.appendingPathComponent("junk")) }
        }
    }

    @Test func walksAnUnpackedTreeWithoutFollowingAnything() throws {
        let scratch = try Scratch()
        let fm = FileManager.default
        func tree(_ name: String, _ build: (URL) throws -> Void) throws -> URL {
            let root = scratch.url.appendingPathComponent(name)
            try fm.createDirectory(at: root.appendingPathComponent("Porto.app/Contents"), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: root.appendingPathComponent("Porto.app/Contents/Info.plist"))
            try build(root.appendingPathComponent("Porto.app"))
            return root
        }
        try UpdateArchive.checkTree(try tree("plain") { _ in })
        try UpdateArchive.checkTree(try tree("inside") { try fm.createSymbolicLink(atPath: $0.appendingPathComponent("Contents/link").path, withDestinationPath: "Info.plist") })
        let outside = [
            try tree("absolute") { try fm.createSymbolicLink(atPath: $0.appendingPathComponent("Contents/link").path, withDestinationPath: "/etc/hosts") },
            try tree("climbs") { try fm.createSymbolicLink(atPath: $0.appendingPathComponent("Contents/link").path, withDestinationPath: "../../../outside") },
            try tree("sideways") { try fm.createSymbolicLink(atPath: $0.appendingPathComponent("link").path, withDestinationPath: "../Other.app") },
            try tree("pipe") { #expect(mkfifo($0.appendingPathComponent("Contents/pipe").path, 0o644) == 0) },
            try tree("setuid") { #expect(chmod($0.appendingPathComponent("Contents/Info.plist").path, 0o4755) == 0) },
        ]
        for root in outside {
            #expect(throws: UpdateError.unsafeArchive, "\(root.lastPathComponent)") { try UpdateArchive.checkTree(root) }
        }
        #expect(throws: UpdateError.unsafeArchive) { try UpdateArchive.checkTree(try tree("large") { _ in }, limits: .init(bytes: 0)) }

        #expect(UpdateArchive.linkStaysInside(target: "../MacOS/Porto", at: ["Porto.app", "Contents", "Resources", "current"]))
        #expect(UpdateArchive.linkStaysInside(target: "Versions/Current/Thing", at: ["Porto.app", "Contents", "Frameworks", "Thing.framework", "Thing"]))
        #expect(!UpdateArchive.linkStaysInside(target: "..", at: ["Porto.app", "link"]))
        #expect(!UpdateArchive.linkStaysInside(target: "a/../../..", at: ["Porto.app", "Contents", "link"]))
        #expect(!UpdateArchive.linkStaysInside(target: "/Applications", at: ["Porto.app", "Contents", "link"]))
        #expect(!UpdateArchive.linkStaysInside(target: "", at: ["Porto.app", "Contents", "link"]))
        #expect(UpdateArchive.components(of: "Porto.app/Contents/") == ["Porto.app", "Contents"])
        #expect(UpdateArchive.components(of: "Porto.app/../x") == nil)
        #expect(UpdateArchive.components(of: "/Porto.app") == nil)
        #expect(UpdateArchive.components(of: "Porto.app/a\nb") == nil)
    }

    // MARK: - Downloading

    /// An archive of a signed throwaway Porto, the release that describes it,
    /// and a stub server that has it.
    private struct Release {
        let server = Stub()
        let scratch: Scratch
        let archive: Data
        let manifest: UpdateManifest
        let staging: UpdateStaging

        init(build: Int = 2, bundleID: String = UpdateSource.bundleID) throws {
            scratch = try Scratch()
            let app = try Fixture.app(in: scratch.folder("source"), build: build, bundleID: bundleID)
            let zip = scratch.url.appendingPathComponent("source.zip")
            try Fixture.zip(app, to: zip)
            archive = try Data(contentsOf: zip)
            manifest = UpdateManifest(version: "1.\(build).0", build: build, url: server.url("Porto-\(build).zip"), sha256: Fixture.sha256(archive),
                                      size: archive.count, minimumSystemVersion: "14.0", notes: "- Notes")
            staging = UpdateStaging(dir: scratch.url.appendingPathComponent("Update"))
            server.serve("Porto-\(build).zip", Stub.File(data: archive))
        }

        func context(policy: UpdateSignature.Policy = .testAdHoc, installedBuild: Int = 1, floor: Int? = nil) -> UpdateStager.Context {
            UpdateStager.Context(feed: server.feed, staging: staging, policy: policy, installedBuild: installedBuild, floor: floor,
                                 installed: nil, configuration: server.configuration)
        }

        var left: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: staging.dir.path)) ?? []).sorted() }
    }

    @Test func downloadsChecksAndStagesARelease() async throws {
        let release = try Release()
        let stages = Recorder<String>()
        let app = try await UpdateStager.stage(release.manifest, context: release.context()) { stage in
            switch stage {
            case .downloading(let received, let total): stages.add(received == total ? "whole" : "part")
            case .verifying: stages.add("verifying")
            }
        }
        #expect(app.path == release.staging.app.path)
        #expect(UpdateBundleInfo(app: app)?.build == 2)
        #expect(stages.all.contains("whole") && stages.all.last == "verifying")
        // Only the checked app and the release it is are kept.
        #expect(release.left == ["staged.json", "unpacked"])
        #expect(release.staging.stagedManifest(feed: release.server.feed) == release.manifest)
        #expect(UpdateStaging.holding(app)?.dir.path == release.staging.dir.path)
        #expect(UpdateStaging.holding(release.scratch.url.appendingPathComponent("source/Porto.app")) == nil)

        // Asked again: the kept app, after every check again, and no request.
        let before = release.server.requests("Porto-2.zip").count
        #expect(try await UpdateStager.stage(release.manifest, context: release.context()) { _ in }.path == app.path)
        #expect(release.server.requests("Porto-2.zip").count == before)
        // Tampered with since: not used; fetched and checked afresh.
        try Data("changed".utf8).write(to: app.appendingPathComponent("Contents/Resources/notes.txt"))
        _ = try await UpdateStager.stage(release.manifest, context: release.context()) { _ in }
        #expect(release.server.requests("Porto-2.zip").count == before + 1)
        #expect(UpdateSignature.refusal(of: release.staging.app, policy: .testAdHoc) == nil)
    }

    @Test func refusesADownloadThatIsNotTheFileDescribed() async throws {
        let release = try Release()
        // Other bytes of the same length: the SHA-256 differs.
        var other = release.archive
        other[other.count / 2] ^= 0xFF
        release.server.serve("Porto-2.zip", Stub.File(data: other))
        await #expect(throws: UpdateError.mismatch) { try await UpdateStager.stage(release.manifest, context: release.context()) { _ in } }
        #expect(release.left.isEmpty, "\(release.left)")

        // The right start, then more than the release holds: stopped by its size.
        release.server.serve("Porto-2.zip", Stub.File(data: release.archive + Data(count: 4096)))
        await #expect(throws: UpdateError.mismatch) { try await UpdateStager.stage(release.manifest, context: release.context()) { _ in } }
        #expect(release.left.isEmpty, "\(release.left)")
        // The same, from a server that doesn't say how much is coming.
        release.server.serve("Porto-2.zip", Stub.File(data: release.archive + Data(count: 4096), saysLength: false))
        await #expect(throws: UpdateError.mismatch) { try await UpdateStager.stage(release.manifest, context: release.context()) { _ in } }
        #expect(release.left.isEmpty, "\(release.left)")
        // Fewer bytes than described.
        release.server.serve("Porto-2.zip", Stub.File(data: release.archive.prefix(release.archive.count - 10)))
        await #expect(throws: UpdateError.mismatch) { try await UpdateStager.stage(release.manifest, context: release.context()) { _ in } }
        #expect(release.left.isEmpty, "\(release.left)")

        release.server.serve("Porto-2.zip", nil)
        await #expect(throws: UpdateError.server(404)) { try await UpdateStager.stage(release.manifest, context: release.context()) { _ in } }
    }

    @Test func aDownloadThatFailsItsChecksLeavesNothingBehind() async throws {
        // The file described, with an app nobody signed for us inside.
        let release = try Release()
        await #expect(throws: UpdateError.notSigned) { try await UpdateStager.stage(release.manifest, context: release.context(policy: .developerID)) { _ in } }
        #expect(release.left.isEmpty, "\(release.left)")

        let other = try Release(bundleID: "com.example.other")
        await #expect(throws: UpdateError.notSigned) { try await UpdateStager.stage(other.manifest, context: other.context()) { _ in } }
        #expect(other.left.isEmpty, "\(other.left)")

        // Not newer than what is installed, and below the floor.
        await #expect(throws: UpdateError.mismatch) { try await UpdateStager.stage(release.manifest, context: release.context(installedBuild: 2)) { _ in } }
        #expect(release.left.isEmpty, "\(release.left)")
        await #expect(throws: UpdateError.replay) { try await UpdateStager.stage(release.manifest, context: release.context(floor: 3)) { _ in } }
        #expect(release.left.isEmpty, "\(release.left)")

        // A zip that is the size and hash described, and reaches outside the app.
        let hostile = try Zip.data([Zip.Entry("Porto.app/../../escaped.txt", Data("x".utf8))])
        let described = UpdateManifest(version: "1.2.0", build: 2, url: release.server.url("hostile.zip"), sha256: Fixture.sha256(hostile),
                                       size: hostile.count, minimumSystemVersion: nil, notes: "")
        release.server.serve("hostile.zip", Stub.File(data: hostile))
        await #expect(throws: UpdateError.unsafeArchive) { try await UpdateStager.stage(described, context: release.context()) { _ in } }
        #expect(release.left.isEmpty, "\(release.left)")
    }

    @Test func goesOnFromWhereAnInterruptedDownloadStopped() async throws {
        let release = try Release()
        let cut = release.archive.count * 2 / 5
        release.server.serve("Porto-2.zip", Stub.File(data: release.archive, etag: "\"v2\"", dropsFirstRequestAt: cut))

        // The connection drops part-way: what arrived is kept, with whose it is.
        await #expect(throws: URLError.self) { try await UpdateStager.stage(release.manifest, context: release.context()) { _ in } }
        #expect(release.left == ["Porto.zip.partial", "partial.json"])
        let kept = UpdateStaging.size(of: release.staging.partial)
        #expect(kept > 0 && kept <= Int64(cut))
        #expect(release.staging.fetched(of: release.manifest) == kept)
        #expect(UpdateDownload.Record.read(release.staging.partialRecord)?.validator == "\"v2\"")
        #expect(release.server.requests("Porto-2.zip").map(\.range) == [nil])

        // The next attempt asks for the rest only, of the same file, and the whole checks out.
        let first = Recorder<Int64>()
        let app = try await UpdateStager.stage(release.manifest, context: release.context()) { stage in
            if case .downloading(let received, _) = stage, first.all.isEmpty { first.add(received) }
        }
        let asked = release.server.requests("Porto-2.zip")
        #expect(asked.count == 2)
        #expect(asked.last?.range == "bytes=\(kept)-")
        #expect(asked.last?.ifRange == "\"v2\"")
        #expect(asked.last?.status == 206)
        #expect(asked.last?.sent == release.archive.count - Int(kept))
        #expect((first.all.first ?? 0) > kept)
        #expect(UpdateSignature.refusal(of: app, policy: .testAdHoc) == nil)
        #expect(release.left == ["staged.json", "unpacked"])
    }

    @Test func startsOverWhenWhatWasKeptCanNoLongerBeContinued() async throws {
        // The file on the server changed: If-Range no longer matches, and the whole file comes back.
        let changed = try Release()
        let cut = changed.archive.count / 2
        changed.server.serve("Porto-2.zip", Stub.File(data: changed.archive, etag: "\"old\"", dropsFirstRequestAt: cut))
        await #expect(throws: URLError.self) { try await UpdateStager.stage(changed.manifest, context: changed.context()) { _ in } }
        changed.server.serve("Porto-2.zip", Stub.File(data: changed.archive, etag: "\"new\""))
        _ = try await UpdateStager.stage(changed.manifest, context: changed.context()) { _ in }
        #expect(changed.server.requests("Porto-2.zip").last?.status == 200)
        #expect(changed.left == ["staged.json", "unpacked"])

        // A server that can't send a part sends the whole file, and that is used.
        let whole = try Release()
        whole.server.serve("Porto-2.zip", Stub.File(data: whole.archive, ranges: false, dropsFirstRequestAt: cut))
        await #expect(throws: URLError.self) { try await UpdateStager.stage(whole.manifest, context: whole.context()) { _ in } }
        _ = try await UpdateStager.stage(whole.manifest, context: whole.context()) { _ in }
        #expect(whole.server.requests("Porto-2.zip").map(\.status) == [200, 200])

        // What was kept is not the start of this release: the continued file
        // fails its hash once, and is fetched again from the start.
        let stale = try Release()
        try FileManager.default.createDirectory(at: stale.staging.dir, withIntermediateDirectories: true)
        try Data(repeating: 9, count: cut).write(to: stale.staging.partial)
        UpdateDownload.Record(sha256: stale.manifest.sha256, size: stale.manifest.size, url: stale.manifest.url.absoluteString, validator: nil)
            .write(to: stale.staging.partialRecord)
        _ = try await UpdateStager.stage(stale.manifest, context: stale.context()) { _ in }
        #expect(stale.server.requests("Porto-2.zip").map(\.range) == ["bytes=\(cut)-", nil])
        #expect(stale.left == ["staged.json", "unpacked"])

        // A part kept for another release is never continued.
        let other = try Release()
        try FileManager.default.createDirectory(at: other.staging.dir, withIntermediateDirectories: true)
        try Data(repeating: 9, count: cut).write(to: other.staging.partial)
        UpdateDownload.Record(sha256: String(repeating: "f", count: 64), size: other.manifest.size, url: other.manifest.url.absoluteString, validator: nil)
            .write(to: other.staging.partialRecord)
        _ = try await UpdateStager.stage(other.manifest, context: other.context()) { _ in }
        #expect(other.server.requests("Porto-2.zip").map(\.range) == [nil])
    }

    @Test func cancelStopsAtOnceAndCleansUp() async throws {
        let release = try Release()
        // The server sends a third and then says nothing more.
        release.server.serve("Porto-2.zip", Stub.File(data: release.archive, stallsAt: release.archive.count / 3))
        let arrived = Recorder<Int64>()
        let task = Task {
            try await UpdateStager.stage(release.manifest, context: release.context()) { stage in
                if case .downloading(let received, _) = stage { arrived.add(received) }
            }
        }
        while arrived.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(FileManager.default.fileExists(atPath: release.staging.partial.path))
        let started = Date()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(release.left.isEmpty, "\(release.left)")

        // Cancelled before it began: nothing is asked for.
        let before = release.server.requests("Porto-2.zip").count
        let early = Task {
            try await Task.sleep(for: .seconds(60))
            return try await UpdateStager.stage(release.manifest, context: release.context()) { _ in }
        }
        early.cancel()
        await #expect(throws: CancellationError.self) { try await early.value }
        #expect(release.server.requests("Porto-2.zip").count == before)
    }

    // MARK: - The swap

    /// An installed Porto and a newer one staged for it, in a scratch folder.
    private struct Install {
        let scratch: Scratch
        let target: URL
        let staging: UpdateStaging
        let store: UpdateStore
        var request: UpdateInstaller.Request { .init(staged: staging.app, target: target) }

        init(installed: Int = 1, staged: Int = 2, stagedBundleID: String = UpdateSource.bundleID) throws {
            scratch = try Scratch()
            target = try Fixture.app(in: scratch.folder("Applications"), build: installed)
            staging = UpdateStaging(dir: scratch.url.appendingPathComponent("Update"))
            try FileManager.default.createDirectory(at: staging.dir, withIntermediateDirectories: true)
            _ = try Fixture.app(in: staging.unpacked, build: staged, bundleID: stagedBundleID)
            try Data("{}".utf8).write(to: staging.stagedRecord)
            store = UpdateStore(file: scratch.url.appendingPathComponent("state.plist"))
        }

        var installedBuild: Int? { UpdateBundleInfo(app: target)?.build }
        var beside: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path)) ?? []).sorted() }
        var staged: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: staging.dir.path)) ?? []).filter { $0 != "install.lock" && $0 != "install.log" }.sorted() }
    }

    @Test func readsTheInstallersArguments() {
        let flag = UpdateInstaller.flag
        #expect(flag == "--apply-update")
        let staged = "/tmp/Update/unpacked/Porto.app", target = "/Applications/Porto.app"
        #expect(UpdateInstaller.request(from: ["Porto", flag, staged, target])
            == .init(staged: URL(fileURLWithPath: staged), target: URL(fileURLWithPath: target)))
        #expect(UpdateInstaller.request(from: ["Porto", flag, staged, target, "--wait", "4242", "--relaunch"])
            == .init(staged: URL(fileURLWithPath: staged), target: URL(fileURLWithPath: target), waitFor: 4242, relaunch: true))
        for bad in [["Porto", flag], ["Porto", flag, staged], ["Porto", "--other", staged, target], ["Porto", flag, "relative/Porto.app", target],
                    ["Porto", flag, staged, "/Applications/Porto"], ["Porto", flag, staged, target, "--wait"],
                    ["Porto", flag, staged, target, "--wait", "1"], ["Porto", flag, staged, target, "--force"]] {
            #expect(UpdateInstaller.request(from: bad) == nil, "\(bad)")
        }
    }

    @Test func exchangesTheInstalledAppForTheNewOneInOneStep() throws {
        let install = try Install()
        let waited = Recorder<pid_t>()
        var request = install.request
        request.waitFor = 4242
        let outcome = UpdateInstaller.run(request, staging: install.staging, store: install.store, policy: .testAdHoc) { waited.add($0) }
        #expect(outcome == .installed)
        #expect(waited.all == [4242])
        #expect(install.installedBuild == 2)
        #expect(UpdateSignature.refusal(of: install.target, policy: .testAdHoc) == nil)
        // Nothing left beside the app, nothing left staged, nothing to say.
        #expect(install.beside == ["Porto.app"])
        #expect(install.staged.isEmpty, "\(install.staged)")
        #expect(install.store.failedInstall == nil)
        #expect(FileManager.default.fileExists(atPath: install.staging.log.path))
    }

    @Test func theExchangeIsOneAtomicRename() throws {
        let scratch = try Scratch()
        let a = scratch.url.appendingPathComponent("a.app"), b = scratch.url.appendingPathComponent("b.app")
        for (folder, mark) in [(a, "old"), (b, "new")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(mark.utf8).write(to: folder.appendingPathComponent("mark"))
        }
        #expect(renamex_np(b.path, a.path, UInt32(RENAME_SWAP)) == 0)
        // Both names hold a whole folder, the other one.
        #expect(try String(contentsOf: a.appendingPathComponent("mark"), encoding: .utf8) == "new")
        #expect(try String(contentsOf: b.appendingPathComponent("mark"), encoding: .utf8) == "old")
        // With nothing to exchange with, nothing moves: the installed app is never left without one.
        #expect(renamex_np(scratch.url.appendingPathComponent("missing.app").path, a.path, UInt32(RENAME_SWAP)) != 0)
        #expect(try String(contentsOf: a.appendingPathComponent("mark"), encoding: .utf8) == "new")
        #expect(UpdateInstaller.candidate(for: URL(fileURLWithPath: "/Applications/Porto.app")).path == "/Applications/.Porto.app.update")
    }

    @Test func checksTheCopyAgainBeforeTheExchange() throws {
        // Under the release rule an ad-hoc copy is refused at the last step too.
        let install = try Install()
        #expect(UpdateInstaller.run(install.request, staging: install.staging, store: install.store, policy: .developerID) == .refused)
        #expect(install.installedBuild == 1)
        #expect(install.beside == ["Porto.app"])
        // Everything of it is gone, and the failure is on record, not yet said.
        #expect(install.staged.isEmpty, "\(install.staged)")
        #expect(install.store.failedInstall == .init(build: 2, version: "1.2.0", reason: .signature, shown: false))

        // Changed in the staging folder after it was checked there.
        let tampered = try Install()
        try Data("changed".utf8).write(to: tampered.staging.app.appendingPathComponent("Contents/Resources/notes.txt"))
        #expect(UpdateInstaller.run(tampered.request, staging: tampered.staging, store: tampered.store, policy: .testAdHoc) == .refused)
        #expect(tampered.installedBuild == 1)
        #expect(tampered.store.failedInstall?.reason == .signature)

        // Another app, a build that is not newer, a build below the floor.
        let other = try Install(stagedBundleID: "com.example.other")
        #expect(UpdateInstaller.run(other.request, staging: other.staging, store: other.store, policy: .testAdHoc) == .refused)
        let same = try Install(installed: 2, staged: 2)
        #expect(UpdateInstaller.run(same.request, staging: same.staging, store: same.store, policy: .testAdHoc) == .refused)
        let older = try Install(installed: 3, staged: 2)
        #expect(UpdateInstaller.run(older.request, staging: older.staging, store: older.store, policy: .testAdHoc) == .refused)
        #expect(older.installedBuild == 3)
        let below = try Install()
        below.store.floor = 5
        #expect(UpdateInstaller.run(below.request, staging: below.staging, store: below.store, policy: .testAdHoc) == .refused)
        #expect(below.installedBuild == 1 && below.beside == ["Porto.app"])
    }

    @Test func aFailedInstallIsRecordedAndKeepsWhatWasStaged() throws {
        for step in ["copy", "swap"] {
            let install = try Install()
            let outcome = UpdateInstaller.run(install.request, staging: install.staging, store: install.store, policy: .testAdHoc, hooks: .init(failing: step))
            #expect(outcome == (step == "copy" ? .copyFailed : .swapFailed))
            #expect(install.installedBuild == 1)
            #expect(install.beside == ["Porto.app"])
            #expect(install.store.failedInstall?.build == 2)
            #expect(install.store.failedInstall?.reason == (step == "copy" ? .copy : .swap))
            #expect(install.store.failedInstall?.shown == false)
            // The checked copy is still there: Install Again needs no download.
            #expect(install.staged == ["staged.json", "unpacked"])
            // Asked again, it goes in, and the record goes with it.
            #expect(UpdateInstaller.run(install.request, staging: install.staging, store: install.store, policy: .testAdHoc) == .installed)
            #expect(install.installedBuild == 2 && install.store.failedInstall == nil)
        }
        let verify = try Install()
        #expect(UpdateInstaller.run(verify.request, staging: verify.staging, store: verify.store, policy: .testAdHoc, hooks: .init(failing: "verify")) == .refused)
        #expect(verify.staged.isEmpty && verify.store.failedInstall?.reason == .signature)

        // Nothing installed to replace, and one installer at a time.
        let gone = try Install()
        try FileManager.default.removeItem(at: gone.target)
        #expect(UpdateInstaller.run(gone.request, staging: gone.staging, store: gone.store, policy: .testAdHoc) == .nothingToReplace)
        #expect(!FileManager.default.fileExists(atPath: gone.target.path))
        let busy = try Install()
        let held = try #require(UpdateInstaller.Lock(busy.staging.lock))
        #expect(UpdateInstaller.run(busy.request, staging: busy.staging, store: busy.store, policy: .testAdHoc) == .busy)
        #expect(busy.installedBuild == 1 && busy.store.failedInstall == nil)
        held.release()
        #expect(UpdateInstaller.run(busy.request, staging: busy.staging, store: busy.store, policy: .testAdHoc) == .installed)
    }

    @Test func theNextLaunchClearsWhatAnInterruptedInstallLeft() throws {
        let fm = FileManager.default
        // Stopped before the exchange: a copy beside the app, and a journal.
        let before = try Install()
        let candidate = UpdateInstaller.candidate(for: before.target)
        try fm.copyItem(at: before.staging.app, to: candidate)
        UpdateInstaller.Journal(build: 2, version: "1.2.0", target: before.target.path, step: .copying).write(to: before.staging.journal)
        UpdateInstaller.settle(app: before.target, runningBuild: 1, staging: before.staging, store: before.store)
        #expect(before.beside == ["Porto.app"])
        #expect(before.installedBuild == 1)
        #expect(!fm.fileExists(atPath: before.staging.journal.path))
        // The old app still opens, the install is on record, and the checked copy can go in when asked.
        #expect(before.store.failedInstall == .init(build: 2, version: "1.2.0", reason: .interrupted, shown: false))
        #expect(before.staged == ["staged.json", "unpacked"])
        #expect(UpdateInstaller.run(before.request, staging: before.staging, store: before.store, policy: .testAdHoc) == .installed)

        // Stopped after the exchange: the new app is in place and the old one sits beside it.
        let after = try Install()
        #expect(renamex_np(after.staging.app.path, after.target.path, UInt32(RENAME_SWAP)) == 0)
        try fm.moveItem(at: after.staging.app, to: UpdateInstaller.candidate(for: after.target))
        // Locked and read-only, as an old version's folders can be.
        let locked = UpdateInstaller.candidate(for: after.target).appendingPathComponent("Contents/Resources")
        #expect(chmod(locked.path, 0o555) == 0)
        UpdateInstaller.Journal(build: 2, version: "1.2.0", target: after.target.path, step: .swapped).write(to: after.staging.journal)
        UpdateInstaller.settle(app: after.target, runningBuild: 2, staging: after.staging, store: after.store)
        #expect(after.beside == ["Porto.app"])
        #expect(after.installedBuild == 2)
        #expect(after.staged.isEmpty, "\(after.staged)")
        #expect(after.store.failedInstall == nil)

        // Only waiting for Porto to quit when it stopped: nothing was tried, nothing to say.
        let waiting = try Install()
        UpdateInstaller.Journal(build: 2, version: "1.2.0", target: waiting.target.path, step: .waiting).write(to: waiting.staging.journal)
        UpdateInstaller.settle(app: waiting.target, runningBuild: 1, staging: waiting.staging, store: waiting.store)
        #expect(waiting.store.failedInstall == nil && waiting.staged == ["staged.json", "unpacked"])

        // While an installer holds the lock, a launch leaves everything alone.
        let working = try Install()
        try fm.copyItem(at: working.staging.app, to: UpdateInstaller.candidate(for: working.target))
        let held = try #require(UpdateInstaller.Lock(working.staging.lock))
        UpdateInstaller.settle(app: working.target, runningBuild: 1, staging: working.staging, store: working.store)
        #expect(working.beside == [".Porto.app.update", "Porto.app"])
        held.release()

        // No staging folder at all: a leftover beside the app still goes.
        let bare = try Install()
        try fm.copyItem(at: bare.staging.app, to: UpdateInstaller.candidate(for: bare.target))
        try fm.removeItem(at: bare.staging.dir)
        UpdateInstaller.settle(app: bare.target, runningBuild: 1, staging: bare.staging, store: bare.store)
        #expect(bare.beside == ["Porto.app"])
    }

    // MARK: - Notes and words

    @Test func hebrewIsolatesVersionsAndSizes() {
        for key in ["Porto %@ is available", "Porto %@ is ready to install", "What’s new in %@", "Downloading… %@ of %@",
                    "Porto couldn’t install %@. You’re still on %@.", "The update server answered with an error (%@)."] {
            let hebrew = L10n.text(key, language: .hebrew)
            #expect(hebrew != key)
            #expect(hebrew.components(separatedBy: "\u{2066}%@\u{2069}").count == key.components(separatedBy: "%@").count, "\(key)")
        }
    }

    @Test func readsReleaseNotesLineByLine() {
        let notes = "### New\n- Porto updates itself\n* Notes in Settings\n\n### Fixes\n\nA plain line.\n"
        #expect(UpdateNotes.lines(notes) == [.heading("New"), .bullet("Porto updates itself"), .bullet("Notes in Settings"),
                                             .heading("Fixes"), .paragraph("A plain line.")])
        #expect(UpdateNotes.lines("").isEmpty)
        #expect(String(UpdateNotes.styled("Now **faster**").characters) == "Now faster")
        // A link is shown as its text and opens nothing.
        let linked = UpdateNotes.styled("See [the site](https://example.com)")
        #expect(String(linked.characters) == "See the site")
        #expect(linked.runs.allSatisfy { $0.link == nil })
    }
}

// MARK: - Fixtures

/// A folder of its own for one test. All of them go when the tests end.
private struct Scratch {
    private static let root: URL = {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("porto-update-tests-\(getpid())")
        scratchRoot = strdup(root.path)
        atexit {
            guard let scratchRoot else { return }
            let path = String(cString: scratchRoot)
            // Folders a test made read-only come off first.
            _ = try? Fixture.run("/bin/chmod", ["-R", "u+w", path])
            try? FileManager.default.removeItem(atPath: path)
        }
        return root
    }()

    let url: URL

    init() throws {
        url = Self.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func folder(_ name: String) -> URL { url.appendingPathComponent(name, isDirectory: true) }
}

private nonisolated(unsafe) var scratchRoot: UnsafeMutablePointer<CChar>?

private final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []

    func add(_ value: Value) { lock.withLock { values.append(value) } }
    var all: [Value] { lock.withLock { values } }
}

private enum Fixture {
    struct Failed: Error { let what: String }

    /// A throwaway Porto.app in `folder`: a copy of /usr/bin/true as its
    /// executable, signed ad hoc under its bundle id.
    static func app(in folder: URL, build: Int, version: String? = nil, bundleID: String = UpdateSource.bundleID, sign: Bool = true) throws -> URL {
        let fm = FileManager.default
        let app = folder.appendingPathComponent("Porto.app")
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/Porto").path)
        try Data("build \(build)".utf8).write(to: app.appendingPathComponent("Contents/Resources/notes.txt"))
        let info: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleExecutable": "Porto", "CFBundleName": "Porto", "CFBundlePackageType": "APPL",
                                   "CFBundleVersion": String(build), "CFBundleShortVersionString": version ?? "1.\(build).0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        if sign { try self.sign(app) }
        return app
    }

    static func sign(_ app: URL) throws {
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", app.path])
    }

    /// The archive a release ships: what `ditto` makes of the app.
    static func zip(_ app: URL, to zip: URL) throws {
        try run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", app.path, zip.path])
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failed(what: "\(tool) \(arguments.joined(separator: " ")): \(text)") }
        return text
    }
}

/// Writes zip files entry by entry, including ones no honest tool would.
private enum Zip {
    struct Entry {
        var name: String
        var data: Data
        /// The Unix file type and rights, as `stat` gives them.
        var mode: UInt32
        var deflate: Bool
        /// The unpacked size the zip states, when it lies.
        var claims: Int?

        init(_ name: String, _ data: Data, mode: UInt32 = 0o100644, deflate: Bool = false, claims: Int? = nil) {
            self.name = name
            self.data = data
            self.mode = mode
            self.deflate = deflate
            self.claims = claims
        }
    }

    static func data(_ entries: [Entry]) throws -> Data {
        var out = Data(), directory = Data()
        func put(_ data: inout Data, _ fields: [(value: Int, bytes: Int)]) {
            for field in fields {
                for shift in 0..<field.bytes { data.append(UInt8(field.value >> (8 * shift) & 0xFF)) }
            }
        }
        for entry in entries {
            let name = Data(entry.name.utf8)
            let packed: Data = entry.deflate ? try (entry.data as NSData).compressed(using: .zlib) as Data : entry.data
            let size = entry.claims ?? entry.data.count
            let offset = out.count
            // Method, time, date, CRC (not checked), packed size, size, name length, extra length.
            let common: [(value: Int, bytes: Int)] = [(entry.deflate ? 8 : 0, 2), (0, 2), (0, 2), (0, 4), (packed.count, 4), (size, 4), (name.count, 2), (0, 2)]
            put(&out, [(0x0403_4B50, 4), (20, 2), (0, 2)])
            put(&out, common)
            out.append(name)
            out.append(packed)
            // Made on Unix, so the type and rights are read from the top half of the attributes.
            put(&directory, [(0x0201_4B50, 4), (3 << 8 | 20, 2), (20, 2), (0, 2)])
            put(&directory, common)
            put(&directory, [(0, 2), (0, 2), (0, 2), (Int(entry.mode) << 16, 4), (offset, 4)])
            directory.append(name)
        }
        let start = out.count
        out.append(directory)
        put(&out, [(0x0605_4B50, 4), (0, 2), (0, 2), (entries.count, 2), (entries.count, 2), (directory.count, 4), (start, 4), (0, 2)])
        return out
    }
}

/// Answers the updater's requests inside the test process: a release host on
/// 127.0.0.1 that sends parts of a file when asked, drops a connection
/// part-way, or stops talking. Each instance has its own paths.
private final class Stub: @unchecked Sendable {
    struct File {
        var data: Data
        var etag: String? = "\"one\""
        var ranges = true
        var saysLength = true
        /// The first request for the file is cut off after this many bytes.
        var dropsFirstRequestAt: Int?
        /// Every request sends this many bytes and then nothing more.
        var stallsAt: Int?
    }

    struct Request {
        var range: String?
        var ifRange: String?
        var status: Int
        var sent: Int
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var files: [String: File] = [:]
    private nonisolated(unsafe) static var log: [String: [Request]] = [:]

    private let id = UUID().uuidString

    var feed: UpdateSource.Feed { UpdateSource.Feed(url: url("update.json"), isTest: true) }
    var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Loader.self]
        return configuration
    }

    func url(_ name: String) -> URL { URL(string: "http://127.0.0.1:9/\(id)/\(name)")! }

    func serve(_ name: String, _ file: File?) {
        Self.lock.withLock { Self.files[url(name).path] = file }
    }

    func requests(_ name: String) -> [Request] {
        Self.lock.withLock { Self.log[url(name).path] ?? [] }
    }

    final class Loader: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "127.0.0.1" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let client else { return }
            let asked = request.value(forHTTPHeaderField: "Range"), ifRange = request.value(forHTTPHeaderField: "If-Range")
            let (file, earlier) = Stub.lock.withLock { (Stub.files[url.path], Stub.log[url.path]?.count ?? 0) }
            func record(_ status: Int, _ sent: Int) {
                Stub.lock.withLock { Stub.log[url.path, default: []].append(Request(range: asked, ifRange: ifRange, status: status, sent: sent)) }
            }
            guard let file else {
                record(404, 0)
                client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!, cacheStoragePolicy: .notAllowed)
                client.urlProtocolDidFinishLoading(self)
                return
            }
            // The rest of the file, when it is still the file the first part came from.
            var start = 0
            if file.ranges, let asked, asked.hasPrefix("bytes="), asked.hasSuffix("-"), let from = Int(asked.dropFirst(6).dropLast()),
               from < file.data.count, ifRange == nil || ifRange == file.etag {
                start = from
            }
            var headers = ["Content-Type": "application/zip", "Accept-Ranges": file.ranges ? "bytes" : "none"]
            if file.saysLength { headers["Content-Length"] = String(file.data.count - start) }
            if let etag = file.etag { headers["ETag"] = etag }
            if start > 0 { headers["Content-Range"] = "bytes \(start)-\(file.data.count - 1)/\(file.data.count)" }
            let status = start > 0 ? 206 : 200
            client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!,
                               cacheStoragePolicy: .notAllowed)

            var stop = file.data.count
            if let drop = file.dropsFirstRequestAt, earlier == 0 { stop = min(stop, drop) }
            if let stall = file.stallsAt { stop = min(stop, stall) }
            var at = start
            while at < stop {
                let next = min(at + 16 << 10, stop)
                client.urlProtocol(self, didLoad: file.data.subdata(in: file.data.startIndex + at..<file.data.startIndex + next))
                at = next
            }
            record(status, at - start)
            if file.stallsAt != nil { return }
            if stop < file.data.count {
                // What was sent has a moment to arrive before the connection is gone.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                    client.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                }
            } else {
                client.urlProtocolDidFinishLoading(self)
            }
        }
    }
}
