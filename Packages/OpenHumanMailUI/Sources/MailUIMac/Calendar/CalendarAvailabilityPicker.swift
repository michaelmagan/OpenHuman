import MailFeatures
import MailTheme
import MailUI
import SwiftUI

// While free times are suggested, the day shows the offered ones; a click on an empty time offers a meeting there,
// a click on an offered time takes it out, and a drag offers or takes out the dragged stretch. Events stay on top,
// so a click on one still opens it.
struct CalendarAvailabilityPicker: View {
    @Bindable var model: CalendarSidebarModel
    let day: CalendarSidebarModel.Day
    let width: CGFloat
    let height: CGFloat
    @Environment(\.theme) private var theme
    @State private var dragged: (from: CGFloat, to: CGFloat)?

    static let clickTolerance: CGFloat = 4

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(width: width, height: height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in dragged = (value.startLocation.y, value.location.y) }
                    .onEnded { value in
                        dragged = nil
                        finish(from: value.startLocation.y, to: value.location.y)
                    })
                .accessibilityHidden(true)
            ForEach(model.offeredSpans(for: day), id: \.start) { span in offered(span) }
            if let dragged {
                let top = min(dragged.from, dragged.to), bottom = max(dragged.from, dragged.to)
                RoundedRectangle(cornerRadius: theme.radiusSM)
                    .strokeBorder(theme.textSuccess.color, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(width: width, height: max(bottom - top, 4))
                    .offset(y: top)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.dayView.offered")
    }

    private func offered(_ span: CalendarDayTimeline.Span) -> some View {
        let text = model.timeText(span.start, span.end)
        return RoundedRectangle(cornerRadius: theme.radiusSM)
            .fill(theme.textSuccess.color.opacity(0.16))
            .overlay(RoundedRectangle(cornerRadius: theme.radiusSM)
                .strokeBorder(theme.textSuccess.color.opacity(0.7), lineWidth: 1))
            .overlay(alignment: .topLeading) {
                Text(verbatim: text).themeFont(theme.typeCaption).foregroundStyle(theme.textSuccess.color)
                    .lineLimit(1).padding(.horizontal, theme.space2).padding(.top, 1)
            }
            .frame(width: width, height: max(CGFloat(span.height) * height, 12), alignment: .topLeading)
            .clipped()
            .offset(y: CGFloat(span.top) * height)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Offered time, \(text)")
            .accessibilityAction(named: "Remove") { model.toggleOffered(at: span.start) }
            .accessibilityIdentifier("calendar.dayView.offeredTime")
    }

    private func finish(from: CGFloat, to: CGFloat) {
        let start = date(at: from)
        if abs(to - from) < Self.clickTolerance {
            model.toggleOffered(at: start)
        } else {
            model.dragOffered(from: start, to: date(at: to))
        }
    }

    private func date(at y: CGFloat) -> Date {
        CalendarDayTimeline.date(at: Double(y / max(height, 1)), day: day.start, timeZone: model.timeZone)
    }
}
