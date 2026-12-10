import Foundation
import Testing
@testable import Porto

/// Runs against the real launchd, with two throwaway jobs loaded from a
/// scratch folder: `PORTO_LAUNCHD_E2E=/some/empty/folder swift test --filter LaunchdEndToEnd`.
/// Skipped otherwise. It only ever touches the com.porto.selftest.* labels and
/// unloads, re-enables and deletes them when it's done.
struct LaunchdEndToEndTests {
    private static let folder = ProcessInfo.processInfo.environment["PORTO_LAUNCHD_E2E"]
    private static let web = "com.porto.selftest.web"
    private static let watchdog = "com.porto.selftest.guard"

    @Test(.enabled(if: folder != nil), .timeLimit(.minutes(5)))
    func stopsStartsAndRestartsARealJob() throws {
        let folder = try #require(Self.folder)
        let domain = LaunchdDomain.gui(getuid())
        let port = try freePort()
        let webPlist = folder + "/\(Self.web).plist", guardPlist = folder + "/\(Self.watchdog).plist"
        let node = try #require(["/usr/local/bin/node", "/opt/homebrew/bin/node"].first { FileManager.default.isExecutableFile(atPath: $0) })
        try FileManager.default.createDirectory(atPath: folder + "/www", withIntermediateDirectories: true)
        let listen = "require('http').createServer((request, response) => response.end('ok')).listen(\(port), '127.0.0.1')"
        try write(["Label": Self.web, "ProgramArguments": [node, "-e", listen],
                   "KeepAlive": true, "RunAtLoad": true, "ThrottleInterval": 5, "WorkingDirectory": folder + "/www"], to: webPlist)
        // A watchdog that loads the web job again whenever it finds it unloaded.
        let script = """
        #!/bin/sh
        while :; do
          /bin/launchctl print \(domain.service(Self.web)) >/dev/null 2>&1 || /bin/launchctl bootstrap \(domain.target) '\(webPlist)'
          sleep 2
        done
        """
        try script.write(toFile: folder + "/guard.sh", atomically: true, encoding: .utf8)
        try write(["Label": Self.watchdog, "ProgramArguments": ["/bin/sh", folder + "/guard.sh"],
                   "KeepAlive": true, "RunAtLoad": true, "ThrottleInterval": 5, "WorkingDirectory": folder], to: guardPlist)

        func launchctl(_ arguments: String...) -> (status: Int32, output: String) {
            let result = Launchd.runLaunchctl(arguments)
            print("$ launchctl \(arguments.joined(separator: " "))  -> \(result.status) \(result.output.split(separator: "\n").first ?? "")")
            return result
        }
        // Whatever happens below, nothing of this stays behind.
        defer {
            for label in [Self.watchdog, Self.web] {
                _ = launchctl("bootout", domain.service(label))
                _ = launchctl("enable", domain.service(label))
            }
            try? FileManager.default.removeItem(atPath: folder)
            print("cleanup: loaded=\(Launchd.loadedLabels(in: domain).filter { $0.contains("porto.selftest") }.sorted()) port free=\(ProcessControl.isPortFree(port))")
        }

        #expect(launchctl("bootstrap", domain.target, webPlist).status == 0)
        #expect(launchctl("bootstrap", domain.target, guardPlist).status == 0)
        let first = try #require(waitForListener(port, differentFrom: nil, seconds: 20))
        print("serving on :\(port), pid \(first)")

        // 1. Stopping its process does nothing lasting: launchd starts it again.
        Thread.sleep(forTimeInterval: 6)
        kill(first, SIGTERM)
        let respawned = try #require(waitForListener(port, differentFrom: first, seconds: 20))
        print("killed pid \(first); launchd respawned it as pid \(respawned)")
        #expect(respawned != first)

        // 2. Detection, through the same scan the app runs.
        let engine = ScanEngine()
        let scan = engine.scan(ScanConfig(minPort: port, maxPort: port, allowlist: Preferences.defaultAllowlist))
        let server = try #require(scan.servers.first { $0.port == port }, "the scan didn't list the server")
        let supervisor = try #require(server.supervisor)
        let job = try #require(supervisor.job)
        print("detected: \(supervisor.name) keepAlive=\(job.keepAlive) runAtLoad=\(job.runAtLoad) throttle=\(job.throttleInterval ?? -1) plist=\(job.plistPath ?? "-") siblings=\(supervisor.siblings.map(\.label)) watchdog=\(supervisor.siblings.map(\.isWatchdog))")
        #expect(job.label == Self.web)
        #expect(job.domain == domain)
        #expect(job.plistPath == webPlist)
        #expect(job.keepAlive && job.runAtLoad && job.throttleInterval == 5)
        #expect(supervisor.siblings.map(\.label) == [Self.watchdog])
        #expect(supervisor.siblings.first?.isWatchdog == true)
        #expect(supervisor.siblings.first?.plistPath == guardPlist)
        #expect(server.restartsAutomatically)
        // A second scan answers from the cache.
        #expect(engine.scan(ScanConfig(minPort: port, maxPort: port, allowlist: Preferences.defaultAllowlist)).servers.first?.supervisor == supervisor)

        let defaultsName = "porto.selftest.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let actions = LaunchdActions(system: LaunchdSystem(launchctl: { arguments in
            let result = Launchd.runLaunchctl(arguments)
            if arguments.first != "print" { print("$ launchctl \(arguments.joined(separator: " "))  -> \(result.status) \(result.output)") }
            return result
        }), store: StoppedJobStore(defaults: defaults))
        let window = Launchd.verifyWindow(throttleInterval: job.throttleInterval)
        #expect(window == 10)
        func pids() -> Set<pid_t> { Launchd.listener(on: port).map { [$0.pid] } ?? [] }

        // 3. Stop for now without the watchdog: it comes back, and Porto says so.
        var original = pids()
        var steps = actions.stop(job: job, siblings: [], disable: false, port: port, name: "selftest")
        #expect(LaunchdActions.stopped(job, in: steps))
        var verdict = Launchd.verifyStopped(port: port, original: original, window: window)
        print("stop for now, web only: \(verdict)")
        guard case .cameBack(_, let returned?, _) = verdict else {
            Issue.record("expected the watchdog to bring it back, got \(verdict)")
            return
        }
        #expect(!original.contains(returned))
        #expect(actions.reconcile().isEmpty, "a job that is loaded again isn't listed as stopped")

        // 4. Stop for now with its group: watchdog first, and the port stays free.
        original = pids()
        steps = actions.stop(job: job, siblings: supervisor.siblings, disable: false, port: port, name: "selftest")
        #expect(steps.map(\.command) == [.bootout(domain, Self.watchdog), .bootout(domain, Self.web)])
        #expect(steps.allSatisfy { $0.succeeded })
        verdict = Launchd.verifyStopped(port: port, original: original, window: window)
        print("stop for now, whole group: \(verdict)")
        #expect(verdict == .stayedFree(seconds: 10))
        #expect(!Launchd.isLoaded(Self.web, in: domain) && !Launchd.isLoaded(Self.watchdog, in: domain))
        var stopped = actions.store.all()
        #expect(stopped.map(\.label) == [Self.watchdog, Self.web])
        #expect(stopped.allSatisfy { !$0.disabled && $0.port == port })
        #expect(stopped.map(\.plistPath) == [guardPlist, webPlist])
        #expect(actions.reconcile() == stopped)

        // 5. Start again.
        for entry in stopped { #expect(actions.start(entry) == nil) }
        #expect(waitForListener(port, differentFrom: nil, seconds: 20) != nil)
        #expect(Launchd.isLoaded(Self.web, in: domain) && Launchd.isLoaded(Self.watchdog, in: domain))
        #expect(actions.store.all().isEmpty)
        print("started again: listening as pid \(pids())")

        // 6. Restart: launchd replaces the process itself.
        Thread.sleep(forTimeInterval: 6)
        let before = try #require(pids().first)
        #expect(actions.restart(job)?.succeeded == true)
        let after = try #require(waitForListener(port, differentFrom: before, seconds: 20))
        print("restart: pid \(before) -> \(after)")
        #expect(Launchd.isLoaded(Self.web, in: domain))

        // 7. Stop and don't start at login.
        original = pids()
        steps = actions.stop(job: job, siblings: supervisor.siblings, disable: true, port: port, name: "selftest")
        #expect(steps.map(\.command) == [.disable(domain, Self.watchdog), .bootout(domain, Self.watchdog),
                                         .disable(domain, Self.web), .bootout(domain, Self.web)])
        #expect(steps.allSatisfy { $0.succeeded })
        verdict = Launchd.verifyStopped(port: port, original: original, window: window)
        print("stop and don't start at login: \(verdict)")
        #expect(verdict == .stayedFree(seconds: 10))
        var overrides = Launchd.runLaunchctl(["print-disabled", domain.target]).output
        print(overrides.split(separator: "\n").filter { $0.contains("porto.selftest") }.joined(separator: "\n"))
        #expect(overrides.contains("\"\(Self.web)\" => disabled") && overrides.contains("\"\(Self.watchdog)\" => disabled"))
        // Disabled means launchd refuses to load it, which is what keeps it off at login.
        #expect(launchctl("bootstrap", domain.target, webPlist).status != 0)
        #expect(!Launchd.isLoaded(Self.web, in: domain))
        stopped = actions.store.all()
        #expect(stopped.map(\.label) == [Self.watchdog, Self.web])
        #expect(stopped.allSatisfy { $0.disabled })

        // 8. Start again enables first.
        for entry in stopped { #expect(actions.start(entry) == nil) }
        #expect(waitForListener(port, differentFrom: nil, seconds: 20) != nil)
        overrides = Launchd.runLaunchctl(["print-disabled", domain.target]).output
        #expect(!overrides.contains("\"\(Self.web)\" => disabled") && !overrides.contains("\"\(Self.watchdog)\" => disabled"))
        #expect(actions.store.all().isEmpty)
        print("started again after disable: listening as pid \(pids())")
    }

    private func write(_ plist: [String: Any], to path: String) throws {
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: URL(fileURLWithPath: path))
    }

    /// The pid listening on the port, once it's one other than `previous`.
    private func waitForListener(_ port: Int, differentFrom previous: pid_t?, seconds: TimeInterval) -> pid_t? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !ProcessControl.isPortFree(port), let pid = Launchd.listener(on: port)?.pid, pid != previous { return pid }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }

    private func freePort() throws -> Int {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(bound == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            _ = $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
