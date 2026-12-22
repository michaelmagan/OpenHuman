import Foundation

extension ThemeTokens {
    /// The tokens at an app zoom level: every type style, spacing step, radius, row height and component size scales;
    /// colors, hairline borders, motion, opacities and ratios stay as they are. The window's own minimum and default
    /// frame stay too, so a zoom never resizes a window. The reader's email CSS is built from the unzoomed tokens and
    /// zoomed as a page instead, so this is for the app's own views only.
    public func zoomed(_ zoom: Double) -> ThemeTokens {
        guard zoom > 0, zoom.isFinite, zoom != 1 else { return self }
        var tokens = self
        func length(_ value: Double) -> Double { (value * zoom * 2).rounded() / 2 }
        func row(_ value: Double) -> Double { (value * zoom).rounded() }
        func scaleType(_ style: inout TypeStyle) {
            style.size = length(style.size)
            style.lineHeight = row(style.lineHeight)
        }

        let styles: [WritableKeyPath<ThemeTokens, TypeStyle>] = [
            \.typeDisplayLG, \.typeDisplay, \.typeSubject, \.typeTitle, \.typeHeadline, \.typeTab, \.typeTabActive,
            \.typeBody, \.typeBodyStrong, \.typePaletteInput, \.typeReader, \.typeMeta, \.typeLabel, \.typeCaption,
            \.typeKeycap, \.typeMono, \.typeTabCount, \.typePaletteRow,
        ]
        for path in styles { scaleType(&tokens[keyPath: path]) }

        let lengths: [WritableKeyPath<ThemeTokens, Double>] = [
            \.space0, \.space1, \.space2, \.space3, \.space4, \.space5, \.space6, \.space7, \.space8, \.space9, \.space10,
            \.space11, \.radiusXS, \.radiusSM, \.radiusMD, \.radiusLG, \.radiusXL, \.radiusPill,
        ]
        for path in lengths { tokens[keyPath: path] = length(tokens[keyPath: path]) }

        let rows: [WritableKeyPath<ThemeTokens, Double>] = [
            \.densityCompactRow, \.densityCompactSplitRow, \.densityDefaultRow, \.densityDefaultSplitRow,
            \.densityComfortableRow, \.densityComfortableSplitRow,
        ]
        for path in rows { tokens[keyPath: path] = row(tokens[keyPath: path]) }

        tokens.component = component.zoomed(length: length, whole: row)
        return tokens
    }
}

extension ThemeTokens.Components {
    func zoomed(length: (Double) -> Double, whole: (Double) -> Double) -> ThemeTokens.Components {
        var c = self
        c.toolbar.height = whole(toolbar.height)
        c.toolbar.paddingX = length(toolbar.paddingX)
        c.toolbar.iconSize = length(toolbar.iconSize)
        c.footer.height = whole(footer.height)
        c.tab.gap = length(tab.gap)
        c.tab.countGap = length(tab.countGap)

        c.row.paddingX = length(self.row.paddingX)
        c.row.dotGutter = length(self.row.dotGutter)
        c.row.senderMin = length(self.row.senderMin)
        c.row.senderMax = length(self.row.senderMax)
        c.row.indicatorWidth = length(self.row.indicatorWidth)
        c.row.dateWidth = length(self.row.dateWidth)
        c.row.columnGap = length(self.row.columnGap)
        c.row.cursorInsetX = length(self.row.cursorInsetX)
        c.row.cursorInsetY = length(self.row.cursorInsetY)
        c.row.cursorRadius = length(self.row.cursorRadius)
        c.row.unreadDotSize = length(self.row.unreadDotSize)
        c.row.groupHeaderHeight = whole(self.row.groupHeaderHeight)
        c.row.chipRadius = length(self.row.chipRadius)

        c.sidebar.width = whole(sidebar.width)
        c.sidebar.minWidth = whole(sidebar.minWidth)
        c.sidebar.maxWidth = whole(sidebar.maxWidth)
        c.labelSidebar.width = whole(labelSidebar.width)
        c.labelSidebar.rowHeight = whole(labelSidebar.rowHeight)
        c.labelSidebar.insetX = length(labelSidebar.insetX)
        c.labelSidebar.radius = length(labelSidebar.radius)

        c.thread.maxWidth = whole(thread.maxWidth)
        c.thread.paddingX = length(thread.paddingX)
        c.thread.collapsedRow = whole(thread.collapsedRow)
        c.thread.messageGap = length(thread.messageGap)
        c.thread.pillEnterOffset = length(thread.pillEnterOffset)
        c.avatar.size = whole(avatar.size)

        c.compose.radius = length(compose.radius)
        c.compose.padding = length(compose.padding)
        c.compose.barHeight = whole(compose.barHeight)
        c.compose.maxWidth = whole(compose.maxWidth)
        c.token.height = whole(token.height)
        c.token.radius = length(token.radius)

        c.palette.width = whole(palette.width)
        c.palette.top = whole(palette.top)
        c.palette.inputHeight = whole(palette.inputHeight)
        c.palette.rowHeight = whole(palette.rowHeight)
        c.palette.groupHeight = whole(palette.groupHeight)
        c.palette.footerHeight = whole(palette.footerHeight)
        c.palette.radius = length(palette.radius)
        c.palette.scopeHeight = whole(palette.scopeHeight)
        c.palette.scopeMaxWidth = whole(palette.scopeMaxWidth)
        c.palette.scopeRadius = length(palette.scopeRadius)
        c.palette.titleHeight = whole(palette.titleHeight)
        c.palette.cursorInset = length(palette.cursorInset)
        c.picker.width = whole(picker.width)
        c.picker.top = whole(picker.top)
        c.picker.rowHeight = whole(picker.rowHeight)

        c.popover.radius = length(popover.radius)
        c.popover.enterOffset = length(popover.enterOffset)
        c.modal.width = whole(modal.width)
        c.modal.radius = length(modal.radius)
        c.modal.padding = length(modal.padding)
        c.toast.height = whole(toast.height)
        c.toast.minWidth = whole(toast.minWidth)
        c.toast.maxWidth = whole(toast.maxWidth)
        c.toast.bottom = length(toast.bottom)
        c.toast.radius = length(toast.radius)
        c.toast.enterOffset = length(toast.enterOffset)
        c.toast.exitOffset = length(toast.exitOffset)
        c.toast.gap = length(toast.gap)
        c.toast.closeSize = length(toast.closeSize)
        c.banner.height = whole(banner.height)
        c.keycap.height = whole(keycap.height)
        c.keycap.minWidth = whole(keycap.minWidth)
        c.keycap.radius = length(keycap.radius)
        c.chipAI.height = whole(chipAI.height)
        c.chipAI.radius = length(chipAI.radius)
        c.highlight.radius = length(highlight.radius)
        c.overlay.enterOffset = length(overlay.enterOffset)
        c.skeleton.pillWidth = whole(skeleton.pillWidth)
        return c
    }
}

extension ResolvedTheme {
    /// The theme with its tokens at an app zoom level (see `ThemeTokens.zoomed`).
    public func zoomed(_ zoom: Double) -> ResolvedTheme {
        guard zoom > 0, zoom.isFinite, zoom != 1 else { return self }
        return ResolvedTheme(themeID: themeID, themeName: themeName, accentID: accentID, appearance: appearance,
                             tokens: tokens.zoomed(zoom), emailColors: emailColors, issues: issues)
    }
}
