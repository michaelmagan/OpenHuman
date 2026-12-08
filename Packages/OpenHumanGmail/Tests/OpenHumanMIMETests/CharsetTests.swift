import Foundation
import Testing
@testable import OpenHumanMIME

@Suite struct CharsetTests {
    private func roundTrip(_ text: String, _ encoding: String.Encoding, label: String,
                           sourceLocation: SourceLocation = #_sourceLocation) {
        guard let data = text.data(using: encoding) else { Issue.record("cannot encode \(label)", sourceLocation: sourceLocation); return }
        let r = CharsetDecoder.decode(data, declaredCharset: label)
        #expect(r.text == text && r.warning == nil, "\(label): \(r)", sourceLocation: sourceLocation)
    }

    @Test func vectors() {
        roundTrip("Grüße café", .utf8, label: "UTF-8")
        roundTrip("Grüße café", .isoLatin1, label: "iso-8859-1")
        roundTrip("Grüße café", .isoLatin1, label: "latin1")
        roundTrip("zażółć gęślą", .isoLatin2, label: "ISO-8859-2")
        roundTrip("zażółć gęślą", .windowsCP1250, label: "windows-1250")
        roundTrip("Привет мир", .windowsCP1251, label: "windows-1251")
        roundTrip("Γειά σου", .windowsCP1253, label: "windows-1253")
        roundTrip("İstanbul ğış", .windowsCP1254, label: "windows-1254")
        roundTrip("“quoted” – €", .windowsCP1252, label: "cp1252")
        roundTrip("こんにちは世界", .shiftJIS, label: "Shift_JIS")
        roundTrip("こんにちは世界", .shiftJIS, label: "x-sjis")
        roundTrip("こんにちは世界", .japaneseEUC, label: "EUC-JP")
        roundTrip("こんにちは世界", .iso2022JP, label: "ISO-2022-JP")
        roundTrip("héllo wörld", .utf16, label: "utf-16")
        roundTrip("héllo wörld", .utf16LittleEndian, label: "utf-16le")
        roundTrip("héllo wörld", .utf16BigEndian, label: "utf-16be")
        roundTrip("héllo", .macOSRoman, label: "macintosh")
        roundTrip("plain ascii", .ascii, label: "us-ascii")
        #if canImport(Darwin)
        roundTrip("你好，世界", CharsetDecoder.encoding(for: "gb18030")!, label: "gb2312")
        roundTrip("你好，世界", CharsetDecoder.encoding(for: "gb18030")!, label: "GB18030")
        roundTrip("你好，世界", CharsetDecoder.encoding(for: "big5")!, label: "big5")
        roundTrip("안녕하세요", CharsetDecoder.encoding(for: "euc-kr")!, label: "euc-kr")
        roundTrip("안녕하세요", CharsetDecoder.encoding(for: "euc-kr")!, label: "ks_c_5601-1987")
        roundTrip("Привет мир", CharsetDecoder.encoding(for: "koi8-r")!, label: "koi8-r")
        #endif
    }

    @Test func literalBytes() {
        #expect(CharsetDecoder.decode(Data([0x80, 0x93, 0x94]), declaredCharset: "windows-1252").text == "€“”")
        #expect(CharsetDecoder.decode(Data([0xE9]), declaredCharset: "ISO-8859-1").text == "é")
        #expect(CharsetDecoder.decode(Data([0xC3, 0xA9]), declaredCharset: "'utf-8'").text == "é")
    }

    @Test func mislabeledInput() {
        #expect(CharsetDecoder.decode(Data("é".utf8), declaredCharset: "us-ascii").text == "é")
        let r = CharsetDecoder.decode(Data([0x63, 0x61, 0x66, 0xE9]), declaredCharset: "utf-8")
        #expect(r.text == "café" && r.warning?.contains("windows-1252") == true)
        #expect(CharsetDecoder.decode(Data("é".utf8), declaredCharset: "klingon").text == "é")
        #expect(CharsetDecoder.decode(Data([0xE9]), declaredCharset: "klingon").text == "é")
        #expect(!CharsetDecoder.decode(Data([0x81, 0x8D, 0x8F, 0x90, 0x9D]), declaredCharset: nil).text.isEmpty)
        #expect(CharsetDecoder.decode(Data([0x61, 0xE2, 0x82]), declaredCharset: "utf-8").warning != nil)
    }

    @Test func utf8UnderAWesternLabelDecodesAsUTF8() {
        let text = "It\u{2019}s \u{201C}done\u{201D} \u{2013} caf\u{E9}, \u{C1}lvaro \u{2026} 5\u{A0}\u{20AC}"
        for label in ["windows-1252", "Windows-1252", "cp1252", "\"windows-1252\"", "iso-8859-1", "ISO-8859-1", "latin1",
                      "iso_8859-1", "iso-8859-15", "latin9"] {
            let r = CharsetDecoder.decode(Data(text.utf8), declaredCharset: label)
            #expect(r.text == text, "\(label)")
            #expect(r.warning?.hasSuffix("with utf-8 bytes; used utf-8") == true, "\(label): \(r)")
        }
        #expect(CharsetDecoder.decode(Data(text.utf8), declaredCharset: "us-ascii").text == text)
        let withMark = Data([0xEF, 0xBB, 0xBF]) + Data("it\u{2019}s".utf8)
        #expect(CharsetDecoder.decode(withMark, declaredCharset: "windows-1252").text == "it\u{2019}s")
    }

    @Test func genuineWesternBytesKeepTheirLabel() throws {
        let samples = ["It\u{2019}s \u{201C}done\u{201D} \u{2013} caf\u{E9}", "Gr\u{FC}\u{DF}e aus Z\u{FC}rich",
                       "se\u{F1}or \u{BF}qu\u{E9}?", "\u{A3}20 or \u{20AC}5", "\u{A9}2026 \u{BD} price",
                       "d\u{E9}j\u{E0} vu \u{B7} na\u{EF}ve", "\u{C5}ngstr\u{F6}m", "fa\u{E7}ade \u{2022} \u{2122}",
                       "\u{C9}t\u{E9} \u{E0} Qu\u{E9}bec", "plain ascii"]
        for sample in samples {
            let cp1252 = try #require(sample.data(using: .windowsCP1252))
            let r = CharsetDecoder.decode(cp1252, declaredCharset: "windows-1252")
            #expect(r.text == sample && r.warning == nil, "\(sample): \(r)")
            if let latin1 = sample.data(using: .isoLatin1) {
                let l = CharsetDecoder.decode(latin1, declaredCharset: "iso-8859-1")
                #expect(l.text == sample && l.warning == nil, "\(sample): \(l)")
            }
        }
    }

    @Test func aWesternLabelGivesWayOnlyToStrictUTF8() {
        let cases: [([UInt8], String)] = [
            ([0x69, 0x74, 0xE2, 0x80], "it\u{E2}\u{20AC}"),
            ([0xC0, 0xAF], "\u{C0}\u{AF}"),
            ([0xED, 0xA0, 0x80], "\u{ED}\u{A0}\u{20AC}"),
            ([0xC2, 0x92], "\u{C2}\u{2019}"),
            ([0xE2, 0x80, 0x99, 0x20, 0x92], "\u{E2}\u{20AC}\u{2122} \u{2019}"),
        ]
        for (bytes, expected) in cases {
            let r = CharsetDecoder.decode(Data(bytes), declaredCharset: "windows-1252")
            #expect(r.text == expected && r.warning == nil, "cut-off, overlong, surrogate, C1 or mixed \(bytes): \(r)")
        }
    }

    @Test func encodedWordsUnderAWesternLabelOrSplitAcrossWords() {
        #expect(HeaderDecoder.decode("=?windows-1252?Q?It=E2=80=99s_ready?=") == "It\u{2019}s ready")
        #expect(HeaderDecoder.decode("=?Windows-1252?Q?It=92s_ready?=") == "It\u{2019}s ready")
        #expect(HeaderDecoder.decode("=?iso-8859-1?Q?Jos=C3=A9?= <jose@example.com>") == "Jos\u{E9} <jose@example.com>")
        #expect(HeaderDecoder.decode("=?UTF-8?Q?It=E2=80?= =?utf-8?Q?=99s?=") == "It\u{2019}s")
        #expect(HeaderDecoder.decode("=?windows-1252?Q?It=E2?=\r\n =?windows-1252?Q?=80=99s?=") == "It\u{2019}s")
        #expect(HeaderDecoder.decode("=?windows-1252?Q?It=E2?=\n\t=?windows-1252?Q?=80=99s?=") == "It\u{2019}s")
        #expect(HeaderDecoder.decode("=?windows-1252?Q?It=E2?=\r\n\t =?windows-1252?Q?=80=99s?=") == "It\u{2019}s")
        #expect(HeaderDecoder.decode("Re: =?windows-1252?Q?caf=E9?=\r\n and\r\n\tmore") == "Re: caf\u{E9} and\tmore")
        #expect(HeaderDecoder.decode("=?windows-1252?Q?caf=E9?=\r\nnext") == "caf\u{E9} next")
        #expect(HeaderDecoder.decode("=?iso-8859-1?Q?caf=E9?= =?UTF-8?Q?_=E2=80=94_ok?=") == "caf\u{E9} \u{2014} ok")
        #expect(HeaderDecoder.decode("Re: =?windows-1252?Q?caf=E9?= and =?windows-1252?Q?cr=E8me?=")
                == "Re: caf\u{E9} and cr\u{E8}me")
    }

    @Test func hostileLabelsAndBytes() {
        var rng = SeededGenerator(seed: 7)
        let labels: [String?] = [nil, "", " ", "*", "utf-8*en", String(repeating: "x", count: 100_000), "\u{0}", "utf\u{0}8",
                                 "utf-16", "utf-32", "iso-2022-jp", "windows-31j", "ibm037", "x-mac-japanese"]
        for label in labels {
            for _ in 0..<20 {
                let n = Int.random(in: 0..<300, using: &rng)
                let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
                _ = CharsetDecoder.decode(data, declaredCharset: label)
            }
        }
    }

    @Test func encodedWordCharsets() {
        let jp = "日本語".data(using: .shiftJIS)!.base64EncodedString()
        #expect(HeaderDecoder.decode("=?Shift_JIS?B?\(jp)?=") == "日本語")
        #expect(HeaderDecoder.decode("=?utf-8?q?a_b?= =?utf-8?q?=C3=A9?=") == "a bé")
        #expect(HeaderDecoder.decode("=?bogus?B?!!!?=") == "=?bogus?B?!!!?=")
    }
}
