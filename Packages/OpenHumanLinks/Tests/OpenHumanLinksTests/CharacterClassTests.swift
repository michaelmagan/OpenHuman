import Testing
@testable import OpenHumanLinks

@Suite struct CharacterClassTests {
    static let alphanumerics = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    static let probes: [Character] = (32..<127).map { Character(Unicode.Scalar(UInt8($0))) }
        + ["é", "ß", "😀", "\u{00A0}", "\u{2028}", "Ａ", "１"]

    private func accepts<T>(_ check: (String) throws -> T, _ input: String) -> Bool {
        (try? check(input)) != nil
    }

    @Test func idsAcceptExactlyLettersDigitsUnderscoreAndDash() {
        let allowed = Set(Self.alphanumerics + "_-")
        for c in Self.probes {
            #expect(accepts(MailLinkParser.validatedID, "a\(c)") == allowed.contains(c), "\(c)")
        }
        #expect(accepts(MailLinkParser.validatedID, String(repeating: "a", count: 64)))
        #expect(!accepts(MailLinkParser.validatedID, String(repeating: "a", count: 65)))
        #expect(!accepts(MailLinkParser.validatedID, ""))
    }

    @Test func settingsIDsAlsoAcceptDotsAndNeedALetter() {
        let allowed = Set(Self.alphanumerics + "._-")
        for c in Self.probes {
            #expect(accepts(MailLinkParser.settingsID, "a\(c)") == allowed.contains(c), "\(c)")
        }
        #expect(!accepts(MailLinkParser.settingsID, "1.2-3"))
    }

    @Test func accountRefsAlsoAcceptPlusAndAt() {
        let allowed = Set(Self.alphanumerics + "._+@-")
        for c in Self.probes {
            #expect(accepts(MailLinkParser.accountRef, "a\(c)") == allowed.contains(c), "\(c)")
        }
        #expect(!accepts(MailLinkParser.accountRef, "._+@-"))
    }

    @Test func addressesRejectStructuralCharactersAndControls() {
        let forbidden = Set("<>()[],;:\"\\ ")
        for c in Self.probes where c != "@" {
            #expect(MailLinkParser.isPlausibleAddress("a\(c)b@example.com") == !forbidden.contains(c), "\(c)")
        }
        #expect(!MailLinkParser.isPlausibleAddress("a\u{0007}b@example.com"))
    }
}
