import SwiftUI

/// Navigation bar, Close button and window background shared by the picker sheets.
struct PickerChrome<Content: View, Trailing: View>: View {
    let title: String
    let trailing: Trailing
    let content: Content
    let onClose: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    init(title: String, onClose: @escaping () -> Void = {}, @ViewBuilder trailing: () -> Trailing,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.onClose = onClose
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        NavigationStack {
            content
                .background(theme.window.ignoresSafeArea())
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            onClose()
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) { trailing }
                }
        }
    }
}

extension PickerChrome where Trailing == EmptyView {
    init(title: String, onClose: @escaping () -> Void = {}, @ViewBuilder content: () -> Content) {
        self.init(title: title, onClose: onClose, trailing: { EmptyView() }, content: content)
    }
}

/// A grouped list row with a hairline below, used by the time and actions lists.
struct PickerRowSeparator: View {
    @Environment(\.touch) private var theme

    var body: some View {
        Rectangle().fill(theme.hairline).frame(height: theme.tokens.borderWidthHairline)
            .padding(.leading, theme.tokens.space5)
    }
}
