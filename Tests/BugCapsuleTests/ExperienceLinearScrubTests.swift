import Foundation
import XCTest

@testable import BugCapsule

/// D73 (QA EA-36c F-1 to F-5, F-8, T-4): the rewritten scrub rules match the patterns they replace exactly, and every
/// family QA found super-linear costs at most 10 ms CPU per value on every surface at the 1,024-unit cap. Synthetic
/// data only.
final class ExperienceLinearScrubTests: XCTestCase {
    // MARK: Differentials (same matches, ranges and groups)

    private struct Rng {
        var x: UInt64
        mutating func next() -> UInt64 {
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            return x
        }
        mutating func pick<T>(_ a: [T]) -> T { a[Int(next() % UInt64(a.count))] }
    }

    private static func same(_ a: [EaPrivacy.AuthMatch], _ b: [EaPrivacy.AuthMatch]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { NSEqualRanges($0.range, $1.range) && $0.groups == $1.groups }
    }

    static let authAlphabet = [
        "authorization", "Authorization", "AUTHORIZATION", "proxy-", "Proxy-", "x", "a", "1", "_", "\"", "'", "\\", "]", "[",
        " ", "\t", "\n", "\u{FEFF}", "\u{3000}", "\u{2028}", "\u{00A0}", ":", "=", ",", ">", "-", "=>", "->", "redacted",
        ":redacted", "REDACTED", "[REDACTED]", "REDACTED]", "/", "Bearer", "bearer ", "Basic", "token", "&", ";", "}", "=\"v\"",
        "'v'", "é", "\u{1F600}", "\u{00AD}", "\u{200B}", "\u{212A}", "\u{17F}", "abc123", "Bearer x1y2z3", ".", "~", "+",
    ]

    /// F-1, F-2: the head scanner finds exactly the old regexes' matches (ranges and every group) on 60,000 seeded
    /// strings over the units that matter, and on every BMP unit placed at each point of a head.
    func testAuthorizationScannersMatchTheRegexesD73() {
        var r = Rng(x: 0xD73F1)
        var diffs: [String] = []
        var matched = 0
        for _ in 0..<60_000 {
            var s = ""
            for _ in 0..<Int(r.next() % 9) { s += r.pick(Self.authAlphabet) }
            if r.next() % 3 == 0 { s = r.pick(["authorization", "Authorization", "proxy-authorization", "x authorization"]) + s }
            let k0 = EaPrivacy.authMatchesBefore(EaPrivacy.keyAuthorizationBefore, s), k1 = EaPrivacy.keyAuthorizationMatches(s)
            let h0 = EaPrivacy.authMatchesBefore(EaPrivacy.authHeaderBefore, s), h1 = EaPrivacy.authHeaderMatches(s)
            matched += k0.count + h0.count
            if !Self.same(k0, k1) && diffs.count < 8 { diffs.append("key " + s.debugDescription) }
            if !Self.same(h0, h1) && diffs.count < 8 { diffs.append("header " + s.debugDescription) }
        }
        let frames = [("authorization", " x"), ("authorization:", "x"), ("authorization", "=x"), ("authorization \"", "x"), ("Authorization: ", "Bearer x1y2z3w4")]
        for u in 0...0xFFFF where !(0xD800...0xDFFF).contains(u) {
            let c = String(utf16CodeUnits: [UInt16(u)], count: 1)
            for (h, t) in frames {
                for s in [h + c + t, h + c + c + t, c + h + t] {
                    if !Self.same(EaPrivacy.authMatchesBefore(EaPrivacy.keyAuthorizationBefore, s), EaPrivacy.keyAuthorizationMatches(s)) && diffs.count < 16 {
                        diffs.append(String(format: "key U+%04X ", u) + s.debugDescription)
                    }
                    if !Self.same(EaPrivacy.authMatchesBefore(EaPrivacy.authHeaderBefore, s), EaPrivacy.authHeaderMatches(s)) && diffs.count < 16 {
                        diffs.append(String(format: "header U+%04X ", u) + s.debugDescription)
                    }
                }
            }
        }
        XCTAssertGreaterThan(matched, 10_000)
        XCTAssertEqual(diffs, [])
    }

    /// F-5: `codePair` and `namedCode` without the adjacent `[ws]*[:=#]?[ws]*` runs find the same matches and groups;
    /// F-4: the strong email token accepts the same tokens. Seeded strings over the units that matter.
    func testCodeAndEmailRewritesMatchD73() {
        var r = Rng(x: 0xD73F5)
        let codeAlphabet = ["otp", "OTP", "pin", "code", "passcode", "cvv", " ", "\t", "\n", "\u{FEFF}", "\u{3000}", "\u{2028}", ":", "=", "#",
                            "is", "was", "are", " is ", "1", "12", "123", "4829", "123456789", "x", "_", "\u{212A}", "wa\u{17F}"]
        let emailAlphabet = ["a", "b", ".", "@", "-", " ", "\u{FEFF}", "\u{1F600}", "é", "..", "a.b", "@a.", "x@y.z"]
        let strongBefore = try! NSRegularExpression(pattern: EaPrivacy.strongEmailBefore)
        let strongNow = try! NSRegularExpression(pattern: EaPrivacy.strongEmail)
        var diffs: [String] = []
        var hits = 0
        for _ in 0..<60_000 {
            var s = ""
            for _ in 0..<Int(r.next() % 10) { s += r.pick(codeAlphabet) }
            for (old, new) in [(EaPrivacy.codePairBefore, EaPrivacy.codePair), (EaPrivacy.namedCodeBefore, EaPrivacy.namedCode)] {
                let a = EaPrivacy.authMatchesBefore(old, s), b = EaPrivacy.authMatchesBefore(new, s)
                hits += a.count
                if !Self.same(a, b) && diffs.count < 8 { diffs.append("code " + s.debugDescription) }
            }
            var e = ""
            for _ in 0..<Int(r.next() % 8) { e += r.pick(emailAlphabet) }
            let range = NSRange(location: 0, length: (e as NSString).length)
            if (strongBefore.firstMatch(in: e, range: range) != nil) != (strongNow.firstMatch(in: e, range: range) != nil) && diffs.count < 8 {
                diffs.append("email " + e.debugDescription)
            }
        }
        XCTAssertGreaterThan(hits, 2_000)
        XCTAssertEqual(diffs, [])
    }

    /// F-3: `markEnd` through the compressed separator run (each `\p{Cf}` run as one unit) equals `markEnd` of the run.
    func testCompressedSeparatorRunsKeepMarkEndD73() {
        var r = Rng(x: 0xD73F3)
        let units = ["\u{00AD}", "\u{FEFF}", "\u{200B}", "\u{2060}", "\u{E0020}", ":", "=", ">", "-", "=>", "->", "&#61;", "&equals;", "\\u003d", "\\x3D",
                     "\u{FF1A}", "\u{FF1D}", " ", "\"", "\u{2260}", "=\u{0338}", "&", "#", "6", "1;"]
        var diffs: [String] = []
        for _ in 0..<50_000 {
            var s = ""
            for _ in 0..<Int(r.next() % 12) { s += r.pick(units) }
            let (a, b) = EaPrivacy.markEndForTest(s)
            if a != b && diffs.count < 8 { diffs.append(s.debugDescription) }
        }
        XCTAssertEqual(diffs, [])
    }

    /// F-8: a pair is redacted the same way whatever came before it (`≠` and `=` + U+0338 are different separators;
    /// the memo is keyed by UTF-16 units).
    func testPairRedactionDoesNotDependOnAnEarlierEquivalentSeparatorD73() {
        // The last rows reuse a memo entry whose separator holds a longer Cf run than the one that filled it (F-3: the
        // compressed offset is mapped back for each head).
        for (alone, prefix) in [("pwd=\u{0338}qaMemoB1", "x\u{2260}y "), ("password\u{2260}qaMemoD1", "a=\u{0338}b "), ("pwd\u{2260}qaMemoC1", "a=\u{0338}b "),
                                ("password\u{200B}\u{200B}\u{200B}=qaMemoE1x", "pwd\u{200B}=qaMemoE0x "),
                                ("token\u{FEFF}\u{FEFF}\u{FEFF}\u{FEFF}:qaMemoF1x", "secret\u{FEFF}:qaMemoF0x "),
                                ("a\u{2060}\u{2060}=b password\u{2060}\u{2060}\u{2060}=qaMemoG1x", "c\u{2060}=d "),
                                // The secret memo is keyed by name and index together.
                                ("data[password]=qaMemoH1x", "data=plain "), ("user[token]=qaMemoI1x", "user[name]=plain ")] {
            let a = EaPrivacy.scrubText(alone)
            let b = EaPrivacy.scrubText(prefix + alone)
            XCTAssertEqual(EaPrivacy.scrubText(prefix) + a, b, alone.debugDescription)
        }
    }

    /// Outputs pinned at their EA-21n values (byte identity): the escaped-quote boundary after a pair (`quoteAhead`'s
    /// group 1) and a separator with a combining mark, alone (the memo compares UTF-16 units, never NFC forms).
    func testPinnedSeparatorAndQuoteOutputsD73() {
        let rows: [(String, String)] = [
            ("secretsecrettoken: token: \\'\u{0338}'", "secretsecrettoken: [REDACTED] \\'\u{0338}'"),
            ("&:password=token: \\\"\", ", "&:password=[REDACTED] \\\"\", "),
            ("note=token: keytoken: \\'\\\":[password]\u{00AD}'", "note=token: [REDACTED] \\'\\\":[password]\u{00AD}'"),
            ("pwd=\u{0338}qaMemoB1", "pwd=[REDACTED]"),
            ("password\u{2260}qaMemoD1", "[REDACTED]"),
            ("password=\u{0338}token: qaSecret99\\\"", "password=[REDACTED] [REDACTED]"),
        ]
        for (input, want) in rows { XCTAssertEqual(EaPrivacy.scrubText(input), want, input.debugDescription) }
    }

    /// `collapseSpaces` without a replacement per run equals the regex replacement, on seeded strings and every BMP unit.
    func testCollapseSpacesMatchesTheRegexD73() {
        var r = Rng(x: 0xD73F7)
        let units = [" ", "  ", "\t", "\n", "\u{FEFF}", "\u{180E}", "\u{200B}", "\u{00A0}", "\u{3000}", "a", "\u{00AD}", "\u{1F600}", "/", "é"]
        var diffs: [String] = []
        for _ in 0..<30_000 {
            var s = ""
            for _ in 0..<Int(r.next() % 10) { s += r.pick(units) }
            if EaPrivacy.collapseSpaces(s) != EaPrivacy.collapseSpacesBefore(s) && diffs.count < 8 { diffs.append(s.debugDescription) }
        }
        for u in 0...0xFFFF where !(0xD800...0xDFFF).contains(u) {
            let s = "a" + String(utf16CodeUnits: [UInt16(u), UInt16(u)], count: 2) + "b"
            if EaPrivacy.collapseSpaces(s) != EaPrivacy.collapseSpacesBefore(s) && diffs.count < 16 { diffs.append(String(format: "U+%04X", u)) }
        }
        XCTAssertEqual(diffs, [])
    }

    // MARK: Gates (CPU per value at the cap)

    private static func cpuMs(_ f: () -> Void) -> Double {
        let c = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        f()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - c) / 1e6
    }
    /// Best CPU time of up to five runs (one when the first is clearly under the bound).
    private static func bestMs(_ f: () -> Void) -> Double {
        var b = cpuMs(f)
        if b > 3 { for _ in 0..<4 { b = min(b, cpuMs(f)) } }
        return b
    }
    private static func value(_ head: String, _ unit: String, _ tail: String, _ n: Int = 1020) -> String {
        let k = max(1, (n - (head as NSString).length - (tail as NSString).length) / (unit as NSString).length)
        return head + String(repeating: unit, count: k) + tail
    }
    static let gateLimitMs = 10.0
    /// The screen surfaces normalize a whole route (each segment scrubbed, then a second fixed-point pass): QA EA-36c
    /// F-7, a linear residual the lead accepted at 10 to 12.7 ms. The F-3 shapes cost 7.5 to 8.8 ms there on the host
    /// (10.1 to 12.7 before) and up to 12.3 ms on a simulator at load 57 to 83, so these two surfaces get the F-7 bound.
    static let screenGateLimitMs = 15.0

    private static func surfaces() -> [(String, (String) -> Void)] {
        let r = Redactor()
        return [
            ("shared", { _ = EaPrivacy.scrubText($0, max: 256) }),
            ("label", { _ = EaNormalize.label($0, scrub: r.scrubTextAfterShared) }),
            ("prop", { _ = EaNormalize.cleanProps([("plan", .string($0))], allowlist: ["plan"], scrub: r.scrubTextAfterShared, isSensitiveKey: r.isSensitiveKey) }),
            ("elementKey", { _ = EaNormalize.elementKey("id/" + $0) }),
            ("tapCaptured", { v in
                _ = EaNormalize.capturedElement(["key": .string("id/" + v), "rawTag": .string(v), "rawRole": .string("button"), "rawLabel": .string(v)],
                                                scrub: r.scrubTextAfterShared, budget: nil)
            }),
            ("screenKey", { _ = EaNormalize.screenKey("/" + $0) }),
            ("classScreen", { _ = EaNormalize.classScreen($0) }),
        ]
    }

    /// D73 F-1 to F-5: each family QA EA-36c found (its head, run unit and tail, at 1,020 units) costs at most 10 ms CPU
    /// on every surface (EA-21n: up to 1,655 ms).
    func testSuperLinearFamiliesStayUnderTheGateD73() {
        let shapes: [(String, String, String)] = [
            ("authorization", "\u{FEFF}", "=x"), ("Proxy-Authorization", "\u{FEFF}", "=x"), ("authorization", "\u{3000}", ":x"),
            ("authorization", "\n", "!"), ("authorization", "\"", "&"), ("authorization", "'", "/"), ("authorization", "\u{FEFF} ", ""),
            ("Authorization: ", "\u{00AD}\u{FEFF}", "@"), ("authorization:", "\"", "x"), ("authorization", "\"\u{FEFF}", "=x"),
            ("a=", "\u{00AD}\u{FEFF}", "\""), ("token:", "\u{00AD}\u{FEFF}", "\""), ("word=", "\u{00AD}\u{FEFF}", "&b=c"), ("password=", "\u{00AD}\u{FEFF}", "!"),
            ("a@b", ".", "@"), ("x@", "a.", "@"), ("cvv", "\u{FEFF}", "x 123"), ("Your OTP is", "\u{FEFF}", "x 123"), ("code", " ", "x 123"),
            ("a=", "\u{00AD}\u{FEFF}", "\u{2260}x"), ("a", "\u{2260}", "x"),
        ]
        var over: [String] = []
        for (sn, f) in Self.surfaces() {
            f("warm up password=abc 4111 1111 1111 1111 a\u{00AD}b:c authorization: Bearer x")
            for (h, u, t) in shapes {
                let ms = Self.bestMs { f(Self.value(h, u, t)) }
                let limit = ["screenKey", "classScreen"].contains(sn) ? Self.screenGateLimitMs : Self.gateLimitMs
                if ms > limit { over.append(String(format: "%@ %@+%@+%@ %.1f ms", sn, h.debugDescription, u.debugDescription, t.debugDescription, ms)) }
            }
        }
        XCTAssertEqual(over, [])
    }

    /// D73: QA EA-36c's grid (every head and tail, the run units of the families it found) at 1,020 units on the
    /// shared text and element key surfaces (one value each) stays under the gate.
    func testQaGridStaysUnderTheGateD73() {
        let heads = ["", "word=", "Pay token: ", "a=", "otp", "otp ", "pin", "code", "passcode", "Your OTP is", "OTP was", "cvv",
                     "authorization", "Authorization: ", "Bearer ", "password=", "token:", "x@", "a@b", "https://u", "{\"password\":",
                     "id/", "[REDACTED]", "secret_", "verify", "mypasscode"]
        let units = ["\u{FEFF}", "\u{00AD}\u{FEFF}", "\n", "\"", "'", ".", "\u{FEFF} ", " \u{FEFF}", "\u{3000}", "[REDACTED]", ":redacted", "a@"]
        let tails = ["", "x", "&b=c", "\"", "=x", "@", " 123", "x 123", ":x", "!", "1234", "12"]
        let surf = Self.surfaces().filter { ["shared", "elementKey"].contains($0.0) }
        var over: [String] = []
        var worst = 0.0
        for (sn, f) in surf {
            f("warm up")
            for h in heads {
                for u in units {
                    for t in tails {
                        let ms = Self.bestMs { f(Self.value(h, u, t)) }
                        worst = max(worst, ms)
                        if ms > Self.gateLimitMs { over.append(String(format: "%@ %@+%@+%@ %.1f ms", sn, h.debugDescription, u.debugDescription, t.debugDescription, ms)) }
                    }
                }
            }
        }
        print(String(format: "D73 grid: %d values x %d surfaces, worst %.2f ms CPU", heads.count * units.count * tails.count, surf.count, worst))
        XCTAssertEqual(over, [])
    }

    /// D73 T-4: `Redactor.markerOnly` on a value made of markers after a pair head stays linear (the pattern before the
    /// EA-21n rewrite took 104 ms at 20 markers and doubled with each one more).
    func testRedactorMarkerOnlyIsLinearD73() {
        let r = Redactor()
        var over: [String] = []
        for lead in ["token=-", "password=(", "secret=."] {
            // Smallest first, stopping at the first value over the gate: a backtracking pattern doubles per marker, so
            // a larger k would not finish.
            for k in [12, 20, 24, 100] {
                let s = lead + String(repeating: "[REDACTED]", count: k) + "a"
                let a = Self.cpuMs { _ = r.scrubTextAfterShared(s) }
                let b = a > Self.gateLimitMs ? 0 : Self.cpuMs { _ = EaNormalize.label(s, scrub: r.scrubTextAfterShared) }
                if a > Self.gateLimitMs || b > Self.gateLimitMs {
                    over.append(String(format: "%@ k%d %.1f / %.1f ms", lead, k, a, b))
                    break
                }
            }
        }
        XCTAssertEqual(over, [])
    }

    /// The unit classes the scanner uses are ICU's, for every BMP unit (case-insensitive where the rules are).
    func testScannerUnitClassesAreIcusD73() {
        func m(_ p: String, _ c: String, _ ci: Bool) -> Bool {
            (try! NSRegularExpression(pattern: p, options: ci ? [.caseInsensitive] : [])).firstMatch(in: c, range: NSRange(location: 0, length: (c as NSString).length)) != nil
        }
        let wsRe = try! NSRegularExpression(pattern: #"^[\t\n\u000B\f\r \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF]$"#)
        let word = try! NSRegularExpression(pattern: "^[A-Za-z0-9_]$", options: [.caseInsensitive])
        let tokenStart = try! NSRegularExpression(pattern: "^[A-Za-z0-9._~+/=-]$", options: [.caseInsensitive])
        let gap = try! NSRegularExpression(pattern: "^[^A-Za-z0-9/>]$", options: [.caseInsensitive])
        let letters = Set("proxyauthorizndec".utf16)
        var bad: [String] = []
        for u in 0...0xFFFF where !(0xD800...0xDFFF).contains(u) {
            let c = String(utf16CodeUnits: [UInt16(u)], count: 1)
            let r = NSRange(location: 0, length: 1)
            let cu = UInt16(u)
            if (wsRe.firstMatch(in: c, range: r) != nil) != EaPrivacy.wsUnit(cu, newline: true) { bad.append(String(format: "ws U+%04X", u)) }
            if (word.firstMatch(in: c, range: r) != nil) != EaPrivacy.ciWordUnit(cu) { bad.append(String(format: "word U+%04X", u)) }
            if (tokenStart.firstMatch(in: c, range: r) != nil) != EaPrivacy.ciTokenStartUnit(cu) { bad.append(String(format: "token U+%04X", u)) }
            if (gap.firstMatch(in: c, range: r) != nil) != EaPrivacy.ciKeyAuthGapUnit(cu) { bad.append(String(format: "gap U+%04X", u)) }
            if u >= 0x80 {
                for l in letters where m("^\\u00\(String(l, radix: 16))$", c, true) { bad.append(String(format: "fold U+%04X", u)) }
            }
        }
        XCTAssertFalse(EaPrivacy.wsUnit(0x0A, newline: false))
        XCTAssertEqual(bad, [])
    }
}

/// EA-21p (D157 b, QA EA-36i X1): chained pair heads (`authorization-…-authorization=>` + a Cf/SHY run). The dead-end
/// memo in the pair search finds exactly the plain regex search's matches, and the chained families stay under the cap
/// and growth gates. Synthetic data only.
extension ExperienceLinearScrubTests {
    static let chainUnits = ["Proxy-Authorization-", "authorization-", "PASSWORD-"]
    static let chainMarks = ["->", "-->", " ->", "=>"]
    static let chainRuns = [" \u{00AD}", " ", "\u{FEFF}"]
    static let chainTails = ["", "\"", "\"\"x"]

    /// QA's chain shape: k units (the last `-` dropped) + mark, then the run up to [n] units, then the tail.
    static func chain(_ unit: String, _ k: Int, _ mark: String, _ run: String, _ tail: String, _ n: Int) -> String {
        let head = String(String(repeating: unit, count: k).dropLast()) + mark
        let c = max(0, (n - (head as NSString).length - (tail as NSString).length) / (run as NSString).length)
        return head + String(repeating: run, count: c) + tail
    }

    /// Every search of a string shares one memo (as `pairs` does), in increasing, decreasing and seeded-shuffled start
    /// order; each result (match and every group range) equals the plain ICU search from that start.
    func testPairDeadEndsMatchTheRegexFromEveryStartEA21p() {
        var checks = 0
        var diffs: [String] = []
        var rng = Rng(x: 0xEA21_0F)
        func check(_ s: String) {
            let n = (s as NSString).length
            let plain = (0...n).map { EaPrivacy.pairMatchSearch(s, from: $0, linear: false) }
            var orders = [Array(0...n), Array((0...n).reversed())]
            var sh = Array(0...n)
            for i in stride(from: sh.count - 1, to: 0, by: -1) { sh.swapAt(i, Int(rng.next() % UInt64(i + 1))) }
            orders.append(sh)
            for order in orders {
                let got = EaPrivacy.pairMatchSearchShared(s, froms: order)
                for (j, from) in order.enumerated() {
                    checks += 1
                    if got[j] != plain[from] && diffs.count < 10 { diffs.append("\(s.debugDescription) from \(from)") }
                }
            }
        }
        // Every word of up to 3 tokens over 17 tokens.
        let tokens = ["Proxy-Authorization", "authorization", "-", "->", "=>", ">", "=", ":", " ", "\u{00AD}", "\u{FEFF}", "\"", "x",
                      "\u{1D400}", "_", "a-", "\\\""]
        var words = [""]
        for _ in 0..<3 { words = words.flatMap { w in tokens.map { w + $0 } } + (words == [""] ? [] : words) }
        for w in Set(words) { check(w) }
        // Names of 125-131 units before each mark (the 128-unit key limit and the 130-start window).
        for k in 125...131 {
            for u in ["a", "-", "a-", "_."] {
                for m in ["->", "-->", " ->", "=>", "=", ":x", "-\u{200F}>x", ">"] {
                    let name = String(String(repeating: u, count: k).prefix(k))
                    check(name + m + "x")
                    check("\"" + name + "\"" + m + "x")
                    check(name + m + " \u{00AD} \"\"x")
                }
            }
        }
        // Chained heads with short runs, every unit, mark, run and tail.
        for u in Self.chainUnits + ["a-"] {
            for k in [1, 2, 3, 5, 7, 9] {
                for m in Self.chainMarks + ["-\u{200B}>", ":"] {
                    for r in Self.chainRuns + ["\u{3000}", "\t"] {
                        for t in Self.chainTails + [":redacted"] {
                            let head = String(String(repeating: u, count: k).dropLast()) + m
                            check(head + String(repeating: r, count: 3) + t)
                        }
                    }
                }
            }
        }
        // Seeded random strings over the same tokens.
        for _ in 0..<3000 {
            var s = ""
            for _ in 0..<Int(rng.next() % 12) { s += rng.pick(tokens) }
            check(s)
        }
        print("EA-21p pair differential: \(checks) start checks, \(diffs.count) differences")
        XCTAssertEqual(diffs, [])
        XCTAssertGreaterThan(checks, 1_000_000)
    }

    /// The D73 cap gate on QA EA-36i's chained families: k = 1/4/8/24 units at 1,024 and 1,025 on every surface
    /// (EA-21o: 25.8 to 26.1 ms on prop in release).
    func testChainedHeadsStayUnderTheCapGateEA21p() {
        var over: [String] = []
        var worst = 0.0
        var values = 0
        for (sn, f) in Self.surfaces() {
            f("warm up authorization-authorization=> \u{FEFF}x")
            let limit = ["screenKey", "classScreen"].contains(sn) ? Self.screenGateLimitMs : Self.gateLimitMs
            for u in Self.chainUnits {
                for k in [1, 4, 8, 24] {
                    for m in Self.chainMarks {
                        for r in Self.chainRuns {
                            for t in Self.chainTails {
                                for n in [1024, 1025] {
                                    let v = Self.chain(u, k, m, r, t, n)
                                    let ms = Self.bestMs { f(v) }
                                    values += 1
                                    worst = max(worst, ms)
                                    if ms > limit { over.append(String(format: "%@ %@ k%d %@ %@ %@ n%d %.1f ms", sn, u, k, m, r.debugDescription, t, n, ms)) }
                                }
                            }
                        }
                    }
                }
            }
        }
        print(String(format: "EA-21p cap gate: %d values, worst %.2f ms CPU", values, worst))
        XCTAssertEqual(over, [])
    }

    /// Growth (248 to 992 units): a chain an eighth of the value long (under the 130-start window at both sizes), then the run. The
    /// O(heads x run) search grew about x16 for x4 size there; linear is x4. Fails when a value costs more than 8 times
    /// its quarter-size value and more than 2 ms (sub-ms ratios are noise, QA EA-36i R-36h-O1).
    func testChainedHeadsGrowLinearlyEA21p() {
        var over: [String] = []
        var shapes = 0
        for (sn, f) in Self.surfaces() {
            f("warm up password-password=> \u{00AD}x")
            for u in Self.chainUnits {
                for m in Self.chainMarks {
                    for r in Self.chainRuns {
                        for t in Self.chainTails {
                            func v(_ n: Int) -> String { Self.chain(u, max(1, (n / 8) / (u as NSString).length), m, r, t, n) }
                            // 248 and 992 units: with the surfaces' `/` or `id/` prefix still under the 1,024 cut (a cut
                            // value is another shape: at 1,024 the screen key loses the tail).
                            // Measure the scrubber, not test-string construction. bestMs only
                            // repeats above 3 ms, but this growth gate starts at 2 ms.
                            let shortInput = v(248), longInput = v(992)
                            var small = Self.cpuMs { f(shortInput) }
                            var big = Self.cpuMs { f(longInput) }
                            if big > 2 {
                                // Use the same five samples for both sides of the ratio.
                                for _ in 0..<4 {
                                    small = min(small, Self.cpuMs { f(shortInput) })
                                    big = min(big, Self.cpuMs { f(longInput) })
                                }
                            }
                            shapes += 1
                            if big > 2 && big > 8 * small {
                                over.append(String(format: "%@ %@ %@ %@ %@ %.2f -> %.2f ms", sn, u, m, r.debugDescription, t, small, big))
                            }
                        }
                    }
                }
            }
        }
        print("EA-21p growth gate: \(shapes) shapes")
        XCTAssertEqual(over, [])
    }
}
