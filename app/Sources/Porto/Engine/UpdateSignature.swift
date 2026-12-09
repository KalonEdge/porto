import Foundation
import Security

/// Who signed an app. An update is only ever Porto when macOS itself says its
/// signature is whole and was made by our Developer ID under Porto's bundle id.
/// Checked on the unpacked download, and again on the copy that is about to
/// replace the installed app.
enum UpdateSignature {
    enum Policy: Equatable, Sendable {
        /// Our Developer ID, Porto's bundle id. The only rule a release follows.
        case developerID
        /// Any whole signature under Porto's bundle id: a test of the updater
        /// with a build nobody notarized. See `policy(environment:installedIsRelease:)`.
        case testAdHoc
    }

    /// The requirement in the code signing language: Apple's root, issued by
    /// the Developer ID authority to a Developer ID Application certificate of
    /// our team, for exactly Porto's identifier.
    static func requirementText(_ policy: Policy = .developerID, team: String = UpdateSource.teamID,
                                bundleID: String = UpdateSource.bundleID) -> String {
        switch policy {
        case .developerID:
            return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(bundleID)\""
                + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        case .testAdHoc:
            return "identifier \"\(bundleID)\""
        }
    }

    /// Nil when `app` passes; otherwise why not. Every file in the bundle is
    /// checked against its seal, nested code and every architecture included.
    static func refusal(of app: URL, policy: Policy = .developerID) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return "no readable signature" }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText(policy) as CFString, [], &requirement) == errSecSuccess, let requirement else {
            return "no requirement"
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, nil)
        switch status {
        case errSecSuccess: return nil
        case errSecCSReqFailed: return "not signed by Porto's developer"
        case errSecCSUnsigned: return "not signed"
        default: return "signature error \(status)"
        }
    }

    /// Whether `app` is a release: signed by our Developer ID as Porto.
    static func isRelease(_ app: URL) -> Bool { refusal(of: app, policy: .developerID) == nil }

    /// The rule for this run. The ad-hoc rule needs all three: the test feed
    /// on this Mac's own address, the variable that asks for it, and an
    /// installed copy that is not a release. A released Porto never relaxes
    /// the rule, whatever its environment says.
    static func policy(environment: [String: String], installedIsRelease: @autoclosure () -> Bool) -> Policy {
        guard UpdateSource.testFeed(environment: environment) != nil,
              environment[UpdateSource.Variable.allowAdHoc] == "1", !installedIsRelease() else { return .developerID }
        return .testAdHoc
    }
}

/// What an app bundle says it is.
struct UpdateBundleInfo: Equatable, Sendable {
    let identifier: String
    let version: String
    let build: Int

    init?(app: URL) {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let identifier = info["CFBundleIdentifier"] as? String,
              let version = info["CFBundleShortVersionString"] as? String,
              let build = (info["CFBundleVersion"] as? String).flatMap(Int.init) else { return nil }
        self.identifier = identifier
        self.version = version
        self.build = build
    }
}

/// The checks every candidate goes through before it may become the installed
/// app, the same for a fresh unpack, one kept from before, and the copy the
/// installer made.
enum UpdateVerifier {
    /// `unpacked` holds Porto.app. Returns it, or throws why it was refused:
    /// the tree, the signature, the bundle id, the build the release describes,
    /// and a build that is newer than the one installed and not below the floor.
    @discardableResult
    static func check(unpacked: URL, policy: UpdateSignature.Policy, expecting manifest: UpdateManifest? = nil,
                      newerThan installedBuild: Int, floor: Int?) throws -> URL {
        try UpdateArchive.checkTree(unpacked)
        let app = unpacked.appendingPathComponent(UpdateSource.appName, isDirectory: true)
        try check(app: app, policy: policy, expecting: manifest, newerThan: installedBuild, floor: floor)
        return app
    }

    static func check(app: URL, policy: UpdateSignature.Policy, expecting manifest: UpdateManifest? = nil,
                      newerThan installedBuild: Int, floor: Int?) throws {
        guard UpdateSignature.refusal(of: app, policy: policy) == nil else { throw UpdateError.notSigned }
        guard let info = UpdateBundleInfo(app: app), info.identifier == UpdateSource.bundleID else { throw UpdateError.notSigned }
        if let manifest, info.build != manifest.build || info.version != manifest.version { throw UpdateError.mismatch }
        guard info.build > installedBuild else { throw UpdateError.mismatch }
        if let floor, info.build < floor { throw UpdateError.replay }
    }
}
