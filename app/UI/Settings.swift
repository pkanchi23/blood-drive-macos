import AppKit
import SwiftUI
import UserNotifications

extension Navigation {
    func setupPause(_ c: SyncCoordinator) {
        let until = prefs.double(forKey: "resumeSyncAt")
        guard c.paused && until > 0 else {
            if until > 0 { prefs.removeObject(forKey: "resumeSyncAt") }
            return
        }
        if until <= Date().timeIntervalSince1970 { togglePause(c) } else { armPause(c, until) }
    }
    func togglePause(_ c: SyncCoordinator) {
        pauseTimer?.invalidate()
        pauseTimer = nil
        resumeTime = nil
        prefs.removeObject(forKey: "resumeSyncAt")
        c.togglePause()
    }
    func snooze(_ c: SyncCoordinator, _ minutes: Int) {
        let until = Date().addingTimeInterval(TimeInterval(minutes * 60)).timeIntervalSince1970
        if !c.paused { c.togglePause() }
        prefs.set(until, forKey: "resumeSyncAt")
        armPause(c, until)
    }
    private func armPause(_ c: SyncCoordinator, _ until: Double) {
        pauseTimer?.invalidate()
        resumeTime = until
        pauseCoordinator = c
        pauseTimer = Timer.scheduledTimer(
            withTimeInterval: max(0.1, until - Date().timeIntervalSince1970), repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let c = self.pauseCoordinator, c.paused, self.resumeTime == until else { return }
                self.togglePause(c)
            }
        }
    }
    func setNotifications(_ enabled: Bool, coordinator c: SyncCoordinator) {
        let center = UNUserNotificationCenter.current()
        if !enabled {
            notifications = false
            center.removeDeliveredNotifications(withIdentifiers: prefs.stringArray(forKey: "notifiedIncidents") ?? [])
            prefs.removeObject(forKey: "notifiedIncidents")
            return
        }
        noticeCoordinator = c
        center.requestAuthorization(options: [.alert]) { granted, _ in
            DispatchQueue.main.async {
                guard let c = self.noticeCoordinator else { return }
                self.notifications = granted
                if !granted {
                    c.message = "To receive review alerts, allow notifications for Blood Drive in System Settings."
                } else {
                    self.reportIncidents(c)
                }
            }
        }
    }
    func reportIncidents(_ c: SyncCoordinator) {
        guard notifications, !c.loading else { return }
        let center = UNUserNotificationCenter.current()
        noticeCoordinator = c
        let old = Set(prefs.stringArray(forKey: "notifiedIncidents") ?? [])
        var current = Set<String>()
        for pair in c.pairs {
            let id = pair.id
            let items = c.reports[id]?.removals ?? []
            let timed = items.filter { !$0.held && $0.deadline > 0 }.min { $0.deadline < $1.deadline }
            let problem = c.problem(pair) != nil
            guard !items.isEmpty || problem else { continue }
            let key = id + "-" + (timed != nil ? "timed" : !items.isEmpty ? "held" : "issue")
            current.insert(key)
            if old.contains(key) { continue }
            let content = UNMutableNotificationContent()
            content.title = timed != nil ? "Removal pending" : "Blood Drive needs review"
            if let timed {
                content.body =
                    "A \(sideName(timed.survivor)) copy may be removed after \(stamp(timed.deadline)). Open Review to hold it."
            } else {
                content.body =
                    items.isEmpty
                    ? "Check a folder before sync continues." : "A remaining copy is on hold. Review your choices."
            }
            content.userInfo = ["pair": id, "item": timed?.id ?? items.first?.id ?? ""]
            center.add(UNNotificationRequest(identifier: key, content: content, trigger: nil)) { error in
                if error != nil {
                    DispatchQueue.main.async {
                        self.noticeCoordinator?.message =
                            "A review notification couldn’t be delivered. Check Review for pending items."
                    }
                }
            }
        }
        if old != current {
            center.removeDeliveredNotifications(withIdentifiers: Array(old.subtracting(current)))
            prefs.set(current.sorted(), forKey: "notifiedIncidents")
        }
    }
}
struct WorkspaceSettings: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var w: WorkspaceModel
    @EnvironmentObject var n: Navigation
    @ObservedObject var library: PhotoLibrary

    var body: some View {
        let pair = c.pairs.first { $0.left == w.info.path }
        let shared = c.pairs.contains { $0.sharedParent == true }
        WorkspaceActivity()
        if let pair {
            Block("Agents") {
                Setting("folder", "Agent instructions", "Google Drive controls actual access.") {
                    SelectionStrip(choices: ["Synced folders", "Workspace only"], selected: Binding(
                        get: { w.everything ? 0 : 1 },
                        set: { narrow in
                            w.read(everything: narrow == 0, shared: shared) { c.limitSharing(to: pair.id) }
                        }))
                        .disabled(library.turning || library.removing || c.loading || c.sharingBusy)
                }
                Line(inset: 48)
                NavigationRow("person.badge.key", "Agent connection",
                    c.pairs.contains { $0.allowShared == true } ? "Sharing allowed. Review access in Google Drive." : "Test Google Drive access or manage sharing.") {
                    n.go(.connect, sub: true)
                }
            }
        }
        Block("Photos") {
            // An unpaired workspace still needs a way to remove existing previews.
            if (pair != nil && w.everything) || library.removing || library.info.on || library.on {
                let folder = shared ? pair.map { name(($0.right as NSString).deletingLastPathComponent) } : nil
                LibraryRow(library: library, shared: folder, inSettings: true)
                Line(inset: 48)
            }
            album
            Line(inset: 48)
            Setting("photo.on.rectangle", "Google Photos",
                w.info.client == true ? "Import photos you select." : "Requires your Google Cloud sign-in file.") {
                if w.info.connected == true { Button("Sign out") { w.disconnect() }.buttonStyle(Press(.flat, small: true)).disabled(w.busy) }
                else if w.info.client == true { Button("Change file…") { w.chooseClient() }.buttonStyle(Press(.flat, small: true)).disabled(w.busy || w.info.unfinishedImport) }
                if w.info.client == true { Button("Add…") { w.addFromGoogle() }.buttonStyle(Press(small: true)).disabled(w.busy || w.info.unfinishedImport) }
                else { Button("Choose file…") { w.chooseClient() }.buttonStyle(Press(small: true)).disabled(w.busy) }
            }
            Line(inset: 48)
            Setting("speedometer", "Daily import limit", bytes(w.info.today ?? 0) + " used today") {
                Menu(bytes(w.info.limit ?? 5_000_000_000)) {
                    ForEach([1, 5, 20, 50], id: \.self) { gb in
                        Button("\(gb) GB") { w.setLimit(Int64(gb) * 1_000_000_000) }
                    }
                }.fixedSize().disabled(w.busy)
            }
        }
    }
    var album: some View {
        Setting("rectangle.stack", w.albumID.isEmpty ? "Sync an album" : w.albumTitle,
            w.albumID.isEmpty ? "Copy full-size originals without location data." : "Copies already here stay if you stop or switch.") {
            if !w.albumID.isEmpty { Button("Stop") { w.forgetAlbum() }.buttonStyle(Press(.flat, small: true)) }
            if w.albums.isEmpty {
                Button(w.albumID.isEmpty ? "Choose album…" : "Switch…") { w.loadAlbums() }.buttonStyle(Press(small: true))
            } else {
                Menu(w.albumID.isEmpty ? "Choose album" : "Switch to") {
                    ForEach(w.albums, id: \.id) { album in Button(album.title) { w.useAlbum(album.id, album.title) } }
                    Divider()
                    Button("Refresh albums") { w.loadAlbums() }
                }.fixedSize()
            }
        }
    }
}

struct Preferences: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var w: WorkspaceModel
    @EnvironmentObject var n: Navigation
    var body: some View {
        Page("Settings", back: n.backAction) {
            Scroller {
                if w.loaded && w.info.hasWorkspace { WorkspaceSettings(library: w.library) }
                Block("General") {
                    Setting(
                        "power", "Start at login",
                        RelayPaths.installed
                            ? ""
                            : "Move Blood Drive to Applications to enable this."
                    ) {
                        Toggle("Start at login", isOn: Binding(get: { c.autostart }, set: { c.setLogin($0) }))
                            .labelsHidden().disabled(!RelayPaths.installed)
                    }
                    Line(inset: 48)
                    Setting("menubar.rectangle", "Show in menu bar") {
                        Toggle("Show in menu bar", isOn: $n.showStatusItem).labelsHidden()
                    }
                    Line(inset: 48)
                    Setting("square.stack", "Project alerts", "New results and photo requests.") {
                        Toggle("Project alerts", isOn: Binding(get: { w.alerts }, set: { w.setAlerts($0) })).labelsHidden()
                    }
                    Line(inset: 48)
                    Setting("bell", "Review alerts", "Pending removals and folder issues.") {
                        Toggle(
                            "Review alerts",
                            isOn: Binding(get: { n.notifications }, set: { n.setNotifications($0, coordinator: c) })
                        ).labelsHidden()
                    }
                    Line(inset: 48)
                    Setting("circle.lefthalf.filled", "Appearance") {
                        SelectionStrip(
                            choices: ["System", "Light", "Dark"],
                            selected: Binding(
                                get: { ["System", "Light", "Dark"].firstIndex(of: n.appearance) ?? 0 },
                                set: { n.appearance = ["System", "Light", "Dark"][$0] }))
                    }
                }
                Well {
                    NavigationRow("questionmark.circle", "Help", "") { n.go(.help, sub: true) }
                    Line(inset: 48)
                    Setting("info.circle", "Blood Drive " + releaseVersion) {
                        Button("Licenses") {
                            reveal(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Licenses").path, folder: true)
                        }.buttonStyle(Press(.flat, small: true))
                    }
                }
            }
        }
    }
}

struct HelpPage: View {
    @EnvironmentObject var n: Navigation
    var body: some View {
        Page("Help", back: n.backAction) {
            Scroller {
                Block("Blood Drive and Google Drive") {
                    Setting(
                        "arrow.left.arrow.right", "Where files go",
                        "Blood Drive compares your chosen Mac folder with a folder in My Drive on this Mac. Google Drive for desktop handles uploads and changes from other devices."
                    )
                    Line(inset: 48)
                    Setting(
                        "cloud", "Check the latest version",
                        "A local match means the two folders agreed. An upload report is Google Drive’s last confirmation for that version. Check Drive activity if another device looks different."
                    ) {
                        Button("Check a file") { n.search() }.buttonStyle(Press(.secondary, small: true))
                    }
                    Line(inset: 48)
                    Setting(
                        "externaldrive", "Keep Drive running",
                        "Use the same account and avoid syncing the Mac folder twice. A second sync app can send files that Blood Drive leaves out."
                    )
                }
                Block("What stays out") {
                    Setting(
                        "folder", "Personal rules",
                        "Detected development projects are skipped as a whole, including documents inside them. Hidden files, links, common secrets, app libraries and build output are left out too."
                    )
                    Line(inset: 48)
                    Setting(
                        "doc.text", "Ignore rules",
                        "Local .gitignore and .relayignore patterns can leave out additional paths. A skipped folder counts once. Check a file to see the rule that applied."
                    )
                    Line(inset: 48)
                    Setting(
                        "lock", "Review private files",
                        "Filters can miss sensitive files. Skipping a path won’t erase an older Drive copy. Files in separate backups follow their own selection."
                    )
                }
                Block("If a copy goes missing") {
                    Setting(
                        "hand.raised", "Hold or restore",
                        "New pairs wait for review. Existing timed pairs can remove a surviving copy after five minutes. Choose Hold removal to keep it or put it back on the missing side."
                    ) {
                        Button("Review") { n.review(sub: true) }.buttonStyle(Press(.flat, small: true))
                    }
                    Line(inset: 48)
                    Setting(
                        "arrow.uturn.backward.circle", "Recovery",
                        "Local versions are on this disk. Restore to a separate folder and check Drive’s Trash or version history for cloud changes."
                    ) {
                        Button("View copies") { n.archive(sub: true) }.buttonStyle(Press(.flat, small: true))
                    }
                    Line(inset: 48)
                    Setting(
                        "externaldrive", "Optional one-way backups",
                        "Backups use a separate Google sign-in. Look under My Drive / Relay Backups for Current and Versions. Local deletion leaves those copies in Drive."
                    )
                }
            }
        }
    }
}
