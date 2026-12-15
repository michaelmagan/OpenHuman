import AppKit
import MailActions
import MailFakes
import MailFeatures
import MailModel
import MailTheme
import MailUI
import OpenHumanCore
import Testing
@testable import MailUIMac

@MainActor
@Suite(.serialized)
struct ThreadListRenderingCacheTests {
    private static let now = Date(timeIntervalSince1970: 1_791_000_000)

    private static func utcFormatting() -> ThreadRowFormatting {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        return ThreadRowFormatting(calendar: calendar, locale: Locale(identifier: "en_US"))
    }

    private static func makeRow(id: Int64, subject: String = "Quarterly review",
                                snippet: String = "Agenda attached",
                                sender: String = "Dana Ruiz", messageCount: Int = 1,
                                isUnread: Bool = true, isStarred: Bool = false,
                                lastMessageAt: Date = now) -> ThreadRow {
        ThreadRow(id: ThreadKey(account: AccountID(1), rowID: id, gmailThreadID: GmailThreadID("t\(id)")),
                  subject: subject, snippet: snippet, participantsDisplay: sender,
                  participants: [], messageCount: messageCount, unreadCount: isUnread ? 1 : 0,
                  draftCount: 0, attachmentCount: 0, isUnread: isUnread, isStarred: isStarred,
                  isImportant: false, userLabelIDs: [], lastMessageAt: lastMessageAt, sortAt: lastMessageAt)
    }

    @Test func unchangedRowConfigureSkipsRedundantWorkAndReappliesOnChangeOrReuse() {
        let style = ThreadRowStyle(theme: .light)
        let format = Self.utcFormatting()
        let day = format.calendar.ordinality(of: .day, in: .era, for: Self.now) ?? 0
        let row = Self.makeRow(id: 1, isStarred: true)
        let texts = style.texts(for: row, chips: [], format: format, location: .system(.inbox))
        let dateEntry = style.dateTextEntry(for: row, location: .system(.inbox), format: format, now: Self.now, day: day)

        let cell = ThreadRowView(style: style)
        cell.frame = NSRect(x: 0, y: 0, width: 900, height: style.rowHeight)
        cell.configure(row, texts: texts, date: dateEntry.text, dateWidth: dateEntry.width,
                       indicators: [.starred], isChecked: false)
        #expect(cell.configureApplyCount == 1)
        #expect(cell.configuredRowID == row.id)

        // Identical inputs skip rebuilding content and avoid redundant display invalidation
        cell.configure(row, texts: texts, date: dateEntry.text, dateWidth: dateEntry.width,
                       indicators: [.starred], isChecked: false)
        #expect(cell.configureApplyCount == 1)

        // Changing checked state re-applies
        cell.configure(row, texts: texts, date: dateEntry.text, dateWidth: dateEntry.width,
                       indicators: [.starred], isChecked: true)
        #expect(cell.configureApplyCount == 2)
        #expect(cell.isChecked)

        // prepareForReuse clears the cached state so the next configure always applies
        cell.prepareForReuse()
        #expect(cell.configuredRowID == nil)
        cell.configure(row, texts: texts, date: dateEntry.text, dateWidth: dateEntry.width,
                       indicators: [.starred], isChecked: true)
        #expect(cell.configureApplyCount == 3)

        // Style replacement invalidates cached configure state
        let darkStyle = ThreadRowStyle(theme: .dark)
        cell.style = darkStyle
        cell.configure(row, texts: texts, date: dateEntry.text, dateWidth: dateEntry.width,
                       indicators: [.starred], isChecked: true)
        #expect(cell.configureApplyCount == 4)

        // Placeholder transition and return to real row
        cell.configurePlaceholder(showsSkeleton: false)
        #expect(cell.isPlaceholder && cell.configuredRowID == nil)
        cell.configurePlaceholder(showsSkeleton: false)
        #expect(cell.isPlaceholder)
        cell.configure(row, texts: texts, date: dateEntry.text, dateWidth: dateEntry.width,
                       indicators: [.starred], isChecked: false)
        #expect(cell.configureApplyCount == 5)
        #expect(!cell.isPlaceholder)
    }

    @Test func dateTextCachingBucketsSameMinuteAndYesterdayAndMatchesFormatting() throws {
        let style = ThreadRowStyle(theme: .light)
        let format = Self.utcFormatting()
        let calendar = format.calendar
        let day = try #require(calendar.ordinality(of: .day, in: .era, for: Self.now))

        let todayA = try #require(calendar.date(bySettingHour: 10, minute: 42, second: 5, of: Self.now))
        let todayB = try #require(calendar.date(bySettingHour: 10, minute: 42, second: 52, of: Self.now))
        let todayNextMin = try #require(calendar.date(bySettingHour: 10, minute: 43, second: 1, of: Self.now))
        let yesterdayMorning = try #require(calendar.date(byAdding: .day, value: -1, to: todayA))
        let yesterdayEvening = try #require(calendar.date(bySettingHour: 21, minute: 15, second: 0, of: yesterdayMorning))
        let earlierSameYear = try #require(calendar.date(byAdding: .day, value: -10, to: todayA))

        let rowTodayA = Self.makeRow(id: 10, lastMessageAt: todayA)
        let rowTodayB = Self.makeRow(id: 11, lastMessageAt: todayB)
        let rowTodayNext = Self.makeRow(id: 12, lastMessageAt: todayNextMin)
        let rowYestA = Self.makeRow(id: 13, lastMessageAt: yesterdayMorning)
        let rowYestB = Self.makeRow(id: 14, lastMessageAt: yesterdayEvening)
        let rowEarlier = Self.makeRow(id: 15, lastMessageAt: earlierSameYear)

        let entryA = style.dateTextEntry(for: rowTodayA, location: .system(.inbox), format: format, now: Self.now, day: day)
        let entryB = style.dateTextEntry(for: rowTodayB, location: .system(.inbox), format: format, now: Self.now, day: day)
        #expect(entryA.text === entryB.text, "same minute today shares the cached attributed string")
        #expect(entryA.width == ceil(entryA.text.size().width))
        #expect(entryA.text.string == ThreadRowStyle.listDate(todayA, format: format, now: Self.now))
        #expect(style.dateFormatCount == 1)

        let entryNext = style.dateTextEntry(for: rowTodayNext, location: .system(.inbox), format: format, now: Self.now, day: day)
        #expect(entryNext.text.string == ThreadRowStyle.listDate(todayNextMin, format: format, now: Self.now))
        #expect(style.dateFormatCount == 2)

        let yestA = style.dateTextEntry(for: rowYestA, location: .system(.inbox), format: format, now: Self.now, day: day)
        let yestB = style.dateTextEntry(for: rowYestB, location: .system(.inbox), format: format, now: Self.now, day: day)
        #expect(yestA.text.string == "Yesterday")
        #expect(yestA.text === yestB.text, "different hours yesterday share one cached entry")
        #expect(style.dateFormatCount == 3)

        let earlier = style.dateTextEntry(for: rowEarlier, location: .system(.inbox), format: format, now: Self.now, day: day)
        #expect(earlier.text.string == ThreadRowStyle.listDate(earlierSameYear, format: format, now: Self.now))
        #expect(style.dateFormatCount == 4)

        style.forget()
        let refetched = style.dateTextEntry(for: rowTodayA, location: .system(.inbox), format: format, now: Self.now, day: day)
        #expect(refetched.text.string == entryA.text.string)
        #expect(style.dateFormatCount == 5)

        var nyCalendar = Calendar(identifier: .gregorian)
        nyCalendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        nyCalendar.locale = Locale(identifier: "en_US")
        let nyFormat = ThreadRowFormatting(calendar: nyCalendar, locale: Locale(identifier: "en_US"))
        let nyDay = try #require(nyCalendar.ordinality(of: .day, in: .era, for: Self.now))
        let nyEntry = style.dateTextEntry(for: rowTodayA, location: .system(.inbox), format: nyFormat, now: Self.now, day: nyDay)
        #expect(nyEntry.text.string == ThreadRowStyle.listDate(todayA, format: nyFormat, now: Self.now))
        #expect(nyEntry.text.string != entryA.text.string, "switching time zones invalidates cached dates")
        #expect(style.dateFormatCount == 6)
    }

    @Test func styleCachesIndicatorsActionIconsChipColorsAndLazyOnFill() throws {
        let style = ThreadRowStyle(theme: .light)
        let format = Self.utcFormatting()

        for indicator in ThreadRowIndicator.allCases {
            let first = try #require(style.indicatorImage(indicator))
            let second = try #require(style.indicatorImage(indicator))
            #expect(first === second, "indicator image for \(indicator) is cached")
        }

        let buttonA = style.actionButtonImage(symbol: "checkmark", title: "Mark done")
        let buttonB = style.actionButtonImage(symbol: "checkmark", title: "Mark done")
        #expect(buttonA === buttonB, "row action symbol image is cached")

        let chipAlpha = style.chips.image("alpha", hue: .coral, muted: false)
        let chipBeta = style.chips.image("beta", hue: .coral, muted: false)
        let chipAlphaAgain = style.chips.image("alpha", hue: .coral, muted: false)
        #expect(chipAlpha.image === chipAlphaAgain.image)
        #expect(chipAlpha.image !== chipBeta.image)
        #expect(style.chips.colorComputations == 1, "contrast color for a hue is computed once across chip titles")
        #expect(style.chips.imageRenders == 2)

        let plainRow = Self.makeRow(id: 20, snippet: "", messageCount: 1)
        let plainTexts = style.texts(for: plainRow, chips: [], format: format, location: .system(.inbox))
        #expect(style.onFill(plainTexts.sender) === plainTexts.sender, "strings without dim runs reuse the original without copying")

        let multiRow = Self.makeRow(id: 21, snippet: "Preview text", messageCount: 3)
        let multiTexts = style.texts(for: multiRow, chips: [], format: format, location: .system(.inbox))
        let lifted = style.onFill(multiTexts.sender)
        #expect(lifted !== multiTexts.sender, "strings with a dim run produce a lifted variant")
        #expect(style.onFill(multiTexts.sender) === lifted, "the lifted variant is cached")
        let countStart = (lifted.string as NSString).range(of: "(3)").location
        #expect(countStart != NSNotFound)
        #expect(lifted.attribute(.foregroundColor, at: countStart, effectiveRange: nil) as? NSColor == style.secondary)
    }

    @Test func calendarHourTextMatchesDirectFormattingAndLineHeightIsPositive() throws {
        for tzID in ["UTC", "America/New_York"] {
            let tz = try #require(TimeZone(identifier: tzID))
            let calendar = CalendarDateMentions.calendar(tz)
            let directStyle = Date.FormatStyle(timeZone: tz).hour()
            for hour in 0..<24 {
                let expectedDate = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 5, hour: hour)))
                let expected = expectedDate.formatted(directStyle)
                let first = CalendarTimeGridView.hourText(hour, timeZone: tz)
                let second = CalendarTimeGridView.hourText(hour, timeZone: tz)
                #expect(first == expected)
                #expect(second == expected)
            }
        }
        #expect(CalendarTextAreaModifier.lineHeight > 0)
    }

    @Test func menuShortcutHintsSkipsUnchangedItemsAndCleansUpCustomCenter() throws {
        let descriptors = ActionCatalog.all
        let hints = MenuShortcutHints(descriptors: descriptors)
        let center = NotificationCenter()
        hints.install(center: center)

        let menu = NSMenu(title: "Test")
        let item = NSMenuItem(title: "Mark done", action: nil, keyEquivalent: "")
        menu.addItem(item)

        hints.apply(to: menu)
        let firstAttributed = try #require(item.attributedTitle)
        #expect(firstAttributed.string.contains("Mark done\t"))

        hints.apply(to: menu)
        let secondAttributed = try #require(item.attributedTitle)
        #expect(firstAttributed === secondAttributed, "unchanged menu item keeps its attributed title without reallocating")

        weak var weakHints: MenuShortcutHints?
        autoreleasepool {
            @MainActor func installTemporary() {
                let temporary = MenuShortcutHints(descriptors: descriptors)
                temporary.install(center: center)
                weakHints = temporary
            }
            installTemporary()
        }
        #expect(weakHints == nil, "installing on a custom center does not retain MenuShortcutHints")
        center.post(name: NSMenu.didBeginTrackingNotification, object: nil)
    }

    @Test func panelsClearRetainedStateOnHideAndThreadListDeallocatesCleanly() {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = NSView(frame: NSRect(x: 40, y: 400, width: 240, height: 28))
        window.contentView?.addSubview(anchor)
        window.orderFrontRegardless()
        defer {
            window.orderOut(nil)
            window.close()
        }

        let completionPanel = CompletionPanel()
        let list = CompletionListModel()
        list.update(query: "da")
        list.receive([EmailAddress(name: "Dana Ruiz", email: "dana@example.com")], for: "da")
        completionPanel.show(list, below: anchor, theme: .light, label: "Recipients", identifier: "test.completion",
                             accessory: { _ in nil }, accept: { _ in })
        #expect(completionPanel.isVisible)
        #expect(completionPanel.hasActiveList)
        completionPanel.hide()
        #expect(!completionPanel.isVisible)
        #expect(!completionPanel.hasActiveList, "hiding releases the list model and callbacks")

        let searchPanel = SearchDropdownPanel()
        let environment = AppEnvironment.fake(corpus: .make(threadCount: 2, now: Self.now))
        let search = environment.overlays.search
        let request = SearchDropdownRequest(search: search, isPresented: true, cursor: 0, showsPreview: false,
                                            theme: .light, accept: { _ in })
        searchPanel.show(request, below: anchor)
        #expect(searchPanel.isVisible)
        #expect(searchPanel.hasActiveRequest)
        searchPanel.hide()
        #expect(!searchPanel.isVisible)
        #expect(!searchPanel.hasActiveRequest, "hiding clears the request so the hidden view stops observing SearchModel")

        weak var weakController: ThreadListViewController?
        autoreleasepool {
            @MainActor func bindTemporaryController() {
                let store = FakeMailStore(corpus: .make(threadCount: 5, now: Self.now))
                let model = ThreadListModel(data: store, location: .system(.inbox), account: AccountID(1))
                let controller = ThreadListViewController(theme: .light, zoom: ReaderPreferences(defaults: nil))
                _ = controller.view
                controller.model = model
                weakController = controller
            }
            bindTemporaryController()
        }
        #expect(weakController == nil, "ThreadListViewController deallocates cleanly with no retain cycles")
    }
}
