import AppKit
import Darwin
import SwiftUI
import UserNotifications

// Getting an agent to the folder, and hearing back from it.

/// macOS only delivers notifications for a real app, and stops anything else.
private var notices: UNUserNotificationCenter? {
    Bundle.main.bundleIdentifier == nil ? nil : .current()
}

extension WorkspaceModel {
    /// Compare Results with what was there before. The first look only takes stock.
    func noticeNews() {
        guard !info.path.isEmpty else { return }
        // Requests by path are answered without the person, so they are not news.
        let requests = Set((info.requests ?? []).compactMap(\.last) + (info.wanted ?? []).compactMap(\.first))
        let results = versions
        guard let before = prefs.stringArray(forKey: "resultsSeen") else {
            prefs.set(results, forKey: "resultsSeen")
            return
        }
        let known = Set(before)
        let new = results.filter { !known.contains($0) }
        // Connection tests appear in Settings. A real file with the same contents still counts.
        // The worker returns the newest 200 rows in the same order as the complete ID list.
        guard !new.isEmpty || !fresh.isEmpty else { return }
        let candidates = fresh.union(new).subtracting(requests)
        var visible = Set<String>()
        let rows = info.results ?? []
        for (index, id) in results.enumerated() where candidates.contains(id) {
            if index < rows.count, rows[index].last == id, let path = rows[index].first, isAgentGreeting(path) { continue }
            visible.insert(id)
        }
        if visible != fresh { fresh = visible }
        guard !new.isEmpty else { return }
        // Remember everything that is still there, and a good number of the rest.
        let now = Set(results)
        prefs.set(before.filter { !now.contains($0) }.suffix(2000) + results, forKey: "resultsSeen")
        if !fresh.isDisjoint(with: new) { alert("agent-results", "New from your agents", "\(plural(fresh.count, "new file")) in Projects.") }
        if !Set(asks.compactMap(\.last)).isDisjoint(with: new) { alert("agent-request", "An agent asked for photos", "Open Projects to see the request.") }
    }
    private var versions: [String] { info.ids ?? (info.results ?? []).filter { $0.count == 5 }.map { $0[4] } }
    func looked() { if !fresh.isEmpty { fresh = [] } }
    /// Names stay out of notifications, as they do in review alerts.
    private func alert(_ id: String, _ title: String, _ text: String) {
        guard alerts else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.userInfo = ["agents": true]
        notices?.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
    func setAlerts(_ on: Bool) {
        guard on else {
            alerts = false
            notices?.removeDeliveredNotifications(withIdentifiers: ["agent-results", "agent-request"])
            return
        }
        notices?.requestAuthorization(options: [.alert]) { granted, _ in
            DispatchQueue.main.async {
                self.alerts = granted
                if !granted { self.warn("To hear from your agents, allow notifications for Blood Drive in System Settings.") }
            }
        }
    }
    func beginTrial(_ trial: AgentTrial) {
        trials.removeAll { $0.agent == trial.agent || $0.root != info.path }
        trials.append(trial)
    }

    func setupTrial(_ target: DraftTarget, reusing last: AgentTrial?) -> AgentTrial {
        // Copy is also the fallback for an existing draft. Use the same test ID.
        if target == .copy, let last, last.root == info.path, !last.arrived(in: info) { return last }
        let agent = target == .claude ? "Claude" : target == .codex ? "Codex" : "Agent"
        return AgentTrial(agent: agent, root: info.path)
    }
}

/// Check the exact unique file we requested. Another agent's upload or a
/// photo request during setup is not evidence that this connection works.
struct AgentTrial: Identifiable {
    let id = String(UUID().uuidString.prefix(8))
    let agent: String
    let root: String
    var file: String { "Hello from \(agent) BD-\(id).md" }
    var path: String { "Results/" + file }
    func arrived(in info: WorkspaceInfo) -> Bool {
        guard info.path == root else { return false }
        if let greetings = info.greetings { return greetings.contains(path) }
        return (info.results ?? []).contains {
            $0.count == 5 && $0[0] == path && (Int64($0[2]) ?? 0) > 0
        }
    }
}

func isAgentGreeting(_ path: String) -> Bool {
    path.hasPrefix("Results/Hello from ") &&
        path.range(of: #"\AResults/Hello from (?:Claude|Codex|Agent) BD-[0-9A-F]{8}\.md\z"#, options: .regularExpression) != nil
}

/// Ask Drive for metadata only. Some files don't have an ID on disk yet.
func driveLink(_ path: String, file: Bool = false) -> URL? {
    var bytes = [UInt8](repeating: 0, count: 256)
    let count = getxattr(path, "com.google.drivefs.item-id#S", &bytes, bytes.count, 0, XATTR_NOFOLLOW_ANY)
    guard count > 10 else { return nil }
    let id = String(decoding: bytes.prefix(count), as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0\n "))
    return driveURL(id: id, file: file)
}
func driveURL(id: String, file: Bool) -> URL? {
    guard id.range(of: #"^[A-Za-z0-9_-]{10,200}\z"#, options: .regularExpression) != nil else { return nil }
    return URL(string: "https://drive.google.com/" + (file ? "file/d/" + id + "/view" : "drive/folders/" + id))
}
/// The connection check can see the selected folders. The optional reminder only needs the workspace.
func driveFolder(_ path: String, _ link: URL?, shared: Bool) -> String {
    let folder = shared ? "the shared Google Drive folder “\(name(path))”" : "“\(path)” in Google Drive"
    return folder + (link.map { " (\($0.absoluteString))" } ?? "")
}

func agentInstructions(_ place: String, _ link: URL?, shared: Bool, inside: String? = nil, guide: Bool = true, also: [String] = [], file: String = "Hello from <your name> <date and time>.md") -> String {
    let start = guide ? "START HERE.md" : (inside.map { "\($0)/START HERE.md" } ?? "START HERE.md")
    let results = inside.map { "\($0)/Results" } ?? "Results"
    var text = "For this test, open \(driveFolder(place, link, shared: shared)) and read “\(start)”."
    if !shared && !also.isEmpty { text += " You may also read " + also.map { "“\($0)”" }.joined(separator: ", ") + "." }
    return text + """

    Save a one-line greeting in “\(results)” as a new Markdown file named exactly “\(file)”. Disable Google Docs conversion and verify the saved file is Markdown. Leave existing files unchanged.
    """
}

func cloudWorkspaceReminder(_ workspace: String, _ link: URL?, shared: Bool) -> String {
    "For ongoing cloud projects, work in the project’s existing persistent workspace. If there isn’t one, recommend \(driveFolder(workspace, link, shared: shared)) to sync work across sessions. "
        + "In the chosen workspace, resume from this project’s latest handoff when available and save results and a short handoff for next time."
}

func setupPrompt(_ check: String, _ reminder: String) -> String {
    """
    Test my Google Drive connection. Tell me whether it works and what to enable if it doesn’t.

    \(check)

    Use this preference for cloud work. If you have cloud-only memory, save just this preference there. Otherwise skip saving it. Leave global, local and project instructions unchanged.

    \(reminder)
    """
}
/// Folders that keep syncing while they are shared, with the way out.
struct SharedRow: View {
    @EnvironmentObject var c: SyncCoordinator
    let pairs: [FolderPair]
    var body: some View {
        Setting("person.2", "Sharing is still allowed", "\(pairs.map(\.title).joined(separator: ", ")) \(pairs.count == 1 ? "keeps" : "keep") syncing while shared in Google Drive.") {
            if c.sharingBusy { ProgressView().controlSize(.mini) }
            Button("Stop allowing…") { stopSharing(c, pairs) }.buttonStyle(Press(small: true)).disabled(c.loading || c.sharingBusy)
        }
    }
}
@MainActor func stopSharing(_ c: SyncCoordinator, _ pairs: [FolderPair]) {
    guard confirm("Stop allowing sharing?",
        "This doesn’t remove anyone’s access. To do that, open Share in Google Drive and remove the agent’s account. While a folder is still shared, Blood Drive won’t sync it.",
        action: "Stop allowing") else { return }
    c.share(pairs.map { ($0.id, "off") })
}

struct ConnectPage: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var w: WorkspaceModel
    @AppStorage("agentAccount") private var account = 0
    @LocalState private var preparing = false
    @LocalState private var lastTrial: AgentTrial?
    @LocalState private var workspaceLink: URL?
    @LocalState private var link: URL?
    @LocalState private var guide = true
    var pair: FolderPair? { c.pairs.first { $0.left == w.info.path } }
    var body: some View {
        Page("Agent connection", back: n.back) {
            if let pair {
                Scroller {
                    if !w.problem.isEmpty { Hint("exclamationmark.circle", w.problem, "", Ink.caution) }
                    who(pair)
                    if sharing(pair) { share(pair) }
                    setup(pair)
                }.onAppear {
                    link = driveLink(place(pair))
                    workspaceLink = w.everything ? driveLink(pair.right) : link
                    // Sharing was already allowed, so another account is the likely answer.
                    if c.pairs.contains(where: { $0.allowShared == true }), prefs.object(forKey: "agentAccount") == nil { account = 1 }
                }
            } else {
                EmptyState("externaldrive", "Not in Google Drive yet", "Connect the folder to Google Drive first. Agents read it from there.") {
                    Button("Connect to Drive…") { n.add(w.info.path) }.buttonStyle(Press(.primary)).disabled(w.info.path.isEmpty)
                }
            }
        }
    }
    /// Where the agent starts: the folder around everything, or just the workspace.
    func place(_ pair: FolderPair) -> String { w.everything ? (pair.right as NSString).deletingLastPathComponent : pair.right }
    func beside(_ pair: FolderPair) -> [FolderPair] { c.pairs.filter { ($0.right as NSString).deletingLastPathComponent == place(pair) } }
    /// Synced somewhere else in Drive.
    func apart(_ pair: FolderPair) -> [FolderPair] {
        w.everything ? c.pairs.filter { $0.usesProvider && !$0.right.hasPrefix(place(pair) + "/") } : []
    }
    /// The top of My Drive can't be shared as one folder.
    func top(_ pair: FolderPair) -> Bool { w.everything && name(place(pair)) == "My Drive" }
    /// An exception that is on always stays in view, with its switch.
    func sharing(_ pair: FolderPair) -> Bool { account == 1 || c.pairs.contains { $0.allowShared == true } }
    func who(_ pair: FolderPair) -> some View {
        Block("Agent’s Google account") {
            Setting("person.crop.circle", account == 0 ? driveAccount(pair.right) : "A different account",
                account == 1 ? "The agent sees only what you share with it." : w.everything ? "The account your folders sync to."
                    : "The account this folder syncs to. The agent may be able to see the rest of that Drive too.") {
                SelectionStrip(choices: ["Same as mine", "Different"], selected: $account)
            }
        }
    }
    func allowed(_ pair: FolderPair) -> Bool {
        w.everything ? beside(pair).allSatisfy { $0.allowShared == true && $0.sharedParent == true } : pair.allowShared == true && pair.sharedParent != true
    }
    func allow(_ pair: FolderPair, _ on: Bool) {
        let all = beside(pair), folder = name(place(pair))
        // Drive shares these too, but only folders side by side can be allowed together.
        let deeper = c.pairs.filter { one in w.everything && one.right.hasPrefix(place(pair) + "/") && !all.contains { $0.id == one.id } }.map(\.title)
        if on, w.everything {
            guard confirm("Allow “\(folder)” to be shared?",
                "Anyone you share it with can read everything in it: \((all.map(\.title) + [w.library.on ? "your photo library" : "your photo library if you start it"]).joined(separator: ", ")). That includes folders you add there later."
                    + (deeper.isEmpty ? "" : "\n\nIt can also read \(deeper.joined(separator: ", ")), deeper inside. Blood Drive stops syncing \(deeper.count == 1 ? "that folder" : "those folders") while “\(folder)” is shared."),
                action: "Allow sharing everything", danger: true) else { return }
            c.share(all.map { ($0.id, "all") })
        } else if on {
            guard confirm("Allow this folder to be shared?",
                "Anyone you share it with can read everything in it. Your other folders stay protected.", action: "Allow sharing") else { return }
            c.share([(pair.id, "on")])
        } else {
            stopSharing(c, c.pairs.filter { $0.allowShared == true })
        }
    }
    func share(_ pair: FolderPair) -> some View {
        let still = c.pairs.filter { $0.allowShared == true }
        return Block("Google Drive sharing") {
            // The switch below speaks for the current choice. An exception from before must stay in view.
            if !still.isEmpty, top(pair) || !allowed(pair) {
                SharedRow(pairs: still)
                Line(inset: 48)
            }
            if top(pair) {
                Setting("exclamationmark.circle", "These folders can’t be shared together",
                    "They sit at the top of My Drive. Choose “Workspace only” in Settings, or use an agent with your own Google account.")
            } else {
                Setting("person.badge.key", "Allow sharing",
                    "Blood Drive stops syncing a folder that becomes shared. This makes an exception for “\(name(place(pair)))”" + (w.everything ? " and the \(plural(beside(pair).count, "folder")) in it." : " only.")) {
                    if c.sharingBusy { ProgressView().controlSize(.mini) }
                    Toggle("Allow sharing", isOn: Binding(get: { allowed(pair) }, set: { allow(pair, $0) }))
                        .labelsHidden().disabled(c.busy || c.loading || c.sharingBusy)
                }
                Line(inset: 48)
                Setting("folder.badge.person.crop", "Share it in Google Drive", w.everything
                    ? "After you allow it, share “\(name(place(pair)))” with the agent’s account as Viewer. Then share “\(name(pair.right))” inside it as Editor, so it can save results. Keep General access on Restricted."
                    : "After you allow it, choose Share, add the agent’s account and give it Editor access so it can save results. Keep General access on Restricted.") {
                    Button("Open in Drive") { if let link { NSWorkspace.shared.open(link) } else { reveal(place(pair)) } }
                        .buttonStyle(Press(small: true))
                }
            }
        }
    }
    func prompt(_ pair: FolderPair, trial: AgentTrial) -> String {
        guard let start = drivePath(place(pair)), let workspace = drivePath(pair.right) else { return "" }
        let check = agentInstructions(start, link, shared: account == 1,
            inside: w.everything ? name(pair.right) : nil, guide: guide,
            also: account == 0 ? apart(pair).compactMap { drivePath($0.right) } : [],
            file: trial.file)
        return setupPrompt(check, cloudWorkspaceReminder(workspace, workspaceLink, shared: account == 1))
    }
    func setup(_ pair: FolderPair) -> some View {
        let away = apart(pair)
        return Block("Test connection") {
            VStack(alignment: .leading, spacing: 13) {
                Text("Check the account, then send the draft. It asks the agent to save a test file and remember your workspace for cloud projects.")
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                if w.everything, account == 1, !away.isEmpty {
                    Text("\(away.map(\.title).joined(separator: ", ")) sync\(away.count == 1 ? "s" : "") to another place in Drive, so the agent can’t see \(away.count == 1 ? "it" : "them").").note()
                }
                HStack(spacing: 8) {
                    Button("Claude") { begin(pair, .claude) }.buttonStyle(Press(.primary))
                    Button("Codex") { begin(pair, .codex) }.buttonStyle(Press())
                    Button("Copy prompt") { begin(pair, .copy) }.buttonStyle(Press())
                }.disabled(preparing)
                if !w.draftFeedback.isEmpty { Text(w.draftFeedback).note() }
            }.padding(17)
            ForEach(w.trials.filter { $0.root == w.info.path }) { trial in
                Line(inset: 48)
                if trial.arrived(in: w.info) {
                    Setting("checkmark.circle", "\(trial.agent) test file received", trial.file) {
                        Button("Show") { reveal(w.info.path + "/" + trial.path) }.buttonStyle(Press(.flat, small: true))
                    }
                } else {
                    Setting("clock", "Waiting for \(trial.agent)", "Look for “\(trial.file)” in Results. Google Docs won’t sync.") {
                        Button("Dismiss") {
                            w.trials.removeAll { $0.id == trial.id }
                            if lastTrial?.id == trial.id { lastTrial = nil }
                        }.buttonStyle(Press(.flat, small: true))
                    }
                }
            }
        }
    }
    func begin(_ pair: FolderPair, _ target: DraftTarget) {
        guard !preparing else { return }
        preparing = true
        Task {
            defer { preparing = false }
            if w.everything {
                // If another file already has this name, use the workspace's own guide.
                guide = !(await w.topGuide()).isEmpty
                if guide { prefs.set(c.pairs.map(\.right).sorted().joined(separator: "\n"), forKey: "agentGuideFor") }
            }
            guard let current = w.projectPair(c.pairs), current.id == pair.id, current.right == pair.right else {
                w.warn("Choose an Agent Workspace in My Drive before connecting an agent.")
                return
            }
            let trial = w.setupTrial(target, reusing: lastTrial)
            let text = prompt(pair, trial: trial)
            guard !text.isEmpty else { w.warn("Check the selected Drive folder and try again."); return }
            lastTrial = trial
            w.beginTrial(trial)
            w.launch(target, prompt: text)
        }
    }
}
