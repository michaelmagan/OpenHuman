import SwiftUI

/// The page behind a grouped `Form` or `List`. Light themes paint the window white, the colour of the system's grouped
/// rows, so the page takes the sunken colour instead and the rows read as cards in every theme.
private struct PhoneGroupedForm: ViewModifier {
    @Environment(\.touch) private var theme

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(theme.sunken)
    }
}

extension View {
    func phoneGroupedForm() -> some View {
        modifier(PhoneGroupedForm())
    }
}
