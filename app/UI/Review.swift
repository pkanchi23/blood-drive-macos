import AppKit
import SwiftUI

struct BrowserRow: View {
    let icon: String, title: String, description: String
    var brief: String? = nil
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Symbol(icon, 14, selected ? Ink.text : Ink.soft)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.system(size: 13.5, weight: selected ? .medium : .regular)).lineLimit(1)
                        .truncationMode(.middle)
                    ViewThatFits(in: .horizontal) {
                        Text(description).note().lineLimit(1).fixedSize()
                        Text(brief ?? description).note().lineLimit(1).minimumScaleFactor(0.92)
                    }.accessibilityLabel(description)
                }
                Spacer(minLength: 1)
            }.padding(.horizontal, 10).frame(height: 56).background(
                selected ? Ink.active : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(RowPress(radius: 8)).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
struct Split<Leading: View, Detail: View>: View {
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var detail: () -> Detail
    var body: some View {
        GeometryReader { size in
            let width = min(267, max(202, size.size.width * 0.355))
            HStack(spacing: 0) {
                leading().frame(width: width).frame(maxHeight: .infinity, alignment: .topLeading)
                Rectangle().fill(Ink.rule).frame(width: 1)
                detail().frame(width: max(1, size.size.width - width - 1)).frame(
                    maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }
}
struct Review: View {
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var c: SyncCoordinator
    @LocalState private var text = ""
    var body: some View {
        let all = c.decisions
        let decisions = all.filter { d in
            (n.reviewPair.isEmpty || n.reviewPair == d.pair.id)
                && (text.isEmpty || (d.pair.title + "/" + d.row.name).localizedCaseInsensitiveContains(text))
        }
        let problems = c.problemPairs.filter { n.reviewPair.isEmpty || $0.id == n.reviewPair }
        let current = decisions.first { $0.row.id == n.reviewID }
        return Page(
            "Review", back: n.backAction,
            actions: {
                if !n.reviewPair.isEmpty {
                    Button("Show all folders") {
                        n.reviewPair = ""
                        n.reviewID = ""
                    }
                }
                if c.busy { ProgressView().controlSize(.mini) }
            }
        ) {
            if all.isEmpty && problems.isEmpty {
                EmptyState(
                    "tray", "Nothing to review",
                    "If a file disappears from one side, you can see the remaining copy here. Check Recovery for files that have already been removed."
                ) {
                    Button("View Recovery") { n.archive(sub: true) }
                }
            } else {
                Split {
                    VStack(spacing: 10) {
                        SearchBar(title: "Filter files", text: $text).padding(.horizontal, 11).padding(.top, 12)
                        ScrollViewReader { reader in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 3) {
                                    ForEach(problems) { p in
                                        BrowserRow(
                                            icon: "exclamationmark.circle", title: p.title,
                                            description: "View folder issue", selected: false
                                        ) { n.go(.detail(p.id), sub: true) }
                                    }
                                    if !decisions.isEmpty {
                                        Text(plural(decisions.count, "removal")).note().padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                    }
                                    ForEach(decisions) { d in
                                        BrowserRow(
                                            icon: d.timed ? "clock" : "hand.raised", title: name(d.row.name),
                                            description: d.pair.title + "  ·  "
                                                + (d.timed ? "After " + d.time : "Held"),
                                            brief: d.timed ? "After " + d.time : "Held",
                                            selected: d.row.id == n.reviewID
                                        ) { n.reviewID = d.row.id }
                                        .id(d.row.id).help(d.row.name)
                                    }
                                    if decisions.isEmpty { Text("No matching files").note().padding(12) }
                                }.padding(.horizontal, 8).padding(.bottom, 10)
                            }.onAppear { if !n.reviewID.isEmpty { reader.scrollTo(n.reviewID, anchor: .center) } }
                        }
                    }
                } detail: {
                    if let current {
                        ReviewDetails(
                            d: current,
                            groupSize: all.filter {
                                $0.pair.id == current.pair.id && $0.row.batch == current.row.batch
                            }.count
                        ).id(current.id)
                    } else if let p = problems.first, decisions.isEmpty {
                        EmptyState(
                            "exclamationmark.circle", "Check " + p.title,
                            c.problem(p) ?? "Review this folder before continuing."
                        ) {
                            Button("View folder") { n.go(.detail(p.id), sub: true) }
                        }
                    } else {
                        EmptyState(
                            "hand.raised", "Select a file",
                            "Each decision applies to one visible file. Other items keep their current timing."
                        ) {
                            if let d = decisions.first { Button("Review first item") { n.reviewID = d.row.id } }
                        }
                    }
                }
            }
        }.onAppear {
            if n.reviewID.isEmpty, let d = decisions.first { n.reviewID = d.row.id }
        }
    }
}
struct ReviewDetails: View {
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var c: SyncCoordinator
    let d: Decision
    let groupSize: Int
    var locked: Bool { c.busy || c.loading || c.holding.contains(d.pair.id) }
    var canWrite: Bool { !locked && !c.paused && !d.pair.paused && !(c.offline && d.pair.usesProvider) }
    var missing: String { sideName(d.row.missing) }
    var survivorPath: String { (d.row.survivor == "mac" ? d.pair.left : d.pair.right) + "/" + d.row.name }
    var body: some View {
        Scroller {
            VStack(alignment: .leading, spacing: 8) {
                Text(name(d.row.name)).font(Ink.head).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                Text(d.pair.title + " / " + d.row.name).note().textSelection(.enabled).fixedSize(
                    horizontal: false, vertical: true)
                if d.pair.usesProvider { Text(driveAccount(d.pair.right)).note().textSelection(.enabled) }
            }
            VStack(alignment: .leading, spacing: 12) {
                Hint(
                    d.timed ? "clock" : "hand.raised",
                    d.timed ? "\(d.side) copy may be removed after \(d.time)" : "Removal held",
                    d.timed
                        ? "Hold it to keep this copy until you decide."
                        : "The remaining copy will stay in place until you decide.",
                    d.timed ? Ink.caution : Ink.muted)
                if d.timed {
                    Button(c.holding.contains(d.pair.id) ? "Requesting hold…" : "Hold removal") {
                        d.act("hold", with: c)
                    }.buttonStyle(Press(.primary)).disabled(c.holding.contains(d.pair.id) || c.loading)
                }
            }
            Well {
                Setting("minus.circle", "Missing on " + missing, "Since " + stamp(d.row.since))
                Line(inset: 48)
                Setting("doc", "Still on " + d.side, bytes(d.row.bytes)) {
                    TinyButton("arrow.up.forward.square", "Show remaining copy in Finder") { reveal(survivorPath) }
                }
            }
            if let error = c.problem(d.pair) {
                Hint("exclamationmark.triangle", "Check this folder", error, Ink.caution)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(
                    groupSize > 1
                        ? "1 of \(groupSize) files selected. Only this copy will change."
                        : "Only this file will change."
                ).note()
                if !canWrite && !locked {
                    Text("Resume this pair and connect to Drive to restore or remove a copy.").note()
                }
                Button("Put back on " + missing) { d.act("recover", with: c) }.buttonStyle(
                    Press(d.timed ? .secondary : .primary)
                ).disabled(!canWrite)
                Button("Remove \(d.side) copy…") { remove() }.buttonStyle(Press(.secondary)).disabled(!canWrite)
            }
            Text(
                "Removing a surviving copy saves it in local Recovery first. Google Drive can carry changes to your other devices."
            ).note().fixedSize(horizontal: false, vertical: true)
        }
    }
    func remove() {
        let explanation =
            "Move only \(d.row.name) from \(d.side) to local Recovery on this Mac. "
            + (d.row.survivor == "drive" ? "Google Drive may remove this file on your other devices. " : "")
            + "Other decisions won’t change."
        guard confirm("Remove the \(d.side) copy?", explanation, action: "Remove \(d.side) copy", danger: true)
        else { return }
        d.act("remove", with: c)
    }
}

struct Version: Identifiable {
    let pair: FolderPair
    let file: SavedFile
    var id: String { file.id }
}
struct Recovery: View {
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var c: SyncCoordinator
    @LocalState private var files = [Version]()
    @LocalState private var loading = true
    @LocalState private var message = ""
    @LocalState private var errors = [String]()
    @LocalState private var restored = ""
    @LocalState private var reload = 0
    var body: some View {
        let term = n.archiveSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = files.filter { v in
            (n.archivePair.isEmpty || v.pair.id == n.archivePair)
                && (term.isEmpty
                    || (v.pair.title + "/" + v.file.name + " " + sideName(v.file.side) + " " + stamp(v.file.at))
                        .localizedCaseInsensitiveContains(term))
        }
        let current = filtered.first { $0.file.path == n.archiveFile }
        let total = filtered.reduce(Int64(0)) { $0 + $1.file.bytes }
        return Page(
            "Recovery", back: n.backAction,
            actions: {
                if !n.archivePair.isEmpty {
                    Button("All folders") {
                        n.archivePair = ""
                        n.archiveSearch = ""
                    }.disabled(n.working)
                }
                TinyButton("arrow.clockwise", "Refresh saved versions") { reload += 1 }.disabled(
                    loading || n.working)
            }
        ) {
            VStack(spacing: 0) {
                if !errors.isEmpty {
                    Hint(
                        "exclamationmark.circle", "Some copies couldn’t be listed", errors.joined(separator: "\n"),
                        Ink.caution
                    ).padding(18)
                    Line()
                }
                if loading {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if files.isEmpty {
                    EmptyState(
                        "arrow.uturn.backward.circle", "No saved copies here",
                        "When Blood Drive replaces or removes a file, it saves the earlier version on this Mac. For other changes, check Google Drive’s Trash and version history."
                    )
                } else {
                    Split {
                        VStack(alignment: .leading, spacing: 10) {
                            SearchBar(title: "Path, date or side", text: $n.archiveSearch).padding(.horizontal, 11)
                                .padding(.top, 12)
                            Text("\(plural(filtered.count,"copy"))   ·   \(bytes(total)) on this Mac").note()
                                .padding(.horizontal, 14)
                            ScrollViewReader { reader in
                                ScrollView {
                                    LazyVStack(alignment: .leading, spacing: 3) {
                                        ForEach(filtered) { v in
                                            BrowserRow(
                                                icon: "doc", title: name(v.file.name),
                                                description: sideName(v.file.side) + "  ·  "
                                                    + compactTime(v.file.at),
                                                brief: sideName(v.file.side) + " · "
                                                    + stamp(v.file.at, concise: true),
                                                selected: v.file.path == current?.file.path
                                            ) {
                                                n.archiveFile = v.file.path
                                                restored = ""
                                                message = ""
                                            }.id(v.id).help(v.file.name)
                                        }
                                    }.padding(.horizontal, 8)
                                }.onAppear { if let current { reader.scrollTo(current.id, anchor: .center) } }
                            }
                        }.disabled(n.working)
                    } detail: {
                        if let current {
                            versionDetail(current)
                        } else {
                            EmptyState(
                                "doc.on.doc", filtered.isEmpty ? "No matches" : "Select a saved copy",
                                "Restore a separate file without changing the original or its paired folder."
                            ) {
                                if let item = filtered.first {
                                    Button("View newest") { n.archiveFile = item.file.path }
                                }
                            }
                        }
                    }
                }
            }
        }.task(id: reload) { await load() }
    }
    @ViewBuilder func versionDetail(_ v: Version) -> some View {
        Scroller {
            VStack(alignment: .leading, spacing: 8) {
                Text(name(v.file.name)).font(Ink.head).lineLimit(3).truncationMode(.middle)
                Text(v.pair.title + " / " + v.file.name).note().textSelection(.enabled)
                if !v.pair.enabled { Text("Unlinked folder").note() }
            }
            Well {
                Setting("clock", "Saved", stamp(v.file.at))
                Line(inset: 48)
                Setting("doc", sideName(v.file.side) + " version", bytes(v.file.bytes)) {
                    TinyButton("arrow.up.forward.square", "Reveal in Finder") { reveal(v.file.path) }
                }
                if v.pair.usesProvider {
                    Line(inset: 48)
                    Setting("externaldrive", "Drive account", driveAccount(v.pair.right))
                }
            }
            VStack(alignment: .leading, spacing: 13) {
                Text(
                    "Choose a local folder outside synced and automatic backup folders. The restored file is verified before it appears. Existing files stay in place."
                ).note().fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Restore a copy…") { restore(v) }.buttonStyle(Press(.primary)).disabled(n.working)
                    if n.working { ProgressView().controlSize(.small) }
                }
                if !message.isEmpty { Hint("exclamationmark.circle", "Couldn’t restore", message, Ink.caution) }
                if !restored.isEmpty {
                    Hint("checkmark.circle", "Verified a separate copy", shortPath(restored), Ink.good)
                    Button("Show in Finder") { reveal(restored) }
                }
            }
        }
    }
    func load() async {
        #if TESTING
            if let sample = n.sampleArchive {
                files = sample
                loading = false
                return
            }
        #endif
        loading = true
        var rows = [Version]()
        var faults = [String]()
        do {
            let pairs: [FolderPair] = try await Bridge.request(["list", "all"])
            for pair in pairs {
                do {
                    try Task.checkCancellation()
                    let result: ArchiveListing = try await Bridge.request(["recovery", pair.id])
                    rows += result.items.map { Version(pair: pair, file: $0) }
                } catch {
                    if Task.isCancelled { return }
                    faults.append(pair.title + " — " + error.localizedDescription)
                }
            }
        } catch {
            if Task.isCancelled { return }
            faults.append(error.localizedDescription)
        }
        files = rows.sorted { $0.file.at > $1.file.at }
        errors = faults
        loading = false
    }
    func restore(_ v: Version) {
        guard !n.working,
            let folder = c.pickFolder(
                "Choose a separate, local folder. Existing files won’t be overwritten.", "Restore a copy")
        else { return }
        message = ""
        restored = ""
        n.working = true
        Task {
            defer { n.working = false }
            do {
                let copy: Restored = try await Bridge.request(["restore-copy", v.pair.id, v.file.id, folder])
                restored = copy.path
            } catch { message = error.localizedDescription }
        }
    }
}
