import AppKit
import SwiftUI

struct LocationRow: View {
    let icon: String, title: String, path: String
    var folder: Bool = false
    var enabled: Bool = true
    var body: some View {
        HStack(spacing: 13) {
            Symbol(icon, 16, Ink.soft)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Ink.label).lineLimit(1).truncationMode(.middle)
                Text(shortPath(path)).note().lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(path)
            }
            Spacer(minLength: 0)
            TinyButton("doc.on.doc", "Copy full path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
            if enabled {
                TinyButton("arrow.up.forward.square", folder ? "Open folder in Finder" : "Show in Finder") {
                    reveal(path, folder: folder)
                }
            }
        }.padding(.horizontal, 16).padding(.vertical, 13)
    }
}
struct Inspector: View {
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var c: SyncCoordinator
    @LocalState private var result: Hits?
    @LocalState private var error = ""
    @LocalState private var searching = false
    @LocalState private var focused = false
    @LocalState private var cursor = 0
    @LocalState private var searched = ""
    var body: some View {
        Page(
            n.checked == nil ? "Check a file" : "File check",
            back: n.history.isEmpty && n.lastPath.isEmpty ? nil : goBack,
            actions: {
                if !n.lastPath.isEmpty {
                    Button("Check again") { n.check(n.lastPath, recheck: true) }.disabled(n.checking)
                }
                if !n.lastPath.isEmpty || !term.isEmpty {
                    Button("Choose file…") { n.pickFile() }.buttonStyle(Press(.primary))
                }
            }
        ) {
            if n.checking {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text("Checking " + name(n.lastPath)).lineLimit(1).truncationMode(.middle)
                    if let time = n.priorReport, time > 0 {
                        Text("Earlier Drive report   ·   " + stamp(time)).note()
                    }
                    Button("Cancel") { n.clearCheck() }
                }.padding(25).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let check = n.checked {
                CheckSummary(item: check)
            } else if !n.checkError.isEmpty {
                EmptyState("exclamationmark.circle", "Couldn’t check this file", n.checkError) {
                    if n.lastPath.isEmpty {
                        Button("Choose file…") { n.pickFile() }
                    } else {
                        Button("Try again") { n.check(n.lastPath, recheck: true) }
                    }
                }
            } else {
                VStack(spacing: 0) {
                    searchInput
                    searchResults
                }
                .task(id: n.find) { await lookup() }
            }
        }
    }
    func goBack() { n.back() }
    var searchInput: some View {
        HStack(spacing: 9) {
            Symbol("magnifyingglass", 14)
            LookupField(text: $n.find, focused: $focused, command: keyboard).id(n.queryID)
                .frame(maxWidth: .infinity)
            if !n.find.isEmpty {
                TinyButton("xmark.circle.fill", "Clear search") { n.search() }
            }
        }.padding(.leading, 10).padding(.trailing, 4).frame(height: 36)
            .background(Ink.pane, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? Ink.accent.opacity(0.7) : Ink.stroke))
            .padding(19)
    }
    func keyboard(_ command: LookupField.Command) -> Bool {
        if command == .clear {
            if !n.find.isEmpty { n.search() } else { n.back() }
            return true
        }
        guard !searching, term == searched, let rows = result?.rows, !rows.isEmpty else {
            return command == .open
        }
        switch command {
        case .previous: cursor = max(0, cursor - 1)
        case .next: cursor = min(rows.count - 1, cursor + 1)
        case .open: if rows.indices.contains(cursor) { open(rows[cursor]) }
        case .clear: break
        }
        return true
    }
    var term: String { n.find.trimmingCharacters(in: .whitespacesAndNewlines) }
    func lookup() async {
        let query = term
        searched = ""
        cursor = 0
        result = nil
        error = ""
        searching = false
        guard !query.isEmpty else { return }
        #if TESTING
            if let sample = n.sampleSearch {
                result = sample
                searched = query
                return
            }
        #endif
        searching = true
        do {
            try await Task.sleep(nanoseconds: 180_000_000)
            let hits: Hits = try await Bridge.request(["find-file", query])
            try Task.checkCancellation()
            guard term == query else { return }
            result = hits
            searched = query
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        searching = false
    }
    @ViewBuilder var searchResults: some View {
        if term.isEmpty {
            EmptyState(
                "doc.viewfinder", "Drop a file anywhere",
                "See which copies match, what Drive last reported, or why a folder was left out. This check won’t move or send anything."
            ) {
                Button("Choose a file") { n.pickFile() }.buttonStyle(Press(.primary))
            }
        } else if searching {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !error.isEmpty {
            EmptyState("exclamationmark.circle", "Couldn’t search", error)
        } else if let result, term == searched, !result.rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(
                        result.more
                            ? "First 100 results. Add more of the name to narrow the list."
                            : plural(result.rows.count, "result") + " in saved comparisons and Recovery"
                    ).note()
                    Spacer()
                    Text("↑↓ Select     ↩ Open").font(Ink.foot).foregroundStyle(Ink.soft)
                        .accessibilityLabel("Use the arrow keys to select a result, then Return to open it.")
                }.padding(.horizontal, 21)
                if result.incomplete == true {
                    Text("Some saved folders couldn’t be searched.").note().padding(.horizontal, 21)
                }
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(result.rows.indices, id: \.self) { i in
                                let row = result.rows[i]
                                Button {
                                    open(row)
                                } label: {
                                    HStack(spacing: 12) {
                                        Symbol(
                                            row.source == "recovery"
                                                ? "arrow.uturn.backward.circle"
                                                : row.source == "review"
                                                    ? "tray" : row.source == "excluded" ? "minus.circle" : "doc", 16
                                        )
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(name(row.path)).font(Ink.label).lineLimit(1).truncationMode(
                                                .middle)
                                            Text(
                                                shortPath(row.path)
                                                    + (row.account.isEmpty ? "" : "  ·  " + row.account)
                                            ).note().lineLimit(1).truncationMode(.middle)
                                        }
                                        Spacer()
                                        Text(
                                            row.source == "recovery"
                                                ? "Recovery"
                                                : row.source == "review"
                                                    ? "Review"
                                                    : row.source == "excluded" ? "Left out" : "Check file"
                                        ).note().fixedSize()
                                        Symbol("chevron.right", 11)
                                    }.padding(.horizontal, 14).padding(.vertical, 12)
                                }.buttonStyle(RowPress(radius: 8))
                                    .background(
                                        i == cursor ? Ink.active : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 8)
                                    )
                                    .accessibilityAddTraits(i == cursor ? .isSelected : [])
                                    .id(i)
                                    .help(row.recoveryPath?.isEmpty == false ? row.recoveryPath! : row.path)
                                Line(inset: 45)
                            }
                        }.padding(.horizontal, 9)
                    }.onChange(of: cursor) { _, index in reader.scrollTo(index) }
                }
            }
        } else {
            EmptyState(
                "magnifyingglass", "No saved match",
                result?.incomplete == true
                    ? "Some saved folders couldn’t be searched. Choose the file in Finder to check it directly."
                    : "Search covers previous comparisons and Recovery. For a new file or a path inside an excluded folder, choose it in Finder or drop it here."
            )
        }
    }
    func open(_ hit: FileHit) {
        if hit.source == "recovery" {
            n.archive(pair: hit.id, query: hit.relative, file: hit.recoveryPath ?? "", sub: true)
        } else if hit.source == "review",
            let row = c.decisions.first(where: { $0.pair.id == hit.id && $0.row.name == hit.relative })
        {
            n.review(pair: hit.id, id: row.row.id, sub: true)
        } else {
            n.check(hit.path)
        }
    }
}

struct CheckSummary: View {
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var c: SyncCoordinator
    let item: FileCheck
    var pair: FolderPair? { c.pairs.first { $0.id == item.id } }
    var icon: String {
        switch item.state {
        case "outside": return "folder.badge.questionmark"
        case "excluded": return "minus.circle"
        case "uploaded": return "checkmark.circle"
        case "review", "unavailable", "unknown": return "exclamationmark.circle"
        case "placeholder": return "icloud.and.arrow.down"
        case "matched": return "equal.circle"
        default: return "clock"
        }
    }
    var tint: Color {
        if item.confirmed { return Ink.good }
        if ["review", "unavailable", "unknown"].contains(item.state) { return Ink.caution }
        return Ink.muted
    }
    var body: some View {
        Scroller {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    Symbol("doc", 17)
                    Text(name(item.path)).font(Ink.label).lineLimit(1).truncationMode(.middle).help(item.path)
                    Spacer(minLength: 2)
                    if item.bytes > 0 { Text(bytes(item.bytes)).note() }
                }
                Well {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .top, spacing: 12) {
                            Symbol(icon, 21, tint).padding(.top, 1)
                            VStack(alignment: .leading, spacing: 7) {
                                Text(item.title).font(.system(size: 18, weight: .semibold))
                                Text(item.detail).foregroundStyle(Ink.muted).lineSpacing(2).fixedSize(
                                    horizontal: false, vertical: true)
                                Text(
                                    item.confirmed && item.uploadedAt > 0
                                        ? "Drive report   ·   " + stamp(item.uploadedAt)
                                        : "Checked   ·   " + stamp(item.checkedAt)
                                ).note()
                            }
                            Spacer(minLength: 2)
                        }
                        primary.padding(.leading, 36)
                    }.padding(18)
                }
                if (item.paused || c.paused || c.offline) && pair != nil {
                    Hint(
                        "pause.circle",
                        item.paused || c.paused ? "Two-way sync is paused" : "Waiting for a connection",
                        "This check uses the copies available on this Mac. Drive can have its own transfer queue.")
                }
            }
            Block("Locations") {
                if !item.left.isEmpty {
                    LocationRow(
                        icon: "laptopcomputer", title: "This Mac", path: item.left,
                        enabled: item.state != "newDrive")
                    Line(inset: 48)
                    LocationRow(
                        icon: "externaldrive",
                        title: item.account.isEmpty ? "Paired folder" : "Google Drive   ·   " + item.account,
                        path: item.right, enabled: !["excluded", "newMac"].contains(item.state))
                } else {
                    LocationRow(icon: "laptopcomputer", title: "This Mac", path: item.path)
                }
            }
            if !item.rule.isEmpty {
                Block("Why it was left out") {
                    Setting("line.3.horizontal.decrease", "Rule", item.rule)
                    if !item.excludedBy.isEmpty {
                        Line(inset: 48)
                        Setting("folder", "Excluded path", item.excludedBy)
                    }
                }
                if item.projectExclusion == true
                    && ["pdf", "docx", "pages", "pptx", "key", "rtf"].contains(
                        (item.path as NSString).pathExtension.lowercased())
                {
                    Text(
                        "If this document is safe to share, you can copy just the document into an included folder. Later edits to the original stay separate."
                    ).note()
                }
            }
            Block("Evidence") {
                Setting("clock", "Checked on this Mac") { Text(stamp(item.checkedAt)).note() }
                if pair != nil {
                    Line(inset: 48)
                    Setting(
                        "arrow.left.arrow.right", "Folder copies",
                        item.matched
                            ? "Both still match the saved comparison."
                            : "A matching version hasn’t been established.")
                    Line(inset: 48)
                    Setting("cloud", "Google Drive", receipt)
                    if item.previousAt > 0 {
                        Line(inset: 48)
                        Setting(
                            "clock.arrow.circlepath", "Earlier upload report",
                            "\(stamp(item.previousAt)). It doesn’t confirm this version.")
                    }
                }
                if item.driveMirror == true {
                    Line(inset: 48)
                    Setting("square.on.square", "Google Drive also watches this location",
                        "Google Drive’s computer backup can include files Blood Drive skips. This check can’t confirm that separate upload.")
                }
                if !item.backups.isEmpty {
                    Line(inset: 48)
                    Setting(
                        "externaldrive.badge.checkmark", "Separate backup selection",
                        "An automatic backup includes an ancestor folder. It has its own rules."
                    ) {
                        Button("View backups") { n.go(.backups, sub: true) }.buttonStyle(
                            Press(.secondary, small: true))
                    }
                }
            }
            if let pair {
                Button("View " + pair.title) { n.go(.detail(pair.id), sub: true) }.buttonStyle(Press(.flat))
            }
        }.onChange(of: c.reports[item.id]?.at) { _, time in
            if let time, time > item.checkedAt, n.page == .inspect, !n.checking { n.check(item.path) }
        }
    }
    var receipt: String {
        if item.confirmed && item.uploadedAt > 0 { return "Reported uploaded on " + stamp(item.uploadedAt) + "." }
        if let at = item.observedAt, at > 0 { return "Upload unconfirmed at " + stamp(at) + "." }
        return "No upload report for this version."
    }
    @ViewBuilder var primary: some View {
        if item.state == "outside" {
            Button("Preview this folder…") { n.add((item.path as NSString).deletingLastPathComponent) }
        } else if item.state == "missing" {
            Button("Search Recovery") { n.archive(pair: item.id, query: item.relative, sub: true) }
        } else if item.state == "review",
            let decision = c.decisions.first(where: { $0.pair.id == item.id && $0.row.name == item.relative })
        {
            Button("Review this file") { n.review(pair: item.id, id: decision.row.id, sub: true) }
        } else if ["changed", "newMac", "newDrive"].contains(item.state), let pair {
            Button("Sync folder…") {
                if confirm(
                    "Sync all of \(pair.title)?",
                    "This checks both folders, copies eligible changes and applies the folder’s removal policy.",
                    action: "Sync folder")
                {
                    c.run("run", pair)
                    n.go(.detail(pair.id), sub: true)
                }
            }.disabled(pair.paused || c.paused || c.busy || c.offline || c.loading)
        } else {
            Button("Show in Finder") { reveal(item.path) }.buttonStyle(Press(.secondary, small: true))
        }
    }
}
