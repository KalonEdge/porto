import SwiftUI

/// Stop for a server something keeps starting again. Stopping its processes
/// would last a few seconds, so this page stops the launchd job behind it,
/// with the jobs that would bring it back, and then watches the port.
struct ManagedStopView: View {
    let server: Server
    @ObservedObject var monitor: ServerMonitor
    let back: () -> Void
    /// Off for snapshots, which draw a sample group launchd has never heard of.
    var refreshesGroup = true

    @ObservedObject private var launchd = LaunchdController.shared
    @State private var job: LaunchdJob?
    @State private var siblings: [LaunchdJob]
    /// Siblings to stop along with the job; all of them unless unticked.
    @State private var selection: Set<String>
    @State private var choseDisable = false
    @State private var hoveredJob: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(server: Server, monitor: ServerMonitor, refreshesGroup: Bool = true, back: @escaping () -> Void) {
        self.server = server
        self.monitor = monitor
        self.refreshesGroup = refreshesGroup
        self.back = back
        _job = State(initialValue: server.supervisor?.job)
        _siblings = State(initialValue: server.supervisor?.siblings ?? [])
        _selection = State(initialValue: Set((server.supervisor?.siblings ?? []).map(\.id)))
    }

    private var color: Color { Theme.portColor(at: monitor.colorIndex(for: server.port)) }
    private var phase: LaunchdController.Phase? { launchd.phases[server.port] }
    private var port: String { String(server.port) }

    var body: some View {
        VStack(spacing: 0) {
            header
            SectionDivider()
            content
            if let job, !job.domain.needsRoot {
                SectionDivider()
                if let phase { progress(phase, job: job) } else { actions(job) }
            }
        }
        .task {
            // The group as it is now, not as it was when the server was first seen.
            guard refreshesGroup, let current = job, phase == nil else { return }
            let fresh = await launchd.group(for: current)
            let known = Set(siblings.map(\.id))
            job = fresh.job
            siblings = fresh.siblings
            selection = selection.intersection(fresh.siblings.map(\.id)).union(fresh.siblings.map(\.id).filter { !known.contains($0) })
        }
        .onDisappear { launchd.dismiss(port: server.port) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xxs) {
            PageHeader(title: server.project.name, back: back)
                .padding(.leading, -8)
            HStack(alignment: .lastTextBaseline, spacing: Theme.Space.xs) {
                PortLabel(port: server.port, status: monitor.status(of: server), color: color, large: true)
                Spacer(minLength: Theme.Space.xs)
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 10, weight: .semibold))
                    Text(L10n.text("Restarts automatically"))
                }
                .font(Theme.body).foregroundStyle(Theme.text2)
            }
        }
        .padding(EdgeInsets(top: 10, leading: Theme.inset, bottom: 14, trailing: Theme.inset))
    }

    // MARK: - What supervises it

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            if let job {
                if job.domain.needsRoot {
                    explanation(L10n.text("A system daemon starts this server again whenever it stops. Porto never asks for your password, so stop it yourself in a terminal:"))
                    CommandBox(command: LaunchdCommand.bootout(job.domain, job.label).shell)
                } else {
                    explanation(L10n.text("launchd starts this server again whenever it stops, so Porto stops its job instead of its processes."))
                    jobs(job)
                }
            } else if let command = server.supervisor?.pm2Command {
                explanation(L10n.text("pm2 starts this server again whenever it stops. Stop it with pm2 in a terminal:"))
                CommandBox(command: command)
            }
        }
        .padding(EdgeInsets(top: 14, leading: Theme.inset, bottom: 14, trailing: Theme.inset))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func explanation(_ text: String) -> some View {
        Text(text).font(Theme.body).foregroundStyle(Theme.text2)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func jobs(_ job: LaunchdJob) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xxs) {
            Eyebrow(L10n.text("Jobs to stop"))
            VStack(spacing: 0) {
                ForEach(Launchd.stopOrder(job: job, siblings: siblings)) { entry in
                    jobRow(entry, isMain: entry.id == job.id)
                }
            }
            .padding(.horizontal, -10)
        }
    }

    /// The server's own job is always stopped; the rest of its group can be left running.
    private func jobRow(_ entry: LaunchdJob, isMain: Bool) -> some View {
        let isOn = isMain || selection.contains(entry.id)
        return HStack(spacing: Theme.Space.s) {
            Checkbox(isOn: isOn, isHovered: hoveredJob == entry.id)
                .opacity(isMain ? 0.45 : 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.label).font(Theme.mono).foregroundStyle(Theme.text1)
                    .lineLimit(1).truncationMode(.middle)
                    .environment(\.layoutDirection, .leftToRight)
                    .help(entry.plistPath ?? entry.label)
                Text(caption(for: entry, isMain: isMain)).font(Theme.caption).foregroundStyle(Theme.text3).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .hoverHighlight(hoveredJob == entry.id && !isMain && phase == nil)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering { hoveredJob = entry.id } else if hoveredJob == entry.id { hoveredJob = nil }
        }
        .onTapGesture {
            guard !isMain, phase == nil else { return }
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.15)) {
                if selection.contains(entry.id) { selection.remove(entry.id) } else { selection.insert(entry.id) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
    }

    private func caption(for entry: LaunchdJob, isMain: Bool) -> String {
        if isMain { return L10n.text("Runs this server") }
        return entry.isWatchdog ? L10n.text("Watchdog · stopped first") : L10n.text("Same group")
    }

    // MARK: - Actions

    private func actions(_ job: LaunchdJob) -> some View {
        VStack(spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.xs) {
                Button(L10n.text("Restart")) {
                    Usage.record(.restart)
                    launchd.restart(server, job: job)
                }
                .buttonStyle(PillButtonStyle())
                .help(LaunchdCommand.kickstart(job.domain, job.label).shell)
                Button { stop(job, disable: false) } label: {
                    Text(L10n.text("Stop for now")).frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: .destructive))
                .keyboardShortcut(.defaultAction)
            }
            Button { stop(job, disable: true) } label: {
                Text(L10n.text("Stop and don’t start at login")).frame(maxWidth: .infinity)
            }
            .buttonStyle(PillButtonStyle())
            Text(L10n.text("Stop for now lasts until you next log in."))
                .font(Theme.caption).foregroundStyle(Theme.text3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 2)
        }
        .padding(Theme.Space.s)
    }

    private func stop(_ job: LaunchdJob, disable: Bool) {
        Usage.record(.stop)
        choseDisable = disable
        launchd.stop(server, job: job, siblings: siblings.filter { selection.contains($0.id) }, disable: disable)
    }

    // MARK: - Progress and result

    private func progress(_ phase: LaunchdController.Phase, job: LaunchdJob) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(alignment: .top, spacing: Theme.Space.s) {
                mark(for: phase).padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(message(for: phase, job: job)).font(Theme.body).foregroundStyle(Theme.text1)
                        .fixedSize(horizontal: false, vertical: true)
                    if let note = note(for: phase) {
                        Text(note).font(Theme.caption).foregroundStyle(Theme.text3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            if !phase.isBusy {
                Button { back() } label: { Text(L10n.text("Done")).frame(maxWidth: .infinity) }
                    .buttonStyle(PillButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(EdgeInsets(top: 14, leading: Theme.inset, bottom: Theme.Space.s, trailing: Theme.inset))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Green only for a stop that was checked and held.
    @ViewBuilder private func mark(for phase: LaunchdController.Phase) -> some View {
        switch phase {
        case .stopping, .verifying, .restarting:
            DotSpinner(size: 16)
        case .finished(.stayedFree), .restarted:
            DotSpinner(frames: Array(DotGlyph.checkStrokes.suffix(1)), size: 16, color: Theme.green)
        case .finished, .failed:
            DotGridView(glyph: .alert, size: 16)
        }
    }

    private func message(for phase: LaunchdController.Phase, job: LaunchdJob) -> String {
        switch phase {
        case .stopping: return L10n.format("Stopping %@…", job.label)
        case .verifying(let seconds): return L10n.format("Checking that port %@ stays free for %d seconds…", port, seconds)
        case .restarting: return L10n.format("Restarting %@…", job.label)
        case .restarted: return L10n.format("launchd restarted %@.", job.label)
        case .finished(.stayedFree(let seconds)): return L10n.format("Stopped. Port %@ stayed free for %d seconds.", port, seconds)
        case .finished(.cameBack(_, _, let label?)): return L10n.format("Port %@ is in use again: %@ started it.", port, label)
        case .finished(.cameBack(let process?, let pid?, _)): return L10n.format("Port %@ is in use again by %@ (pid %@).", port, process, String(pid))
        case .finished(.cameBack): return L10n.format("Port %@ is in use again.", port)
        case .finished(.stillRunning): return L10n.format("Port %@ is still in use: the server didn’t stop.", port)
        case .failed(let output): return output.isEmpty ? L10n.text("launchctl couldn’t do that.") : output
        }
    }

    private func note(for phase: LaunchdController.Phase) -> String? {
        switch phase {
        case .finished(.stayedFree):
            return choseDisable
                ? L10n.text("It won’t start at login. Start it again in Settings → Ports & processes.")
                : L10n.text("It starts again when you next log in, or from Settings → Ports & processes.")
        case .finished(.cameBack):
            return L10n.text("Something started it again. Open the server to see what restarts it.")
        default:
            return nil
        }
    }
}

/// A command to run by hand, with a button that copies it.
struct CommandBox: View {
    let command: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Space.s) {
            Text(command).font(Theme.mono).foregroundStyle(Theme.text1)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.layoutDirection, .leftToRight)
            Button(copied ? L10n.text("Copied") : L10n.text("Copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                copied = true
            }
            .buttonStyle(PillButtonStyle())
        }
        .padding(Theme.Space.s)
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).strokeBorder(Theme.outline, lineWidth: 1))
    }
}
