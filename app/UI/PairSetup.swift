import AppKit
import SwiftUI
import SystemConfiguration

struct PairSetup: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    @LocalState var local = ""
    @LocalState var account = ""
    @LocalState var existing = ""
    @LocalState var preview: PairPlan?
    @LocalState private var task: Task<Void, Never>?
    @LocalState private var reading = false
    @LocalState private var error = ""
    @LocalState private var atLogin = false
    @LocalState private var host = computerName()
    static func computerName() -> String {
        let computer = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "My Mac"
        let text = computer.components(separatedBy: CharacterSet(charactersIn: "/:\r\n")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text.hasPrefix(".") ? "My Mac" : String(text.prefix(80))
    }
    var destination: String {
        if !existing.isEmpty { return existing }
        if local.isEmpty || account.isEmpty { return "" }
        let old = c.pairs.map(\.right).first { path in
            path.hasPrefix(account + "/Relay/")
                && path.dropFirst(account.count + 1).split(separator: "/").count == 3
        }
        let parent = old.map { ($0 as NSString).deletingLastPathComponent } ?? account + "/Blood Drive/" + host
        return parent + "/" + name(local)
    }
    var body: some View {
        Page(
            preview == nil ? "Add folder" : "Review changes", back: goBack,
            actions: {
                if reading {
                    ProgressView().controlSize(.mini)
                    if !n.working { Button("Stop") { stop() } }
                } else if let plan = preview {
                    Button("Preview again") { start(false) }
                    if plan.ready {
                        Button("Start two-way sync") { start(true) }.buttonStyle(Press(.primary)).disabled(
                            !canActivate(plan))
                    }
                } else {
                    Button("Preview changes") { start(false) }.buttonStyle(Press(.primary)).disabled(
                        local.isEmpty || destination.isEmpty || !c.drives.contains(account))
                }
            }
        ) {
            Scroller {
                if reading {
                    Hint(
                        "clock", n.working ? "Rechecking your choices…" : "Comparing both folders…",
                        n.working
                            ? "Sync starts only if the plan and destination still match."
                            : "Reading available files. No changes will be applied.")
                }
                if !error.isEmpty { Hint("exclamationmark.circle", "Couldn’t finish setup", error, Ink.caution) }
                if let plan = preview {
                    PreviewDetails(plan: plan)
                    if !c.autostart && RelayPaths.installed {
                        Well {
                            Setting("power", "Start Blood Drive at login") {
                                Toggle("Start at login", isOn: $atLogin).labelsHidden()
                            }
                        }
                    }
                } else {
                    selection.disabled(reading)
                }
            }.disabled(n.working)
        }.onAppear {
            if local.isEmpty { local = n.newFolder }
            #if TESTING
                if let sample = n.samplePlan {
                    local = sample.left
                    existing = sample.right
                    account = c.drives.first ?? ""
                    preview = sample
                }
            #else
                c.findDrives()
            #endif
        }.onDisappear { if !n.working { stop() } }
    }
    @ViewBuilder var selection: some View {
        Block("This Mac") {
            Setting(
                "folder", local.isEmpty ? "Choose a working folder" : name(local),
                local.isEmpty ? "Pick a folder you use on this Mac." : shortPath(local)
            ) {
                Button(local.isEmpty ? "Choose folder…" : "Change…") {
                    if let folder = c.pickFolder("Choose a folder on this Mac to pair with Drive.", "Use folder") {
                        local = folder
                        existing = ""
                        error = ""
                    }
                }
            }
        }
        if c.drives.isEmpty {
            Block("Google Drive") {
                Setting(
                    "externaldrive", "Connect Google Drive for desktop",
                    "Sign in to Drive on this Mac, then check again. Files sync through My Drive."
                ) {
                    Button("Check again") { c.findDrives() }
                }
                Line(inset: 48)
                Setting("arrow.down.app", "Get Google Drive for desktop") {
                    Button("Open Google") {
                        NSWorkspace.shared.open(URL(string: "https://www.google.com/drive/download/")!)
                    }.buttonStyle(Press(.flat, small: true))
                }
            }
        } else {
            Block("Google Drive") {
                Setting(
                    "person.crop.circle", "Google account",
                    account.isEmpty ? "Choose a signed-in account." : driveAccount(account)
                ) {
                    Menu(account.isEmpty ? "Choose account" : "Change") {
                        ForEach(c.drives, id: \.self) { root in
                            Button(driveAccount(root)) {
                                account = root
                                existing = ""
                                error = ""
                            }
                        }
                    }.fixedSize().controlSize(.regular)
                }
                if !account.isEmpty {
                    Line(inset: 48)
                    Setting(
                        "folder", existing.isEmpty ? "Destination" : "Existing destination",
                        destination.isEmpty ? "Select a Mac folder first." : shortPath(destination)
                    ) {
                        if !existing.isEmpty {
                            Button("Use default") { existing = "" }.buttonStyle(Press(.flat, small: true))
                        }
                        Button("Choose…") {
                            guard
                                let folder = c.pickFolder(
                                    "Use a private folder inside this account’s My Drive.", "Use folder",
                                    URL(fileURLWithPath: account))
                            else { return }
                            guard folder.hasPrefix(account + "/") else {
                                error = "Choose a folder in the selected Google account."
                                return
                            }
                            existing = folder
                            error = ""
                        }
                    }
                }
            }
        }
        Block("How this pair works") {
            Setting(
                "arrow.left.arrow.right", "Two-way sync",
                "Eligible changes go in both directions. If both copies changed, both versions are kept.")
            Line(inset: 48)
            Setting(
                "hand.raised", "Review every removal",
                "When one copy goes missing, the other stays in place until you decide.")
            Line(inset: 48)
            Setting(
                "line.3.horizontal.decrease", "Personal rules",
                "Leaves out detected code projects, app libraries, hidden files, local ignore matches and common secrets."
            )
        }
        Text(
            "Preview reads available files without sending them. Avoid choosing a folder already backed up by Drive for desktop or another sync app."
        ).note().fixedSize(horizontal: false, vertical: true)
    }
    func goBack() {
        guard !n.working else { return }
        stop()
        if preview != nil {
            preview = nil
            error = ""
        } else {
            n.back()
        }
    }
    func stop() {
        task?.cancel()
        task = nil
        reading = false
    }
    func canActivate(_ plan: PairPlan) -> Bool {
        plan.ready && !reading && !c.loading && !c.busy && !n.working && !c.paused && !c.offline
            && c.drives.contains(account) && !plan.token.isEmpty && plan.left == local && plan.right == destination
    }
    func start(_ activate: Bool) {
        guard !reading else { return }
        let args: [String]
        if activate {
            guard let plan = preview, canActivate(plan) else { return }
            args = ["pair-activate", plan.left, plan.right, plan.token]
            n.working = true
        } else {
            args = ["pair-preview", local, destination]
        }
        error = ""
        reading = true
        task = Task {
            do {
                let value: PairPlan = try await Bridge.request(args)
                try Task.checkCancellation()
                guard value.activated && activate && !value.id.isEmpty else {
                    preview = value
                    reading = false
                    n.working = false
                    return
                }
                c.reload {
                    if atLogin && !c.autostart { c.setLogin(true) }
                    n.working = false
                    reading = false
                    c.selected = value.id
                    n.go(.detail(value.id))
                    c.schedule(id: value.id)
                }
            } catch {
                if Task.isCancelled { return }
                self.error = error.localizedDescription
                reading = false
                n.working = false
                preview = nil
            }
        }
    }
}
struct PreviewDetails: View {
    @EnvironmentObject var c: SyncCoordinator
    var plan: PairPlan
    @LocalState private var search = ""
    @LocalState private var kind = ""
    let descriptions = [
        "up": "To Drive", "down": "To Mac", "same": "Matched", "conflict": "Keep both", "download": "Online only",
        "skip": "Left out", "unknown": "Check first",
    ]
    var filtered: [[String]] {
        plan.rows.compactMap { row in
            guard row.count >= 3, kind.isEmpty || row[1] == kind,
                search.isEmpty || row.joined(separator: " ").localizedCaseInsensitiveContains(search)
            else { return nil }
            let detail = descriptions[row[1]] ?? row[1]
            return [row[0], detail + (row[2].isEmpty ? "" : "  ·  " + row[2])]
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 23) {
            if plan.changed {
                Hint(
                    "arrow.clockwise", "The plan changed",
                    "Nothing was paired. Review this updated preview before starting sync.", Ink.caution)
            }
            if plan.shared == true {
                Hint("person.2", "This folder will be shared too",
                    "You allowed “\(name((plan.right as NSString).deletingLastPathComponent))” to be shared with an agent. Everyone it’s shared with can read this folder.", Ink.caution)
            }
            if !plan.blocked.isEmpty {
                Hint("exclamationmark.circle", "Check before pairing", plan.blocked, Ink.caution)
            }
            if plan.driveMirror == true {
                Hint("square.on.square", "Google Drive already syncs here",
                    "This selection overlaps a folder in Google Drive’s computer settings. Pairing it adds another sync route. Blood Drive’s exclusions apply only to this pair.", Ink.caution)
            }
            if c.paused || c.offline {
                Hint(
                    "pause.circle", c.paused ? "Resume sync before starting" : "Reconnect before starting",
                    "You can still review the preview.")
            }
            Well {
                LocationRow(icon: "laptopcomputer", title: "This Mac", path: plan.left, folder: true)
                Line(inset: 48)
                LocationRow(
                    icon: "externaldrive",
                    title: plan.account + (plan.existing ? "  ·  Existing folder" : "  ·  New folder"),
                    path: plan.right, folder: true, enabled: plan.existing)
            }
            VStack(alignment: .leading, spacing: 10) {
                Heading("First sync") { Text("No files sent").note() }
                Well {
                    Setting("arrow.up.right", "Copy to Drive") {
                        Text("\(plural(plan.up,"file"))   ·   \(bytes(plan.upBytes))").note()
                    }
                    Line(inset: 48)
                    Setting("arrow.down.left", "Copy to this Mac") {
                        Text("\(plural(plan.down,"file"))   ·   \(bytes(plan.downBytes))").note()
                    }
                    Line(inset: 48)
                    Setting(
                        "doc.on.doc", "Keep both versions",
                        plan.conflicts > 0
                            ? "Drive’s copy receives a separate name. Its size is included in the estimates." : ""
                    ) { Text(plural(plan.conflicts, "conflict")).note() }
                    Line(inset: 48)
                    Setting(
                        "hand.raised", "Review every removal",
                        "If one copy disappears, the remaining copy waits for your decision."
                    ) { Text(plural(plan.removals, "removal")).note() }
                }
                Text(
                    "\(plan.same.formatted()) already matched   ·   \(plan.skipped.formatted()) left out   ·   \(plan.unknown.formatted()) unknown"
                ).note()
                if plan.downloads > 0 {
                    Text(
                        "\(plural(plan.downloads,"online-only item")) (\(bytes(plan.downloadBytes))). No downloads requested."
                    ).note()
                }
                if plan.ready && plan.up + plan.down + plan.conflicts + plan.same == 0 {
                    Hint(
                        "folder", "No eligible files yet",
                        "New files that pass the Personal rules will be included.")
                }
                if !plan.backups.isEmpty {
                    Hint(
                        "externaldrive", "Separate backup overlap",
                        "An automatic backup also covers part of this selection. Its own rules still apply.",
                        Ink.caution)
                }
            }
            if !plan.rows.isEmpty {
                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 8) {
                        Menu(kind.isEmpty ? "All paths" : descriptions[kind] ?? "Filter") {
                            Button("All paths") { kind = "" }
                            ForEach(["up", "down", "conflict", "skip", "download", "unknown", "same"], id: \.self) {
                                key in
                                Button(descriptions[key] ?? key) { kind = key }
                            }
                        }.fixedSize().controlSize(.regular)
                        Spacer()
                        SearchBar(title: "Filter preview", text: $search).frame(maxWidth: 275)
                    }
                    FileRows(rows: filtered, icon: "doc", empty: "No matching paths")
                }
            }
        }
    }
}
