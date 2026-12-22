import Foundation
import Testing
@testable import MailTheme

@Suite struct ThemeZoomTests {
    @Test func actualSizeIsTheSameTokens() {
        let tokens = ThemeTokens.light
        #expect(tokens.zoomed(1) == tokens)
        #expect(tokens.zoomed(0) == tokens && tokens.zoomed(.infinity) == tokens, "a bad level changes nothing")
    }

    @Test func typeSpacingRowsAndComponentsScale() {
        let base = ThemeTokens.light
        let big = base.zoomed(2)
        #expect(big.typeBody.size == base.typeBody.size * 2)
        #expect(big.typeBody.lineHeight == base.typeBody.lineHeight * 2)
        #expect(big.typeReader.size == base.typeReader.size * 2, "the reader's type is used by drafts and replies too")
        #expect(big.typeCaption.weight == base.typeCaption.weight && big.typeCaption.family == base.typeCaption.family)
        #expect(big.space4 == base.space4 * 2 && big.radiusMD == base.radiusMD * 2)
        #expect(big.densityDefaultRow == base.densityDefaultRow * 2 && big.rowHeight == base.rowHeight * 2)
        #expect(big.component.toolbar.height == base.component.toolbar.height * 2)
        #expect(big.component.palette.rowHeight == base.component.palette.rowHeight * 2)
        #expect(big.component.toast.height == base.component.toast.height * 2)
        #expect(big.component.sidebar.width == base.component.sidebar.width * 2)
    }

    @Test func colorsHairlinesMotionRatiosAndTheWindowStay() {
        let base = ThemeTokens.light
        let small = base.zoomed(0.8)
        #expect(small.textPrimary == base.textPrimary && small.bgWindow == base.bgWindow)
        #expect(small.borderWidthHairline == base.borderWidthHairline && small.borderWidthFocus == base.borderWidthFocus)
        #expect(small.motionEnterBase == base.motionEnterBase && small.motionToastInfo == base.motionToastInfo)
        #expect(small.component.row.senderPct == base.component.row.senderPct)
        #expect(small.component.palette.topRatio == base.component.palette.topRatio)
        #expect(small.component.modal.enterScale == base.component.modal.enterScale)
        #expect(small.component.window == base.component.window)
        #expect(small.readerMaxImageWidth == base.readerMaxImageWidth, "the email's own CSS is zoomed as a page")
    }

    @Test func theResolvedThemeKeepsItsIdentity() {
        let theme = ResolvedTheme.dark
        let zoomed = theme.zoomed(1.25)
        #expect(zoomed.themeID == theme.themeID && zoomed.appearance == theme.appearance)
        #expect(zoomed.accentID == theme.accentID && zoomed.emailColors == theme.emailColors)
        #expect(zoomed.tokens == theme.tokens.zoomed(1.25))
        #expect(theme.zoomed(1) == theme)
    }
}
