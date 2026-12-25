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

    @Test func utf8UnderANonWesternSingleByteLabelDecodesAsUTF8() throws {
        let polish = "Za\u{17C}\u{F3}\u{142}\u{107} g\u{119}\u{15B}l\u{105} ja\u{17A}\u{144}"
        for label in ["iso-8859-2", "ISO-8859-2", "windows-1250", "windows-1251", "koi8-r"] {
            let r = CharsetDecoder.decode(Data(polish.utf8), declaredCharset: label)
            #expect(r.text == polish, "\(label): \(r)")
            #expect(r.warning?.hasSuffix("with utf-8 bytes; used utf-8") == true, "\(label): \(r)")
        }
        let latin2Bytes = try #require(polish.data(using: .isoLatin2))
        let latin2 = CharsetDecoder.decode(latin2Bytes, declaredCharset: "iso-8859-2")
        #expect(latin2.text == polish && latin2.warning == nil, "genuine iso-8859-2 bytes keep their label: \(latin2)")
        let russian = "\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}, \u{43C}\u{438}\u{440}"
        let cp1251Bytes = try #require(russian.data(using: .windowsCP1251))
        let cp1251 = CharsetDecoder.decode(cp1251Bytes, declaredCharset: "windows-1251")
        #expect(cp1251.text == russian && cp1251.warning == nil, "\(cp1251)")
        let sjis = CharsetDecoder.decode(Data("\u{65E5}\u{672C}".utf8), declaredCharset: "shift_jis")
        #expect(sjis.warning?.contains("with utf-8 bytes") != true, "a multi-byte label is not second-guessed")
    }

    @Test func latin2CapitalsThatHappenToBeUTF8KeepTheirLabel() throws {
        for sample in ["P\u{D3}\u{141} CENY", "G\u{118}\u{15A}", "Wyprzeda\u{17C}: P\u{D3}\u{141} CENY"] {
            let bytes = try #require(sample.data(using: .isoLatin2))
            let r = CharsetDecoder.decode(bytes, declaredCharset: "iso-8859-2")
            #expect(r.text == sample && r.warning == nil, "\(sample): \(r)")
        }
        let russian = "\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}, \u{43C}\u{438}\u{440}"
        let r = CharsetDecoder.decode(Data(russian.utf8), declaredCharset: "iso-8859-2")
        #expect(r.text == russian, "Cyrillic UTF-8 away from Latin letters is still read as UTF-8: \(r)")
        let caps = "MO\u{17B}E P\u{D3}\u{141}NOC"
        #expect(CharsetDecoder.decode(Data(caps.utf8), declaredCharset: "iso-8859-2").text == caps, "U+017B is not counted")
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

    @Test func latin1AndASCIILabelsDecodeAsWindows1252() {
        let bytes: [UInt8] = [0x64, 0x6F, 0x6E, 0x92, 0x74, 0x20, 0x96, 0x20, 0x80, 0x35, 0x20, 0x93, 0x6F, 0x6B, 0x94]
        let expected = "don\u{2019}t \u{2013} \u{20AC}5 \u{201C}ok\u{201D}"
        for label in ["iso-8859-1", "ISO-8859-1", "latin1", "l1", "iso_8859-1:1987", "iso88591", "cp819", "csisolatin1"] {
            let r = CharsetDecoder.decode(Data(bytes), declaredCharset: label)
            #expect(r.text == expected && r.warning == nil, "\(label): \(r)")
        }
        for label in ["us-ascii", "ascii", "ANSI_X3.4-1968"] {
            let r = CharsetDecoder.decode(Data(bytes), declaredCharset: label)
            #expect(r.text == expected && r.warning?.hasSuffix("used windows-1252") == true, "\(label): \(r)")
        }
        let undefined = CharsetDecoder.decode(Data([0x81, 0x8D, 0x8F, 0x90, 0x9D]), declaredCharset: "iso-8859-1")
        #expect(undefined.text == "\u{81}\u{8D}\u{8F}\u{90}\u{9D}" && undefined.warning == nil)
        #expect(CharsetDecoder.normalize("Latin1") == "windows-1252")
        #expect(CharsetDecoder.normalize("iso-8859-15") == "iso-8859-15")
    }

    @Test func otherLabelsFollowTheirWHATWGEncoding() {
        #expect(CharsetDecoder.normalize("ISO-8859-9") == "windows-1254")
        let turkish = CharsetDecoder.decode(Data([0xFD, 0x92, 0xF0]), declaredCharset: "iso-8859-9")
        #expect(turkish.text == "\u{131}\u{2019}\u{11F}" && turkish.warning == nil, "\(turkish)")
        #expect(CharsetDecoder.normalize("ks_c_5601-1987") == "euc-kr")
        #expect(CharsetDecoder.normalize("GBK") == "gb18030")
        #if canImport(Darwin)
        #expect(CharsetDecoder.decode(Data([0xFD, 0x81]), declaredCharset: "iso-8859-9").text == "\u{131}\u{81}")
        for label in ["ks_c_5601-1987", "euc-kr"] {
            #expect(CharsetDecoder.decode(Data([0x8C, 0x63]), declaredCharset: label) == ("\u{B620}", nil), "\(label)")
        }
        #expect(CharsetDecoder.decode(Data([0xA1, 0x85]), declaredCharset: "tis-620").text == "\u{E01}\u{2026}")
        #endif
    }

    @Test func aStrayByteInUTF8CostsOnlyThatByte() {
        let stray = Data("It\u{2019}s ready".utf8) + Data([0xA0]) + Data(" \u{2014} caf\u{E9}".utf8)
        for label: String? in ["utf-8", "UTF8", nil, "us-ascii", "x-made-up"] {
            let r = CharsetDecoder.decode(stray, declaredCharset: label)
            #expect(r.text == "It\u{2019}s ready\u{FFFD} \u{2014} caf\u{E9}", "\(String(describing: label)): \(r)")
            #expect(r.warning?.hasSuffix("invalid utf-8 bytes replaced") == true, "\(String(describing: label)): \(r)")
        }
        let withMark = Data([0xEF, 0xBB, 0xBF, 0xC3, 0xA9, 0xFF])
        #expect(CharsetDecoder.decode(withMark, declaredCharset: "utf-8").text == "\u{E9}\u{FFFD}")
        let cutOff = CharsetDecoder.decode(Data([0xC3, 0xA9, 0x61, 0xE2, 0x82]), declaredCharset: "utf-8")
        #expect(cutOff.text == "\u{E9}a\u{FFFD}")
        let western = CharsetDecoder.decode(Data([0x64, 0xE9, 0x6A, 0xE0, 0x20, 0x92]), declaredCharset: "utf-8")
        #expect(western.text == "d\u{E9}j\u{E0} \u{2019}" && western.warning?.hasSuffix("used windows-1252") == true)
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
