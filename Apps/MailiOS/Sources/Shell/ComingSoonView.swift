import SwiftUI

/// Body of a destination or settings page that is not built yet.
struct ComingSoonView: View {
    let title: String
    var message = "This comes to iPhone in a later update."
    @Environment(\.touch) private var theme

    var body: some View {
        VStack(spacing: theme.tokens.space3) {
            Image(systemName: "clock")
                .font(.system(.largeTitle))
                .foregroundStyle(theme.textTertiary)
                .accessibilityHidden(true)
            Text(title)
                .font(theme.headline)
                .foregroundStyle(theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(theme.snippet)
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(theme.tokens.space8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.window.ignoresSafeArea())
    }
}

/// A placeholder destination presented as a sheet: title bar with Close, then `ComingSoonView`.
struct ComingSoonSheet: View {
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ComingSoonView(title: title)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                }
        }
    }
}
