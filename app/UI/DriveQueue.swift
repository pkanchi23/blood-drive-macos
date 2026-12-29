import AppKit
import SwiftUI

/// A separate computer backup in Google Drive for desktop. These counts must
/// never be added to the pair's own changes, errors or upload confirmations.
struct DriveMirror: Decodable {
    let path: String
    var count: Int?
    var bytes: Int64?
    var excluded: String?
    var excludedCount: Int?

    var status: String {
        guard let count, let bytes else { return "Queue unavailable" }
        if count == 0 { return "No uploads queued" }
        return plural(count, "file") + "  ·  " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    var detail: String {
        guard let excluded, let excludedCount else { return "" }
        return "\(excludedCount.formatted()) in “\(excluded)”, which Blood Drive skips."
    }

    static func summary(_ rows: [DriveMirror]) -> String {
        var count = 0, size: Int64 = 0
        for row in rows {
            guard let n = row.count, let b = row.bytes, n >= 0, b >= 0,
                  n <= Int.max - count, b <= Int64.max - size else {
                return "Some counts are unavailable. Check Google Drive for desktop."
            }
            count += n
            size += b
        }
        if count == 0 { return "No uploads queued for these folders." }
        return "\(plural(count, "file")) · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) queued independently of Blood Drive."
    }
}

struct DriveQueue: View {
    let folders: [DriveMirror]
    @LocalState private var open = false
    @LocalState private var refreshing = false
    @LocalState private var revision = 0
    @LocalState private var queue: [DriveMirror]?
    private var title: String {
        let names = folders.map { name($0.path) }
        if names.count <= 3 { return "Google Drive also syncs " + ListFormatter.localizedString(byJoining: names) }
        return "Google Drive also syncs \(plural(names.count, "folders"))"
    }
    private var subtitle: String {
        guard open else { return "Its computer backup has a separate upload queue." }
        if refreshing { return "Checking the queue on this Mac…" }
        return queue.map(DriveMirror.summary) ?? "These computer backups can include files Blood Drive skips."
    }
    var body: some View {
        Well {
            Setting("square.on.square", open ? "Google Drive’s separate upload queue" : title, subtitle) {
                Button(open ? "Hide" : "Check queue") {
                    queue = nil
                    open.toggle()
                }
                    .buttonStyle(Press(.secondary, small: true))
            }
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    Line(inset: 48)
                    if let queue {
                        ForEach(queue.indices, id: \.self) { i in
                            let row = queue[i]
                            if i > 0 { Line(inset: 48) }
                            Setting("folder", shortPath(row.path), row.detail) {
                                Text(row.status).note().monospacedDigit().fixedSize()
                            }
                        }
                        if queue.isEmpty {
                            Setting("checkmark", "No overlapping Google Drive folders found")
                        }
                    } else if !refreshing {
                        Setting("questionmark.circle", "Couldn’t read Google Drive’s queue", "Check Google Drive for desktop.")
                    }
                    Line(inset: 48)
                    HStack(spacing: 12) {
                        Text("Queued sizes can include files already on this Mac. Review folders in Google Drive → Settings → Preferences.")
                            .note().fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if refreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            TinyButton("arrow.clockwise", "Refresh Google Drive queue") { revision += 1 }
                        }
                        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.drivefs") {
                            Button("Open Google Drive") {
                                NSWorkspace.shared.openApplication(at: app, configuration: .init())
                            }.buttonStyle(Press(.secondary, small: true))
                        }
                    }.padding(.horizontal, 17).padding(.vertical, 12)
                }.task(id: revision) {
                    refreshing = true
                    let rows: [DriveMirror]?
                    #if TESTING
                        rows = folders
                    #else
                        rows = try? await Bridge.request(["drive-activity", "queue"])
                    #endif
                    guard !Task.isCancelled else { return }
                    queue = rows?.sorted { ($0.count ?? -1) > ($1.count ?? -1) }
                    refreshing = false
                }
            }
        }
        #if TESTING
            .onAppear { open = folders.contains { $0.count != nil } }
        #endif
    }
}
