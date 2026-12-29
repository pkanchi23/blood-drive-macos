import AppKit

extension DriveDelegate: NSMenuItemValidation {
    @discardableResult private func add(
        _ menu: NSMenu, _ title: String, _ selector: Selector, _ key: String = "", responder: Bool = false
    ) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: selector, keyEquivalent: key)
        if !responder { item.target = self }
        return item
    }

    private func submenu(_ parent: NSMenu, _ title: String) -> NSMenu {
        let menu = NSMenu(title: title)
        parent.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        return menu
    }

    func installMenus() {
        let main = NSMenu()
        let app = submenu(main, "Blood Drive")
        add(app, "About Blood Drive", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), responder: true)
        app.addItem(.separator())
        add(app, "Settings…", #selector(settings), ",")
        app.addItem(.separator())
        let services = submenu(app, "Services")
        app.addItem(.separator())
        add(app, "Hide Blood Drive", #selector(NSApplication.hide(_:)), "h", responder: true)
        add(app, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", responder: true)
            .keyEquivalentModifierMask = [.command, .option]
        add(app, "Show All", #selector(NSApplication.unhideAllApplications(_:)), responder: true)
        app.addItem(.separator())
        add(app, "Quit Blood Drive", #selector(NSApplication.terminate(_:)), "q", responder: true)

        let file = submenu(main, "File")
        add(file, "Add Folder…", #selector(pairFolder))
        add(file, "Check a File…", #selector(choose), "o")
        file.addItem(.separator())
        add(file, "Close Window", #selector(NSWindow.performClose(_:)), "w", responder: true)

        let edit = submenu(main, "Edit")
        add(edit, "Undo", Selector(("undo:")), "z", responder: true)
        add(edit, "Redo", Selector(("redo:")), "Z", responder: true)
        edit.addItem(.separator())
        add(edit, "Cut", #selector(NSText.cut(_:)), "x", responder: true)
        add(edit, "Copy", #selector(NSText.copy(_:)), "c", responder: true)
        add(edit, "Paste", #selector(NSText.paste(_:)), "v", responder: true)
        add(edit, "Delete", #selector(NSText.delete(_:)), responder: true)
        add(edit, "Select All", #selector(NSText.selectAll(_:)), "a", responder: true)
        edit.addItem(.separator())
        add(edit, "Find a File…", #selector(search), "f")

        let view = submenu(main, "View")
        add(view, "Back", #selector(goBack), "[")
        view.addItem(.separator())
        add(view, "Projects", #selector(openPage(_:))).representedObject = Route.workspace
        add(view, "Folders", #selector(openPage(_:))).representedObject = Route.folders
        view.addItem(.separator())
        add(view, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", responder: true)
            .keyEquivalentModifierMask = [.command, .control]

        let sync = submenu(main, "Sync")
        add(sync, "Sync Now", #selector(syncNow), "r")
        sync.addItem(.separator())
        add(sync, pauseTitle, #selector(pause))
        let duration = submenu(sync, "Pause For")
        for (label, minutes) in [("15 Minutes", 15), ("1 Hour", 60), ("8 Hours", 480)] {
            add(duration, label, #selector(pauseFor(_:))).tag = minutes
        }

        let windows = submenu(main, "Window")
        add(windows, "Show Blood Drive", #selector(showMain))
        windows.addItem(.separator())
        add(windows, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", responder: true)
        add(windows, "Zoom", #selector(NSWindow.performZoom(_:)), responder: true)
        windows.addItem(.separator())
        add(windows, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), responder: true)

        let help = submenu(main, "Help")
        add(help, "Blood Drive Help", #selector(openPage(_:)), "?").representedObject = Route.help
        NSApp.mainMenu = main
        NSApp.servicesMenu = services
        NSApp.windowsMenu = windows
        NSApp.helpMenu = help
    }

    private var pauseTitle: String { c.paused ? "Resume Two-Way Sync" : "Pause Two-Way Sync" }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard !quitting else { return false }
        let canNavigate = !n.working && window?.attachedSheet == nil
        switch item.action {
        case #selector(showMain):
            return true
        case #selector(syncNow):
            return c.canSyncNow && !n.working
        case #selector(pause):
            item.title = pauseTitle
            return !c.loading && (c.paused || !c.pairs.isEmpty) && !n.working
        case #selector(pauseFor(_:)):
            return !c.loading && !c.pairs.isEmpty && !n.working
        case #selector(openPage(_:)):
            guard let page = item.representedObject as? Route else { return false }
            item.state = n.page == page && window?.isVisible == true ? .on : .off
            return canNavigate
        case #selector(goBack):
            return canNavigate && window?.isVisible == true
                && (!n.history.isEmpty || (n.page == .inspect && !n.lastPath.isEmpty))
        case #selector(pairFolder):
            return canNavigate && !c.loading
        default:
            return canNavigate
        }
    }

    @objc private func choose() {
        showMain()
        DispatchQueue.main.async { self.n.pickFile() }
    }
    @objc private func search() {
        n.search()
        n.show?()
    }
    @objc private func pairFolder() {
        n.add()
        n.show?()
    }
    @objc private func goBack() { n.back() }
    @objc private func openPage(_ item: NSMenuItem) {
        guard let page = item.representedObject as? Route else { return }
        n.open(page)
    }
    @objc private func settings() { n.open(.settings) }
    @objc private func syncNow() {
        guard c.canSyncNow, !n.working, !quitting else { return }
        c.scheduleAll()
    }
    @objc private func pause() { n.togglePause(c) }
    @objc private func pauseFor(_ item: NSMenuItem) { n.snooze(c, item.tag) }
}
