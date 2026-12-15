import MailFeatures
import MailModel
import SwiftUI

/// The rename prompt and the delete confirmation for one of the user's own labels.
struct LabelEditPrompts: ViewModifier {
    @Binding var renaming: LabelInfo?
    @Binding var deleting: LabelInfo?
    let handler: ThreadActionHandler?
    @State private var newName = ""

    func body(content: Content) -> some View {
        content
            .alert("Rename label", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                    .autocorrectionDisabled()
                Button("Rename") {
                    if let label = renaming { handler?.renameLabel(label, to: newName) }
                    renaming = nil
                }
                Button("Cancel", role: .cancel) { renaming = nil }
            } message: {
                Text("Use / to nest it under another label.")
            }
            .onChange(of: renaming) { _, label in newName = label?.name ?? "" }
            .alert(deleting.map { LabelEditText.deleteTitle($0.name) } ?? "Delete label?",
                   isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
                Button("Delete", role: .destructive) {
                    if let label = deleting { handler?.deleteLabel(label) }
                    deleting = nil
                }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: {
                Text(LabelEditText.deleteMessage)
            }
    }
}

extension View {
    func labelEditPrompts(renaming: Binding<LabelInfo?>, deleting: Binding<LabelInfo?>,
                          handler: ThreadActionHandler?) -> some View {
        modifier(LabelEditPrompts(renaming: renaming, deleting: deleting, handler: handler))
    }
}

/// The two label actions as a context menu, for rows that stand for a label of the user's own.
struct LabelEditMenu: View {
    let label: LabelInfo
    @Binding var renaming: LabelInfo?
    @Binding var deleting: LabelInfo?

    var body: some View {
        Button { renaming = label } label: { Label("Rename", systemImage: "pencil") }
        Button(role: .destructive) { deleting = label } label: { Label("Delete", systemImage: "trash") }
    }
}
