import Foundation
import Testing
@testable import Porto

private let uid: uid_t = 501
private let gui = LaunchdDomain.gui(uid)
private let started = Date(timeIntervalSince1970: 1_800_000_000)

private func process(_ pid: pid_t, parent: pid_t, _ comm: String) -> ProcSnapshot {
    ProcSnapshot(pid: pid, ppid: parent, comm: comm, startTime: started.addingTimeInterval(TimeInterval(pid)))
}

/// A launchd job (sh → node → next-server), a server run from Terminal, one
/// under pm2 and one left behind by a shell that exited.
private let table: [pid_t: ProcSnapshot] = Dictionary(uniqueKeysWithValues: [
    process(500, parent: 1, "sh"), process(501, parent: 500, "node"), process(502, parent: 501, "node"),
    process(600, parent: 1, "Terminal"), process(601, parent: 600, "login"), process(602, parent: 601, "zsh"), process(603, parent: 602, "node"),
    process(700, parent: 1, "node"), process(701, parent: 700, "node"),
    process(800, parent: 1, "tmux"), process(801, parent: 800, "zsh"), process(802, parent: 801, "python3"),
    process(900, parent: 1, "postgres"),
    process(950, parent: 951, "node"), process(951, parent: 950, "node"),
].map { ($0.pid, $0) })

private let guiDomain = """
gui/501 = {
\ttype = login
\tservices = {
\t\t       0     78 \tio.fig.launcher
\t\t     500      - \tcom.example.dev.web
\t\t     510      - \tcom.example.dev.postgres
\t\t     520      - \tcom.example.dev.guard
\t\t       0      - \tcom.example.dev.web.helper
\t\t     530      - \tcom.example.other.thing
\t\t     600   (pe) \tapplication.com.apple.Terminal.1152921500311879915.1152921500311879920
\t}

\tunmanaged processes = {
\t\tcom.apple.xpc.launchd.unmanaged.loginwindow.441 = {
\t\t\tactive count = 9
\t\t}
\t}
\tdisabled services = {
\t\t"com.example.dev.guard" => enabled
\t}
}
"""

private let systemDomain = """
system = {
\ttype = system
\tservices = {
\t\t       0      - \tcom.apple.rpmuxd
\t\t     900      - \tcom.example.pg.daemon
\t}
}
"""

private func servicePrint(_ label: String, path: String, pid: pid_t) -> String {
    """
    gui/501/\(label) = {
    \tactive count = 1
    \tpath = \(path)
    \ttype = LaunchAgent
    \tstate = running

    \tprogram = /bin/sh
    \targuments = {
    \t\t/bin/sh
    \t\tpath = /not/the/plist
    \t}

    \tdomain = gui/501 [100020]
    \tpid = \(pid)
    }
    """
}

private func plist(_ label: String, program: [String], keepAlive: Any = true, throttle: Int? = 5) -> Data {
    var contents: [String: Any] = ["Label": label, "ProgramArguments": program, "KeepAlive": keepAlive, "RunAtLoad": true]
    if let throttle { contents["ThrottleInterval"] = throttle }
    return try! PropertyListSerialization.data(fromPropertyList: contents, format: .xml, options: 0)
}

private let agents = "/Users/me/Library/LaunchAgents"

/// launchctl and the plist folders, answered from fixtures; every command is recorded.
private final class FakeLaunchd {
    var commands: [[String]] = []
    var statuses: [String: Int32] = [:]
    var loaded: Set<String> = ["com.example.dev.web", "com.example.dev.postgres", "com.example.dev.guard", "com.example.dev.web.helper"]
    var files: [String: Data] = [
        agents + "/com.example.dev.web.plist": plist("com.example.dev.web", program: ["/bin/sh", "/Users/me/stack/web.sh"]),
        agents + "/com.example.dev.postgres.plist": plist("com.example.dev.postgres", program: ["/opt/homebrew/bin/postgres", "-D", "/Users/me/pg"]),
        agents + "/stack-guard.plist": plist("com.example.dev.guard", program: ["/bin/sh", "/Users/me/stack/guard.sh"]),
        "/Library/LaunchDaemons/com.example.pg.daemon.plist": plist("com.example.pg.daemon", program: ["/usr/local/bin/postgres"], keepAlive: ["SuccessfulExit": false], throttle: nil),
    ]

    var system: LaunchdSystem {
        LaunchdSystem(uid: uid, launchctl: { [unowned self] arguments in
            commands.append(arguments)
            let line = arguments.joined(separator: " ")
            if let status = statuses[line] { return (status, "Boot-out failed: \(status): Operation not permitted") }
            switch arguments.first {
            case "print":
                switch arguments[1] {
                case "gui/501": return (0, guiDomain)
                case "user/501": return (113, "Could not find domain for user: 501")
                case "system": return (0, systemDomain)
                case "gui/501/com.example.dev.web" where loaded.contains("com.example.dev.web"):
                    return (0, servicePrint("com.example.dev.web", path: agents + "/com.example.dev.web.plist", pid: 500))
                case "gui/501/com.example.dev.postgres" where loaded.contains("com.example.dev.postgres"):
                    return (0, servicePrint("com.example.dev.postgres", path: agents + "/com.example.dev.postgres.plist", pid: 510))
                case let service:
                    // Loaded, but launchd doesn't say from where (or the caller can't read it).
                    let label = service.split(separator: "/").last.map(String.init) ?? ""
                    return loaded.contains(label) ? (0, "\(service) = {\n\tstate = running\n}") : (113, "Could not find service")
                }
            case "bootout":
                let label = arguments[1].split(separator: "/").last.map(String.init) ?? ""
                return loaded.remove(label) == nil ? (3, "Boot-out failed: 3: No such process") : (0, "")
            case "bootstrap":
                let label = files[arguments[2]].flatMap(Launchd.readPlist)?.label ?? ""
                return loaded.insert(label).inserted ? (0, "") : (5, "Bootstrap failed: 5: Input/output error")
            default:
                return (0, "")
            }
        }, agentDirectories: [agents, "/Library/LaunchAgents"], daemonDirectories: ["/Library/LaunchDaemons"],
        contents: { [unowned self] in files[$0] },
        files: { [unowned self] directory in
            files.keys.filter { ($0 as NSString).deletingLastPathComponent == directory }.map { ($0 as NSString).lastPathComponent }
        })
    }
}

private func arguments(for process: ProcSnapshot) -> ProcArgs? {
    switch process.pid {
    case 500: return ProcArgs(executablePath: "/bin/sh", arguments: ["/bin/sh", "/Users/me/stack/web.sh"], environment: ["XPC_SERVICE_NAME": "com.example.dev.web"])
    case 600: return ProcArgs(executablePath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", arguments: ["Terminal"],
                              environment: ["XPC_SERVICE_NAME": "application.com.apple.Terminal.1.2"])
    case 700: return ProcArgs(executablePath: "/usr/local/bin/node", arguments: ["PM2 v5.3.0: God Daemon (/Users/me/.pm2)"], environment: [:])
    case 800: return ProcArgs(executablePath: "/opt/homebrew/bin/tmux", arguments: ["tmux"], environment: ["XPC_SERVICE_NAME": "0"])
    default: return nil
    }
}

private func job(_ name: String, watchdog: Bool = false, domain: LaunchdDomain = gui) -> LaunchdJob {
    LaunchdJob(label: "com.example.dev.\(name)", domain: domain, plistPath: agents + "/com.example.dev.\(name).plist", keepAlive: true,
               runAtLoad: true, throttleInterval: 5, program: "/bin/sh /Users/me/stack/\(watchdog ? "guard" : name).sh")
}

private func temporaryDefaults() -> UserDefaults {
    let name = "porto.tests.launchd.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

struct LaunchdParsingTests {
    @Test func walksUpToTheProcessUnderLaunchd() throws {
        let chain = try #require(Launchd.ancestors(of: 502, in: table))
        #expect(chain.map(\.pid) == [502, 501, 500])
        #expect(try #require(Launchd.ancestors(of: 603, in: table)).last?.comm == "Terminal")
        #expect(Launchd.ancestors(of: 900, in: table)?.map(\.pid) == [900])
        // A parent that exited, a pid that isn't there, and a loop of reused pids.
        #expect(Launchd.ancestors(of: 42, in: [42: process(42, parent: 41, "node")]) == nil)
        #expect(Launchd.ancestors(of: 4242, in: table) == nil)
        #expect(Launchd.ancestors(of: 950, in: table) == nil)
    }

    @Test func readsLaunchctlList() {
        let services = Launchd.parseList("PID\tStatus\tLabel\n-\t0\tcom.apple.progressd\n768\t0\tcom.apple.Finder\n45076\t-9\tcom.example.dev.web\n")
        #expect(services == [LaunchdService(pid: nil, label: "com.apple.progressd"), LaunchdService(pid: 768, label: "com.apple.Finder"),
                             LaunchdService(pid: 45076, label: "com.example.dev.web")])
        #expect(Launchd.parseList("").isEmpty)
    }

    @Test func readsADomainsServices() {
        let services = Launchd.parseDomain(guiDomain)
        #expect(services.count == 7)
        #expect(services.first == LaunchdService(pid: nil, label: "io.fig.launcher"))
        #expect(services.first { $0.pid == 500 }?.label == "com.example.dev.web")
        // The disabled list and unmanaged processes below it aren't services.
        #expect(!services.contains { $0.label.contains("loginwindow") || $0.label.contains("enabled") })
        #expect(Launchd.parseDomain("Could not find domain for user: 501").isEmpty)
    }

    @Test func readsAServicesPlistPathAndPid() {
        let service = Launchd.parseService(servicePrint("com.example.dev.web", path: "/Users/me/My Stack/web.plist", pid: 500))
        #expect(service.path == "/Users/me/My Stack/web.plist")
        #expect(service.pid == 500)
        #expect(Launchd.parseService("Bad request.\nCould not find service").path == nil)
    }

    @Test func readsWhatAPlistSaysAboutRestarting() throws {
        let web = try #require(Launchd.readPlist(plist("com.example.dev.web", program: ["/bin/sh", "/Users/me/stack/web.sh"])))
        #expect(web == LaunchdPlist(label: "com.example.dev.web", keepAlive: true, runAtLoad: true, throttleInterval: 5, program: "/bin/sh /Users/me/stack/web.sh"))
        // Conditions count as KeepAlive; an empty dictionary or false doesn't.
        #expect(Launchd.readPlist(plist("a", program: ["/bin/a"], keepAlive: ["SuccessfulExit": false]))?.keepAlive == true)
        #expect(Launchd.readPlist(plist("a", program: ["/bin/a"], keepAlive: [String: Any]()))?.keepAlive == false)
        #expect(Launchd.readPlist(plist("a", program: ["/bin/a"], keepAlive: false, throttle: nil)) ==
                LaunchdPlist(label: "a", keepAlive: false, runAtLoad: true, throttleInterval: nil, program: "/bin/a"))
        let single = try PropertyListSerialization.data(fromPropertyList: ["Label": "b", "Program": "/bin/b"], format: .binary, options: 0)
        #expect(Launchd.readPlist(single) == LaunchdPlist(label: "b", program: "/bin/b"))
        #expect(Launchd.readPlist(Data("not a plist".utf8)) == nil)
    }

    @Test func groupsJobsByLabelPrefix() {
        #expect(Launchd.groupPrefix(of: "com.example.dev.web") == "com.example.dev")
        // A vendor's whole namespace, or every Homebrew service, isn't a stack.
        #expect(Launchd.groupPrefix(of: "com.google.keystone") == nil)
        #expect(Launchd.groupPrefix(of: "homebrew.mxcl.postgresql@16") == nil)
        #expect(Launchd.groupPrefix(of: "web") == nil)
        let labels = Launchd.parseDomain(guiDomain).map(\.label)
        #expect(Launchd.siblingLabels(of: "com.example.dev.web", among: labels) ==
                ["com.example.dev.guard", "com.example.dev.postgres", "com.example.dev.web.helper"])
        #expect(Launchd.siblingLabels(of: "com.example.other.thing", among: labels).isEmpty)
        #expect(Launchd.siblingLabels(of: "homebrew.mxcl.redis", among: ["homebrew.mxcl.redis", "homebrew.mxcl.postgresql@16"]).isEmpty)
    }

    @Test func spotsWatchdogsAndStopsThemFirst() {
        #expect(Launchd.isWatchdog(label: "com.example.dev.guard", program: nil))
        #expect(Launchd.isWatchdog(label: "com.example.dev.keeper", program: "/bin/sh /Users/me/stack/Watchdog.sh"))
        #expect(Launchd.isWatchdog(label: "com.example.dev.supervisor", program: nil))
        #expect(Launchd.isWatchdog(label: "com.example.dev.health-monitor", program: nil))
        #expect(!Launchd.isWatchdog(label: "com.example.dev.web", program: "/bin/sh /Users/me/stack/web.sh"))
        // The stack's own name doesn't make every job in it a watchdog.
        #expect(!Launchd.isWatchdog(label: "com.watchtower.dev.web", program: "/Users/me/guardian/bin/web"))

        let order = Launchd.stopOrder(job: job("web"), siblings: [job("valkey"), job("guard", watchdog: true), job("postgres")])
        #expect(order.map(\.label) == ["com.example.dev.guard", "com.example.dev.web", "com.example.dev.postgres", "com.example.dev.valkey"])
        #expect(Launchd.stopOrder(job: job("web"), siblings: []).map(\.label) == ["com.example.dev.web"])
    }
}

struct LaunchdResolverTests {
    @Test func findsTheJobBehindAServerAndItsGroup() throws {
        let fake = FakeLaunchd()
        let resolver = LaunchdResolver(system: fake.system)
        let chain = try #require(Launchd.ancestors(of: 502, in: table))
        let supervisor = try #require(resolver.supervisor(chain: chain, arguments: arguments, executablePath: { _ in nil }))
        let found = try #require(supervisor.job)
        #expect(found == LaunchdJob(label: "com.example.dev.web", domain: gui, plistPath: agents + "/com.example.dev.web.plist", keepAlive: true,
                                    runAtLoad: true, throttleInterval: 5, program: "/bin/sh /Users/me/stack/web.sh"))
        #expect(supervisor.restartsAutomatically)
        #expect(supervisor.name == "com.example.dev.web")
        // Watchdog first. Its plist isn't named after its label, and launchd didn't say where it is.
        #expect(supervisor.siblings.map(\.label) == ["com.example.dev.guard", "com.example.dev.postgres", "com.example.dev.web.helper"])
        #expect(supervisor.siblings[0].plistPath == agents + "/stack-guard.plist")
        #expect(supervisor.siblings[0].isWatchdog)
        #expect(supervisor.siblings[2].plistPath == nil)
        #expect(fake.commands.allSatisfy { $0.first == "print" })
    }

    @Test func asksLaunchctlOncePerProcess() throws {
        let fake = FakeLaunchd()
        let resolver = LaunchdResolver(system: fake.system)
        let chain = try #require(Launchd.ancestors(of: 502, in: table))
        _ = resolver.supervisor(chain: chain, arguments: arguments, executablePath: { _ in nil })
        let runs = resolver.launchctlRuns
        #expect(runs == 5)
        for _ in 0..<10 { #expect(resolver.supervisor(chain: chain, arguments: arguments, executablePath: { _ in nil })?.job != nil) }
        #expect(resolver.launchctlRuns == runs)

        // A different process under the same pid is looked up afresh; a dead one is forgotten.
        var reused = table
        reused[500] = ProcSnapshot(pid: 500, ppid: 1, comm: "sh", startTime: started.addingTimeInterval(9999))
        _ = resolver.supervisor(chain: try #require(Launchd.ancestors(of: 502, in: reused)), arguments: arguments, executablePath: { _ in nil })
        #expect(resolver.launchctlRuns > runs)
        resolver.prune(keeping: [:])
        let before = resolver.launchctlRuns
        _ = resolver.supervisor(chain: chain, arguments: arguments, executablePath: { _ in nil })
        #expect(resolver.launchctlRuns > before)
    }

    @Test func neverShellsOutForServersStartedFromAnApp() throws {
        let fake = FakeLaunchd()
        let resolver = LaunchdResolver(system: fake.system)
        let chain = try #require(Launchd.ancestors(of: 603, in: table))
        #expect(resolver.supervisor(chain: chain, arguments: arguments, executablePath: { _ in nil }) == nil)
        // Known only by its path, as for a process whose environment can't be read.
        #expect(resolver.supervisor(chain: [process(610, parent: 1, "Code")], arguments: { _ in nil },
                                    executablePath: { _ in "/Applications/Visual Studio Code.app/Contents/MacOS/Electron" }) == nil)
        #expect(fake.commands.isEmpty)
        // Nor for a chain that doesn't reach launchd.
        #expect(resolver.supervisor(chain: [process(603, parent: 602, "node")], arguments: arguments) == nil)
        #expect(fake.commands.isEmpty)
    }

    @Test func leavesOrphansAndTerminalMultiplexersAlone() throws {
        let fake = FakeLaunchd()
        let resolver = LaunchdResolver(system: fake.system)
        let chain = try #require(Launchd.ancestors(of: 802, in: table))
        #expect(resolver.supervisor(chain: chain, arguments: arguments, executablePath: { _ in nil }) == nil)
        // It looked in each domain once, and remembers there was nothing to find.
        #expect(fake.commands == [["print", "gui/501"], ["print", "user/501"], ["print", "system"]])
        #expect(resolver.supervisor(chain: chain, arguments: arguments, executablePath: { _ in nil }) == nil)
        #expect(fake.commands.count == 3)
    }

    @Test func recognisesPM2AndDocker() throws {
        let fake = FakeLaunchd()
        let resolver = LaunchdResolver(system: fake.system)
        let pm2 = resolver.supervisor(chain: try #require(Launchd.ancestors(of: 701, in: table)), arguments: arguments, executablePath: { _ in nil })
        #expect(pm2 == .pm2(process: nil))
        #expect(pm2?.restartsAutomatically == true)
        #expect(Supervisor.pm2(process: "3").pm2Command == "pm2 stop 3")
        #expect(Supervisor.pm2(process: "my api").pm2Command == "pm2 stop 'my api'")
        #expect(Supervisor.pm2(process: nil).pm2Command == "pm2 stop all")
        #expect(Launchd.isPM2(comm: "PM2 v5.3.0: God", title: nil))
        #expect(!Launchd.isPM2(comm: "node", title: "next-server (v15.0.0)"))

        let docker = resolver.supervisor(chain: [process(620, parent: 1, "com.docker.backend")], arguments: { _ in nil },
                                         executablePath: { _ in "/Applications/Docker.app/Contents/MacOS/com.docker.backend" })
        #expect(docker == .docker)
        #expect(docker?.restartsAutomatically == false)
        #expect(docker?.name == "Docker Desktop")
        #expect(fake.commands.isEmpty)
    }

    @Test func findsDaemonsInTheSystemDomain() throws {
        let fake = FakeLaunchd()
        let resolver = LaunchdResolver(system: fake.system)
        let supervisor = resolver.supervisor(chain: try #require(Launchd.ancestors(of: 900, in: table)), arguments: { _ in nil },
                                             executablePath: { _ in "/usr/local/bin/postgres" })
        let daemon = try #require(supervisor?.job)
        #expect(daemon.domain == .system)
        #expect(daemon.label == "com.example.pg.daemon")
        #expect(daemon.plistPath == "/Library/LaunchDaemons/com.example.pg.daemon.plist")
        #expect(daemon.keepAlive)
        #expect(daemon.throttleInterval == nil)
        #expect(supervisor?.siblings.isEmpty == true)
    }

    @Test func aJobWithoutKeepAliveOnlyRestartsUnderAWatchdog() {
        var plain = job("web")
        plain.keepAlive = false
        #expect(!Supervisor.launchd(job: plain, siblings: [job("postgres")]).restartsAutomatically)
        #expect(Supervisor.launchd(job: plain, siblings: [job("guard", watchdog: true)]).restartsAutomatically)
        #expect(Supervisor.launchd(job: job("web"), siblings: []).restartsAutomatically)
    }
}

struct LaunchdCommandTests {
    @Test func buildsTheCommandsLaunchctlTakes() {
        #expect(LaunchdCommand.bootout(gui, "com.example.dev.web").arguments == ["bootout", "gui/501/com.example.dev.web"])
        #expect(LaunchdCommand.disable(gui, "com.example.dev.web").arguments == ["disable", "gui/501/com.example.dev.web"])
        #expect(LaunchdCommand.enable(gui, "com.example.dev.web").arguments == ["enable", "gui/501/com.example.dev.web"])
        #expect(LaunchdCommand.kickstart(gui, "com.example.dev.web").arguments == ["kickstart", "-k", "gui/501/com.example.dev.web"])
        #expect(LaunchdCommand.bootstrap(gui, plist: "/Users/me/My Stack/web.plist").arguments == ["bootstrap", "gui/501", "/Users/me/My Stack/web.plist"])
        #expect(LaunchdCommand.bootstrap(gui, plist: "/Users/me/My Stack/web.plist").shell == "launchctl bootstrap gui/501 '/Users/me/My Stack/web.plist'")
        #expect(LaunchdCommand.bootout(.user(501), "a.b").shell == "launchctl bootout user/501/a.b")
        // Daemons need root, which Porto leaves to the person.
        #expect(LaunchdCommand.bootout(.system, "com.example.pg.daemon").shell == "sudo launchctl bootout system/com.example.pg.daemon")
        #expect(LaunchdDomain(target: "gui/501") == gui)
        #expect(LaunchdDomain(target: "system") == .system)
        #expect(LaunchdDomain(target: "user/502") == .user(502))
        #expect(LaunchdDomain(target: "gui") == nil)
        #expect(LaunchdDomain(target: "pid/12") == nil)
    }

    @Test func stopsWatchdogsThenTheJobThenTheRest() {
        let siblings = [job("postgres"), job("guard", watchdog: true)]
        #expect(Launchd.stopCommands(job: job("web"), siblings: siblings, disable: false) == [
            .bootout(gui, "com.example.dev.guard"), .bootout(gui, "com.example.dev.web"), .bootout(gui, "com.example.dev.postgres"),
        ])
        #expect(Launchd.stopCommands(job: job("web"), siblings: [job("guard", watchdog: true)], disable: true) == [
            .disable(gui, "com.example.dev.guard"), .bootout(gui, "com.example.dev.guard"),
            .disable(gui, "com.example.dev.web"), .bootout(gui, "com.example.dev.web"),
        ])
        #expect(Launchd.restartCommand(for: job("web")) == .kickstart(gui, "com.example.dev.web"))
    }

    @Test func neverRunsAnythingAgainstTheSystemDomain() {
        let fake = FakeLaunchd()
        let daemon = job("pg", domain: .system)
        #expect(Launchd.stopCommands(job: daemon, siblings: [], disable: true).isEmpty)
        let steps = Launchd.run([.bootout(.system, daemon.label), .kickstart(.system, daemon.label)], system: fake.system)
        #expect(steps.allSatisfy { !$0.succeeded })
        #expect(fake.commands.isEmpty)
        #expect(Launchd.startCommands(for: StoppedJob(job: daemon, disabled: true, stoppedAt: started)).isEmpty)
    }

    @Test func startsAgainByEnablingThenLoading() {
        let stopped = StoppedJob(job: job("web"), disabled: true, stoppedAt: started)
        #expect(Launchd.startCommands(for: stopped) == [.enable(gui, "com.example.dev.web"), .bootstrap(gui, plist: agents + "/com.example.dev.web.plist")])
        #expect(Launchd.startCommands(for: StoppedJob(job: job("web"), disabled: false, stoppedAt: started)) ==
                [.bootstrap(gui, plist: agents + "/com.example.dev.web.plist")])
        var lost = job("web")
        lost.plistPath = nil
        #expect(Launchd.startCommands(for: StoppedJob(job: lost, disabled: false, stoppedAt: started)).isEmpty)
    }

    @Test func waitsLongerThanTheThrottleInterval() {
        #expect(Launchd.verifyWindow(throttleInterval: nil) == 10)
        #expect(Launchd.verifyWindow(throttleInterval: 5) == 10)
        #expect(Launchd.verifyWindow(throttleInterval: 10) == 13)
        #expect(Launchd.verifyWindow(throttleInterval: 30) == 33)
    }
}

struct LaunchdActionTests {
    @Test func remembersWhatItStoppedAndStartsItAgain() {
        let fake = FakeLaunchd()
        let actions = LaunchdActions(system: fake.system, store: StoppedJobStore(defaults: temporaryDefaults()))
        let web = job("web"), watchdog = LaunchdJob(label: "com.example.dev.guard", domain: gui, plistPath: agents + "/stack-guard.plist",
                                                    keepAlive: true, program: "/bin/sh /Users/me/stack/guard.sh")
        let steps = actions.stop(job: web, siblings: [watchdog], disable: true, port: 5363, name: "storefront", now: started)
        #expect(fake.commands == [["disable", "gui/501/com.example.dev.guard"], ["bootout", "gui/501/com.example.dev.guard"],
                                  ["disable", "gui/501/com.example.dev.web"], ["bootout", "gui/501/com.example.dev.web"]])
        #expect(LaunchdActions.stopped(web, in: steps))
        #expect(!fake.loaded.contains("com.example.dev.web") && !fake.loaded.contains("com.example.dev.guard"))

        let stopped = actions.store.all()
        #expect(stopped.map(\.label) == ["com.example.dev.guard", "com.example.dev.web"])
        #expect(stopped.allSatisfy { $0.disabled && $0.domain == "gui/501" && $0.stoppedAt == started && $0.port == 5363 && $0.name == "storefront" })
        #expect(stopped[1].plistPath == agents + "/com.example.dev.web.plist")
        // It survives a relaunch: a second store reads the same defaults.
        #expect(StoppedJobStore(defaults: actions.store.defaults).all() == stopped)

        fake.commands = []
        #expect(actions.start(stopped[1]) == nil)
        #expect(fake.commands.filter { $0.first != "print" } ==
                [["enable", "gui/501/com.example.dev.web"], ["bootstrap", "gui/501", agents + "/com.example.dev.web.plist"]])
        #expect(fake.loaded.contains("com.example.dev.web"))
        #expect(actions.store.all().map(\.label) == ["com.example.dev.guard"])
    }

    @Test func stopForNowLeavesTheJobEnabled() {
        let fake = FakeLaunchd()
        let actions = LaunchdActions(system: fake.system, store: StoppedJobStore(defaults: temporaryDefaults()))
        actions.stop(job: job("web"), siblings: [], disable: false, now: started)
        #expect(fake.commands == [["bootout", "gui/501/com.example.dev.web"]])
        #expect(actions.store.all().map(\.disabled) == [false])
        // Stopping it again replaces the entry rather than adding one.
        fake.loaded.insert("com.example.dev.web")
        actions.stop(job: job("web"), siblings: [], disable: true, now: started.addingTimeInterval(60))
        #expect(actions.store.all().count == 1)
        #expect(actions.store.all()[0].disabled)
    }

    @Test func aJobThatWontUnloadIsEnabledAgainAndNotRemembered() {
        let fake = FakeLaunchd()
        fake.statuses["bootout gui/501/com.example.dev.web"] = 1
        let actions = LaunchdActions(system: fake.system, store: StoppedJobStore(defaults: temporaryDefaults()))
        let steps = actions.stop(job: job("web"), siblings: [job("postgres")], disable: true, now: started)
        #expect(!LaunchdActions.stopped(job("web"), in: steps))
        #expect(fake.commands.last == ["enable", "gui/501/com.example.dev.web"])
        #expect(actions.store.all().map(\.label) == ["com.example.dev.postgres"])
    }

    @Test func aJobThatIsAlreadyGoneCountsAsStopped() {
        let fake = FakeLaunchd()
        fake.loaded = []
        let actions = LaunchdActions(system: fake.system, store: StoppedJobStore(defaults: temporaryDefaults()))
        let steps = actions.stop(job: job("web"), siblings: [], disable: false, now: started)
        #expect(steps.map(\.status) == [3])
        #expect(LaunchdActions.stopped(job("web"), in: steps))
        #expect(LaunchdStep(command: .bootstrap(gui, plist: "/a.plist"), status: 3, output: "").succeeded == false)
    }

    @Test func startingAgainReportsWhatFailed() {
        let fake = FakeLaunchd()
        fake.loaded = []
        let actions = LaunchdActions(system: fake.system, store: StoppedJobStore(defaults: temporaryDefaults()))
        var lost = job("web")
        lost.plistPath = "/Users/me/gone/web.plist"
        let stopped = StoppedJob(job: lost, disabled: false, stoppedAt: started)
        actions.store.record([stopped])
        fake.statuses["bootstrap gui/501 /Users/me/gone/web.plist"] = 5
        #expect(actions.start(stopped)?.status == 5)
        #expect(actions.store.all() == [stopped])

        // Loaded by something else in the meantime: nothing to load, just forget it.
        fake.loaded = ["com.example.dev.web"]
        fake.commands = []
        #expect(actions.start(stopped) == nil)
        #expect(!fake.commands.contains { $0.first == "bootstrap" })
        #expect(actions.store.all().isEmpty)
    }

    @Test func forgetsJobsThatAreLoadedAgain() {
        let fake = FakeLaunchd()
        let actions = LaunchdActions(system: fake.system, store: StoppedJobStore(defaults: temporaryDefaults()))
        var elsewhere = job("web")
        elsewhere.label = "com.example.dev.stopped"
        actions.store.record([StoppedJob(job: job("web"), disabled: false, stoppedAt: started),
                              StoppedJob(job: elsewhere, disabled: true, stoppedAt: started)])
        // The web job is back in the domain's service list; the other one isn't.
        #expect(actions.reconcile().map(\.label) == ["com.example.dev.stopped"])
        #expect(fake.commands == [["print", "gui/501"]])
        actions.store.remove(["gui/501/com.example.dev.stopped"])
        #expect(actions.store.all().isEmpty)
        #expect(actions.store.defaults.object(forKey: Preferences.launchdStopped) == nil)
        fake.commands = []
        #expect(actions.reconcile().isEmpty)
        #expect(fake.commands.isEmpty)
    }

    @Test func restartKickstartsTheJob() {
        let fake = FakeLaunchd()
        let actions = LaunchdActions(system: fake.system, store: StoppedJobStore(defaults: temporaryDefaults()))
        #expect(actions.restart(job("web"))?.succeeded == true)
        #expect(fake.commands == [["kickstart", "-k", "gui/501/com.example.dev.web"]])
        #expect(actions.store.all().isEmpty)
    }
}

struct StopVerificationTests {
    /// Plays a timeline: for each half second, who is listening on the port.
    private func verdict(_ timeline: [pid_t?], original: Set<pid_t> = [100], window: TimeInterval = 10) -> (StopVerdict, TimeInterval) {
        var tick = 0, slept: TimeInterval = 0
        let owner: () -> pid_t? = { timeline.isEmpty ? nil : timeline[min(tick, timeline.count - 1)] }
        let result = Launchd.verifyStopped(port: 5363, original: original, window: window,
                                           isFree: { _ in owner() == nil },
                                           listener: { _ in owner().flatMap { $0 > 0 ? ($0, "node") : nil } },
                                           sleep: { slept += $0; tick += 1 })
        return (result, slept)
    }

    @Test func succeedsOnlyAfterTheWholeWindow() {
        let (result, waited) = verdict([nil])
        #expect(result == .stayedFree(seconds: 10))
        #expect(waited == 10)
        #expect(verdict([nil], window: 13).1 == 13)
    }

    @Test func countsFromWhenTheOldProcessLetGo() {
        // Three seconds to exit, then free: ten more seconds, not seven.
        let (result, waited) = verdict(Array(repeating: 100, count: 6) + [nil])
        #expect(result == .stayedFree(seconds: 10))
        #expect(waited == 13)
    }

    @Test func saysWhatCameBack() {
        // launchd's throttle is five seconds; the respawn shows up as a new pid.
        let (result, waited) = verdict(Array(repeating: nil, count: 11) + [4242])
        #expect(result == .cameBack(process: "node", pid: 4242, label: nil))
        #expect(waited == 5.5)
        // Straight over the top of the old one.
        #expect(verdict([100, 4242]).0 == .cameBack(process: "node", pid: 4242, label: nil))
        // Something that can't be inspected took the port after it was free.
        #expect(verdict([nil, nil, -1]).0 == .cameBack(process: nil, pid: nil, label: nil))
    }

    @Test func noticesAServerThatNeverStopped() {
        let (result, waited) = verdict([100])
        #expect(result == .stillRunning)
        #expect(waited == 10)
    }
}

struct SupervisedServerPolicyTests {
    private func server(supervisor: Supervisor?) -> Server {
        let now = Date()
        return Server(port: 5363, pid: 2, rootPid: 2, processName: "node", addresses: ["*"], cwd: "/", cwdExists: true, command: nil, launch: nil,
                      launchDirectory: nil, startedAt: now.addingTimeInterval(-30 * 86400), project: ProjectInfo(name: "web"),
                      conductorWorkspace: nil, agent: nil, processes: [], processStarts: [:], memory: 0, cpu: 0, connections: 0, history: [],
                      lastActive: now.addingTimeInterval(-20 * 86400), isProtected: false, supervisor: supervisor)
    }

    @Test func cleanUpNeverSuggestsAServerThatWouldComeBack() {
        func reason(_ supervisor: Supervisor?) -> CleanUpReason? {
            ServerMonitor.cleanUpReason(for: server(supervisor: supervisor), deletedWorktree: true, idleThreshold: 3600, longRunningThreshold: 86400)
        }
        #expect(reason(nil) != nil)
        #expect(reason(.docker) != nil)
        #expect(reason(.launchd(job: job("web"), siblings: [])) == nil)
        #expect(reason(.pm2(process: "0")) == nil)
        #expect(server(supervisor: .launchd(job: job("web"), siblings: [])).restartsAutomatically)
        #expect(!server(supervisor: nil).restartsAutomatically)
    }

    @Test func autopilotSeesWhetherAServerIsSupervised() {
        let supervised = AutopilotServer(server(supervisor: .launchd(job: job("web"), siblings: [])), now: Date(), transcriptModifiedAt: nil)
        #expect(supervised.restartsAutomatically)
        #expect(!AutopilotServer(server(supervisor: nil), now: Date(), transcriptModifiedAt: nil).restartsAutomatically)
    }
}
