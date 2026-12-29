import AppKit
import SwiftUI

struct SelectionStrip: View {
    let choices: [String]
    @Binding var selected: Int
    var body: some View {
        HStack(spacing: 2) {
            ForEach(choices.indices, id: \.self) { i in
                Button {
                    selected = i
                } label: {
                    Text(choices[i]).font(.system(size: 13, weight: .medium)).lineLimit(1).fixedSize().padding(
                        .horizontal, 11
                    ).frame(height: 27)
                        .foregroundStyle(i == selected ? Ink.text : Ink.muted)
                        .background(i == selected ? Ink.button : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                        .shadow(color: Color.black.opacity(i == selected ? 0.08 : 0), radius: 1, y: 1)
                }.buttonStyle(RowPress(radius: 6)).accessibilityAddTraits(i == selected ? .isSelected : [])
            }
        }.padding(3).background(Ink.text.opacity(0.065), in: RoundedRectangle(cornerRadius: 8))
    }
}
struct FileRows: View {
    let rows: [[String]], icon: String
    var select: ((String) -> Void)?
    var empty = "Nothing here yet"
    var body: some View {
        if rows.isEmpty {
            Text(empty).note().frame(maxWidth: .infinity).padding(.vertical, 28)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows.indices, id: \.self) { i in
                    let row = rows[i]
                    if row.count >= 2 {
                        if i > 0 { Line(inset: 42) }
                        Button {
                            select?(row[0])
                        } label: {
                            HStack(spacing: 11) {
                                Symbol(icon, 14, Ink.soft)
                                Text(row[0]).font(.system(size: 13.5)).lineLimit(1).truncationMode(.middle).frame(
                                    maxWidth: .infinity, alignment: .leading)
                                Text(row[1]).note().multilineTextAlignment(.trailing).lineLimit(3).frame(
                                    maxWidth: 220, alignment: .trailing)
                                if select != nil { Symbol("chevron.right", 10, Ink.soft) }
                            }.padding(.horizontal, 15).padding(.vertical, 11).frame(minHeight: 43)
                        }.buttonStyle(RowPress()).help(row[0] + "\n" + row[1]).accessibilityHint(
                            select == nil ? "" : "Check this file")
                    }
                }
            }.background(Ink.group, in: RoundedRectangle(cornerRadius: 10)).clipShape(
                RoundedRectangle(cornerRadius: 10))
        }
    }
}
struct Comparison: Decodable {
    var id: String
    var readOnly: Bool
    var checked, count, errors, skipped, waiting, downloadCount, unknownFolders: Int
    var bytes, downloadBytes: Int64
    var rows, issues: [[String]]
    var providerWarning: Bool
}
struct PairDetails: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    let id: String
    @LocalState private var tab = 0
    @LocalState private var filter = ""
    @LocalState private var verifying = false
    @LocalState private var verification: Comparison?
    @LocalState private var failure = ""
    @LocalState private var audit = false
    @LocalState private var verificationJob: Task<Void, Never>?
    var pair: FolderPair? { c.pairs.first { $0.id == id } }
    var data: PairReport? { c.reports[id] }
    var body: some View {
        if let p = pair {
            Page(
                p.title, back: n.back,
                actions: {
                    Button(p.paused ? "Resume" : "Pause") { c.run(p.paused ? "resume" : "pause", p) }.disabled(
                        c.busy || c.loading)
                    Button("Sync now") { c.run("run", p) }.buttonStyle(Press(.primary)).disabled(
                        c.busy || c.loading || c.paused || p.paused || (p.usesProvider && c.offline) || verifying)
                    Menu {
                        Button("Verify local contents") { verify(false) }
                        Button("View Recovery") { n.archive(pair: id, sub: true) }
                        Divider()
                        Button("Unlink folder…", role: .destructive) { unlink(p) }.disabled(c.busy || c.loading)
                    } label: {
                        Symbol("ellipsis", 17).frame(width: 28, height: 29)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(
                        "Folder options")
                }
            ) {
                Scroller {
                    if c.running == id {
                        HStack(spacing: 11) {
                            ProgressView().controlSize(.small)
                            Text(c.progress).note()
                        }
                    }
                    if let issue = c.problem(p) {
                        Hint("exclamationmark.circle", "Check this folder", issue, Ink.caution)
                    }
                    if (data?.waiting ?? 0) > 0 {
                        Well {
                            Setting(
                                "tray", "\(plural(data?.waiting ?? 0,"removal")) to review",
                                "Check the remaining copy before deciding."
                            ) {
                                Button("Review") { n.review(pair: p.id, sub: true) }.buttonStyle(
                                    Press(.secondary, small: true))
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(data?.coverage ?? "Waiting for comparison").font(Ink.label)
                            Spacer()
                            Text("Compared " + stamp(data?.completedAt)).note()
                        }
                        Well {
                            LocationRow(icon: "laptopcomputer", title: "This Mac", path: p.left, folder: true)
                            Line(inset: 48)
                            LocationRow(
                                icon: "externaldrive",
                                title: p.usesProvider
                                    ? "Google Drive   ·   " + driveAccount(p.right) : "Paired folder",
                                path: p.right, folder: true)
                        }
                    }
                    Well {
                        Setting(
                            "line.3.horizontal.decrease",
                            p.profile == "project" ? "Project rules" : "Personal rules",
                            p.profile == "project"
                                ? "Includes source files. Skips generated output, common secrets and local ignore matches."
                                : "Skips detected development projects, common secrets and local ignore matches."
                        ) {
                            Button("How it works") { n.go(.help, sub: true) }.buttonStyle(Press(.flat, small: true))
                        }
                        Line(inset: 48)
                        Setting("trash", "Review every removal", policyText(p)) {
                            Toggle(
                                "Review every removal",
                                isOn: Binding(get: { p.removalPolicy == "review" }, set: { setPolicy(p, $0) })
                            ).labelsHidden().disabled(c.busy || c.loading)
                        }
                        if p.allowShared == true {
                            Line(inset: 48)
                            SharedRow(pairs: [p])
                        }
                    }
                    if let data {
                        folderFiles(p, data)
                        if data.provider { Well { UploadRow(pair: p, report: data) } }
                    }
                    VStack(alignment: .leading, spacing: 11) {
                        Heading("Verify contents") {
                            if verifying {
                                ProgressView().controlSize(.mini)
                                Button("Stop") {
                                    verificationJob?.cancel()
                                    verifying = false
                                }.buttonStyle(Press(.secondary, small: true))
                            } else {
                                Button("Verify local files") { verify(false) }.buttonStyle(
                                    Press(.secondary, small: true)
                                ).disabled(c.busy || c.loading)
                            }
                        }
                        Text(
                            "Read available files on both sides and compare their contents. This check won’t start sync or download online-only items. Background sync keeps its own schedule."
                        ).note().fixedSize(horizontal: false, vertical: true)
                        if !failure.isEmpty {
                            Hint("exclamationmark.circle", "Couldn’t verify files", failure, Ink.caution)
                        }
                        if let v = verification { verificationView(v) }
                    }
                }
            }.onDisappear { verificationJob?.cancel() }
        } else {
            EmptyState(
                "folder", "Folder unlinked",
                "The files stay in place. Any saved copies remain available in Recovery."
            ) {
                Button("Recovery") { n.archive(sub: true) }.buttonStyle(Press(.flat))
                Button("View folders") { n.go(.folders) }
            }
        }
    }
    func folderFiles(_ p: FolderPair, _ r: PairReport) -> some View {
        let rows = [r.recent, r.skips, r.issues][tab]
        let visible =
            filter.isEmpty
            ? rows : rows.filter { row in row.contains { $0.localizedCaseInsensitiveContains(filter) } }
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 14) {
                SelectionStrip(choices: ["Recent", "Left out", "Issues"], selected: $tab)
                Spacer()
                SearchBar(title: "Filter paths", text: $filter).frame(maxWidth: 250)
            }
            FileRows(
                rows: visible, icon: ["doc", "minus.circle", "exclamationmark.circle"][tab],
                select: { rel in n.check(p.left + "/" + rel) },
                empty: filter.isEmpty
                    ? ["No changes recorded yet", "Nothing left out", "No issues reported"][tab]
                    : "No matching paths")
            if tab == 1 && rows.count < r.skipped {
                Text(
                    "Showing the first \(rows.count) of \(r.skipped) excluded paths. Use Check a file for any other path."
                ).note()
            }
        }
    }
    func policyText(_ p: FolderPair) -> String {
        p.removalPolicy == "review"
            ? "Keep the remaining copy until you decide."
            : "Small removals can reach the other folder after five minutes. Larger groups wait for review."
    }
    func setPolicy(_ p: FolderPair, _ review: Bool) {
        if !review
            && !confirm(
                "Allow timed removals in \(p.title)?",
                "After a file disappears, the other copy can be removed after five minutes. Existing holds stay in place. This can also affect Google Drive.",
                action: "Allow timed removals", danger: true)
        {
            return
        }
        c.run("policy", p, extra: [review ? "review" : "timed"])
    }
    func unlink(_ p: FolderPair) {
        let others = p.allowShared == true && c.pairs.contains { $0.id != p.id && $0.allowShared == true }
        guard
            confirm(
                "Unlink \(p.title)?",
                "Stop syncing \(shortPath(p.left)) and \(p.displayDrive). Both folders and their files stay in place. Separate backups keep their own schedule."
                    + (others ? "\n\nYour other folders may still be shared with an agent. You can stop that on each folder’s page." : ""),
                action: "Unlink folder", danger: true)
        else { return }
        c.run("unlink", p)
    }
    func verify(_ online: Bool) {
        guard !verifying else { return }
        if online {
            let estimate =
                verification.map {
                    plural($0.downloadCount, "online-only item") + " (" + bytes($0.downloadBytes) + ")"
                } ?? "online-only items"
            guard
                confirm(
                    "Allow Drive downloads for this check?",
                    "Verifying this folder can download \(estimate), use data and take up space. The size can change. No sync actions will be applied by this check.",
                    action: "Download and verify")
            else { return }
        }
        verifying = true
        failure = ""
        verification = nil
        audit = online
        verificationJob = Task {
            do {
                let result: Comparison = try await Bridge.request([online ? "audit" : "verify", id])
                try Task.checkCancellation()
                guard result.readOnly, result.id == id else { throw UserProblem("Unexpected comparison result.") }
                verification = result
            } catch {
                if Task.isCancelled { return }
                failure = error.localizedDescription
            }
            verifying = false
        }
    }
    @ViewBuilder func verificationView(_ v: Comparison) -> some View {
        let actions = [
            "up": "Would copy to Drive", "down": "Would copy to Mac", "conflict": "Changes on both sides",
            "lostLeft": "Missing on Mac", "lostRight": "Missing in Drive",
        ]
        let rows =
            v.issues
            + v.rows.compactMap { row -> [String]? in
                guard row.count >= 2 else { return nil }
                return [row[0], actions[row[1]] ?? row[1]]
            }
        Hint(
            "doc.text.magnifyingglass", "\(v.count.formatted()) matching files",
            "\(plural(v.checked,"item")) checked, \(v.skipped.formatted()) left out, \(plural(v.errors,"issue")). "
                + (v.providerWarning ? "Drive access unconfirmed." : "No changes applied by this check."))
        if !rows.isEmpty {
            FileRows(
                rows: Array(rows.prefix(100)), icon: "doc",
                select: { rel in if let pair { n.check(pair.left + "/" + rel) } })
        }
        if v.unknownFolders > 0 {
            Text("\(plural(v.unknownFolders,"path")) unavailable. The result is incomplete.").note()
        }
        if v.downloadCount > 0 && !audit {
            Button("Include online-only items (\(bytes(v.downloadBytes)))…") { verify(true) }.buttonStyle(
                Press(.secondary, small: true))
        }
    }
}
struct UploadRow: View {
    @EnvironmentObject var n: Navigation
    let pair: FolderPair
    let report: PairReport
    var body: some View {
        let r = report
        let count = min(r.eligible, r.cloudConfirmed ?? 0)
        let detail: String
        if r.eligible == 0 {
            detail = r.coverage
        } else if count == 0 {
            detail = "No confirmed uploads in this comparison."
        } else if let last = r.receiptAt, last > 0 {
            let from = stamp(r.oldestReceiptAt ?? last)
            let to = stamp(last)
            detail =
                from == to
                ? "Drive reported uploads at " + to + "." : "Upload reports from " + from + " – " + to + "."
        } else {
            detail = "Saved upload reports. Check a file for its latest status."
        }
        return Setting(pair.icon, pair.title, detail) {
            VStack(alignment: .trailing, spacing: 4) {
                if r.eligible > 0 {
                    Text("\(count.formatted()) of \(r.eligible.formatted())").font(Ink.label).monospacedDigit()
                }
                if let note = r.note { Text(note).note() }
            }
        }
    }
}
struct Activity: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    @LocalState var filter = ""
    var body: some View {
        Page(
            "Activity", back: n.backAction,
            actions: {
                if c.busy {
                    ProgressView().controlSize(.mini)
                    Text(c.progress).note().lineLimit(1)
                }
                TinyButton("arrow.clockwise", "Sync active folders") { c.scheduleAll() }.disabled(
                    c.busy || c.paused || c.loading || c.pairs.isEmpty)
            }
        ) {
            if c.reports.isEmpty {
                EmptyState(
                    "clock.arrow.circlepath", "No activity yet",
                    "Completed comparisons and recent file changes will appear here.")
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        SelectionStrip(choices: ["Changes", "Drive reports"], selected: $n.activityTab)
                        Spacer()
                        if n.activityTab == 0 {
                            SearchBar(title: "Filter activity", text: $filter).frame(maxWidth: 280)
                        }
                    }.padding(.horizontal, 21).padding(.top, 18)
                    if n.activityTab == 0 { changes } else { uploads }
                }
            }
        }
    }
    var changes: some View {
        let rows = c.pairs.compactMap { pair -> (FolderPair, PairReport, [[String]])? in
            guard let r = c.reports[pair.id] else { return nil }
            let hits =
                filter.isEmpty
                ? r.recent : r.recent.filter { $0.joined(separator: " ").localizedCaseInsensitiveContains(filter) }
            return hits.isEmpty ? nil : (pair, r, hits)
        }.sorted { $0.1.lastChange > $1.1.lastChange }
        return Group {
            if rows.isEmpty {
                EmptyState(
                    "clock.arrow.circlepath", filter.isEmpty ? "No recent changes" : "No matches",
                    "This history only includes changes made by Blood Drive.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(rows.indices, id: \.self) { i in
                            let row = rows[i]
                            VStack(alignment: .leading, spacing: 10) {
                                Heading(row.0.title) { Text("Last change " + stamp(row.1.lastChange)).note() }
                                FileRows(
                                    rows: row.2, icon: "doc", select: { file in n.check(row.0.left + "/" + file) })
                            }
                        }
                        Text("Up to 150 recent changes per folder. Select a file to check its current version.")
                            .note()
                    }.padding(21)
                }
            }
        }
    }
    var uploads: some View {
        Scroller {
            Text(
                "Google Drive for desktop reports uploads separately from local comparisons. Reports can be older than your last check. Choose a file to see the time for its version."
            ).foregroundStyle(Ink.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            Well {
                let pairs = c.pairs.filter { c.reports[$0.id]?.provider == true }
                ForEach(pairs) { p in
                    if p.id != pairs.first?.id { Line(inset: 48) }
                    if let report = c.reports[p.id] {
                        Button {
                            n.go(.detail(p.id), sub: true)
                        } label: {
                            UploadRow(pair: p, report: report)
                        }.buttonStyle(RowPress())
                    }
                }
                if pairs.isEmpty { Setting("cloud", "No Google Drive reports available") }
            }
            Button("Check a file…") { n.pickFile() }
        }
    }
}
