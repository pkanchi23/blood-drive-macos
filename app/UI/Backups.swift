import AppKit
import SwiftUI

struct Backups: View {
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var b: RelayModel
    var body: some View {
        Page(
            "Backups", back: n.backAction,
            actions: {
                if b.busy {
                    ProgressView().controlSize(.mini)
                    Button("Stop") { b.stop() }
                } else if !b.paths.isEmpty {
                    Button("Add folder…") { b.add() }
                    if let path = b.selected {
                        Button("Scan") { b.start("preview", path) }
                        Button("Back up…") { send(path) }.buttonStyle(Press(.primary)).disabled(
                            !b.connected || !b.plan.ready || b.plan.pending < 1 || b.plan.error)
                    }
                }
            }
        ) {
            if b.paths.isEmpty {
                EmptyState(
                    "externaldrive.badge.plus", "One-way backups",
                    "Save a separate copy in Google Drive. Older versions stay in Drive when you edit or delete local files. Preview a folder before connecting your account."
                ) {
                    Button("Choose a folder…") { b.add() }.buttonStyle(Press(.primary)).disabled(b.busy)
                }
            } else {
                Scroller {
                    if let path = b.selected { summary(path) }
                    options
                    if let path = b.selected, b.plan.ready { entries(path) }
                }
            }
        }
    }
    @ViewBuilder func summary(_ path: String) -> some View {
        let plan = b.plan
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Menu {
                    ForEach(b.paths, id: \.self) { p in
                        Button(shortPath(p)) {
                            b.selected = p
                            b.search = ""
                            b.tab = 0
                            if b.plans[p] == nil { b.start("preview", p) }
                        }
                    }
                } label: {
                    HStack {
                        Symbol("folder")
                        Text(name(path)).font(Ink.label)
                        Symbol("chevron.down", 12)
                    }
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(b.busy)
                Text(shortPath(path)).note().lineLimit(1).truncationMode(.middle).help(path)
                Spacer()
                Menu {
                    Button("Open in Finder") { reveal(path, folder: true) }
                    Button("Verify all files") { b.start("audit", path) }.disabled(!b.connected)
                    Button("Restore a copy…") { b.restore(path) }.disabled(!b.connected)
                    Divider()
                    Button("Remove from backups…", role: .destructive) {
                        if confirm(
                            "Stop backing up \(name(path))?",
                            "Remove the folder from this list and turn off automatic backups. The original files and existing Drive copies stay in place.",
                            action: "Remove from backups")
                        {
                            b.remove(path)
                        }
                    }
                } label: {
                    Symbol("ellipsis", 17).frame(width: 27, height: 26)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(b.busy)
                    .accessibilityLabel("Backup options")
            }
            Well {
                VStack(alignment: .leading, spacing: 12) {
                    Hint(
                        plan.error ? "exclamationmark.circle" : plan.success ? "checkmark.circle" : "externaldrive",
                        plan.status,
                        plan.ready
                            ? "\(plan.included.formatted()) included   ·   \(plan.skipped.formatted()) left out   ·   \(bytes(plan.size)) queued"
                            : "", plan.error ? Ink.caution : plan.success ? Ink.good : Ink.muted)
                    if let progress = plan.progress {
                        HStack {
                            ProgressView(value: progress).progressViewStyle(.linear)
                            Text(plan.speed).note().monospacedDigit()
                        }
                    }
                    if !plan.restored.isEmpty {
                        Button("Show restored folder") { reveal(plan.restored, folder: true) }
                    }
                }.padding(16)
                if !plan.last.isEmpty {
                    Line(inset: 48)
                    Setting("clock", "Last verified backup") { Text(plan.last).note() }
                }
            }
            if c.pairs.contains(where: {
                path == $0.left || path.hasPrefix($0.left + "/") || $0.left.hasPrefix(path + "/")
            }) {
                Hint(
                    "arrow.left.arrow.right", "Also covered by two-way sync",
                    "Backups can include source files that Personal sync leaves out. Check the included list before uploading.",
                    Ink.caution)
            }
        }
    }
    var options: some View {
        Block("One-way backup settings") {
            Setting(
                "person.crop.circle", b.connected ? "Google Drive connected" : "Separate Google sign-in",
                b.connected
                    ? "My Drive / Relay Backups / " + b.plan.folder
                    : b.accountMessage.isEmpty
                        ? "Two-way folders use Drive for desktop. Backups connect directly." : b.accountMessage
            ) {
                if !b.connected {
                    Button("Connect…") {
                        if confirm(
                            "Connect Google Drive for backups?",
                            "Choose your personal Google account in the browser. Blood Drive uses rclone to access files it creates. Signing in doesn’t send this folder.",
                            action: "Open Google sign-in")
                        {
                            b.start("connect")
                        }
                    }.disabled(b.busy)
                }
            }
            if let path = b.selected {
                Line(inset: 48)
                Setting(
                    "clock.arrow.circlepath", "Back up every 15 minutes",
                    "Runs while Blood Drive is open, even if two-way sync is paused."
                ) {
                    Toggle(
                        "Automatic backup",
                        isOn: Binding(
                            get: { b.automatic.contains(path) },
                            set: { enabled in
                                if !enabled
                                    || confirm(
                                        "Enable automatic backup?",
                                        "Every 15 minutes, eligible new and modified files in \(shortPath(path)) will be sent to Google Drive without another prompt.",
                                        action: "Enable backups")
                                {
                                    b.setAuto(path, enabled)
                                }
                            })
                    ).labelsHidden().disabled(
                        b.busy
                            || (!b.automatic.contains(path)
                                && (!b.connected || b.plan.last.isEmpty || b.plan.error))
                    )
                }
            }
            Line(inset: 48)
            Setting("speedometer", "Limit backup transfers to 1 MiB/s") {
                Toggle("Limit backup bandwidth", isOn: $b.quiet).labelsHidden().disabled(b.busy)
            }
        }
    }
    func send(_ path: String) {
        guard
            confirm(
                "Back up \(name(path))?",
                "Blood Drive will rescan and send all current eligible changes to My Drive / Relay Backups / \(b.plan.folder). Older copies stay in Versions. Review private files first.",
                action: "Back up")
        else { return }
        b.start("backup", path)
    }
    func entries(_ path: String) -> some View {
        let rows = b.plan.entries.filter { entry in
            (b.tab == 0 ? !entry.ignored : entry.ignored)
                && (b.search.isEmpty || (entry.path + " " + entry.state).localizedCaseInsensitiveContains(b.search))
        }.map { [$0.path, $0.state + ($0.ignored ? "" : "  ·  " + bytes($0.size))] }
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                SelectionStrip(choices: ["Included", "Left out"], selected: $b.tab)
                Spacer()
                SearchBar(title: "Filter by path or rule", text: $b.search).frame(maxWidth: 268)
            }
            FileRows(
                rows: rows, icon: "doc", select: { rel in reveal(path + "/" + rel) }, empty: "No matching files")
        }
    }
}
