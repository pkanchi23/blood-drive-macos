import AppKit
import SwiftUI

extension PairReport {
    var eligible: Int { matched ?? max(0, count - waiting) }
    var coverage: String {
        if completedAt == nil && comparisonErrors > 0 { return "Comparison incomplete" }
        let status =
            eligible == 0
            ? (waiting > 0 ? "No matching copies" : "No eligible files") : "\(eligible.formatted()) matched"
        if skipped == 0 { return status }
        return status + "   ·   \(skipped.formatted()) left out"
    }
    var note: String? {
        if waiting > 0 { return "\(waiting) to review" }
        if errors > 0 || providerWarning { return "Needs attention" }
        if (cloudUnknown ?? 0) > 0 { return "Drive status unknown" }
        if (cloudPending ?? 0) > 0 { return "Waiting for Drive" }
        if pendingCloud > 0 { return "\(pendingCloud) online only" }
        return nil
    }
}
struct Folders: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var b: RelayModel
    @LocalState private var mirrors = [DriveMirror]()
    var body: some View {
        Page(
            "Folders",
            actions: {
                Button("Check a file") { n.search() }
                if !c.pairs.isEmpty {
                    Button {
                        n.add()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus").font(.system(size: 12, weight: .medium))
                            Text("Add folder")
                        }
                    }.buttonStyle(Press(.primary)).disabled(c.loading)
                }
            }
        ) {
            if c.pairs.isEmpty && c.loading {
                EmptyState("folder", "Loading folders…", "Reading saved comparisons.")
            } else if c.pairs.isEmpty {
                EmptyState(
                    "folder.badge.plus", "Pair a folder with Google Drive",
                    "Keep working in the same folder on your Mac. Preview what will copy in each direction before turning on sync."
                ) {
                    Button("Recovery") { n.archive(sub: true) }.buttonStyle(Press(.flat))
                    Button("One-way backups") { n.go(.backups, sub: true) }.buttonStyle(Press(.flat))
                    Button("Add folder…") { n.add() }.buttonStyle(Press(.primary))
                }
            } else {
                Scroller {
                    if c.paused || c.reviewCount > 0 || c.offline || (!c.watcherHealthy && !c.watcherConnecting) {
                        StatusNotice()
                    }
                    if !mirrors.isEmpty {
                        DriveQueue(folders: mirrors).id(mirrors.map(\.path))
                    }
                    ForEach(accounts, id: \.self) { account in
                        AccountGroup(account: account, pairs: c.pairs.filter { driveAccount($0.right) == account })
                    }
                    Well {
                        NavigationRow("clock.arrow.circlepath", "Activity", "") { n.go(.activity, sub: true) }
                        Line(inset: 48)
                        NavigationRow("arrow.uturn.backward.circle", "Recovery", "") { n.archive(sub: true) }
                        Line(inset: 48)
                        NavigationRow("externaldrive", "One-way backups", b.automatic.isEmpty ? "" : plural(b.automatic.count, "folder") + " scheduled") {
                            n.go(.backups, sub: true)
                        }
                    }
                }.task(id: c.pairs.map(\.left)) {
                    #if TESTING
                        mirrors = n.sampleMirrors ?? []
                    #else
                        let fresh: [DriveMirror]? = try? await Bridge.request(["drive-activity"])
                        if !Task.isCancelled { mirrors = fresh ?? [] }
                    #endif
                }
            }
        }
    }
    var accounts: [String] { Array(Set(c.pairs.map { driveAccount($0.right) })).sorted() }
}
struct AccountGroup: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    let account: String
    let pairs: [FolderPair]
    var provider: Bool { pairs.contains(where: { $0.usesProvider }) }
    var data: [PairReport] { pairs.compactMap { c.reports[$0.id] } }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                Symbol(provider ? "externaldrive" : "folder", 15, Ink.soft)
                Text(provider ? "Google Drive" : "Local folders").font(Ink.label).fixedSize()
                if provider { Text(account).note().lineLimit(1).truncationMode(.middle).help(account) }
                Spacer(minLength: 2)
                Text("Last checked").note().fixedSize()
            }.padding(.leading, 2).padding(.trailing, 44)
            Well {
                ForEach(pairs) { p in
                    if p.id != pairs.first?.id { Line(inset: 48) }
                    FolderLine(pair: p)
                }
            }
            if provider && !data.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(uploadSummary).note().fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Details") {
                        n.activityTab = 1
                        n.go(.activity, sub: true)
                    }.buttonStyle(.plain).font(Ink.small.weight(.medium)).foregroundStyle(Ink.muted)
                }.padding(.horizontal, 2).padding(.top, 2)
            }
        }
    }
    var uploadSummary: String {
        let matched = data.reduce(0) { $0 + $1.eligible }
        let count = data.reduce(0) { $0 + min($1.eligible, $1.cloudConfirmed ?? 0) }
        let skipped = data.reduce(0) { $0 + $1.skipped }
        let confirmed = matched == 0 ? "No files matched yet" : count == matched
            ? "Drive confirmed \(plural(count, "file"))"
            : "Drive confirmed \(count.formatted()) of \(matched.formatted()) files"
        return skipped > 0 ? confirmed + "  ·  \(skipped.formatted()) left out" : confirmed
    }
}
struct FolderLine: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    var pair: FolderPair
    var report: PairReport? { c.reports[pair.id] }
    var problem: Bool { c.problem(pair) != nil || (report?.waiting ?? 0) > 0 }
    var status: String? {
        if problem { return (report?.waiting ?? 0) > 0 ? report?.note : "Needs attention" }
        if pair.paused || c.paused { return "Paused" }
        if c.running == pair.id { return "Checking…" }
        return report?.note
    }
    var body: some View {
        Button {
            n.go(.detail(pair.id), sub: true)
        } label: {
            HStack(spacing: 12) {
                Symbol(pair.icon, 17, Ink.muted)
                Text(pair.title).font(Ink.label).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                Spacer(minLength: 0)
                if let status {
                    Text(status).font(Ink.small.weight(.medium)).foregroundStyle(problem ? Ink.caution : Ink.muted)
                        .lineLimit(1)
                }
                Text(stamp(report?.completedAt, concise: true)).font(.system(size: 13)).foregroundStyle(Ink.muted)
                    .monospacedDigit()
                    .frame(minWidth: 76, alignment: .trailing).lineLimit(1).fixedSize().help(
                        "Last successful comparison · " + stamp(report?.completedAt))
                Symbol("chevron.right", 11, Ink.soft)
            }.padding(.horizontal, 16).frame(height: 47)
        }.buttonStyle(RowPress()).help(shortPath(pair.left) + " ↔ " + pair.displayDrive)
            .contextMenu {
                Button("Open Mac folder") { reveal(pair.left, folder: true) }
                Button("Open Drive folder") { reveal(pair.right, folder: true) }
                Divider()
                Button(pair.paused ? "Resume this folder" : "Pause this folder") {
                    c.run(pair.paused ? "resume" : "pause", pair)
                }.disabled(c.busy || c.loading)
                Button("Sync now") { c.run("run", pair) }.disabled(c.busy || c.loading || c.paused || pair.paused)
            }
    }
}
/// Decisions that wait for the person. Shown first on the pages they use.
struct ReviewNotice: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    var body: some View {
        Group {
            if let d = c.decisions.first, d.timed {
                Setting(
                    "clock.badge.exclamationmark", "\(d.side) copy may be removed after \(d.time)",
                    d.pair.title + " / " + d.row.name
                ) {
                    Button(c.holding.contains(d.pair.id) ? "Requesting hold…" : "Hold removal") {
                        d.act("hold", with: c)
                    }.buttonStyle(Press(.primary, small: true)).disabled(c.holding.contains(d.pair.id) || c.loading)
                    Button("Review") { n.review(pair: d.pair.id, id: d.row.id, sub: true) }.buttonStyle(
                        Press(.secondary, small: true))
                }
            } else if c.reviewCount > 0 {
                Setting(
                    "tray", "\(plural(c.reviewCount,"item")) to review", "Check pending removals and folder issues."
                ) {
                    Button("Review") { n.review(sub: true) }.buttonStyle(Press(.secondary, small: true))
                }
            }
        }
    }
}
struct NavigationRow: View {
    let icon: String, title: String, detail: String, open: () -> Void
    init(_ icon: String, _ title: String, _ detail: String, open: @escaping () -> Void) {
        self.icon = icon
        self.title = title
        self.detail = detail
        self.open = open
    }
    var body: some View {
        Button(action: open) { Setting(icon, title, detail) { Symbol("chevron.right", 11, Ink.soft) } }.buttonStyle(RowPress())
    }
}
struct StatusNotice: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    var body: some View {
        Well {
            ReviewNotice()
            if c.paused {
                Setting(
                    "pause.circle", "Two-way sync paused",
                    n.resumeTime.map { "Resumes " + stamp($0) } ?? (c.busy ? "The current check will finish." : "Drive and separate backups can still run.")
                ) {
                    Button("Resume") { n.togglePause(c) }.buttonStyle(Press(.secondary, small: true))
                }
            } else if c.offline {
                Setting(
                    "wifi.slash", "Waiting for a connection",
                    "Drive folders will be checked again when the network returns.")
            } else if !c.watcherHealthy && !c.watcherConnecting {
                Setting(
                    "clock", "Periodic checks only",
                    "The file watcher is reconnecting. Folders are still checked every four minutes.")
            }
        }
    }
}
