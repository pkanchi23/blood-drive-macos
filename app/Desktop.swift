import AppKit
import SwiftUI
import UserNotifications

/// One regular macOS app. A login launch defers opening the window until requested.
/// The process lock and bundle identity are shared with Relay to protect upgrades.
@MainActor
final class DriveDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate,
    UNUserNotificationCenterDelegate
{
    let c = SyncCoordinator()
    let backups = RelayModel()
    let workspace = WorkspaceModel()
    let n = Navigation()
    var item: NSStatusItem?
    var window: NSWindow?
    var popover: NSPopover?
    var token: Int32 = -1
    var launched = false
    var quitting = false
    private var iconKey = ""
    private var lastTip = ""
    private var quittingSince: Date?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let background = CommandLine.arguments.contains("--background")
        do {
            try FileManager.default.createDirectory(
                at: RelayPaths.data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let lock = RelayPaths.data.appendingPathComponent("instance.lock").path
            token = Darwin.open(lock, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard token >= 0 else {
                throw UserProblem("The local settings folder isn’t available. Check access and try again.")
            }
            guard flock(token, LOCK_EX | LOCK_NB) == 0 else {
                if !background {
                    DistributedNotificationCenter.default().postNotificationName(
                        Notification.Name("app.relayfiles.open"), object: nil, userInfo: nil,
                        deliverImmediately: true)
                }
                NSApp.terminate(nil)
                return
            }
        } catch {
            if !background {
                let alert = NSAlert()
                alert.messageText = "Couldn’t start Blood Drive"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
            NSApp.terminate(nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(activationRequested(_:)), name: Notification.Name("app.relayfiles.open"),
            object: nil)
        UNUserNotificationCenter.current().delegate = self
        // Read the local snapshots while AppKit sets up menus and the status item.
        n.setupPause(c)
        c.load()
        n.applyAppearance()
        n.show = { [weak self] in self?.showMain() }
        installMenus()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        n.statusVisibilityChanged = { [weak self] visible in
            if !visible { self?.popover?.performClose(nil) }
            self?.item?.isVisible = visible
        }
        item?.isVisible = n.showStatusItem
        if let button = item?.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        c.refreshed = { [weak self] in self?.refresh() }
        c.compared = { [weak self] pair, report in
            guard let self else { return }
            self.workspace.compared(pair, receivedResult: report.receivedResult == true)
            self.workspace.folders(self.c.pairs.map(\.right))
        }
        workspace.allowed = { [weak self] in self.map { !$0.c.paused } ?? false }
        // Someone who uses agents lands there. Otherwise the app opens on Folders.
        workspace.opened = { [weak self] in
            guard let self, self.window == nil, self.n.page == .folders else { return }
            self.n.go(.workspace)
        }
        workspace.warn = { [weak self] in self?.c.message = $0 }
        workspace.start()
        if prefs.bool(forKey: "usesAgents") { n.go(.workspace) }
        refresh()
        launched = true
        if !background { showMain() }
    }
    func root<V: View>(_ view: V) -> some View {
        view.environmentObject(c).environmentObject(n).environmentObject(backups).environmentObject(workspace)
    }
    static func makeWindow<V: View>(_ view: V, remember: Bool = true) -> NSWindow {
        let area = NSRect(x: 0, y: 0, width: 990, height: 750)
        let w = NSWindow(
            contentRect: area, styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        w.title = "Blood Drive"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.titlebarSeparatorStyle = .none
        w.isReleasedWhenClosed = false
        w.isMovableByWindowBackground = true
        w.tabbingMode = .disallowed
        w.collectionBehavior.insert(.fullScreenPrimary)
        let host = NSHostingView(rootView: view)
        host.safeAreaRegions = []
        // The window owns the minimum size and autoresizing. SwiftUI need
        // not recompute content-based constraints as reports arrive.
        host.sizingOptions = []
        host.frame = area
        host.autoresizingMask = [.width, .height]
        w.contentView = host
        w.setContentSize(area.size)
        w.minSize = NSSize(width: 790, height: 555)
        w.center()
        if remember { w.setFrameAutosaveName("Blood Drive") }
        return w
    }
    @objc func activationRequested(_ notification: Notification) { showMain() }
    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, window === closed else { return }
        if n.page == .inspect {
            n.clearCheck()
            n.find = ""
        }
        // Release hidden views, especially large file and history lists.
        // Coordinator, timers, in-flight operations and the status item live independently.
        if !n.working { window = nil }
    }
    @objc func showMain() {
        guard !quitting else { return }
        popover?.performClose(nil)
        if window == nil {
            window = Self.makeWindow(root(DriveWindow()))
            window?.delegate = self
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        if !c.loading { c.findDrives() }
    }
    @objc func togglePopover() {
        guard let button = item?.button, !quitting else { return }
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        // Hidden hosting controllers can keep an obsolete fitting size. Measure
        // fresh content on each open and release it while the menu is closed.
        let menu = makePopover()
        popover = menu
        menu.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        button.highlight(true)
    }
    func makePopover() -> NSPopover {
        let menu = NSPopover()
        menu.behavior = .transient
        menu.animates = false
        menu.delegate = self
        let content = root(StatusMenu()).onGeometryChange(for: CGSize.self) {
            $0.size
        } action: { [weak menu] size in
            guard let menu, menu.isShown, size.width > 0, size.height > 0, menu.contentSize != size else { return }
            menu.contentSize = size
        }
        let hosting = NSHostingController(rootView: content)
        hosting.sizingOptions = [.preferredContentSize]
        menu.contentViewController = hosting
        menu.contentSize = hosting.view.fittingSize
        return menu
    }
    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === popover else { return }
        popover = nil
        item?.button?.highlight(false)
    }
    static func icon(_ key: String) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { _ in
            NSColor.black.setFill()
            let outline = Brand().path(in: CGRect(x: key.isEmpty ? 0 : -1.5, y: 0, width: 19, height: 19)).cgPath
            let mark = NSBezierPath(cgPath: outline)
            mark.windingRule = .evenOdd
            mark.fill()
            if !key.isEmpty {
                let ctx = NSGraphicsContext.current!.cgContext
                ctx.saveGState()
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: CGRect(x: 11.5, y: 0, width: 9, height: 9))
                ctx.restoreGState()
                if key == "paused" {
                    NSBezierPath(
                        roundedRect: NSRect(x: 13.5, y: 1.5, width: 2, height: 5.5), xRadius: 0.6, yRadius: 0.6
                    ).fill()
                    NSBezierPath(
                        roundedRect: NSRect(x: 17, y: 1.5, width: 2, height: 5.5), xRadius: 0.6, yRadius: 0.6
                    ).fill()
                } else {
                    NSBezierPath(ovalIn: NSRect(x: 13.5, y: 1.5, width: 5.5, height: 5.5)).fill()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }
    func refresh() {
        let key = c.reviewCount > 0 || c.hasError ? "review" : c.paused ? "paused" : ""
        if let button = item?.button {
            if key != iconKey || button.image == nil {
                iconKey = key
                button.image = Self.icon(key)
            }
            let next = "Blood Drive · " + c.shortLine
            if lastTip != next {
                button.toolTip = next
                button.setAccessibilityLabel(next)
                lastTip = next
            }
        }
        n.reportIncidents(c)
    }
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let pair = info["pair"] as? String ?? ""
        let id = info["item"] as? String ?? ""
        let agents = info["agents"] != nil
        DispatchQueue.main.async {
            if agents { self.n.go(.workspace) } else { self.n.review(pair: pair, id: id) }
            self.showMain()
            completionHandler()
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if launched { showMain() }
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    var outstanding: Bool { c.busy || !c.holding.isEmpty || c.receiptJob != nil || n.working || backups.busy }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard launched else { return .terminateNow }
        if backups.busy {
            if !confirm(
                "Stop the current backup and quit?",
                "A stopped backup might be incomplete. The next backup checks for remaining changes. Two-way sync will finish its current operation.",
                action: "Stop backup and quit")
            {
                return .terminateCancel
            }
            backups.stop()
        }
        quitting = true
        c.setQuitting(true)
        backups.timer?.invalidate()
        // Imports resume from their ledger, so stopping one here is safe.
        workspace.stop()
        n.clearCheck()
        guard outstanding else { return .terminateNow }
        quittingSince = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.finishQuit() }
        return .terminateLater
    }
    private func finishQuit() {
        if !outstanding {
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        if let start = quittingSince, Date().timeIntervalSince(start) > 90 {
            quitting = false
            c.setQuitting(false)
            backups.refreshTimer()
            workspace.resumeAfterCancelledQuit()
            NSApp.reply(toApplicationShouldTerminate: false)
            c.message = "An operation is still finishing. Try quitting again when it’s complete."
            showMain()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.finishQuit() }
    }
    func applicationWillTerminate(_ notification: Notification) {
        DistributedNotificationCenter.default().removeObserver(self)
        if token >= 0 { Darwin.close(token) }
    }
}

#if !TESTING
    @main @MainActor enum EntryPoint {
        static func main() {
            if CommandLine.arguments.contains("--write-login-item") {
                do { try RelayPaths.login(true) } catch {
                    fputs(error.localizedDescription + "\n", stderr)
                    exit(1)
                }
                return
            }
            let app = NSApplication.shared
            let delegate = DriveDelegate()
            app.setActivationPolicy(.regular)
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        }
    }
#endif
