import Foundation
import MailModel
import Testing
@testable import MailFeatures

@Suite struct InviteTextDecodingTests {
    private static let utc = TimeZone(identifier: "UTC")!

    private static func invite(summary: [UInt8]) -> Data {
        var data = Data("BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:fold@example.com\r\n".utf8)
        data.append(contentsOf: Array("DTSTART:20261015T140000Z\r\nDTEND:20261015T150000Z\r\n".utf8))
        data.append(contentsOf: summary)
        data.append(contentsOf: Array("\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n".utf8))
        return data
    }

    @Test func aFoldInsideAUTF8CharacterIsJoinedBeforeDecoding() throws {
        // "SUMMARY:Réunion" folded between the two bytes of "é" (C3 A9)
        let summary: [UInt8] = Array("SUMMARY:R".utf8) + [0xC3, 0x0D, 0x0A, 0x20, 0xA9] + Array("union".utf8)
        let text = ICSParser.text(from: Self.invite(summary: summary))
        let parsed = try #require(ICSParser.parse(text, defaultZone: Self.utc))
        #expect(parsed.title == "Réunion")
    }

    @Test func aBareLineFeedFoldWithATabIsJoinedToo() {
        let data = Data([0x41, 0x0A, 0x09, 0x42, 0x0A, 0x43])
        #expect(ICSParser.text(from: data) == "AB\nC")
    }

    @Test func aWindows1252FileKeepsItsAccents() throws {
        // "SUMMARY:Café" with é as the single windows-1252 byte E9
        let summary: [UInt8] = Array("SUMMARY:Caf".utf8) + [0xE9]
        let text = ICSParser.text(from: Self.invite(summary: summary))
        let parsed = try #require(ICSParser.parse(text, defaultZone: Self.utc))
        #expect(parsed.title == "Café")
    }

    @Test func aReadThatStopsInsideTheLastCharacterStaysUTF8() {
        let data = Data(Array("SUMMARY:Réunion ".utf8) + [0xE2, 0x82])
        #expect(ICSParser.text(from: data, cappedRead: true) == "SUMMARY:Réunion ")
    }

    @Test func aWindows1252FileEndingInAnAccentKeepsIt() {
        let data = Data(Array("SUMMARY:Caf".utf8) + [0xE9])
        #expect(ICSParser.text(from: data) == "SUMMARY:Café")
    }
}
