import MailFeatures
import MailTheme
import MailUI
import SwiftUI

/// Colours for an event drawn on the agenda, the time grid or the month, from the shared calendar palette.
struct CalendarEventStyle {
    let colors: CalendarPalette.BlockColors

    init(colorIndex: Int, isDeclined: Bool, isInvited: Bool, isTentative: Bool, isPast: Bool, tokens: ThemeTokens) {
        let state = CalendarPalette.state(isSelected: false, isDeclined: isDeclined, needsAnswer: isInvited,
                                          isTentative: isTentative, isPast: isPast)
        colors = CalendarPalette.block(colorIndex, state: state, tokens: tokens)
    }

    init(_ row: PhoneCalendarPresentation.Row, tokens: ThemeTokens) {
        self.init(colorIndex: row.colorIndex, isDeclined: row.isDeclined, isInvited: row.isInvited,
                  isTentative: row.isTentative, isPast: row.isPast, tokens: tokens)
    }

    init(_ block: CalendarTimeGrid.Block, tokens: ThemeTokens) {
        self.init(colorIndex: block.colorIndex, isDeclined: block.isDeclined, isInvited: block.isInvited,
                  isTentative: block.isTentative, isPast: block.isPast, tokens: tokens)
    }

    var fill: Color { colors.fill.color }
    var text: Color { colors.text.color }
    var bar: Color { colors.bar.color }
    var border: Color? { colors.border?.color }
    var dash: [CGFloat] { colors.dashedBorder ? [4, 3] : [] }
}

extension CalendarPalette {
    /// The dot colour for a source or day marker.
    static func dot(_ index: Int, theme: TouchTheme) -> Color {
        ink(index, tokens: theme.tokens).color
    }
}
