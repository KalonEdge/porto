import SwiftUI

/// The first row of Settings → About → Updates: what the updater is doing, in
/// one line, with the one or two things that can be done about it.
struct UpdateStatusRow: View {
    @ObservedObject var updater: Updater

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Space.s) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).foregroundStyle(isProblem ? Theme.softRed : Theme.text1)
                    .fixedSize(horizontal: false, vertical: true)
                if case .downloading(let received, let total) = updater.phase {
                    UpdateProgressBar(fraction: total > 0 ? Double(received) / Double(total) : 0)
                }
                if let caption {
                    Text(caption).font(Theme.caption).foregroundStyle(Theme.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Theme.Space.xs)
            actions.fixedSize()
        }
    }

    /// An install that failed stays on this row until it goes in, is skipped
    /// or is superseded, while nothing else is going on.
    private var failed: UpdateStore.FailedInstall? {
        switch updater.phase {
        case .idle, .available, .upToDate: return updater.failedInstall
        default: return nil
        }
    }

    private var isSkipped: Bool { updater.offer != nil && updater.offer?.build == updater.skippedBuild }

    private var isProblem: Bool {
        if case .failed = updater.phase { return true }
        return failed != nil
    }

    private var title: String {
        if let failed { return L10n.format("Porto couldn’t install %@. You’re still on %@.", failed.version, AppInfo.version) }
        let version = updater.offer?.version ?? ""
        switch updater.phase {
        case .idle: return L10n.format("Version %@", AppInfo.version)
        case .checking: return L10n.text("Checking…")
        case .upToDate: return L10n.text("Porto is up to date")
        case .available: return L10n.format("Porto %@ is available", version)
        case .downloading(let received, let total):
            guard received > 0 else { return L10n.text("Downloading…") }
            return L10n.format("Downloading… %@ of %@", ByteCountFormatter.string(fromByteCount: received, countStyle: .file),
                               ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
        case .verifying: return L10n.text("Checking the download…")
        case .ready: return L10n.format("Porto %@ is ready to install", version)
        case .installing: return L10n.text("Installing…")
        case .failed(let message): return message
        }
    }

    private var caption: String? {
        if let failed {
            switch failed.reason {
            case .signature: return L10n.text("The new version didn’t pass its signature check.")
            case .interrupted: return L10n.text("The update was interrupted before it finished.")
            case .copy, .swap: return L10n.text("The app couldn’t be replaced on this disk.")
            }
        }
        switch updater.phase {
        case .idle, .upToDate:
            return updater.lastChecked.map { L10n.format("Last checked %@", $0.formatted(.dateTime.locale(L10n.locale))) }
        case .available:
            if isSkipped { return L10n.text("You skipped this version.") }
            return updater.installLocation == nil
                ? L10n.text("This copy of Porto can’t replace itself here. Move it to Applications, or download the new version.") : nil
        case .ready:
            return updater.automaticallyDownloads ? L10n.text("Installs when you quit Porto.") : nil
        default:
            return nil
        }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: Theme.Space.xs) {
            if failed != nil {
                Button(L10n.text("Skip This Version"), action: updater.skipThisVersion)
                Button(L10n.text("Install Again"), action: updater.installAgain)
            } else {
                switch updater.phase {
                case .idle, .upToDate, .checking:
                    Button(L10n.text("Check for Updates…"), action: updater.checkForUpdates).disabled(!updater.canCheckForUpdates)
                case .available:
                    if !isSkipped { Button(L10n.text("Skip This Version"), action: updater.skipThisVersion) }
                    download
                case .downloading, .verifying:
                    Button(L10n.text("Cancel"), action: updater.cancel)
                case .ready:
                    Button(L10n.text("Skip This Version"), action: updater.skipThisVersion)
                    Button(L10n.text("Install & Relaunch"), action: updater.installAndRelaunch)
                case .installing:
                    EmptyView()
                case .failed:
                    if updater.offer == nil {
                        Button(L10n.text("Check for Updates…"), action: updater.checkForUpdates)
                    } else {
                        download
                    }
                }
            }
        }
    }

    /// Download here, or the release page for a copy that can't replace itself.
    @ViewBuilder private var download: some View {
        if updater.installLocation == nil {
            Button(L10n.text("Open Download Page"), action: updater.openDownloadPage)
        } else {
            Button(L10n.text("Download"), action: updater.download)
        }
    }
}

/// A hairline of progress under the status line.
private struct UpdateProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { bar in
            Capsule().fill(Theme.memoryTrack)
                .overlay(alignment: .leading) {
                    Capsule().fill(Theme.text1).frame(width: bar.size.width * min(max(fraction, 0), 1))
                }
        }
        .frame(height: 3)
        .frame(maxWidth: 240)
        .accessibilityElement()
        .accessibilityValue(Text(Format.percent(fraction * 100)))
    }
}

/// What is new in the version on offer: the release's notes, in a box that
/// scrolls when they are long and always opens at their first line.
struct UpdateNotesRow: View {
    let version: String
    let notes: String
    @State private var height: CGFloat = 0

    private static let tallest: CGFloat = 132

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(L10n.format("What’s new in %@", version)).font(Theme.captionMedium).foregroundStyle(Theme.text2)
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(UpdateNotes.lines(notes).enumerated()), id: \.offset) { _, line in
                        switch line {
                        case .heading(let text):
                            Text(text).font(Theme.bodyMedium).foregroundStyle(Theme.text1).padding(.top, 3)
                        case .bullet(let text):
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                Text("•").foregroundStyle(Theme.text3)
                                Text(UpdateNotes.styled(text)).foregroundStyle(Theme.text2)
                            }
                        case .paragraph(let text):
                            Text(UpdateNotes.styled(text)).foregroundStyle(Theme.text2)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .background(GeometryReader { content in
                    Color.clear.preference(key: NotesHeight.self, value: content.size.height)
                })
            }
            .defaultScrollAnchor(.top)
            .frame(height: min(max(height, 1), Self.tallest))
            .onPreferenceChange(NotesHeight.self) { height = $0 }
            // Another release's notes start at their own first line.
            .id(version)
        }
    }

    private struct NotesHeight: PreferenceKey {
        static let defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
    }
}

/// Release notes as the changelog writes them: `###` headings, `-` bullets
/// and plain paragraphs, one per line.
enum UpdateNotes {
    enum Line: Equatable {
        case heading(String)
        case bullet(String)
        case paragraph(String)
    }

    static func lines(_ notes: String) -> [Line] {
        notes.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return nil }
            if line.hasPrefix("#") { return .heading(line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)) }
            if line.hasPrefix("- ") || line.hasPrefix("* ") { return .bullet(String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)) }
            return .paragraph(line)
        }
    }

    /// Emphasis and `code` within a line; anything Markdown can't read stays
    /// as written. Links are shown as text and open nothing.
    static func styled(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var styled = try? AttributedString(markdown: text, options: options) else { return AttributedString(text) }
        for run in styled.runs where run.link != nil { styled[run.range].link = nil }
        return styled
    }
}
