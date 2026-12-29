import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct Brand: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: .init(x: 12, y: 0.5))
        p.addCurve(to: .init(x: 21, y: 14), control1: .init(x: 14.8, y: 4.4), control2: .init(x: 21, y: 8.6))
        p.addCurve(to: .init(x: 12, y: 23.1), control1: .init(x: 21, y: 19), control2: .init(x: 17, y: 23.1))
        p.addCurve(to: .init(x: 3, y: 14), control1: .init(x: 7, y: 23.1), control2: .init(x: 3, y: 19))
        p.addCurve(to: .init(x: 12, y: 0.5), control1: .init(x: 3, y: 8.6), control2: .init(x: 9.2, y: 4.4))
        p.closeSubpath()
        p.move(to: .init(x: 6.9, y: 11.6))
        p.addQuadCurve(to: .init(x: 7.9, y: 10.6), control: .init(x: 6.9, y: 10.6))
        p.addLine(to: .init(x: 10.5, y: 10.6))
        p.addLine(to: .init(x: 12, y: 12.1))
        p.addLine(to: .init(x: 16.1, y: 12.1))
        p.addQuadCurve(to: .init(x: 17.1, y: 13.1), control: .init(x: 17.1, y: 12.1))
        p.addLine(to: .init(x: 17.1, y: 17.1))
        p.addQuadCurve(to: .init(x: 16.1, y: 18.1), control: .init(x: 17.1, y: 18.1))
        p.addLine(to: .init(x: 7.9, y: 18.1))
        p.addQuadCurve(to: .init(x: 6.9, y: 17.1), control: .init(x: 6.9, y: 18.1))
        p.closeSubpath()
        return p.applying(
            CGAffineTransform(translationX: r.minX, y: r.minY).scaledBy(x: r.width / 24, y: r.height / 24))
    }
}
struct Logo: View {
    var size: CGFloat = 22
    var body: some View {
        Brand().fill(Ink.text, style: FillStyle(eoFill: true)).frame(width: size, height: size).accessibilityHidden(
            true)
    }
}
struct DriveWindow: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    @LocalState private var hovering = false
    var body: some View {
        HStack(spacing: 0) {
            NavigationRail().frame(width: 211)
            VStack(spacing: 0) {
                if !c.message.isEmpty {
                    HStack(spacing: 10) {
                        Symbol("exclamationmark.circle", 15, Ink.caution)
                        Text(c.message).note().fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        Spacer(minLength: 0)
                        TinyButton("xmark", "Dismiss") { c.message = "" }
                    }.padding(.horizontal, 14).padding(.vertical, 7).background(Ink.group)
                    Line()
                }
                destination.id(n.page)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Ink.pane)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Ink.text.opacity(0.075))
                )
                .padding([.leading], 0).padding([.trailing, .vertical], 8)
        }.styleRoot().background(Ink.base).ignoresSafeArea()
            .frame(minWidth: 790, minHeight: 555)
            .overlay {
                if hovering {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14).fill(Ink.pane.opacity(0.96))
                        RoundedRectangle(cornerRadius: 14).strokeBorder(
                            Ink.accent, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                        EmptyState("doc.viewfinder", "Drop a file to check it", "Nothing will be sent or moved.")
                    }.padding(14).allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $hovering) { n.drop($0) }
    }
    @ViewBuilder var destination: some View {
        switch n.page {
        case .folders: Folders()
        case .detail(let id): PairDetails(id: id)
        case .inspect: Inspector()
        case .review: Review()
        case .recovery: Recovery()
        case .activity: Activity()
        case .add: PairSetup()
        case .backups: Backups()
        case .settings: Preferences()
        case .workspace: WorkspacePage()
        case .connect: ConnectPage()
        case .help: HelpPage()
        }
    }
}
struct NavigationRail: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var b: RelayModel
    @EnvironmentObject var w: WorkspaceModel
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Spacer()
                Logo(size: 17)
                Text("Blood Drive").font(.system(size: 13, weight: .semibold))
            }.padding(.horizontal, 9).frame(height: 44)
            link(.workspace, "square.stack", "Projects", count: w.news, busy: w.busy)
            link(.folders, "folder", "Folders", count: c.reviewCount, busy: b.busy)
            Spacer(minLength: 16)
            link(.settings, "gearshape", "Settings")
            Line().padding(.bottom, 6)
            HStack(spacing: 6) {
                Circle().fill(c.tint).frame(width: 7, height: 7)
                Text(c.shortLine).font(Ink.foot).lineLimit(1).truncationMode(.tail).help(c.shortStatus)
                Spacer(minLength: 1)
                if !c.pairs.isEmpty {
                    TinyButton(c.paused ? "play" : "pause", c.paused ? "Resume sync" : "Pause two-way sync") {
                        n.togglePause(c)
                    }
                }
            }.padding(.leading, 9).padding(.bottom, 14)
        }.padding(.horizontal, 10).disabled(n.working)
    }
    func link(_ dest: Route, _ icon: String, _ title: String, count: Int = 0, busy: Bool = false) -> some View {
        let selected = n.page.section == dest
        return Button {
            n.go(dest)
        } label: {
            HStack(spacing: 10) {
                Symbol(icon, 15, selected ? Ink.accent : Ink.soft)
                Text(title).font(selected ? Ink.label : Ink.body).foregroundStyle(selected ? Ink.text : Ink.muted).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                if count > 0 {
                    Text(count.formatted()).font(Ink.foot.weight(.semibold)).foregroundStyle(Ink.caution).padding(
                        .horizontal, 6
                    ).padding(.vertical, 1).background(
                        Ink.caution.opacity(0.1), in: RoundedRectangle(cornerRadius: 5)).fixedSize()
                }
                if busy { ProgressView().controlSize(.mini) }
            }.frame(height: 34).padding(.horizontal, 10).background(
                selected ? Ink.active : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(RowPress(radius: 8)).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
var releaseVersion: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.11.0"
}

struct StatusMenu: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var b: RelayModel
    @EnvironmentObject var w: WorkspaceModel
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Logo(size: 20)
                Text("Blood Drive").font(.system(size: 15, weight: .semibold))
                Spacer()
                TinyButton("power", "Quit Blood Drive") { NSApp.terminate(nil) }
            }.padding(.horizontal, 12).padding(.vertical, 9)
            Line()
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Circle().fill(c.tint).frame(width: 8, height: 8)
                    Text(c.shortLine).font(Ink.label)
                    Spacer()
                    if c.busy { ProgressView().controlSize(.mini) }
                }
                if c.paused && c.busy {
                    Text("Pausing after this check").note()
                } else if c.paused {
                    Text(n.resumeTime.map { "Resumes " + stamp($0) } ?? "Google Drive can finish existing uploads.").note()
                } else if c.pairs.isEmpty && !c.loading {
                    Text("Choose what goes to My Drive.").note()
                } else if c.offline && c.pairs.contains(where: { $0.usesProvider }) {
                    Text("Drive checks resume when you reconnect.").note()
                } else if let date = c.oldestComparison {
                    let active = c.pairs.filter { !$0.paused }.count
                    Text(plural(active, "folder") + " checked since " + stamp(date, concise: true)).note()
                } else if !c.loading && c.pairs.contains(where: { !$0.paused }) {
                    Text("Waiting for folder checks").note()
                }
                if b.busy { Text("Separate backup in progress").note() }
            }.padding(.horizontal, 17).padding(.vertical, 13)
            if let d = c.decisions.first, d.timed {
                VStack(alignment: .leading, spacing: 9) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(d.pair.title + " / " + d.row.name).font(Ink.small.weight(.medium))
                            .lineLimit(1).truncationMode(.middle).help(d.row.name)
                        Text("\(d.side) copy may be removed after \(d.time).").note()
                    }
                    HStack {
                        Button(c.holding.contains(d.pair.id) ? "Requesting hold…" : "Hold removal") {
                            d.act("hold", with: c)
                        }.buttonStyle(Press(.primary, small: true)).disabled(
                            c.holding.contains(d.pair.id) || c.loading)
                        Button("Review \(c.reviewCount)") {
                            n.review(id: d.row.id)
                            n.show?()
                        }.buttonStyle(Press(.flat, small: true))
                    }
                }.padding(11).frame(maxWidth: .infinity, alignment: .leading).background(
                    Ink.group, in: RoundedRectangle(cornerRadius: 8)
                ).padding(.horizontal, 9).padding(.bottom, 9)
            } else if c.reviewCount > 0 {
                line("tray", "Review items", "\(c.reviewCount)") {
                    n.review()
                    n.show?()
                }
            }
            if w.news > 0 {
                line("square.stack", w.fresh.isEmpty ? "An agent asked for photos" : "New from your agents", "\(w.news)") { n.open(.workspace) }
                    .padding(.bottom, 6)
            }
            Line()
            VStack(spacing: 1) {
                line("macwindow", "Open Blood Drive") { n.show?() }
                if !c.pairs.isEmpty {
                    line("arrow.clockwise", "Sync now") { c.scheduleAll() }
                        .disabled(!c.canSyncNow || n.working)
                    line(c.paused ? "play" : "pause", c.paused ? "Resume sync" : "Pause sync") {
                        n.togglePause(c)
                    }.disabled(c.loading || n.working)
                }
            }.padding(.vertical, 6)
        }.frame(width: 320).fixedSize(horizontal: true, vertical: true).background(Ink.pane).styleRoot()
            .onDrop(of: [.fileURL], isTargeted: nil) { n.drop($0, revealWindow: true) }
    }
    func line(_ icon: String, _ text: String, _ count: String = "", action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Symbol(icon, 14)
                Text(text).font(Ink.body)
                Spacer()
                if !count.isEmpty { Text(count).note() }
            }.padding(.horizontal, 11).frame(height: 34)
        }.buttonStyle(RowPress(radius: 7)).padding(.horizontal, 6)
    }
}
