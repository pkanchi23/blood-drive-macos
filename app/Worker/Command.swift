import Darwin
import Foundation

func syncCommand(_ args: [String]) throws -> Any {
    if let extra = try inspectionCommand(args) { return extra }
    guard let mode = args.first else { throw Problem("Choose an operation.") }
    if mode == "list", args.count == 1 || args == ["list", "all"] {
        return try jsonValue(pairs(includeDisabled: args.count == 2))
    }
    if mode == "setup", args.count >= 4 {
        try privateState()
        return try jsonValue(setup(args[1], args[2], Array(args.dropFirst(3))))
    }
    if mode == "link", args.count == 3 || args.count == 4 {
        try privateState()
        return try jsonValue(linkPair(args[1], args[2], args.count == 4 ? args[3] : "personal"))
    }
    if mode == "inspect", args.count == 3 { return try synchronize(makePair(args[1], args[2]), "peek") }
    guard args.count >= 2, validID(args[1]) else { throw Problem("Choose a linked folder.") }
    let tag = args[1]
    let dir = state + "/Pairs/" + tag
    if ["peek", "preview", "verify", "audit", "recovery"].contains(mode) && args.count == 2 {
        let pair = try readPair(tag)
        if mode == "recovery" { return try recoveryList(pair) }
        guard pair.enabled else { throw Problem("This pair is no longer linked.") }
        return try synchronize(pair, mode)
    }
    try privateState()
    guard try metadata(dir + "/pair.json") != nil else { throw Problem("Unknown folder.") }
    let selection = mode == "review" ? try ReviewSelection(args) : nil
    guard args.count == 2 || selection != nil || (["policy", "share", "approve", "recover"].contains(mode) && args.count == 3)
        || (mode == "restore-copy" && args.count == 4) else { throw Problem("Unexpected operation arguments.") }
    let stopping = mode == "pause" || mode == "unlink"
    if stopping { try saveData(Data(), dir + "/stop") }
    return try exclusive(dir + "/pair.lock", waiting: stopping || selection?.operation == "hold") {
        var pair = try readPair(tag)
        if mode == "restore-copy", args.count == 4 {
            return try exclusive(state + "/settings.lock") { try restoreCopy(pair, args[2], args[3]) }
        }
        guard pair.enabled else { throw Problem("This pair is no longer linked.") }
        if ["pause", "resume", "unlink"].contains(mode) {
            pair.paused = mode != "resume"
            pair.enabled = mode != "unlink"
            try savePair(pair)
            if mode == "resume" {
                let d = try openFolder(dir)
                defer { close(d) }
                if unlinkat(d, "stop", 0) != 0 && errno != ENOENT { try check(errno, "Resume pair") }
            }
            return try jsonValue(readPair(tag))
        }
        if mode == "share", args.count == 3 {
            guard ["on", "off", "all"].contains(args[2]), args[2] != "on" || isWorkspace(pair.left) else {
                throw Problem("Only the agent workspace can be shared on its own.")
            }
            // Never treat the top of My Drive as one shared folder.
            if args[2] == "all", try !under(pair.right, cloud) || DriveLocation(pair.right).parts.count < 2 {
                throw Problem("Keep synced folders inside one folder in My Drive to share them together.")
            }
            pair.allowShared = args[2] == "off" ? nil : true
            pair.sharedParent = args[2] == "all" ? true : nil
            try savePair(pair)
            return try jsonValue(readPair(tag))
        }
        if mode == "policy", args.count == 3 { return try jsonValue(changePolicy(pair, args[2])) }
        if let selection = selection, selection.operation == "hold" { return try holdSelection(pair, selection) }
        guard ["run", "receipts", "review", "approve", "recover"].contains(mode) else {
            throw Problem("Unknown operation.")
        }
        guard !pair.paused, try metadata(dir + "/stop") == nil else { throw Problem("Sync paused.") }
        if mode == "receipts" { return try refreshReceipts(pair) }
        return try synchronize(pair, mode, args.count > 2 ? args[2] : nil, selection: selection)
    }
}

@main enum RelayWorker {
    static func main() {
        umask(0o077)
        encoder.outputFormatting = [.withoutEscapingSlashes]
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard args.count >= 2 else { throw Problem("Choose sync or backup.") }
            if args[0] != "backup" { fetchOnlyWhenAsked() }
            switch args[0] {
            case "sync":
                let result = try syncCommand(Array(args.dropFirst()))
                event("result", ["data": result])
            case "workspace":
                event("result", ["data": try workspaceCommand(Array(args.dropFirst()))])
            case "backup":
                try backupCommand(Array(args.dropFirst()))
            default: throw Problem("Unrecognized operation.")
            }
        } catch {
            event("error", ["text": error.localizedDescription])
            exit(1)
        }
    }
}
