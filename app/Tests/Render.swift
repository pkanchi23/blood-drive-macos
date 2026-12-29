import AppKit
import SwiftUI

// Render the production views in an offscreen window. Only invented data.
// No subscriptions, login item, connection, sync job or user files are used.
@main @MainActor enum Render {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let target = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let c = SyncCoordinator()
        let n = Navigation()
        let b = RelayModel()
        let w = WorkspaceModel()
        let exampleTime = Date().timeIntervalSince1970 - 600
        c.loading = false
        c.watcherHealthy = true
        let dirs = ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"]
        for (index, folder) in dirs.enumerated() {
            let p = FolderPair(
                id: "sample-\(index)", left: "/Users/sam/" + folder,
                right: RelayPaths.home.path
                    + "/Library/CloudStorage/GoogleDrive-sam@example.com/My Drive/Blood Drive/MacBook Air/"
                    + folder, paused: false, enabled: true, removalPolicy: "review", profile: "personal")
            c.pairs.append(p)
            let counts = [48, 240, 12, 0, 0, 0]
            let fixture: [String: Any] = [
                "id": p.id, "at": exampleTime, "count": counts[index], "waiting": 0, "review": false, "errors": 0,
                "up": 1, "down": 0, "conflicts": 0, "skipped": [4, 12, 3, 1, 1, 1][index], "batch": "",
                "recent": [
                    ["Travel/Itinerary.pdf", "Copied to Drive"], ["Ideas.txt", "Copied to Mac"],
                    ["Trip/Checklist.pages", "Copied to Drive"],
                ],
                "skips": [
                    ["Projects/Hearth", "Development project"], ["Projects/Tide", "Development project"],
                    ["Drafts/.DS_Store", "System file"],
                ], "missing": [], "issues": [], "recovery": "", "providerWarning": false, "provider": true,
                "pendingCloud": index == 1 ? 1 : 0, "lastChange": exampleTime - 3600,
                "cloudConfirmed": counts[index], "cloudPending": 0, "cloudErrors": 0, "elapsedMS": 190,
                "completedAt": exampleTime - Double(index * 5),
                "receiptAt": counts[index] > 0 ? exampleTime - 7600 : 0, "oldestReceiptAt": exampleTime - 180000,
            ]
            c.reports[p.id] = try JSONDecoder().decode(
                PairReport.self, from: JSONSerialization.data(withJSONObject: fixture))
        }
        c.drives = [RelayPaths.home.path + "/Library/CloudStorage/GoogleDrive-sam@example.com/My Drive"]
        c.drive = c.drives[0]
        c.selected = c.pairs.first?.id
        c.autostart = true
        let args = Set(CommandLine.arguments.dropFirst(2))
        func render<V: View>(
            _ view: V, _ label: String, _ width: CGFloat = 990, _ height: CGFloat = 750, _ dark: Bool = true
        ) throws {
            if !args.isEmpty && !args.contains(label) { return }
            app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let appearance = app.effectiveAppearance
            w.refreshProblem = ""
            let screen = view.environmentObject(c).environmentObject(n).environmentObject(b).environmentObject(w).environment(
                \.colorScheme, dark ? ColorScheme.dark : .light)
            let host = NSHostingView(rootView: screen)
            let size = height > 0 ? NSSize(width: width, height: height) : host.fittingSize
            let bounds = NSRect(origin: .zero, size: size)
            let win = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.appearance = appearance
            win.contentView = host
            win.setContentSize(size)
            host.frame = bounds
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            host.layoutSubtreeIfNeeded()
            win.displayIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                fatalError("Bitmap unavailable")
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            let image = rep.representation(using: .png, properties: [:])!
            try image.write(to: target.appendingPathComponent(label + ".png"))
            print(label, rep.pixelsWide, rep.pixelsHigh)
            win.close()
        }
        try render(DriveWindow(), "folders")
        try render(DriveWindow(), "light", 990, 750, false)
        try render(DriveWindow(), "small", 790, 555)
        try render(StatusMenu(), "menu", 320, 0)
        try render(StatusMenu(), "menu-light", 320, 0, false)
        n.sampleMirrors = Array(c.pairs.prefix(3)).map { DriveMirror(path: $0.left) }
        try render(DriveWindow(), "mirror")
        n.sampleMirrors = [
            DriveMirror(path: "/Users/sam/Documents", count: 1200, bytes: 512_000_000, excluded: "Projects", excludedCount: 1180),
            DriveMirror(path: "/Users/sam/Desktop", count: 1, bytes: 128_000),
            DriveMirror(path: "/Users/sam/Downloads", count: 0, bytes: 0)
        ]
        try render(DriveWindow(), "queue")
        try render(DriveWindow(), "queue-small", 790, 555, false)
        n.sampleMirrors = nil

        n.go(.inspect)
        let root = c.pairs[0]
        let sample = "Projects/Storybook/Proposal.pdf"
        n.lastPath = root.left + "/" + sample
        n.checked = FileCheck(
            state: "excluded", title: "Left out of this pair",
            detail:
                "Storybook contains package.json. Personal skips this project. An older copy may remain in Drive.",
            path: n.lastPath, left: n.lastPath, right: root.right + "/" + sample, account: "sam@example.com",
            id: root.id, relative: sample, profile: "personal", rule: "package.json",
            excludedBy: "Projects/Storybook", paused: false, matched: false, confirmed: false,
            checkedAt: exampleTime, uploadedAt: 0, previousAt: 0, bytes: 1_250_000, backups: [])
        n.checked?.projectExclusion = true
        try render(DriveWindow(), "excluded")
        try render(DriveWindow(), "excluded-light", 790, 640, false)
        let uploaded = "Travel/Itinerary.pdf"
        n.lastPath = root.left + "/" + uploaded
        n.checked?.path = n.lastPath
        n.checked?.left = n.lastPath
        n.checked?.right = root.right + "/" + uploaded
        n.checked?.relative = uploaded
        n.checked?.excludedBy = ""
        n.checked?.projectExclusion = false
        n.checked?.state = "uploaded"
        n.checked?.title = "Drive reported this upload"
        n.checked?.detail = "Both copies still match the version Google Drive reported uploaded."
        n.checked?.confirmed = true
        n.checked?.matched = true
        n.checked?.uploadedAt = exampleTime - 180000
        n.checked?.rule = ""
        try render(DriveWindow(), "uploaded")
        n.clearCheck()
        try render(DriveWindow(), "lookup")
        n.find = "itinerary"
        n.sampleSearch = Hits(
            rows: [
                FileHit(
                    path: root.left + "/Travel/Itinerary.pdf", relative: "Travel/Itinerary.pdf",
                    account: "sam@example.com", id: root.id, source: "index"),
                FileHit(
                    path: root.left + "/Trips/Itinerary.pages", relative: "Trips/Itinerary.pages",
                    account: "sam@example.com", id: root.id, source: "review"),
                FileHit(
                    path: root.left + "/Archive/Last year/Itinerary.pdf",
                    relative: "Archive/Last year/Itinerary.pdf",
                    account: "sam@example.com", id: root.id, source: "recovery"),
                FileHit(
                    path: root.left + "/Drafts/Itinerary", relative: "Drafts/Itinerary",
                    account: "sam@example.com", id: root.id, source: "excluded"),
            ], more: false)
        try render(DriveWindow(), "search")
        try render(DriveWindow(), "search-small", 790, 555, false)
        n.sampleSearch = nil
        n.find = ""
        n.go(.settings)
        try render(DriveWindow(), "settings")
        try render(DriveWindow(), "settings-light", 990, 750, false)
        n.go(.workspace)
        // No worker here, so the page must not ask for one.
        w.stop()
        w.loaded = true
        try render(DriveWindow(), "workspace-empty")
        w.info = WorkspaceInfo(lost: "/Users/sam/Agent Workspace")
        try render(DriveWindow(), "workspace-lost", 990, 750, false)
        c.pairs.append(FolderPair(id: "sample-ws", left: "/Users/sam/Agent Workspace",
            right: c.drives[0] + "/Blood Drive/MacBook Air/Agent Workspace", paused: false, enabled: true,
            removalPolicy: "review", profile: "personal", allowShared: true))
        w.info = WorkspaceInfo(path: "/Users/sam/Agent Workspace", files: 128, photos: 96, videos: 14, deferred: 0,
            bytes: 2_480_000_000, today: 640_000_000, limit: 5_000_000_000, issues: [],
            results: [["Results/Lake weekend.mp4", "video", "48200000", "", "a"], ["Results/Lake film/Handoff 2026-05-14 1830 UTC Claude.md", "document", "2100", "", "h"], ["Results/Shot list.pdf", "document", "91000", "", "b"],
                ["Results/Garden cut.mp4", "video", "31200000", "sent", "c"]], session: "", client: true, connected: true, canSend: true)
        w.info.handoffs = [
            ["Results/Lake film/Handoff 2026-05-14 1830 UTC Claude.md", "2026-05-14T18:30:00Z", "h"],
            ["Results/Weekend itinerary/Handoff 2026-05-13 1455 UTC Codex.md", "2026-05-13T14:55:00Z", "older"],
        ]
        w.info.requests = [["Two or three wide shots of the lake at sunset, for the opening", "r"]]
        prefs.set(false, forKey: "agentAlerts")
        w.library.sample(LibraryInfo(on: true, count: 6240, leftOut: 3, undescribed: 6240, pages: 2, bytes: 1_010_000_000), total: 12000, left: 5760)
        w.notice = "42 new items added  ·  3 already here"
        w.fresh = ["a", "h"]
        try render(DriveWindow(), "workspace", 990, 1080)
        try render(DriveWindow(), "projects-small", 790, 555, false)
        try render(HandoffSheet(project: w.info.projects.first!, note: "## Goal\nFinish the film.\n\n## Next step\nChoose the opening shot from the three lake scenes. Export the cut for review and check the captions on a small screen.", error: ""), "handoff", 520, 408, false)
        let normalProjects = w.info.handoffs
        w.info.handoffs?.insert(["Results/Very long name for a video about climbing in the Dolomites this winter/Handoff 2026-05-14 1930 UTC Codex.md", "2026-05-14T19:30:00Z", "h2"], at: 0)
        w.info.handoffs?.append(["Results/Archive/Handoff.md", "2026-01-01T00:00:00Z", "h3"])
        try render(DriveWindow(), "projects-many", 790, 720)
        w.info.handoffs = normalProjects
        try render(StatusMenu(), "menu-news", 320, 0)
        w.library.sample(LibraryInfo(on: true, count: 11997, leftOut: 3, undescribed: 9120, pages: 0, bytes: 2_980_000_000), total: 12000, left: 0)
        try render(DriveWindow(), "workspace-light", 990, 1080, false)
        w.info.requests = []
        w.fresh = []
        let workspacePair = c.pairs.firstIndex { $0.left == w.info.path }!
        let sharedBefore = c.pairs[workspacePair].allowShared
        c.pairs[workspacePair].allowShared = nil
        w.notice = ""
        try render(DriveWindow(), "projects", 990, 750, false)
        n.go(.settings)
        try render(DriveWindow(), "settings-full", 990, 970)
        try render(DriveWindow(), "settings-small", 790, 555, false)
        n.go(.connect, sub: true)
        try render(DriveWindow(), "connect", 990, 790)
        c.pairs[workspacePair].allowShared = sharedBefore
        UserDefaults.standard.set(1, forKey: "agentAccount")
        let check = AgentTrial(agent: "Claude", root: w.info.path)
        w.beginTrial(check)
        w.beginTrial(AgentTrial(agent: "Codex", root: w.info.path))
        w.info.results?.insert([check.path, "document", "120", "", "new"], at: 0)
        try render(DriveWindow(), "connect-other", 990, 1080, false)
        w.everything = false
        try render(DriveWindow(), "connect-one", 990, 1040)
        w.everything = true
        UserDefaults.standard.removeObject(forKey: "agentAccount")
        w.trials = []
        w.info.results?.removeFirst()
        n.go(.workspace)
        var stuck = c.reports["Desktop"] ?? c.reports.values.first!
        stuck.skips = [["Results", "Development project"]]
        c.reports["sample-ws"] = stuck
        w.info.issues = [["Media/2026-08/Router.jpg", "This picture may show a password. Agents that open it can read it. Remove it if you don’t want that."]]
        try render(DriveWindow(), "project-issues", 990, 1250)
        c.reports["sample-ws"] = nil
        w.info.issues = []
        w.info.results = []
        w.info.handoffs = []
        w.info.photos = 0
        w.info.videos = 0
        w.notice = ""
        w.info.session = "s"
        w.info.connected = false
        w.info.client = false
        w.library.sample(LibraryInfo(), total: 0, left: 0, on: false)
        w.info.session = ""
        try render(DriveWindow(), "workspace-new", 990, 750)
        n.go(.settings)
        try render(DriveWindow(), "settings-new", 790, 920, false)
        n.go(.workspace)
        w.library.sample(LibraryInfo(on: true, count: 11959, leftOut: 3, undescribed: 0, pages: 0, bytes: 2_980_000_000), total: 12000, left: 0, missed: 38)
        try render(DriveWindow(), "library-missed", 990, 750)
        w.library.sample(LibraryInfo(on: true, count: 11959, leftOut: 3, undescribed: 0, pages: 0, bytes: 2_980_000_000), total: 12000, left: 0, on: false, removal: "off")
        w.library.problem = "Google Drive isn’t available right now."
        try render(DriveWindow(), "library-removing", 990, 750)
        w.info.session = "s"
        c.pairs.removeLast()
        try render(DriveWindow(), "workspace-small", 790, 555, false)
        n.go(.backups)
        try render(DriveWindow(), "backups")
        n.go(.activity)
        try render(DriveWindow(), "activity")
        n.activityTab = 1
        try render(DriveWindow(), "receipts")
        try render(DriveWindow(), "receipts-small", 790, 555, false)
        n.activityTab = 0
        n.go(.detail(root.id))
        try render(DriveWindow(), "detail")
        try render(DriveWindow(), "detail-light", 790, 600, false)
        n.add()
        try render(DriveWindow(), "pair")
        let plan = PairPlan(
            left: "/Users/sam/Travel", right: c.drives[0] + "/Blood Drive/MacBook Air/Travel",
            account: "sam@example.com", token: "preview", id: "", blocked: "", ready: true, activated: false,
            changed: false, existing: false, up: 12, down: 0, same: 0, conflicts: 0, removals: 0, skipped: 1,
            unknown: 0, downloads: 0, upBytes: 12_002_109, downBytes: 0, downloadBytes: 0,
            rows: [
                ["Tickets.pdf", "up", "120 KB"], ["Airport map.pdf", "up", "450 KB"],
                [".DS_Store", "skip", "Hidden item"],
            ], backups: [])
        n.samplePlan = plan
        try render(DriveWindow(), "preview")
        n.go(.help)
        try render(DriveWindow(), "help")
        n.review()
        try render(DriveWindow(), "review-empty")
        let d1 = Removal(
            id: "d1", name: "Travel/Itinerary.pdf", action: "lostLeft", missing: "mac", survivor: "drive",
            held: false, since: exampleTime + 500, deadline: exampleTime + 800, batch: "folder1", bytes: 854922)
        let d2 = Removal(
            id: "d2", name: "Travel/Boarding pass.pdf", action: "lostRight", missing: "drive", survivor: "mac",
            held: true, since: exampleTime - 86400, deadline: 0, batch: "folder2", bytes: 75333)
        c.reports[root.id]?.removals = [d1, d2]
        c.reports[root.id]?.waiting = 2
        c.reports[root.id]?.review = true
        c.reports[root.id]?.timed = 1
        c.reports[root.id]?.held = 1
        n.reviewID = "d1"
        try render(DriveWindow(), "review")
        try render(StatusMenu(), "menu-review", 320, 0)
        n.reviewID = "d2"
        try render(DriveWindow(), "review-small", 790, 555, false)
        n.go(.folders)
        try render(DriveWindow(), "attention")
        n.sampleArchive = (0..<5).map { i in
            let names = [
                "Travel/Itinerary.pdf", "Inbox/Quarterly statement.pdf", "Travel/Itinerary.pdf",
                "Notes/Reading list.txt", "Photos/Forest.jpg",
            ]
            let item = SavedFile(
                id: "version" + String(i), name: names[i], side: i % 2 == 0 ? "drive" : "mac",
                path: "/example/Archive/" + String(i), at: exampleTime - Double(i * 16550), bytes: 854922)
            return Version(pair: root, file: item)
        }
        n.archive(file: "/example/Archive/0")
        try render(DriveWindow(), "recovery")
        try render(DriveWindow(), "recovery-small", 790, 555, false)
        n.go(.folders)
        c.pairs = []
        c.reports = [:]
        try render(DriveWindow(), "welcome")
        try render(StatusMenu(), "menu-empty", 320, 0)
    }
}
