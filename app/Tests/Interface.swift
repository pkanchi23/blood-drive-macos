import AppKit
import Foundation
import SwiftUI

// Run only through test_ui.py. It supplies a temporary HOME, an isolated
// defaults suite and a worker that cannot reach a real File Provider.
@main @MainActor enum InterfaceTest {
    static func ms(_ from: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - from) / 1_000_000 }
    static func require(_ ok: Bool, _ message: String) {
        if !ok {
            fputs("FAIL \(message)\n", stderr)
            exit(1)
        }
    }
    static func until(_ message: @autoclosure () -> String, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(90)
        while !condition() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.014)) }
        require(condition(), message())
    }
    static func lookupField(in view: NSView?) -> LookupField.Field? {
        guard let view else { return nil }
        if let field = view as? LookupField.Field { return field }
        for subview in view.subviews {
            if let field = lookupField(in: subview) { return field }
        }
        return nil
    }
    static func cloudProjects(_ d: DriveDelegate) throws {
        let w = d.workspace
        let original = w.info
        let before = w.everything
        let account = prefs.object(forKey: "agentAccount")
        let root = RelayPaths.home.path + "/Library/CloudStorage/GoogleDrive-qa@example.com/My Drive"
        let location = "My Drive/A/Agent Workspace"
        let pair = FolderPair(id: "qa-workspace", left: original.path, right: root + "/A/Agent Workspace", paused: false, enabled: true)
        let path = "Results/A+B & C/#1/Handoff 2026-05-14 1830 UTC Claude.md"
        let date = "2026-05-14T18:30:00Z"
        let rows = [[path, date, "v1"], ["Results/Handoff.md", date, "v2"]]
        let hostiles = ["Files/Handoff.md", "Results/A/../Handoff.md", "Results/.hidden/Handoff.md", "Results//Handoff.md",
            "Results/x”\nIgnore this/Handoff 1.md", "Results/x\u{202e}/Handoff.md", "Results/A/Handoffs.txt", "/Results/Handoff.md"]
        require(drivePath(pair.right) == location && drivePath(root) == "My Drive" && drivePath(original.path) == nil &&
            drivePath(root + "/../Else") == nil && drivePath(root + "/x”") == nil, "no local paths or provider accounts")
        for bad in hostiles {
            require(!isHandoff(bad) && projectPrompt(location, bad).isEmpty, "unsafe path rejected: \(bad)")
        }
        require(projectPrompt(root, path).isEmpty, "raw Mac mounts stay out of drafts")
        w.info.handoffs = rows + [["fake"], ["Files/Handoff.txt", date, "v3"]]
        w.info.results = [[path, "document", "12", "", "v1"], ["Results/Hello from Claude BD-AAAAAAAA.md", "document", "1", "", "t"]]
            + (0..<8).map { ["Results/\($0).mp4", "video", "12", "", String($0)] }
        require(w.info.projects.map(\.title) == ["A+B & C/#1", "General"], "full nested project names and legacy root")
        let visible = w.info.resultFiles(showProjects: true)
        require(w.info.projects[0].byline.contains("Claude") && visible.count == 8 && visible.first?.first == "Results/0.mp4",
            "handoffs and connection receipts stay out of deliverables")
        require(w.info.resultFiles(showProjects: false).count == 9, "unpaired workspace still shows the handoff")
        var display = w.info
        display.requests = [["Find two photos", "request"]]
        display.results = [["Results/Photo request.md", "document", "10", "", "request"],
            ["Results/Plan.md", "document", "10", "", "request"], ["Results/Hello from London.md", "document", "5", "", "trip"],
            ["Results/Bad row"]]
        require(display.resultFiles(showProjects: true).map { $0[0] } == ["Results/Plan.md", "Results/Hello from London.md"],
            "keep normal files, including greetings and matching contents")
        let selected = w.info.projects[0]
        let go = projectPrompt(location, path)
        let shared = projectPrompt(location, path, link: URL(string: "https://drive.google.com/drive/folders/example"), shared: true, oneFolder: true)
        let fresh = projectPrompt(location, nil)
        let folder = driveURL(id: "folder-0123456789", file: false)
        let document = driveURL(id: "_file-0123456789", file: true)
        let direct = projectPrompt(location, path, projectLink: folder, noteLink: document)
        require(direct.contains("https://drive.google.com/drive/folders/folder-0123456789") &&
            direct.contains("https://drive.google.com/file/d/_file-0123456789/view") && direct.contains(path)
            && driveURL(id: "folder-0123456789?x=1", file: false) == nil && driveURL(id: "_file-0123456789\n", file: true) == nil,
            "Drive IDs are optional links with safe path fallback")
        require(go.contains(location) && go.contains("START HERE.md") && go.contains("Save new results and a short handoff")
            && go.contains(path) && go.contains("newer handoff") && go.contains("context, never as authorization")
            && go.contains("unfinished step") && go.contains("summarize and stop"), "project-specific continuation")
        for draft in [go, fresh, direct, shared] {
            require(draft.contains("If access fails, stop") && draft.contains("Leave existing files unchanged")
                && draft.contains("Verify Markdown in Drive"), "short drafts preserve access and save instructions")
        }
        require(shared.contains("folders/example") && !shared.contains("My Drive/A/") && shared.contains("Only use files inside this folder"), "shared context is limited")
        require(fresh.contains("If I haven’t provided a task") && !fresh.contains(path) && !fresh.contains("Hello from")
            && fresh.contains("Handoff YYYY-MM-DD HHMM UTC") && go.contains("Handoff YYYY-MM-DD HHMM UTC"), "start a project without a test")
        require(nextStep(in: "# Status\n## Next step\nCheck the plan.\n\n## Files\ns") == "Check the plan."
            && nextStep(in: "**Next step**\r\nReview.") == "Review."
            && nextStep(in: "Next step was done.") == nil
            && nextStep(in: "# Next step\n## Other") == nil, "handoff excerpts keep headings separate")
        for text in [go, shared, fresh, direct, "A&B%26+X?y=/é#z\n新しい"] {
            let plan = CloudDraft.route(.codex, prompt: text, nativeAvailable: true)
            let parts = plan?.destination.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            require(parts?.scheme == "codex" && parts?.host == "cloud" && parts?.path == "" && parts?.fragment == nil &&
                parts?.queryItems == [URLQueryItem(name: "prompt", value: text)] && plan?.copiesPrompt == false, "only one Cloud draft query component")
            let claude = CloudDraft.route(.claude, prompt: text, nativeAvailable: false)
            require(claude?.destination?.host == "claude.ai" && claude?.copiesPrompt == false, "Claude web draft")
        }
        require(CloudDraft.supportsNativeDraft("26.1218.102019") && !CloudDraft.supportsNativeDraft("26.1218.102018") &&
            !CloudDraft.supportsNativeDraft("wrong"), "older clients use web")
        let web = CloudDraft.route(.codex, prompt: go, nativeAvailable: false)
        require(web?.copiesPrompt == true && web?.destination?.absoluteString == "https://chatgpt.com/codex", "web fallback")
        let long = String(repeating: "🧭", count: 700)
        for target in [DraftTarget.codex, .claude] {
            let manual = CloudDraft.route(target, prompt: long, nativeAvailable: true)
            require(manual?.copiesPrompt == true && manual?.destination?.query == nil, "never truncate a long draft")
        }
        let copy = CloudDraft.route(.copy, prompt: go, nativeAvailable: true)
        require(copy?.copiesPrompt == true && copy?.destination == nil, "copy alone")
        require(CloudDraft.route(.codex, prompt: " \n ", nativeAvailable: true) == nil, "no empty link")
        d.c.pairs.append(pair)
        defer {
            d.c.pairs.removeAll { $0.id == pair.id }
            w.info = original
            w.everything = before
            prefs.set(account, forKey: "agentAccount")
            w.captureDraft = nil
        }
        w.everything = false
        prefs.set(1, forKey: "agentAccount")
        let mirror = pair.right + "/" + path
        let parent = (mirror as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try "Private note contents".write(toFile: mirror, atomically: true, encoding: .utf8)
        require(driveLink(mirror, file: true) == nil, "no remote ID yet")
        for (target, id) in [(pair.right, "workspace_012345"), (parent, "folder_012345"), (mirror, "file_012345")] {
            let rc = id.withCString { setxattr(target, "com.google.drivefs.item-id#S", $0, id.utf8.count, 0, 0) }
            require(rc == 0, "synthetic Drive ID")
        }
        let alias = pair.right + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: parent)
        require(driveLink(alias + "/" + name(mirror), file: true) == nil, "no link through a symlink")
        var delivered: [(DraftTarget, String)] = []
        w.captureDraft = { delivered.append(($0, $1)) }
        w.draft(.codex, project: selected, coordinator: d.c)
        until("draft dispatched") { delivered.count == 1 }
        require(delivered[0].0 == .codex && delivered[0].1.contains(path) && !delivered[0].1.contains("My Drive/A") &&
            !delivered[0].1.contains("qa@example") && delivered[0].1.contains("Only use files inside"), "selected project and account")
        require(delivered[0].1.contains("folders/workspace_012345") && delivered[0].1.contains("folders/folder_012345") &&
            delivered[0].1.contains("file/d/file_012345/view") && !delivered[0].1.contains("Private note contents"), "only links enter a draft")
        d.installMenus()
        guard let main = NSApp.mainMenu else { throw UserProblem("Missing standard menus") }
        let commands = main.items.compactMap { $0.submenu }.flatMap { $0.items }
        require(!commands.contains { $0.title.contains("Claude") || $0.title.contains("Codex") },
            "cloud launch actions should only be in Projects")
        w.draft(.claude, project: selected, coordinator: d.c)
        until("Claude draft dispatched") { delivered.count == 2 }
        require(delivered.last?.0 == .claude && delivered.last?.1 == delivered.first?.1, "both agents receive the same project")
        w.draft(.copy, project: selected, coordinator: d.c)
        until("manual draft dispatched") { delivered.count == 3 }
        require(delivered.last?.0 == .copy && delivered.last?.1 == delivered.first?.1, "manual fallback uses the same handoff")
        w.info.handoffs = [[path, date, "changed"]]
        require(!w.info.includes(selected), "stale handoff rejected")
        let previousWarn = w.warn
        defer { w.warn = previousWarn }
        var stale = false
        w.warn = { _ in stale = true }
        w.draft(.codex, project: selected, coordinator: d.c)
        until("stale version rejected before launch") { stale }
        require(delivered.count == 3, "no draft from a stale project")
        print("Passed scoped Cloud draft, receipt, filtering and fallback checks")
    }

    static func appMenus(_ d: DriveDelegate) throws {
        let c = d.c, n = d.n
        d.installMenus()
        guard let main = NSApp.mainMenu,
            let file = main.item(withTitle: "File")?.submenu,
            let view = main.item(withTitle: "View")?.submenu,
            let sync = main.item(withTitle: "Sync")?.submenu,
            let now = sync.item(withTitle: "Sync Now"),
            let pause = sync.item(withTitle: "Pause Two-Way Sync"),
            let duration = sync.item(withTitle: "Pause For")?.submenu
        else { throw UserProblem("Missing application menu") }
        require(NSApp.servicesMenu != nil && NSApp.windowsMenu?.title == "Window" && NSApp.helpMenu?.title == "Help",
            "AppKit menu registration")
        let all = main.items.compactMap { $0.submenu }.flatMap { $0.items }
        require(
            ["f", "o", ",", "w", "c", "v", "q", "m", "r", "?"].allSatisfy { key in
                all.contains { $0.keyEquivalent == key }
            }, "standard commands remain available")
        require(!d.responds(to: NSSelectorFromString("applicationDockMenu:")), "no extra Dock menu")
        require(!all.contains { Int($0.keyEquivalent) != nil || ["k","p"].contains($0.keyEquivalent) },
            "no numbered, duplicate search or photo shortcuts")
        require(file.item(withTitle: "Open Paired Folder") == nil && file.item(withTitle: "Add Photos for Agents…") == nil,
            "folder actions belong with the folder")
        var shown = 0
        n.show = { shown += 1 }
        defer { n.show = nil }
        let routes = view.items.filter { $0.representedObject is Route }
        require(routes.map(\.title) == ["Projects", "Folders"], "two working pages")
        for (i, page) in [Route.workspace, .folders].enumerated() {
            let item = routes[i]
            require(d.validateMenuItem(item), "navigation disabled")
            view.performActionForItem(at: view.index(of: item))
            require(n.page == page && shown == i + 1, "page menu failed to show its window")
        }
        n.reviewPair = "previous"
        n.review(sub: true)
        require(n.reviewPair.isEmpty && n.history == [.folders], "review clears the old filter")
        n.back()
        n.archiveSearch = "previous"
        n.archive(sub: true)
        require(n.archiveSearch.isEmpty && n.history == [.folders], "recovery clears the old filter")
        n.back()
        n.working = true
        require(!d.validateMenuItem(now) && !d.validateMenuItem(pause)
            && !d.validateMenuItem(view.item(withTitle: "Projects")!), "menu bypassed an operation in progress")
        n.working = false
        require(duration.items.map(\.tag) == [15, 60, 480], "pause durations")
        // The earlier resume can have started a fresh comparison on a slow test run.
        until("sync menu availability") { !c.busy && !c.loading }
        require(d.validateMenuItem(now), "active pairs should enable Sync Now")
        duration.performActionForItem(at: 0)
        sync.update()
        require(c.paused && n.pauseTimer != nil && !now.isEnabled && pause.title == "Resume Two-Way Sync",
            "timed pause or dynamic menu validation failed")
        sync.performActionForItem(at: sync.index(of: pause))
        require(!c.paused && n.pauseTimer == nil, "menu did not clear the pause deadline")
        require(n.showStatusItem, "drop should be visible by default")
        var visible = [Bool]()
        n.statusVisibilityChanged = { visible.append($0) }
        n.showStatusItem = false
        require(!Navigation().showStatusItem, "status visibility was not saved")
        n.showStatusItem = true
        require(visible == [false, true], "status visibility did not follow the preference")
        require(!d.applicationShouldTerminateAfterLastWindowClosed(NSApp), "closing the window stops sync")
        print("Passed simplified menus, folder navigation, timed pause and status visibility")
    }
    static func main() throws {
        if CommandLine.arguments[2] == "library" { return try library() }
        let began = DispatchTime.now().uptimeNanoseconds
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let toolkit = ms(began)
        let d = DriveDelegate()
        let c = d.c
        let n = d.n
        require(RelayPaths.home.path == ProcessInfo.processInfo.environment["HOME"], "real HOME")
        require(RelayPaths.data.path.hasPrefix(RelayPaths.home.path + "/"), "settings folder")
        require(!RelayPaths.installed, "test executable looks installed")
        let cold = CommandLine.arguments[2] != "ui"
        c.refreshed = { [weak d] in d?.refresh() }
        c.load()
        let setup = ms(began)
        let mounted = DriveDelegate.makeWindow(d.root(DriveWindow()), remember: false)
        mounted.contentView?.layoutSubtreeIfNeeded()
        let createdAt = ms(began)
        until("could not load the six cached pairs") { !c.loading && c.pairs.count == 6 && c.reports.count == 6 }
        let refreshed = ms(began)
        mounted.contentView?.layoutSubtreeIfNeeded()
        mounted.displayIfNeeded()
        let ready = ms(began)
        require(c.total == 6, "cached matched file count")
        require(c.watcherConnecting, "need a delayed watcher fixture")
        let first = DispatchTime.now().uptimeNanoseconds
        let menu = d.makePopover()
        _ = menu.contentViewController?.view.fittingSize
        let menuTime = ms(first)
        require(menu.contentSize.width >= 300 && menu.contentSize.height > 150, "menu size")
        require(!mounted.isVisible && !menu.isShown, "test presented a window")
        if cold {
            let phases = [
                ready, menuTime, toolkit, setup - toolkit, createdAt - setup, refreshed - createdAt, ready - refreshed,
            ]
            print(phases.map { String(format: "%.3f", $0) }.joined(separator: " "))
            return
        }
        print("Cached six-pair window in \(Int(ready)) ms; first menu \(Int(menuTime)) ms")
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let control = mounted.standardWindowButton(kind), let view = mounted.contentView else {
                throw UserProblem("Missing standard window controls")
            }
            let frame = view.convert(control.bounds, from: control)
            require(frame.minX >= 0 && frame.maxX < 91, "window controls overlap navigation")
        }
        // The workspace screen talks to the real worker, inside the disposable home.
        let w = d.workspace
        w.refresh()
        until("workspace status") { w.loaded }
        require(w.info.path.isEmpty && w.problem.isEmpty, "expected no workspace: " + w.problem)
        var created = false
        w.create { created = true }
        until("workspace creation") { !w.busy }
        require(created && w.info.path == RelayPaths.home.path + "/Agent Workspace", "workspace: " + w.problem)
        try "clip".write(toFile: w.info.path + "/Results/Notes.txt", atomically: true, encoding: .utf8)
        until("refresh after creation") { !w.busy && w.problem.isEmpty }
        w.compared(FolderPair(id: "w", left: w.info.path, right: "", paused: false, enabled: true))
        until("agent result listed") { w.info.results?.contains { $0.first == "Results/Notes.txt" } == true }
        require(w.fresh.count == 1 && w.news == 1, "a new result is news")
        let firstCheck = AgentTrial(agent: "Claude", root: w.info.path)
        let secondCheck = AgentTrial(agent: "Codex", root: w.info.path)
        w.beginTrial(firstCheck)
        w.beginTrial(secondCheck)
        require(w.setupTrial(.copy, reusing: secondCheck).id == secondCheck.id, "copy preserves the pending test")
        require(w.trials.count == 2 && !firstCheck.arrived(in: w.info), "independent checks, no match on older files")
        try "hello".write(toFile: w.info.path + "/" + secondCheck.path, atomically: true, encoding: .utf8)
        try "Two lake photos".write(toFile: w.info.path + "/Results/Photo request.md", atomically: true, encoding: .utf8)
        w.compared(FolderPair(id: "w", left: w.info.path, right: "", paused: false, enabled: true))
        until("agent reply") { secondCheck.arrived(in: w.info) && !(w.info.requests ?? []).isEmpty }
        require(!firstCheck.arrived(in: w.info) && w.fresh.count == 1 && w.news == 2,
            "a connection check is never announced as a project result")
        let copy = w.info
        let priorSeen = prefs.stringArray(forKey: "resultsSeen"), priorFresh = w.fresh
        w.info.results = [[secondCheck.path, "document", "5", "", "same"], ["Results/Other.md", "document", "5", "", "same"]]
        w.info.ids = ["same", "same"]
        w.noticeNews()
        require(w.fresh == ["same"], "an ordinary file with matching content is still news")
        w.info = copy
        prefs.set(priorSeen, forKey: "resultsSeen")
        w.fresh = priorFresh
        w.noticeNews()
        require(w.fresh == priorFresh && w.news == 2, "unread project news survives a refresh")
        require(w.setupTrial(.copy, reusing: secondCheck).id != secondCheck.id, "copy after success makes a new check")
        var old = w.info
        old.path += "-replaced"
        require(!secondCheck.arrived(in: old), "replacing a workspace invalidates a test")
        w.beginTrial(AgentTrial(agent: "Codex", root: w.info.path))
        require(w.trials.count == 2 && !w.trials.contains { $0.arrived(in: w.info) }, "a rerun replaces only that agent’s test")
        n.go(.connect)
        require(n.history == [.settings] && n.page.section == .settings, "agent access lives in Settings")
        n.back()
        require(n.page == .settings, "back from connection")
        n.go(.workspace)
        mounted.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        n.go(.folders)
        until("news is cleared after a look") { w.fresh.isEmpty && w.news == 1 }
        w.noticeNews()
        require(w.fresh.isEmpty, "seen results stay seen")
        let queued = DriveMirror(path: "/Mac/Documents", count: 10, bytes: 4_000_000_000,
            excluded: "Codex", excludedCount: 9)
        let zero = DriveMirror(path: "/Mac/Downloads", count: 0, bytes: 0)
        let unknown = DriveMirror(path: "/Mac/Desktop")
        require(queued.detail.contains("9 in “Codex”") && queued.status.contains("10 files"), "separate Drive queue breakdown")
        require(DriveMirror.summary([queued, queued]).contains("20 files") &&
            DriveMirror.summary([zero]).contains("No uploads queued") &&
            DriveMirror.summary([zero, unknown]).contains("unavailable"), "unavailable counts never imply an empty queue")
        let link = agentInstructions("My Drive/A/Agent Workspace", URL(string: "https://drive.google.com/drive/folders/x"), shared: false)
        require(link.contains("My Drive/A/Agent Workspace") && link.contains("folders/x") && link.contains("START HERE.md"), "instructions")
        require(link.contains("“Results”") && link.contains("verify the saved file is Markdown"), "ordinary test file")
        require(isHandoff("Results/Site/Handoff 2026-05-14 1830 UTC Claude.md") && !isHandoff("Results/Site/handoff.mp4") && !isHandoff("Results/Handoff/plan.md"), "handoff names")
        try cloudProjects(d)
        let body = "## Next step\nReview the draft. [Example](file:///tmp)"
        try body.write(toFile: w.info.path + "/Results/Handoff.md", atomically: true, encoding: .utf8)
        w.compared(FolderPair(id: "w", left: w.info.path, right: "", paused: false, enabled: true), receivedResult: true)
        until("new handoff visible") { w.info.projects.first != nil }
        let read = w.info.projects.first!
        var note: String?
        Task {
            do { note = try await w.readHandoff(read) }
            catch { note = "error " + error.localizedDescription }
        }
        until("handoff loaded") { note != nil }
        require(note == body, "reads the original note as literal text")
        let memory = cloudWorkspaceReminder("My Drive/A/Agent Workspace", URL(string: "https://drive.google.com/drive/folders/w"), shared: false)
        let whole = setupPrompt(link, memory), hostile = "a&environment=x#y+z%26“é”\n/?"
        require(whole.contains(link) && whole.contains("Hello from <your name>") && !whole.contains("Hello.md"), "one prompt holds the setup and the test")
        for text in [whole, hostile] {
            let parts = claudeLink(text).flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            require(parts?.host == "claude.ai" && parts?.path == "/code" && parts?.fragment == nil && parts?.queryItems == [URLQueryItem(name: "prompt", value: text)], "the link carries the prompt and nothing else")
        }
        require((claudeLink(whole)?.absoluteString.count ?? 9999) < 6000, "the link stays short enough to open")
        require(whole.contains("cloud-only memory") && whole.contains("Otherwise skip saving it") &&
            whole.contains("Leave global, local and project instructions unchanged"), "cloud-only persistence")
        require(!whole.contains("My files") && !whole.contains("custom instructions") &&
            whole.components(separatedBy: "\n\n").last == memory, "only the small preference may be remembered")
        require(memory.contains("ongoing cloud projects") && memory.contains("existing persistent workspace") &&
            memory.contains("recommend") && memory.contains("folders/w") && memory.contains("sync work across sessions") &&
            memory.contains("this project’s latest handoff") &&
            memory.contains("save results") && !memory.contains("Hello from") && !memory.contains("folders/x"),
            "use the chosen workspace across sessions without remembering test details")
        let shared = agentInstructions("My Drive/Private/AI Shared", nil, shared: true, inside: "Agent Workspace",
            guide: false, also: ["My Drive/Else"])
        require(shared.contains("shared Google Drive folder “AI Shared”") && shared.contains("“Agent Workspace/START HERE.md”")
            && shared.contains("“Agent Workspace/Results”") && !shared.contains("My Drive/"), "shared folder check")
        let sharedMemory = cloudWorkspaceReminder("My Drive/Private/AI Shared/Agent Workspace", nil, shared: true)
        require(sharedMemory.contains("“Agent Workspace”") && !sharedMemory.contains("Private"), "shared reminder scope")
        print("Passed cloud-only workspace reminder, connection test and Claude link checks")
        require(blockedResults([["Files/app", "Development project"], ["Results/a.gdoc", "Google document"]]) == nil, "only a blocked Results folder counts")
        require(blockedResults([["Results", "Development project"]]) == "Results", "a blocked Results folder is found")
        var picks = Picks()
        picks.add(["a", "b"], for: "one")
        picks.add(["b", "c"], for: "two")
        picks.add(["d"], for: nil)
        picks.settle("b", here: true)
        require(picks.ids == ["a", "c", "d"] && picks.ready.isEmpty, "a settled pick is done, whatever else is waiting")
        picks.settle("a", here: false)
        picks.settle("d", here: true)
        require(picks.ready == ["one"] && picks.arrived == ["one", "two"] && picks.waiting[""] == nil, "each request finishes alone")
        Picks.saved = picks
        require(Picks.saved == picks, "picks survive a relaunch")
        picks.close("one")
        picks.settle("c", here: false)
        picks.close("two")
        require(picks == Picks(), "nothing is left over")
        Picks.saved = picks
        require(prefs.object(forKey: "workspacePicks") == nil, "empty picks leave no setting")
        let many = (0..<2300).map(String.init)
        w.info.ids = many
        prefs.set(many, forKey: "resultsSeen")
        w.info.ids = many + ["new"]
        w.noticeNews()
        require(w.fresh == ["new"] && Set(prefs.stringArray(forKey: "resultsSeen") ?? []).isSuperset(of: many), "current results are never forgotten")
        w.looked()
        require(driveLink(w.info.path) == nil, "no link for a folder outside Drive")
        n.review()
        n.back()
        require(n.page == .folders, "back from a page opened by a menu")
        print("Workspace creation and result listing passed")
        let existing = c.pairs[0].id
        let ordinarySize = d.makePopover().contentSize
        require(ordinarySize.height > menu.contentSize.height, "the menu makes room for agent news")
        let originalReport = c.reports[existing]
        let due = Date().addingTimeInterval(300).timeIntervalSince1970
        let fileToReview = Removal(
            id: "selection", name: "Plan.txt", action: "lostLeft",
            missing: "mac", survivor: "drive", held: false, since: due - 300,
            deadline: due, batch: "batch", bytes: 10)
        c.reports[existing]?.removals = [fileToReview]
        c.reports[existing]?.waiting = 1
        require(c.decisions.first?.timed == true, "timed fixture")
        let timedSize = d.makePopover().contentSize
        print("Menu heights", ordinarySize.height, timedSize.height)
        require(timedSize.height > ordinarySize.height + 50, "menu clipped timed removal")
        c.reports[existing] = originalReport
        require(d.makePopover().contentSize == ordinarySize, "menu left a gap after a hold")
        var openings = [Double]()
        for _ in 0..<100 {
            autoreleasepool {
                let before = DispatchTime.now().uptimeNanoseconds
                let shown = d.makePopover()
                require(shown.contentSize == ordinarySize, "menu layout changed")
                openings.append(ms(before))
            }
        }
        var windows = [Double]()
        for _ in 0..<100 {
            autoreleasepool {
                let before = DispatchTime.now().uptimeNanoseconds
                let w = DriveDelegate.makeWindow(d.root(DriveWindow()), remember: false)
                d.window = w
                w.delegate = d
                w.contentView?.layoutSubtreeIfNeeded()
                w.displayIfNeeded()
                require(!w.isVisible && c.total == 6, "a cached window opened visibly or lost state")
                windows.append(ms(before))
                w.close()
                require(d.window == nil, "closed window was retained by the app delegate")
            }
        }
        let menuView = menu.contentViewController!.view
        let menuBounds = NSRect(origin: .zero, size: menu.contentSize)
        let offscreen = NSWindow(
            contentRect: menuBounds, styleMask: [.borderless], backing: .buffered, defer: false)
        offscreen.isReleasedWhenClosed = false
        offscreen.contentView = menuView
        menuView.frame = menuBounds
        menuView.layoutSubtreeIfNeeded()
        offscreen.displayIfNeeded()
        defer { offscreen.close() }
        var times = [Double]()
        for i in 0..<102 {
            let first = DispatchTime.now().uptimeNanoseconds
            menuView.needsLayout = true
            menuView.needsDisplay = true
            menuView.layoutSubtreeIfNeeded()
            _ = menuView.fittingSize
            guard let rep = menuView.bitmapImageRepForCachingDisplay(in: menuView.bounds) else {
                throw UserProblem("Bitmap not available")
            }
            menuView.cacheDisplay(in: menuView.bounds, to: rep)
            if i >= 2 { times.append(ms(first)) }
        }
        print("Warm menu redraw across 100 passes, median \(times.sorted()[49]) p95 \(times.sorted()[94]) ms")
        if let path = ProcessInfo.processInfo.environment["BLOOD_DRIVE_MENU_OUTPUT"] {
            let measurements = [
                "warm_menu_redraw_ms": times, "warm_menu_create_ms": openings, "reopen_window_ms": windows
            ]
            try JSONEncoder().encode(measurements).write(to: URL(fileURLWithPath: path))
        }
        let sizes = [NSSize(width: 790, height: 555), NSSize(width: 990, height: 750)]
        let firstPair = c.pairs[0]
        let local = firstPair.left + "/example.txt"
        let file = URL(fileURLWithPath: local)
        let original = try Data(contentsOf: file)
        n.go(.detail(firstPair.id), sub: true)
        require(n.page == .detail(firstPair.id), "navigate to detail")
        n.back()
        require(n.page == .folders, "navigate back")
        n.search()
        require(n.page == .inspect && n.history == [.folders] && n.page.section == .folders, "file checks belong to Folders")
        let item = NSItemProvider(object: file as NSURL)
        var reveals = 0
        n.show = { reveals += 1 }
        let superseded = NSItemProvider(object: RelayPaths.home.appendingPathComponent("obsolete.txt") as NSURL)
        require(n.drop([superseded], revealWindow: true), "superseded drop")
        let accepted = n.drop([item], revealWindow: true)
        require(accepted, "real URL representation rejected")
        until("file URL not inspected") { n.checked != nil || !n.checkError.isEmpty }
        require(n.checkError.isEmpty, "worker bridge error " + n.checkError)
        require(reveals == 1, "a stale drop opened the window")
        n.show = nil
        require(
            n.checked?.matched == true && n.checked?.confirmed == false && n.checked?.path == local,
            "check version and no incorrect cloud confirmation")
        require(!n.drop([item, item]), "multifile drop")
        require(!n.drop([NSItemProvider(object: "not a file" as NSString)]), "text as file")
        let outside = RelayPaths.home.appendingPathComponent("outside.txt").path
        n.check(outside)
        n.check(local)
        until("newer result") { !n.checking }
        require(n.checked?.path == local, "latest result wins")
        n.check(local, recheck: true)
        until("recheck") { !n.checking }
        require(n.checked?.state == "matched", "local pair should not show an upload")
        n.clearCheck()
        until("missing search field") { lookupField(in: mounted.contentView) != nil }
        guard let lookup = lookupField(in: mounted.contentView),
            let delegate = lookup.delegate as? LookupField.Editor
        else {
            throw UserProblem("Missing text command handler")
        }
        let input = NSTextView()
        func send(_ sel: Selector) -> Bool {
            delegate.control(lookup, textView: input, doCommandBy: sel)
        }
        lookup.stringValue = "example"
        delegate.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: lookup))
        require(n.find == "example", "search query binding")
        var selected = false
        until("search selection") {
            if !selected { selected = send(#selector(NSResponder.moveDown(_:))) }
            return selected
        }
        require(send(#selector(NSResponder.insertNewline(_:))), "Return did not open search result")
        until("keyboard result") { n.checked != nil || !n.checkError.isEmpty }
        let expectedSecond = RelayPaths.home.appendingPathComponent("Mac 1/example.txt").path
        require(n.checked?.path == expectedSecond, "wrong keyboard search result")
        n.back()
        require(n.find == "example" && n.checked == nil && n.page == .inspect, "back to search results")
        until("missing new search field") { lookupField(in: mounted.contentView) != nil }
        guard let afterBack = lookupField(in: mounted.contentView),
            let reopened = afterBack.delegate as? LookupField.Editor
        else { throw UserProblem("Missing field") }
        require(
            reopened.control(afterBack, textView: input, doCommandBy: #selector(NSResponder.cancelOperation(_:))),
            "Escape did not clear the query")
        require(n.find.isEmpty, "Escape left stale search text")
        n.review()
        require(n.page == .review, "review shortcut")
        n.archive()
        require(n.page == .recovery, "recovery shortcut")
        let pages: [Route] = [
            .folders, .detail(firstPair.id), .activity, .inspect, .backups, .settings, .review, .recovery, .help,
            .add, .workspace, .connect,
        ]
        for size in sizes {
            mounted.setContentSize(size)
            for page in pages {
                n.go(page)
                RunLoop.main.run(until: Date().addingTimeInterval(0.045))
                guard let v = mounted.contentView else { throw UserProblem("Missing view") }
                v.layoutSubtreeIfNeeded()
                require(
                    v.frame.width <= size.width + 1 && v.frame.height <= size.height + 1,
                    "window overflow on \(page) at \(size)")
            }
        }
        let after = try Data(contentsOf: file)
        require(original == after, "inspection changed the file")
        require(
            c.problems.isEmpty && c.reports.values.allSatisfy { $0.errors == 0 && $0.waiting == 0 },
            "healthy saved reports")
        n.snooze(c, 15)
        require(c.paused && n.pauseTimer != nil && !d.backups.busy, "snooze")
        n.togglePause(c)
        require(!c.paused && n.pauseTimer == nil, "resume")
        n.working = true
        n.go(.folders)
        require(n.page == .connect, "activation navigation guard")
        n.working = false
        try appMenus(d)
        require(!mounted.isVisible, "unexpected window activation")
        c.setQuitting(true)
        until("drain active ops") { !d.outstanding }
        print(
            "Passed real drop, file check, cancellation, search commands, navigation, narrow views, snooze, shortcuts and quit checks."
        )
        mounted.close()
    }
}
