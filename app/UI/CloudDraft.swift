import AppKit
import Security

enum DraftTarget { case claude, codex, copy }

struct DraftRoute: Equatable {
    let destination: URL?
    let copiesPrompt: Bool
}

private let codexBundleID = "com.openai.codex"
private let claudeWeb = URL(string: "https://claude.ai/code")!
private let codexWeb = URL(string: "https://chatgpt.com/codex")!

/// Keep one query item even when a filename contains a plus, ampersand, or fragment.
/// A long prompt can still be pasted intact. Never shorten a path to fit a URL.
private func draftLink(_ base: String, _ prompt: String) -> URL? {
    let limit = 6000 - base.utf8.count
    let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    guard prompt.utf8.count <= limit, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        let encoded = prompt.addingPercentEncoding(withAllowedCharacters: plain), encoded.utf8.count <= limit else { return nil }
    return URL(string: base + encoded)
}

func claudeLink(_ prompt: String) -> URL? { draftLink(claudeWeb.absoluteString + "?prompt=", prompt) }
func codexCloudLink(_ prompt: String) -> URL? { draftLink("codex://cloud?prompt=", prompt) }

@MainActor enum CloudDraft {
    nonisolated static func route(_ target: DraftTarget, prompt: String, nativeAvailable: Bool) -> DraftRoute? {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        switch target {
        case .copy: return DraftRoute(destination: nil, copiesPrompt: true)
        case .claude:
            let url = claudeLink(prompt)
            return DraftRoute(destination: url ?? claudeWeb, copiesPrompt: url == nil)
        case .codex:
            let url = nativeAvailable ? codexCloudLink(prompt) : nil
            return DraftRoute(destination: url ?? codexWeb, copiesPrompt: url == nil)
        }
    }

    /// The Cloud draft route is present in this release. Older local-only links
    /// can leave the user in the wrong environment, so offer web and paste there.
    nonisolated static func supportsNativeDraft(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return false }
        let numbers = parts.compactMap { UInt($0) }
        return numbers.count == 3 && !numbers.lexicographicallyPrecedes([26, 1218, 102019])
    }

    /// A registered scheme or an app name alone cannot establish who sees the prompt.
    nonisolated static func verifiedCodex(at app: URL,
        running: [NSRunningApplication] = NSRunningApplication.runningApplications(withBundleIdentifier: codexBundleID)) -> Bool {
        let identity = #"""
        identifier "com.openai.codex" and anchor apple generic
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        and certificate leaf[subject.OU] = "2DC432GLL2"
        """#
        var requirement: SecRequirement?
        guard app.isFileURL, running.count <= 1,
            SecRequirementCreateWithString(identity as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }

        var code: SecStaticCode?
        if let active = running.first {
            // Check the running process afresh without rereading the entire app.
            guard !active.isTerminated, active.bundleURL?.standardizedFileURL == app.standardizedFileURL else { return false }
            let attributes = [kSecGuestAttributePid as String: active.processIdentifier] as CFDictionary
            var guest: SecCode?
            guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest,
                SecCodeCheckValidity(guest, [], requirement) == errSecSuccess,
                SecCodeCopyStaticCode(guest, [], &code) == errSecSuccess, !active.isTerminated else { return false }
        } else {
            guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
                SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else { return false }
        }
        var info: CFDictionary?
        guard let code, SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
            let plist = (info as? [String: Any])?[kSecCodeInfoPList as String] as? [String: Any],
            plist["CFBundleIdentifier"] as? String == codexBundleID,
            let handlers = plist["CFBundleURLTypes"] as? [[String: Any]],
            handlers.contains(where: { ($0["CFBundleURLSchemes"] as? [String])?.contains("codex") == true }),
            let version = plist["CFBundleShortVersionString"] as? String else { return false }
        return supportsNativeDraft(version)
    }

    nonisolated static func nativeApplication() -> URL? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: codexBundleID)
        let candidates = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: codexBundleID)
        return candidates.first { verifiedCodex(at: $0, running: running) }
    }

    /// Both direct routes open drafts. The user checks the account and sends.
    static func open(_ target: DraftTarget, prompt: String, feedback: @escaping (String) -> Void) {
        guard let initial = route(target, prompt: prompt, nativeAvailable: true) else {
            feedback("The prompt is empty.")
            return
        }
        Task {
            var plan = initial
            let workspace = NSWorkspace.shared
            let config = NSWorkspace.OpenConfiguration()
            config.addsToRecentItems = false
            if target == .codex, !plan.copiesPrompt, let url = plan.destination {
                if let app = await Task.detached(priority: .userInitiated, operation: { nativeApplication() }).value {
                    config.allowsRunningApplicationSubstitution = false
                    do {
                        _ = try await workspace.open([url], withApplicationAt: app, configuration: config)
                        feedback("")
                        return
                    } catch { /* Fall back to the web composer below. */ }
                }
                config.allowsRunningApplicationSubstitution = true
                plan = DraftRoute(destination: codexWeb, copiesPrompt: true)
            }

            if plan.copiesPrompt {
                let board = NSPasteboard.general
                board.clearContents()
                guard board.setString(prompt, forType: .string) else {
                    feedback("Couldn’t copy the prompt. Try again.")
                    return
                }
            }
            guard let url = plan.destination else { feedback("Copied"); return }
            do {
                _ = try await workspace.open(url, configuration: config)
                if !plan.copiesPrompt { feedback("") }
                else if target == .claude { feedback("Prompt copied. Paste it in Claude.") }
                else { feedback("Prompt copied. Choose Cloud in Codex and paste.") }
            } catch {
                feedback(plan.copiesPrompt ? "Prompt copied. Open the site and paste it." : "Couldn’t open Claude. Use Copy prompt.")
            }
        }
    }
}
