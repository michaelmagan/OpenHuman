import Foundation
import MailFeatures
import SwiftUI

/// A searchable list of time zones: city or region words narrow it, cities that start with the text first.
struct TimeZonePicker: View {
    let title: String
    /// Zones already chosen; they show a check and, when `allowsRepeats` is off, can't be picked again.
    var chosen: Set<String> = []
    var allowsRepeats = true
    let pick: (String) -> Void
    @State private var query = ""
    @Environment(\.touch) private var theme

    static func matches(_ query: String, among identifiers: [String] = TimeZone.knownTimeZoneIdentifiers) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return identifiers.sorted() }
        return CalendarSidebarModel.zoneMatches(trimmed, among: identifiers, limit: 60)
    }

    var body: some View {
        let found = Self.matches(query)
        List {
            ForEach(found, id: \.self) { identifier in
                let isChosen = chosen.contains(identifier)
                Button { pick(identifier) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(CalendarSidebarModel.zoneCity(identifier)).foregroundStyle(theme.textPrimary)
                            Text(detail(identifier)).font(theme.caption).foregroundStyle(theme.textTertiary)
                        }
                        Spacer()
                        if isChosen { Image(systemName: "checkmark").foregroundStyle(theme.accent).accessibilityHidden(true) }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isChosen && !allowsRepeats)
                .accessibilityAddTraits(isChosen ? .isSelected : [])
            }
            if found.isEmpty {
                Text("No matching time zone").foregroundStyle(theme.textTertiary)
            }
        }
        .searchable(text: $query, prompt: "City or time zone")
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func detail(_ identifier: String) -> String {
        guard let zone = TimeZone(identifier: identifier) else { return identifier }
        let region = identifier.split(separator: "/").first.map(String.init) ?? ""
        return [region, CalendarAvailability.abbreviation(zone, at: Date())].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
