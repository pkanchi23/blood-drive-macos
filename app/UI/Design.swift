import AppKit
import SwiftUI

// Shared macOS surfaces and type. A raised content pane sits inside a quiet sidebar.
enum Ink {
    static func tone(_ a: Int, _ b: Int) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? b : a
                return NSColor(
                    srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
            })
    }
    static let base = tone(0xf8f8f8, 0x101010)
    static let pane = tone(0xffffff, 0x171717)
    static let group = tone(0xf7f7f7, 0x232323)
    static let active = tone(0xe5e5e5, 0x303030)
    static let hover = tone(0xeeeeee, 0x292929)
    static let text = tone(0x181818, 0xf4f4f4)
    static let muted = tone(0x606060, 0xb4b4b4)
    static let soft = tone(0x717171, 0xa2a2a2)
    static let rule = tone(0xe9e9e9, 0x333333)
    static let stroke = tone(0xe1e1e1, 0x383838)
    static let button = tone(0xffffff, 0x383838)
    static let accent = tone(0x414cca, 0xabb5ff)
    static let good = tone(0x22714c, 0x7bcfa3)
    static let caution = tone(0x96500c, 0xf6b965)
    static let bad = tone(0xb92937, 0xff838b)
    static let small = Font.system(size: 12.5)
    static let body = Font.system(size: 14)
    static let label = Font.system(size: 14, weight: .medium)
    static let head = Font.system(size: 19, weight: .semibold)
    static let foot = Font.system(size: 12)
    static let radius: CGFloat = 10
}
enum ActionLook { case primary, secondary, flat, danger }
struct Press: ButtonStyle {
    var kind: ActionLook = .secondary
    var small = false
    @Environment(\.isEnabled) private var enabled
    @LocalState private var over = false
    init(_ kind: ActionLook = .secondary, small: Bool = false) {
        self.kind = kind
        self.small = small
    }
    func makeBody(configuration: Configuration) -> some View {
        let solid = kind == .primary || kind == .danger
        let shape = RoundedRectangle(cornerRadius: small ? 6 : 8, style: .continuous)
        let fill =
            solid
            ? (kind == .danger ? Ink.bad : Ink.text)
            : (kind == .flat ? (over ? Ink.active : Color.clear) : Ink.button)
        return configuration.label
            .font(.system(size: small ? 12.5 : 13.5, weight: .medium))
            .lineLimit(1).fixedSize()
            .foregroundStyle(solid ? Ink.pane : kind == .flat && !over ? Ink.muted : Ink.text)
            .padding(.horizontal, small ? 9 : 12).frame(height: small ? 26 : 31)
            .background(fill, in: shape)
            .overlay {
                if kind == .secondary { shape.strokeBorder(Ink.text.opacity(over ? 0.21 : 0.11), lineWidth: 1) }
            }
            .shadow(color: kind == .flat ? .clear : Color.black.opacity(0.06), radius: 1, y: 1)
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.65 : over && solid ? 0.86 : 1)
            .contentShape(shape).onHover { over = $0 }
    }
}
struct RowPress: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    @LocalState private var over = false
    var radius: CGFloat = 0
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle())
            .background(
                configuration.isPressed ? Ink.active : over && enabled ? Ink.hover : Color.clear,
                in: RoundedRectangle(cornerRadius: radius)
            )
            .opacity(enabled ? 1 : 0.5).onHover { over = $0 }
    }
}
struct Symbol: View {
    let icon: String, size: CGFloat, tint: Color
    init(_ icon: String, _ size: CGFloat = 15, _ tint: Color = Ink.muted) {
        self.icon = icon
        self.size = size
        self.tint = tint
    }
    var body: some View {
        Image(systemName: icon).font(.system(size: size, weight: .regular)).foregroundStyle(tint).frame(
            width: size + 3, height: size + 3
        ).accessibilityHidden(true)
    }
}
struct TinyButton: View {
    let icon: String, title: String, press: () -> Void
    init(_ icon: String, _ title: String, action: @escaping () -> Void) {
        self.icon = icon
        self.title = title
        self.press = action
    }
    var body: some View {
        Button(action: press) { Symbol(icon, 15).frame(width: 30, height: 30) }
            .buttonStyle(RowPress(radius: 7)).help(title).accessibilityLabel(title)
    }
}
struct Line: View {
    var inset: CGFloat = 0
    var body: some View {
        Rectangle().fill(Ink.rule).frame(height: 1).padding(.leading, inset).accessibilityHidden(true)
    }
}
struct Well<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Ink.radius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) { content() }.frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.group).clipShape(shape).overlay(
                shape.strokeBorder(Ink.text.opacity(0.045), lineWidth: 1))
    }
}
struct Heading<Trailing: View>: View {
    var title: String
    @ViewBuilder var trailing: () -> Trailing
    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.trailing = trailing
    }
    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(Ink.label).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            trailing()
        }
        .frame(minHeight: 22).padding(.horizontal, 2)
    }
}
extension Heading where Trailing == EmptyView { init(_ title: String) { self.init(title) { EmptyView() } } }
struct Block<Content: View>: View {
    var title: String
    @ViewBuilder var content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Heading(title)
            Well { content() }
        }
    }
}
struct Setting<Value: View>: View {
    var icon: String, title: String, detail: String
    @ViewBuilder var value: () -> Value
    init(_ icon: String, _ title: String, _ detail: String = "", @ViewBuilder value: @escaping () -> Value) {
        self.icon = icon
        self.title = title
        self.detail = detail
        self.value = value
    }
    var body: some View {
        HStack(spacing: 13) {
            if !icon.isEmpty { Symbol(icon, 15, Ink.soft) }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Ink.label).fixedSize(horizontal: false, vertical: true)
                if !detail.isEmpty { Text(detail).note().fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 2)
            value()
        }.padding(.horizontal, 17).padding(.vertical, 12).frame(minHeight: 51)
    }
}
extension Setting where Value == EmptyView {
    init(_ icon: String, _ title: String, _ detail: String = "") { self.init(icon, title, detail) { EmptyView() } }
}
struct Page<Trailing: View, Content: View>: View {
    var title: String, back: (() -> Void)?
    @ViewBuilder var actions: () -> Trailing
    @ViewBuilder var content: () -> Content
    init(
        _ title: String, back: (() -> Void)? = nil, @ViewBuilder actions: @escaping () -> Trailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.back = back
        self.actions = actions
        self.content = content
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let back { TinyButton("chevron.left", "Back", action: back) }
                Text(title).font(Ink.head).lineLimit(1).truncationMode(.middle).help(title).accessibilityAddTraits(
                    .isHeader)
                Spacer(minLength: 4)
                actions()
            }.padding(.leading, back == nil ? 21 : 11).padding(.trailing, 18).frame(height: 60)
            Line()
            content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
extension Page where Trailing == EmptyView {
    init(_ title: String, back: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(title, back: back, actions: { EmptyView() }, content: content)
    }
}
struct Scroller<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 25) { content() }.padding(.horizontal, 21).padding(.top, 18)
                .padding(.bottom, 32).frame(maxWidth: 840, alignment: .leading).frame(maxWidth: .infinity)
        }.scrollBounceBehavior(.basedOnSize)
    }
}
struct Hint: View {
    var icon: String, title: String, text: String, tint: Color
    init(_ icon: String, _ title: String, _ text: String = "", _ tint: Color = Ink.muted) {
        self.icon = icon
        self.title = title
        self.text = text
        self.tint = tint
    }
    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Symbol(icon, 15, tint).padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Ink.label)
                if !text.isEmpty { Text(text).note().textSelection(.enabled) }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
struct EmptyState<Actions: View>: View {
    var icon: String, title: String, text: String
    @ViewBuilder var actions: () -> Actions
    init(_ icon: String, _ title: String, _ text: String, @ViewBuilder actions: @escaping () -> Actions) {
        self.icon = icon
        self.title = title
        self.text = text
        self.actions = actions
    }
    var body: some View {
        VStack(spacing: 11) {
            Symbol(icon, 32, Ink.soft).padding(.bottom, 5)
            Text(title).font(.system(size: 18, weight: .semibold))
            Text(text).font(Ink.body).foregroundStyle(Ink.muted).lineSpacing(3).frame(maxWidth: 380).fixedSize(
                horizontal: false, vertical: true)
            HStack(spacing: 10) { actions() }.padding(.top, 7)
        }.multilineTextAlignment(.center).padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
extension EmptyState where Actions == EmptyView {
    init(_ icon: String, _ title: String, _ text: String) { self.init(icon, title, text) { EmptyView() } }
}
struct SearchBar: View {
    let title: String
    @Binding var text: String
    @FocusState private var focus: Bool
    var body: some View {
        HStack(spacing: 9) {
            Symbol("magnifyingglass", 14)
            TextField(title, text: $text).textFieldStyle(.plain).font(Ink.body).focused($focus)
            if !text.isEmpty {
                Button {
                    text = ""
                    focus = true
                } label: {
                    Symbol("xmark.circle.fill", 13)
                }.buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }.padding(.horizontal, 10).frame(height: 34).background(Ink.pane, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8).strokeBorder(
                    focus ? Ink.accent.opacity(0.7) : Ink.stroke, lineWidth: 1)
            )
    }
}
extension View {
    func note() -> some View { self.font(Ink.small).foregroundStyle(Ink.muted).lineSpacing(2) }
    func styleRoot() -> some View {
        self.font(Ink.body).foregroundStyle(Ink.text).tint(Ink.accent).buttonStyle(Press()).toggleStyle(.switch)
            .controlSize(.small)
    }
}
func plural(_ n: Int, _ noun: String) -> String {
    if noun == "copy" && n != 1 { return "\(n.formatted()) copies" }
    return "\(n.formatted()) \(noun)" + (n == 1 ? "" : "s")
}
func stamp(_ seconds: Double?, concise: Bool = false) -> String {
    guard let seconds, seconds > 0, seconds.isFinite else { return "Not yet" }
    let d = Date(timeIntervalSince1970: seconds)
    if concise && Calendar.current.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
    return d.formatted(date: .abbreviated, time: concise ? .omitted : .shortened)
}
func compactTime(_ seconds: Double) -> String {
    let date = Date(timeIntervalSince1970: seconds)
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
    if calendar.isDate(date, equalTo: Date(), toGranularity: .year) {
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
    return date.formatted(date: .numeric, time: .shortened)
}
func shortPath(_ path: String) -> String {
    if let index = path.range(of: "/My Drive/"), path.contains("/Library/CloudStorage/GoogleDrive-") {
        return "My Drive/" + path[index.upperBound...]
    }
    let prefix = RelayPaths.home.path + "/"
    return path.hasPrefix(prefix) ? "~/" + String(path.dropFirst(prefix.count)) : path
}
func driveAccount(_ path: String) -> String {
    let account = path.split(separator: "/").first(where: { $0.hasPrefix("GoogleDrive-") })
    return account.map { String($0.dropFirst(12)) } ?? "Local folder"
}
func reveal(_ path: String, folder: Bool = false) {
    let url = URL(fileURLWithPath: path, isDirectory: folder)
    if folder { NSWorkspace.shared.open(url) } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}
@discardableResult func confirm(_ title: String, _ detail: String, action: String, danger: Bool = false) -> Bool {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = detail
    let cancel = a.addButton(withTitle: "Cancel")
    let yes = a.addButton(withTitle: action)
    if danger { yes.hasDestructiveAction = true }
    cancel.keyEquivalent = "\r"
    return a.runModal() == .alertSecondButtonReturn
}

// Explicitly use the property wrapper, also available with Command Line Tools alone.
typealias LocalState<Value> = SwiftUI.State<Value>
