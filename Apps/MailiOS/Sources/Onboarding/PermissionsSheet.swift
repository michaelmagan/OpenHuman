import SwiftUI

struct PermissionRows: View {
    let model: PhonePermissionsModel
    @Environment(\.touch) private var theme
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: theme.tokens.space3) {
            ForEach(model.rows) { row in
                HStack(spacing: theme.tokens.space3) {
                    Image(systemName: row.permission.symbol)
                        .font(theme.icon)
                        .foregroundStyle(theme.accent)
                        .frame(width: 32)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.permission.title).font(theme.bodyStrong).foregroundStyle(theme.textPrimary)
                        Text(row.permission.line).font(theme.snippet).foregroundStyle(theme.textSecondary)
                    }
                    Spacer(minLength: theme.tokens.space2)
                    if let title = row.actionTitle {
                        Button(title) { Task { await model.perform(row) } }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("\(title), \(row.permission.title)")
                    } else {
                        Text(row.statusText).font(theme.caption).foregroundStyle(theme.textSecondary)
                    }
                }
                .padding(theme.tokens.space4)
                .background(RoundedRectangle(cornerRadius: theme.radiusCard).fill(theme.elevated))
                .accessibilityElement(children: .combine)
            }
        }
        .task { await model.refresh() }
        .onChange(of: scenePhase) { _, phase in
            // Why: the user may have flipped a switch in Settings and come back
            if phase == .active { Task { await model.refresh() } }
        }
    }
}

struct PermissionsSheet: View {
    let phone: PhoneMail
    @State private var model: PhonePermissionsModel?
    @Environment(\.touch) private var theme

    var body: some View {
        NavigationStack {
            ScrollView {
                if let model {
                    VStack(alignment: .leading, spacing: theme.tokens.space4) {
                        Text("All optional. Nothing here stops Mail from working.")
                            .font(theme.snippet)
                            .foregroundStyle(theme.textSecondary)
                        PermissionRows(model: model)
                    }
                    .padding(theme.gutter)
                }
            }
            .background(theme.window.ignoresSafeArea())
            .navigationTitle("Permissions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { phone.dismiss(.permissions) } }
            }
        }
        .task { model = PhonePermissionsModel(port: PhoneOnboarding.permissions(for: phone)) }
    }
}
