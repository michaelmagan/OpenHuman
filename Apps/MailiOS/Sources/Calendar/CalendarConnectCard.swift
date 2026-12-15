import MailFeatures
import MailModel
import SwiftUI

/// Connect and disconnect Google Calendar, per account. Consent runs in the same in-app web sign-in the Gmail
/// sign-in uses, with the calendar's own permission and token.
struct CalendarConnectCard: View {
    let phone: PhoneMail
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    var body: some View {
        NavigationStack {
            ScrollView {
                CalendarConnectContent(phone: phone)
                    .padding(theme.tokens.space4)
            }
            .background(theme.window)
            .navigationTitle("Google Calendar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// The connect rows and their explanation; shared by the sheet, the empty calendar screen and the settings row.
struct CalendarConnectContent: View {
    let phone: PhoneMail
    @Environment(\.touch) private var theme

    var body: some View {
        let model = PhoneCalendarConnection.model(for: phone)
        VStack(alignment: .leading, spacing: theme.tokens.space4) {
            Image(systemName: "calendar.badge.plus")
                .font(.system(.largeTitle))
                .foregroundStyle(theme.accent)
                .accessibilityHidden(true)
            Text("Connect Google Calendar")
                .font(theme.headline)
                .foregroundStyle(theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(CalendarConnectRowState.signInText)
                .font(theme.snippet)
                .foregroundStyle(theme.textSecondary)
            if model.routesByAccount {
                ForEach(model.calendarInboxes) { inbox in
                    CalendarConnectRow(
                        row: CalendarConnectRowState(account: inbox.account.email, state: inbox.state,
                                                     isBusy: inbox.isBusy, error: inbox.errorMessage),
                        clientLine: model.clientLine(inbox),
                        clients: model.showsClientPicker ? model.clients : [],
                        chooseClient: { model.chooseClient($0, for: inbox) },
                        connect: { Task { await model.connect(inbox) } },
                        cancel: { model.cancel(inbox) },
                        disconnect: { Task { await model.disconnect(inbox) } })
                }
            } else if let row = model.phoneRows.first {
                CalendarConnectRow(row: row, clientLine: nil, clients: [], chooseClient: { _ in },
                                   connect: { Task { await model.setConnected(true) } },
                                   cancel: {},
                                   disconnect: { Task { await model.setConnected(false) } })
            } else {
                Text("No account here can connect a calendar.")
                    .font(theme.snippet)
                    .foregroundStyle(theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CalendarConnectRow: View {
    let row: CalendarConnectRowState
    let clientLine: String?
    let clients: [OAuthClientSummary]
    let chooseClient: (OAuthClientSummary.ID) -> Void
    let connect: () -> Void
    let cancel: () -> Void
    let disconnect: () -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space3) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: theme.tokens.space1) {
                    Text(row.account)
                        .font(theme.bodyStrong)
                        .foregroundStyle(theme.textPrimary)
                    Text(row.status)
                        .font(theme.snippet)
                        .foregroundStyle(row.phase == .needsReconnect ? theme.textWarning : theme.textSecondary)
                }
                Spacer(minLength: theme.tokens.space3)
                action
            }
            if let note = row.note {
                Text(note)
                    .font(theme.snippet)
                    .foregroundStyle(row.problem == nil ? theme.textSecondary : theme.textDanger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let clientLine {
                if clients.isEmpty {
                    Text(clientLine).font(theme.caption).foregroundStyle(theme.textTertiary)
                } else {
                    Menu {
                        ForEach(clients) { client in
                            Button("Client ending …\(client.shortID)") { chooseClient(client.id) }
                        }
                    } label: {
                        Text(clientLine).font(theme.caption)
                    }
                }
            }
        }
        .padding(theme.tokens.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.connect.row")
    }

    @ViewBuilder
    private var action: some View {
        if let title = row.connectTitle {
            Button(title, action: connect)
                .buttonStyle(.borderedProminent)
                .frame(minHeight: 44)
        } else if row.canCancel {
            HStack(spacing: theme.tokens.space2) {
                ProgressView()
                Button("Cancel", action: cancel)
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
            }
        } else if row.canDisconnect {
            Button("Turn off", role: .destructive, action: disconnect)
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
        }
    }
}

/// One line for the Calendar settings page: status of the calendar connection with a way into the connect sheet.
struct CalendarSettingsRow: View {
    let phone: PhoneMail
    @Environment(\.touch) private var theme

    var body: some View {
        let rows = PhoneCalendarConnection.model(for: phone).phoneRows
        Button { phone.presentNested(.calendarConnect) } label: {
            HStack {
                VStack(alignment: .leading, spacing: theme.tokens.space1) {
                    Text("Google Calendar").foregroundStyle(theme.textPrimary)
                    Text(summary(rows)).font(theme.snippet).foregroundStyle(theme.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(theme.textTertiary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.calendar.connect")
    }

    func summary(_ rows: [CalendarConnectRowState]) -> String {
        let connected = rows.filter(\.isConnected).count
        if rows.contains(where: { $0.phase == .needsReconnect }) { return String(localized: "Needs connecting again") }
        if connected == 0 { return String(localized: "Not connected") }
        return rows.count > 1 ? String(localized: "\(connected) of \(rows.count) connected") : String(localized: "Connected")
    }
}
