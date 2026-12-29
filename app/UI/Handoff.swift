import SwiftUI

/// A plain-text excerpt of the section suggested by START HERE.md. The entire
/// note is always available, including notes that use a different format.
func nextStep(in text: String) -> String? {
    let lines = text.components(separatedBy: .newlines)
    let marks = CharacterSet(charactersIn: "#* \t:")
    guard let index = lines.firstIndex(where: {
        $0.trimmingCharacters(in: marks).lowercased() == "next step"
    }) else { return nil }
    let section = lines.dropFirst(index + 1).prefix { line in
        let clean = line.trimmingCharacters(in: .whitespaces)
        return !clean.hasPrefix("#") && !(clean.hasPrefix("**") && clean.hasSuffix("**"))
    }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    return section.isEmpty ? nil : section
}

struct HandoffView: View {
    @EnvironmentObject var w: WorkspaceModel
    let project: CloudProject
    @LocalState private var note: String?
    @LocalState private var error = ""

    var body: some View {
        HandoffSheet(project: project, note: note, error: error)
            .task {
                do { note = try await w.readHandoff(project) }
                catch { self.error = error.localizedDescription }
            }
    }
}

struct HandoffSheet: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var w: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    let project: CloudProject
    let note: String?
    let error: String

    var body: some View {
        let current = w.info.includes(project)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: project.title).font(Ink.head).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: project.byline).note().lineLimit(1).truncationMode(.middle).help(name(project.path))
                }
                Spacer(minLength: 12)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(Press())
            }
            if !current {
                message("This project changed. Reopen it to see the latest handoff.")
            } else if !error.isEmpty {
                message(error)
            } else if let note {
                HandoffText(note: note)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !w.draftFeedback.isEmpty { Text(w.draftFeedback).note() }
            HStack {
                Button("Show in Finder") { reveal(w.info.path + "/" + project.path) }
                    .buttonStyle(Press(.flat, small: true))
                Spacer()
                Button("Copy prompt") { w.draft(.copy, project: project, coordinator: c) }
                    .buttonStyle(Press(small: true))
            }.disabled(!current)
        }
        .foregroundStyle(Ink.text).padding(22).frame(width: 520, height: 408).background(Ink.pane)
    }

    private func message(_ text: String) -> some View {
        Text(text).note().multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct HandoffText: View {
    let note: String
    @LocalState private var section = 0

    var body: some View {
        let next = nextStep(in: note)
        VStack(alignment: .leading, spacing: 10) {
            if next != nil {
                SelectionStrip(choices: ["Next step", "Full handoff"], selected: $section)
            }
            ScrollView {
                Text(verbatim: section == 1 ? note : next ?? note)
                    .font(Ink.body).lineSpacing(4).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(15)
            }.id(section).background(Ink.group, in: RoundedRectangle(cornerRadius: Ink.radius))
        }
    }
}
