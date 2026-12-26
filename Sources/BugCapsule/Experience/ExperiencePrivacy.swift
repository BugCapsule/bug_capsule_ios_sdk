import Foundation

/// The shared Experience Analytics privacy rules (decisions D40, D44, D45,
/// D46, D47, D49, D50): a port of the backend's canonical normalizer
/// (`bug_capsule_backend/src/experience/privacy.ts`), held to the shared
/// vector file `test/fixtures/experience/privacy-vectors.json` (vendored in
/// `Tests/BugCapsuleTests/Resources/experience/`). What leaves the device is
/// already a fixed point of the backend: the server finds nothing to scrub.
///
/// - Cards in any spelling (D44, D49): digit groups in any Unicode digit
///   script joined by 1–3 non-alphanumeric separators, 13–19 digits passing
///   Luhn; searched after up to two percent-decodings; redacted before any cut.
/// - Password-like (D45): one token of 8+ characters with a letter, a digit
///   and a symbol; the spelled word only when decorated (`Pa55word`).
/// - Screen keys (D46): spaces kept (never `-`), case kept, NFC, no
///   percent-encoding; `#`/`?` are URL syntax only in URL-shaped routes.
///
/// Regexes run on UTF-16 (`NSRegularExpression`), like JavaScript. Whitespace,
/// `\b` and `\d` follow JavaScript (ASCII word characters and digits), not ICU.
enum EaPrivacy {
    static let redacted = "[REDACTED]"
    /// How iOS screen keys are produced (D46): native screen names.
    static let routeModeNative = "native"

    /// JavaScript `\s`.
    private static let ws = #"\t\n\u000B\f\r \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF"#
    /// JavaScript `[^\S\n]` (whitespace but a line feed).
    private static let wsNoNL = #"\t\u000B\f\r \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF"#
    /// JavaScript `\b` (ASCII word characters).
    private static let b = "(?:(?<=[A-Za-z0-9_])(?![A-Za-z0-9_])|(?<![A-Za-z0-9_])(?=[A-Za-z0-9_]))"

    // MARK: - Regex helper

    struct Re: @unchecked Sendable {
        let re: NSRegularExpression
        init(_ pattern: String, _ caseInsensitive: Bool = false) {
            re = try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
        }

        func test(_ s: String) -> Bool {
            re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
        }

        func matches(_ s: String) -> [NSTextCheckingResult] {
            re.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length))
        }

        /// JavaScript `String.replace(re/g, fn)`; [fn] gets the groups (nil when a group did not take part).
        func replace(_ s: String, _ fn: ([String?]) -> String) -> String {
            let ns = s as NSString
            let ms = matches(s)
            if ms.isEmpty { return s }
            var out = ""
            var at = 0
            for m in ms {
                out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
                var groups: [String?] = []
                for i in 0..<m.numberOfRanges {
                    let r = m.range(at: i)
                    groups.append(r.location == NSNotFound ? nil : ns.substring(with: r))
                }
                out += fn(groups)
                at = m.range.location + m.range.length
            }
            return out + ns.substring(from: at)
        }

        /// Like [replace], with the match and the source string (for rules that look past the match).
        func replaceWithMatch(_ s: String, _ fn: (NSTextCheckingResult, [String?], String) -> String) -> String {
            let ns = s as NSString
            let ms = matches(s)
            if ms.isEmpty { return s }
            var out = ""
            var at = 0
            for m in ms {
                out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
                var groups: [String?] = []
                for i in 0..<m.numberOfRanges {
                    let r = m.range(at: i)
                    groups.append(r.location == NSNotFound ? nil : ns.substring(with: r))
                }
                out += fn(m, groups, s)
                at = m.range.location + m.range.length
            }
            return out + ns.substring(from: at)
        }
    }

    // MARK: - UTF-16 string helpers (JavaScript semantics, never grapheme clusters; I-P3-5)

    /// JavaScript `s.split(sep)`: literal, on UTF-16 code units.
    static func jsSplit(_ s: String, _ sep: String) -> [String] {
        let ns = s as NSString
        var out: [String] = []
        var at = 0
        while at <= ns.length {
            let r = ns.range(of: sep, options: .literal, range: NSRange(location: at, length: ns.length - at))
            if r.location == NSNotFound { break }
            out.append(ns.substring(with: NSRange(location: at, length: r.location - at)))
            at = r.location + r.length
        }
        out.append(ns.substring(from: at))
        return out
    }

    /// JavaScript `s.indexOf(sub, from)`.
    static func jsIndexOf(_ s: String, _ sub: String, from: Int = 0) -> Int? {
        let ns = s as NSString
        guard from <= ns.length else { return nil }
        let r = ns.range(of: sub, options: .literal, range: NSRange(location: from, length: ns.length - from))
        return r.location == NSNotFound ? nil : r.location
    }

    static func jsStartsWith(_ s: String, _ prefix: String) -> Bool { s.utf16.starts(with: prefix.utf16) }
    static func jsEndsWith(_ s: String, _ suffix: String) -> Bool { s.utf16.reversed().starts(with: suffix.utf16.reversed()) }
    static func jsContains(_ s: String, _ sub: String) -> Bool { jsIndexOf(s, sub) != nil }

    // MARK: - Text basics

    private static let spaces = Re("[\(ws)\\u180E\\u200B]+")
    private static let jsWhitespace = CharacterSet(charactersIn: "\t\n\u{0B}\u{0C}\r \u{A0}\u{1680}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")
        .union(CharacterSet(charactersIn: "\u{2000}"..."\u{200A}"))

    /// JavaScript `String.trim()`.
    static func jsTrim(_ s: String) -> String { s.trimmingCharacters(in: jsWhitespace) }

    /// Collapses every run of (Unicode) whitespace to one ASCII space and trims.
    static func collapseSpaces(_ value: String) -> String {
        // D73 (F-7): one pass over the units instead of a replacement per run (`spaces`' members are all BMP units, and
        // `+` takes each maximal run, so a run becomes one space either way).
        var out: [UInt16] = []
        var changed = false
        var inRun = false
        out.reserveCapacity(value.utf16.count)
        for c in value.utf16 {
            if wsUnit(c, newline: true) || c == 0x180E || c == 0x200B {
                if !inRun { out.append(0x20) }
                if inRun || c != 0x20 { changed = true }
                inRun = true
            } else {
                out.append(c)
                inRun = false
            }
        }
        return jsTrim(changed ? String(utf16CodeUnits: out, count: out.count) : value)
    }
    /// Tests only: the regex replacement `collapseSpaces` stands for.
    static func collapseSpacesBefore(_ value: String) -> String { jsTrim(spaces.replace(value) { _ in " " }) }

    static func nfc(_ value: String) -> String { value.precomposedStringWithCanonicalMapping }

    private static let percentRun = Re("(?:%[0-9a-fA-F]{2})+")

    /// Percent-decodes every valid UTF-8 sequence; invalid runs stay as sent.
    /// An encoded `/` stays encoded (`%2F`) so it never splits a segment; in a
    /// URL-shaped key `%23` and `%3F` stay encoded too ([urlShaped], D53 c).
    static func percentDecode(_ value: String, urlShaped: Bool = false) -> String {
        guard value.contains("%") else { return value }
        let keep: Set<UInt8> = urlShaped ? [0x2F, 0x23, 0x3F] : [0x2F]
        return percentRun.replace(value) { g in decodeRun(g[0]!, keep: keep) ?? g[0]! }
    }

    /// At most two decodings (D49 b): `%2520` hides a space behind two encodings.
    static func percentDecodeTwice(_ value: String) -> String { percentDecode(percentDecode(value)) }

    private static func decodeRun(_ run: String, keep: Set<UInt8>) -> String? {
        let u = Array(run.utf8)
        var out = ""
        var bytes: [UInt8] = []
        func flush() -> Bool {
            if bytes.isEmpty { return true }
            guard let s = String(bytes: bytes, encoding: .utf8) else { return false }
            out += s
            bytes = []
            return true
        }
        var i = 0
        while i + 2 < u.count {
            let byte = UInt8(String(decoding: u[(i + 1)...(i + 2)], as: UTF8.self), radix: 16)!
            if keep.contains(byte) {
                if !flush() { return nil }
                out += "%" + String(format: "%02X", byte)
            } else {
                bytes.append(byte)
            }
            i += 3
        }
        return flush() ? out : nil
    }

    /// Any Unicode decimal digit (Nd: Arabic-Indic, full-width, …) as ASCII (D49 a).
    static func asciiDigits(_ value: String) -> String {
        if value.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 || $0.properties.generalCategory != .decimalNumber }) {
            return value
        }
        var out = String.UnicodeScalarView()
        for s in value.unicodeScalars {
            if s.properties.generalCategory == .decimalNumber, let v = s.properties.numericValue, let d = Unicode.Scalar(48 + UInt32(v)) {
                out.append(d)
            } else {
                out.append(s)
            }
        }
        return String(out)
    }

    static func luhn<S: Sequence>(_ digits: S) -> Bool where S.Element == UInt8 {
        var sum = 0
        for (i, d) in digits.reversed().enumerated() {
            var x = Int(d)
            if i % 2 == 1 {
                x *= 2
                if x > 9 { x -= 9 }
            }
            sum += x
        }
        return sum % 10 == 0
    }

    static func luhn(_ digits: String) -> Bool { luhn(digits.utf8.map { $0 - 48 }) }

    // MARK: - Cards (D44, D49)

    /// Digit groups joined by separators: anything but letters and digits, 1–3 characters.
    /// An HTML or JS whitespace escape (`&nbsp;` `&#32;` `&#160;` `&#x20;` `&#xa0;` `\u0020` `\u00a0` `\x20`) is one
    /// separator character (D58 g).
    private static let cardEsc = #"&nbsp;|&#32;|&#160;|&#[xX]20;|&#[xX][aA]0;|\\u0020|\\u00[aA]0|\\[xX]20"#
    private static let digitRun = Re(#"\p{Nd}+(?:(?:"# + cardEsc + #"|[^\p{L}\p{N}]){1,3}\p{Nd}+)*"#)
    /// Digit groups of a run; the digits inside an escape separator are not a group.
    private static let digitGroup = Re(cardEsc + #"|\p{Nd}+"#)

    /// [start, end) UTF-16 spans of card numbers in any spelling. Digit groups are runs of one digit script (D56 a):
    /// where the code point of the script's zero changes a new group starts, so `456` glued to an Arabic-Indic card
    /// is checked as the card it holds, in one pass.
    static func cardSpans(_ text: String) -> [Range<Int>] {
        let runs = digitRun.matches(text)
        if runs.isEmpty { return [] }
        let u = Array(text.utf16)
        var spans: [Range<Int>] = []
        // Groups of one run, flat (D62 c: no per-group allocation): start, length, and their digits in `flat` from
        // `first[k]` (255 = an astral digit unit, which never passes Luhn).
        var gAt: [Int] = []
        var gLen: [Int] = []
        var first: [Int] = []
        var flat: [UInt8] = []
        for m in runs {
            gAt.removeAll(keepingCapacity: true)
            gLen.removeAll(keepingCapacity: true)
            first.removeAll(keepingCapacity: true)
            flat.removeAll(keepingCapacity: true)
            for g in digitGroup.re.matches(in: text, range: m.range) {
                let a = g.range.location
                guard startsWithNd(u, a) else { continue }
                // The backend's `scriptRuns`: a BMP digit belongs to the run of its zero; each unit of an astral digit
                // is a run of its own.
                var zero: Int? = nil
                for k in a..<(a + g.range.length) {
                    var z: Int? = nil
                    var d: UInt8 = 255
                    if let sc = Unicode.Scalar(u[k]), sc.properties.generalCategory == .decimalNumber, let v = sc.properties.numericValue {
                        d = UInt8(v)
                        z = Int(u[k]) - Int(v)
                    }
                    if z == nil || z != zero {
                        gAt.append(k)
                        gLen.append(0)
                        first.append(flat.count)
                    }
                    zero = z
                    gLen[gLen.count - 1] += 1
                    flat.append(d)
                }
            }
            first.append(flat.count)
            var i = 0
            while i < gAt.count {
                var j = i
                while j < gAt.count {
                    let count = first[j + 1] - first[i]
                    if count > 19 { break }
                    if count >= 13 && luhnFlat(flat, first[i], first[j + 1]) {
                        spans.append(gAt[i]..<(gAt[j] + gLen[j]))
                        i = j
                        break
                    }
                    j += 1
                }
                i += 1
            }
        }
        return spans
    }

    /// Luhn over `flat[from..<to]`; a 255 (astral digit unit) never passes.
    private static func luhnFlat(_ flat: [UInt8], _ from: Int, _ to: Int) -> Bool {
        var sum = 0
        var k = 0
        var i = to - 1
        while i >= from {
            let d = flat[i]
            if d == 255 { return false }
            var x = Int(d)
            if k % 2 == 1 {
                x *= 2
                if x > 9 { x -= 9 }
            }
            sum += x
            k += 1
            i -= 1
        }
        return sum % 10 == 0
    }

    /// `^\p{Nd}` at UTF-16 offset [a] (by code point, as the regex reads it).
    private static func startsWithNd(_ u: [UInt16], _ a: Int) -> Bool {
        let c = u[a]
        if c >= 0xD800 && c <= 0xDBFF, a + 1 < u.count, u[a + 1] >= 0xDC00 && u[a + 1] <= 0xDFFF {
            let v = 0x10000 + ((UInt32(c) - 0xD800) << 10) + (UInt32(u[a + 1]) - 0xDC00)
            return Unicode.Scalar(v)?.properties.generalCategory == .decimalNumber
        }
        return Unicode.Scalar(c)?.properties.generalCategory == .decimalNumber
    }

    static func hasCardNumber(_ text: String) -> Bool { !cardSpans(text).isEmpty }

    private static func replaceSpans(_ text: String, _ spans: [Range<Int>], _ by: String) -> String {
        let ns = text as NSString
        var out = ""
        var at = 0
        for r in spans {
            out += ns.substring(with: NSRange(location: at, length: r.lowerBound - at)) + by
            at = r.upperBound
        }
        return out + ns.substring(from: at)
    }

    /// Counts redactions the way the backend's `ScrubCounter` does (redactionCounts vectors).
    final class Counter {
        var redacted = 0
    }

    // MARK: - Secret name=value pairs (D51)

    /// The backend Redactor's sensitive keys (`src/agents/redaction.ts`), compared after lowercasing and removing `- _ . space`.
    private static let sensitiveSubstrings = [
        "password", "passwd", "token", "secret", "apikey", "authorization", "cookie", "cardnumber",
        "creditcard", "privatekey", "sessionid", "credential", "accesskey", "clientsecret",
    ]
    private static let sensitiveExact: Set<String> = ["pin", "pan", "otp", "ssn", "cvv", "cvc", "passcode", "iban", "jwt"]
    private static let secretNameExtra: Set<String> = ["pwd", "pass", "code", "auth", "session", "sid", "card", "refresh", "access", "sig", "key"]
    private static let secretNamePart = Re("csrf|xsrf|signature", true)

    private static func isSensitiveKeyName(_ key: String) -> Bool {
        let k = String(key.lowercased().unicodeScalars.filter { !($0 == "-" || $0 == "_" || $0 == "." || jsWhitespace.contains($0)) }.map(Character.init))
        if k.isEmpty { return false }
        return sensitiveExact.contains(k) || sensitiveSubstrings.contains { k.contains($0) }
    }

    /// D51: a name whose `=` value is a secret: the whole name or its last `-`/`_`/`.` part is a sensitive key or
    /// one of `pwd pass code auth session sid card`.
    static func isSecretName(_ name: String) -> Bool {
        let last = nameParts.replace(name) { _ in "\u{0}" }.split(separator: "\u{0}").last.map(String.init) ?? ""
        return [name, last].contains {
            !$0.isEmpty && (isSensitiveKeyName($0) || secretNameExtra.contains($0.lowercased()) || secretNamePart.test($0))
        }
    }
    private static let nameParts = Re("[-_.]")

    /// A value that is already a redaction marker: never redacted or counted again.
    static func isRedactionMarker(_ value: String) -> Bool {
        value == redacted || value == ":redacted" || value == "REDACTED"
    }

    /// D57: a secret by position. A name (letters, digits, `_ . -`, U+00AD), optional `[…]` index groups (not
    /// `[REDACTED]`), then a separator run of 1–6 characters without letters, digits, `/`, `>`, newline or brackets
    /// (`->`, `=>` count as two; never the `:` of `:redacted` or `:id`) holding a mark (`: = ： ＝ -> =>`).
    /// D58 c: an encoded `=` or `:` is one separator unit and a mark (`&#61;` `&#x3d;` `&#58;` `&#x3a;` `&equals;`
    /// `&colon;` `\u003d` `\u003a` `\x3d`).
    private static let encodedMark = #"&#(?:61|[xX]3[dDaA]|58);|&(?:equals|colon);|\\u003[dDaA]|\\[xX]3[dD]"#
    /// D58 a: default-ignorables (`\p{Cf}`: RLM, LRM, ZWSP, WJ, ALM, BOM) may sit anywhere in the run and never count.
    private static let pairHead = Re(
        #"([\p{L}\p{N}_.\-\u00AD]{1,64})((?:\[(?!REDACTED\])[^\]\[\#(ws)=:：＝]{0,64}\])*)((?:\p{Cf}*(?:->|=>|"# + encodedMark
            + #"|(?!:redacted|:id(?![A-Za-z0-9_]))[^\p{L}\p{N}\p{Cf}/>\n\[\]])){1,6}\p{Cf}*)"#)
    private static let mark = Re("=>|->|" + encodedMark + "|[:=：＝]")
    private static let schemeWord = Re(#"^(?:bearer|basic|token|digest|apikey|negotiate|ntlm|dpop|hawk)\z"#, true)
    /// Only markers and characters that are not letters or numbers. D70 b: the same language as
    /// `^[^\p{L}\p{N}]*(?:(?::redacted|\[REDACTED\]|REDACTED)[^\p{L}\p{N}]*)*$`, without its ambiguity (`[REDACTED]`
    /// was also `[` + `REDACTED` + `]`, so a run of k markers before a letter took 2^k paths).
    private static let onlyMarker = Re(#"^(?:[^\p{L}\p{N}]|REDACTED|:redacted)*$"#)
    /// Tests only: the pattern [onlyMarker] replaces, for the equivalence test.
    static let onlyMarkerBefore = Re(#"^[^\p{L}\p{N}]*(?:(?::redacted|\[REDACTED\]|REDACTED)[^\p{L}\p{N}]*)*$"#)
    static func onlyMarkerForTest(_ s: String, before: Bool) -> Bool { (before ? onlyMarkerBefore : onlyMarker).test(s) }
    private static let semanticPrefix: Set<String> = ["testid", "bc", "action", "key", "id", "type", "role"]
    /// Spaces and default-ignorables before a value: never the value itself (D58 a); then `\` before a quote.
    private static let pairLead = Re(#"^[\#(wsNoNL)\p{Cf}]*"#)
    /// D62 b′ (backend `QUOTE_PREFIX`): up to 3 punctuation characters before an opening quote (not a word character,
    /// whitespace, `, ; &`, a quote or a backslash), or up to 2 of them and one r/u/b/f string prefix letter.
    private static let quotePrefixClass = #"[^A-Za-z0-9_\#(ws)"'\\,;&]"#
    private static let quotePrefix = Re("^(?:" + quotePrefixClass + "{1,3}|" + quotePrefixClass + #"{0,2}[rubfRUBF])(?=\\?["'])"#)
    private static let escapedQuoteLead = Re(#"^\\(?=["'])"#)
    private static let spacesAt = Re(#"[\#(wsNoNL)]+"#)
    /// `password:/x` in element keys (D58 b): a value that starts at a `/` is the next segment; the `/` stays.
    private static let elementSlashLead = Re(#"^[\#(wsNoNL)\p{Cf}]*/"#)
    /// JavaScript `^[^\S\n]+`: the spaces between a scheme word (or an Authorization value) and its token.
    private static let spaceRunNoNL = Re(#"^[\#(wsNoNL)]+"#)
    /// D60: a value that ends in a mark (possibly encoded), then only default-ignorables (`xtoken=`, `xpwd:\u200f`).
    private static let endMark = Re(#"(?:=>|->|"# + encodedMark + #"|[:=：＝])\p{Cf}*\z"#)
    /// D60: spaces or default-ignorables, then a quote, optionally escaped (`\"`).
    /// D73 F-2: possessive. The run's class holds neither `\\` nor a quote, so giving units back can never let the rest
    /// match (same matches and groups); anchored, as it is used, one call is linear.
    private static let quoteAhead = Re(#"[\#(wsNoNL)\p{Cf}]*+(\\?)(["'])"#)
    /// D60 item 2: a quote right after a mark opens the next value (`api_key='v'`); it does not close this one.
    private static let markBeforeQuote = Re(#"[:=>：＝][\#(ws)\p{Cf}]*\z"#)
    /// D60 item 2: a separator after a closing quote makes the quoted text a key (`"Authorization": "v"`).
    private static let separatorAhead = Re(#"^[\#(ws)\p{Cf}]*(?:=>|->|[:=：＝])"#)
    private static let authorizationName = Re("authorization", true)
    private static let pairChars = CharacterSet(charactersIn: "=:：＝>&\\")
    private static let indexNames = Re("[^\\[\\]]+")

    /// Where a pair's value ends: the rest of the segment in keys (up to `/` or `>` in element keys), the next value
    /// token in text.
    enum PairMode { case text, segment, element }

    private static func firstMatchLength(_ re: Re, _ s: String) -> Int {
        re.re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length))?.range.length ?? 0
    }

    /// The end of the last mark in a pair head's separator run, or -1 when there is none.
    /// D73 F-3: the separator runs of one text with each maximal `\p{Cf}` run (ICU's class) seen as a single unit.
    /// No `mark` alternative can match a Cf unit, so a mark match lies inside one stretch of non-Cf units and
    /// `markEnd` of the compressed run, mapped back, equals `markEnd` of the run itself, whatever the Cf runs' lengths.
    /// A pair head's run holds at most 6 marks of at most 8 units, so its compressed form is short.
    struct SeparatorRuns {
        private let ns: NSString
        /// End of the Cf run that holds offset i (i itself when the unit at i is not in one), filled lazily.
        private var cfEnd: [Int32]

        init(_ ns: NSString) {
            self.ns = ns
            let n = ns.length
            var ends = [Int32](repeating: 0, count: n + 1)
            for i in 0...n { ends[i] = Int32(i) }
            for m in cfRunRe.re.matches(in: ns as String, range: NSRange(location: 0, length: n)) {
                let e = Int32(m.range.location + m.range.length)
                for i in m.range.location..<(m.range.location + m.range.length) { ends[i] = e }
            }
            cfEnd = ends
        }

        /// The compressed units of [a, e) (a Cf run becomes U+FEFF) and, for each compressed offset (and the end),
        /// its offset in the run.
        func compressed(_ a: Int, _ e: Int) -> ([UInt16], [Int]) {
            var key: [UInt16] = []
            var offsets: [Int] = []
            var i = a
            while i < e {
                let ce = Swift.min(Int(cfEnd[i]), e)
                offsets.append(i - a)
                if ce > i {
                    key.append(0xFEFF)
                    i = ce
                } else {
                    key.append(ns.character(at: i))
                    i += 1
                }
            }
            offsets.append(e - a)
            return (key, offsets)
        }
    }
    private static let cfRunRe = Re(#"\p{Cf}+"#)

    /// D73 F-3, tests only: `markEnd` of a run, directly and through `SeparatorRuns`.
    static func markEndForTest(_ run: String) -> (Int, Int) {
        let ns = run as NSString
        let (key, offsets) = SeparatorRuns(ns).compressed(0, ns.length)
        let e = markEnd(String(utf16CodeUnits: key, count: key.count))
        return (markEnd(run), e < 0 ? -1 : offsets[e])
    }

    private static func markEnd(_ run: String) -> Int {
        var end = -1
        for k in mark.matches(run) { end = k.range.location + k.range.length }
        return end
    }

    /// A pair head whose name or an index-group name is a secret name (NFKC, soft hyphens ignored, D58 h digit strip).
    private static func secretHead(_ name: String, _ index: String) -> Bool {
        func clean(_ n: String) -> String {
            // D58 h: digits glued to a secret name (`pin1234`, `otp_1`, `token-３`) do not hide it.
            stripGluedDigits(n.precomposedStringWithCompatibilityMapping.replacingOccurrences(of: "\u{AD}", with: "", options: .literal))
        }
        return isSecretName(clean(name))
            || indexNames.matches(index).contains { isSecretName(clean((index as NSString).substring(with: $0.range))) }
    }

    /// D60: a secret name and a separator run holding a mark start exactly at UTF-16 offset [i] (a bounded anchored match).
    static func secretPairAt(_ s: String, _ i: Int) -> Bool { secretPairAt(HeadScanner(s), i) }

    /// The same, on a scanner the caller keeps across positions of one text (no per-call copy of the text, D68 b).
    static func secretPairAt(_ scanner: HeadScanner, _ i: Int) -> Bool {
        let ns = scanner.text
        guard i <= ns.length, let h = scanner.at(i) else { return false }
        let index = ns.substring(with: NSRange(location: h.nameEnd, length: h.indexEnd - h.nameEnd))
        return markEnd(ns.substring(with: NSRange(location: h.indexEnd, length: h.end - h.indexEnd))) >= 0
            && secretHead(ns.substring(with: NSRange(location: h.start, length: h.nameEnd - h.start)), index)
    }

    static func unitIsJsSpace(_ u: UInt16) -> Bool { Unicode.Scalar(u).map { jsWhitespace.contains($0) } ?? false }
    static func unitIsCf(_ u: UInt16) -> Bool { Unicode.Scalar(u)?.properties.generalCategory == .format }
    /// Backend `VALUE_CHAR` (privacy.ts): a default-ignorable, or not whitespace and not `, ; & ) ] } " '`.
    private static func textValueUnit(_ u: UInt16) -> Bool {
        if unitIsCf(u) { return true }
        switch u {
        case 0x2C, 0x3B, 0x26, 0x29, 0x5D, 0x7D, 0x22, 0x27: return false
        default: return !unitIsJsSpace(u)
        }
    }
    /// D60 `BOUNDARY`: `/ = : > ;` or a default-ignorable (one UTF-16 unit; kept for callers that test a BMP unit).
    static func boundaryUnit(_ u: UInt16) -> Bool { boundaryAt([u], 0) == 1 }

    /// D62 h (backend `boundaryAt`): the length (1 or 2 UTF-16 units) of the boundary character at [i], or 0. Boundary
    /// characters are `/ = : > ; | + # ?`, tab, and every `\p{Cf}` code point (an astral one such as U+1D173 too).
    static func boundaryAt(_ u: [UInt16], _ i: Int) -> Int {
        let c = u[i]
        if c >= 0xD800 && c <= 0xDBFF {
            guard i + 1 < u.count, u[i + 1] >= 0xDC00 && u[i + 1] <= 0xDFFF else { return 0 }
            let v = 0x10000 + ((UInt32(c) - 0xD800) << 10) + (UInt32(u[i + 1]) - 0xDC00)
            return Unicode.Scalar(v)?.properties.generalCategory == .format ? 2 : 0
        }
        switch c {
        case 0x2F, 0x3D, 0x3A, 0x3E, 0x3B, 0x7C, 0x2B, 0x23, 0x3F, 0x09: return 1
        default: return unitIsCf(c) ? 1 : 0
        }
    }

    /// D62 a (backend `SCHEME_END`, case-insensitive on ASCII only): [s] is, or ends in, an auth scheme word after a
    /// character that is not an ASCII letter or digit.
    static func schemeEnd(_ s: String) -> Bool {
        let u = Array(s.utf16)
        for w in schemeWords {
            let n = w.count
            guard u.count >= n else { continue }
            var ok = true
            for k in 0..<n {
                var c = u[u.count - n + k]
                if c >= 0x41 && c <= 0x5A { c += 32 }
                if c != w[k] { ok = false; break }
            }
            if !ok { continue }
            if u.count == n { return true }
            let p = u[u.count - n - 1]
            if !((p >= 0x30 && p <= 0x39) || (p >= 0x41 && p <= 0x5A) || (p >= 0x61 && p <= 0x7A)) { return true }
        }
        return false
    }
    private static let schemeWords: [[UInt16]] = ["bearer", "basic", "token", "digest", "apikey", "negotiate", "ntlm", "dpop", "hawk"].map { Array($0.utf16) }

    /// D60 (backend `valueToken`): the unquoted text value at the start of [s], up to whitespace or `, ; & ) ] } " '`
    /// (a default-ignorable never ends it), and never past a run of boundary characters followed by a secret pair
    /// (`x/token="v"` → `x`, cut). Linear: each boundary run is checked with one bounded anchored match.
    static func valueToken(_ s: String, from: Int = 0) -> (token: String, cut: Bool) {
        let u = Array(s.utf16)
        var i = from
        var scanner: HeadScanner?
        while i < u.count && textValueUnit(u[i]) {
            if boundaryAt(u, i) == 0 {
                i += 1
                continue
            }
            var j = i
            while j < u.count, case let w = boundaryAt(u, j), w > 0, textValueUnit(u[j]) { j += w }
            if scanner == nil { scanner = HeadScanner(s) }
            if secretPairAt(scanner!, j) { return ((s as NSString).substring(with: NSRange(location: from, length: i - from)), true) }
            i = j
        }
        return ((s as NSString).substring(with: NSRange(location: from, length: i - from)), false)
    }

    /// One `pairHead` match: UTF-16 offsets of its start and of the ends of the name, the index groups and the
    /// separator run (groups 1, 2 and 3 of the regex).
    struct HeadMatch: Equatable {
        let start: Int
        let nameEnd: Int
        let indexEnd: Int
        let end: Int
    }

    /// One `[…]` index group of a pair head (deterministic: its class excludes both brackets).
    private static let indexGroup = Re(#"\[(?!REDACTED\])[^\]\[\#(ws)=:：＝]{0,64}\]"#)
    /// One separator unit of a pair head. None starts with a default-ignorable, so a `\p{Cf}` run before it is skipped
    /// whole.
    private static let headUnit = Re("->|=>|" + encodedMark + #"|(?!:redacted|:id(?![A-Za-z0-9_]))[^\p{L}\p{N}\p{Cf}/>\n\[\]]"#)
    private static let letterOrNumberRe = Re(#"^[\p{L}\p{N}]\z"#)
    private static let formatRe = Re(#"^\p{Cf}\z"#)
    /// ICU's own `\p{L}\p{N}` (bit 0) and `\p{Cf}` (bit 1) per non-ASCII code point, so the scanner classifies exactly
    /// as the regex it replaces whatever Unicode version Swift's own tables have.
    nonisolated(unsafe) private static var classCache: [UInt32: UInt8] = [:]
    private static let classLock = NSLock()

    fileprivate static func icuClass(_ cp: UInt32, _ unitOf: () -> String) -> UInt8 {
        classLock.lock()
        if let c = classCache[cp] {
            classLock.unlock()
            return c
        }
        classLock.unlock()
        let unit = unitOf()
        let c: UInt8 = (letterOrNumberRe.test(unit) ? 1 : 0) | (formatRe.test(unit) ? 2 : 0)
        classLock.lock()
        if classCache.count < 65_536 { classCache[cp] = c }
        classLock.unlock()
        return c
    }

    /// D68 b: the pair head `pairHead` matched without backtracking (the Android `HeadScanner` approach). The regex
    /// tries every name length (1–64 code points, longest first), then the index groups (most first), then 1–6
    /// separator units, each after a `\p{Cf}` run. U+00AD is both a name character and `\p{Cf}`, so for every start
    /// and name length ICU re-scanned the rest of a soft-hyphen run (QA EA-33b B-3: seconds per value). Here what
    /// follows a name depends only on where the name ends, so it is computed once per end position ([tail]) and the
    /// Cf run ends and separator units once per position. The heads and groups are the regex's.
    final class HeadScanner {
        private let s: String
        private let ns: NSString
        private let subject: String
        var text: NSString { ns }
        private let u: [UInt16]
        private let n: Int
        private var ends = [Int](repeating: 0, count: 65)
        private var cfAt = [Int](repeating: 0, count: 65)
        private var lastUnitPos = -1
        private var lastUnitEnd = -1
        private var atCalls = 0

        // Prepared for `find` (one pass over the text; see `prepare`).
        private var prepared = false
        private var kls: [UInt8] = []
        private var cfRun: [Int32] = []
        private var nameRun: [Int32] = []
        private var ordinal: [Int32] = []
        private var position: [Int32] = []
        private var unitMemo: [Int32] = []
        private var goodEnd: [Int32] = []
        private var goodIndex: [Int32] = []
        private var prevGood: [Int32] = []

        init(_ s: String) {
            self.s = s
            u = Array(s.utf16)
            n = u.count
            // A UTF-16 copy that the regex calls read directly (a native Swift string is bridged on each call).
            ns = NSString(characters: u, length: n)
            subject = ns as String
        }

        private func midPair(_ i: Int) -> Bool {
            i > 0 && i < n && u[i] >= 0xDC00 && u[i] <= 0xDFFF && u[i - 1] >= 0xD800 && u[i - 1] <= 0xDBFF
        }

        /// The width of the code point at [i] (a lone surrogate is its own code point, as in ICU).
        private func width(_ i: Int) -> Int {
            let c = u[i]
            return c >= 0xD800 && c <= 0xDBFF && i + 1 < n && u[i + 1] >= 0xDC00 && u[i + 1] <= 0xDFFF ? 2 : 1
        }

        /// Bit 0 name character (`[\p{L}\p{N}_.\-\u00AD]`), bit 1 `\p{Cf}`, bit 3 letter or number, as ICU classifies.
        private func classify(_ i: Int) -> UInt8 {
            let c = u[i]
            if c < 0x80 {
                let ln = (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
                return ln ? 9 : c == 0x5F || c == 0x2E || c == 0x2D ? 1 : 0
            }
            let w = width(i)
            var cp = UInt32(c)
            if w == 2 { cp = 0x10000 + ((UInt32(c) - 0xD800) << 10) + (UInt32(u[i + 1]) - 0xDC00) }
            let ic = EaPrivacy.icuClass(cp) { ns.substring(with: NSRange(location: i, length: w)) }
            var r = (ic & 1) | (ic & 2) | ((ic & 1) << 3)
            if cp == 0xAD { r |= 1 }
            return r
        }

        private func klass(_ i: Int) -> UInt8 { prepared ? kls[i] : classify(i) }
        private func isName(_ i: Int) -> Bool { klass(i) & 1 != 0 }
        private func isCf(_ i: Int) -> Bool { klass(i) & 2 != 0 }
        private func isLetterOrNumber(_ i: Int) -> Bool { klass(i) & 8 != 0 }

        /// The end of the `\p{Cf}*` run at [p].
        private func cfSkip(_ p: Int) -> Int {
            if p >= n { return n }
            if prepared { return Int(cfRun[p]) }
            var e = p
            while e < n && isCf(e) { e += width(e) }
            return e
        }

        /// The end of the separator unit at [q], or -1.
        private func unitAt(_ q: Int) -> Int {
            if q >= n { return -1 }
            if prepared, unitMemo[q] != -2 { return Int(unitMemo[q]) }
            if !prepared, q == lastUnitPos { return lastUnitEnd }
            // No separator unit starts with a letter, a number or a `\p{Cf}` (every alternative starts with `- = & \`
            // or a character outside those classes): no regex call there.
            if klass(q) & 10 != 0 {
                if prepared { unitMemo[q] = -1 }
                return -1
            }
            let m = headUnit.re.firstMatch(in: subject, options: .anchored, range: NSRange(location: q, length: n - q))
            let r = m.map { $0.range.location + $0.range.length } ?? -1
            if prepared { unitMemo[q] = Int32(r) } else { (lastUnitPos, lastUnitEnd) = (q, r) }
            return r
        }

        /// The end of the separator run whose Cf run starts at [p] (`(?:\p{Cf}*UNIT){1,6}\p{Cf}*`), or -1.
        private func runEnd(_ p: Int) -> Int {
            var pos = unitAt(cfSkip(p))
            if pos < 0 { return -1 }
            var reps = 1
            while reps < 6 {
                let e = unitAt(cfSkip(pos))
                if e < 0 { break }
                pos = e
                reps += 1
            }
            return cfSkip(pos)
        }

        /// What follows a name that ends at [pe]: the index groups (most first, as the regex backs off) and then the
        /// separator run. Returns (index end, run end), or nil. Nothing after a name starts with a letter or number.
        private func tail(_ pe: Int) -> (Int, Int)? {
            if pe >= n || isLetterOrNumber(pe) { return nil }
            if u[pe] != 0x5B {
                let r = runEnd(pe)
                return r >= 0 ? (pe, r) : nil
            }
            var chain = [pe]
            var q = pe
            while q < n && u[q] == 0x5B,
                  let m = indexGroup.re.firstMatch(in: subject, options: .anchored, range: NSRange(location: q, length: n - q)) {
                q = m.range.location + m.range.length
                chain.append(q)
            }
            for g in stride(from: chain.count - 1, through: 0, by: -1) {
                let r = runEnd(chain[g])
                if r >= 0 { return (chain[g], r) }
            }
            return nil
        }

        /// The head that starts exactly at [i] (the anchored regex match), or nil: the longest name (≤ 64 code points)
        /// with something after it.
        func at(_ i: Int) -> HeadMatch? {
            if i >= n { return nil }
            // A scanner asked at many places of one text (`valueToken` at each boundary) prepares once, and then each
            // place costs O(1) as in `find` (D68 b: a soft-hyphenated run made every place cost 64 regex probes).
            atCalls += 1
            if !midPair(i) && (prepared || atCalls > 8) {
                if !prepared { prepare() }
                return headStartingAt(i)
            }
            var k = 0
            var p = i
            // A range that begins inside a surrogate pair: ICU reads the whole code point at the start, which then
            // spans the one remaining unit.
            if midPair(i) {
                guard isName(i - 1) else { return nil }
                p = i + 1
                k = 1
                ends[1] = p
            }
            while k < 64 && p < n && isName(p) {
                p += width(p)
                k += 1
                ends[k] = p
            }
            if k == 0 { return nil }
            var l = k
            while l >= 1 {
                if let (ix, r) = tail(ends[l]) { return HeadMatch(start: i, nameEnd: ends[l], indexEnd: ix, end: r) }
                l -= 1
            }
            return nil
        }

        /// One pass: classes, Cf-run and name-run ends, code point ordinals, and for every place a name can end the
        /// head tail there ([goodEnd]), with the last such place at or before each position ([prevGood]).
        private func prepare() {
            kls = [UInt8](repeating: 0, count: n + 1)
            var q = 0
            var cps = 0
            ordinal = [Int32](repeating: 0, count: n + 1)
            position = []
            position.reserveCapacity(n + 1)
            while q < n {
                kls[q] = classify(q)
                ordinal[q] = Int32(cps)
                position.append(Int32(q))
                let w = width(q)
                if w == 2 { ordinal[q + 1] = Int32(cps) }
                cps += 1
                q += w
            }
            ordinal[n] = Int32(cps)
            position.append(Int32(n))
            cfRun = [Int32](repeating: Int32(n), count: n + 1)
            nameRun = [Int32](repeating: Int32(n), count: n + 1)
            var k = cps - 1
            while k >= 0 {
                let p = Int(position[k])
                let next = Int(position[k + 1])
                cfRun[p] = kls[p] & 2 != 0 ? cfRun[next] : Int32(p)
                nameRun[p] = kls[p] & 1 != 0 ? nameRun[next] : Int32(p)
                if next - p == 2 {
                    cfRun[p + 1] = Int32(p + 1)
                    nameRun[p + 1] = Int32(p + 1)
                }
                k -= 1
            }
            unitMemo = [Int32](repeating: -2, count: n + 1)
            prepared = true
            goodEnd = [Int32](repeating: -1, count: n + 1)
            goodIndex = [Int32](repeating: 0, count: n + 1)
            prevGood = [Int32](repeating: -1, count: n + 1)
            var last: Int32 = -1
            for k in 0...cps {
                let p = Int(position[k])
                if k > 0, kls[Int(position[k - 1])] & 1 != 0, let (ix, r) = tail(p) {
                    goodEnd[p] = Int32(r)
                    goodIndex[p] = Int32(ix)
                    last = Int32(p)
                }
                prevGood[p] = last
                if k < cps, Int(position[k + 1]) - p == 2 { prevGood[p + 1] = last }
            }
        }

        /// The leftmost head at or after [from] (the unanchored search). ICU starts a search whose range begins inside
        /// a surrogate pair right there, but never starts a later attempt inside one. A start's head is the last place
        /// a name can end that lies within both its name run and its 64 code points.
        func find(_ from: Int) -> HeadMatch? {
            if from >= n { return nil }
            var i = from
            if midPair(from) {
                if let h = at(from) { return h }
                i = from + 1
            }
            if !prepared { prepare() }
            while i < n {
                if let h = headStartingAt(i) { return h }
                i += width(i)
            }
            return nil
        }

        /// The head that starts at [i] (not inside a surrogate pair) on a prepared scanner, in O(1).
        private func headStartingAt(_ i: Int) -> HeadMatch? {
            guard kls[i] & 1 != 0 else { return nil }
            let window = Int(position[min(Int(ordinal[i]) + 64, position.count - 1)])
            let limit = min(Int(nameRun[i]), window)
            let pe = Int(prevGood[limit])
            return pe > i ? HeadMatch(start: i, nameEnd: pe, indexEnd: Int(goodIndex[pe]), end: Int(goodEnd[pe])) : nil
        }
    }

    /// Tests only: the leftmost `pairHead` match at or after [from], by the scanner or by the plain ICU search.
    static func pairHeadSearch(_ s: String, from: Int, linear: Bool) -> HeadMatch? {
        if linear { return HeadScanner(s).find(from) }
        let len = (s as NSString).length
        guard let m = pairHead.re.firstMatch(in: s, range: NSRange(location: from, length: len - from)) else { return nil }
        let r1 = m.range(at: 1)
        let r2 = m.range(at: 2)
        let nameEnd = r1.location + r1.length
        return HeadMatch(start: m.range.location, nameEnd: nameEnd, indexEnd: r2.location == NSNotFound ? nameEnd : r2.location + r2.length,
                         end: m.range.location + m.range.length)
    }

    /// Tests only: the anchored match at every place of [s] in order from one scanner (its prepared O(1) path after
    /// the first few places), by the scanner or by ICU.
    static func pairHeadAtEach(_ s: String, linear: Bool) -> [HeadMatch?] {
        let len = (s as NSString).length
        if !linear { return (0...len).map { pairHeadAt(s, $0, linear: false) } }
        let scanner = HeadScanner(s)
        return (0...len).map { scanner.at($0) }
    }

    /// Tests only: the anchored `pairHead` match at [i], by the scanner or by ICU.
    static func pairHeadAt(_ s: String, _ i: Int, linear: Bool) -> HeadMatch? {
        if linear { return HeadScanner(s).at(i) }
        let len = (s as NSString).length
        guard i <= len, let m = pairHead.re.firstMatch(in: s, options: .anchored, range: NSRange(location: i, length: len - i)) else { return nil }
        let r1 = m.range(at: 1)
        let r2 = m.range(at: 2)
        let nameEnd = r1.location + r1.length
        return HeadMatch(start: m.range.location, nameEnd: nameEnd, indexEnd: r2.location == NSNotFound ? nameEnd : r2.location + r2.length,
                         end: m.range.location + m.range.length)
    }

    /// D57 (backend `redactSecretPairs`): when the name, its NFKC form without soft hyphens, or an index group is a
    /// secret name, the value after the last mark becomes [marker]. A bare name is kept (D45); a value that is only
    /// markers is kept and not counted; in keys a semantic prefix before a tight `:` with no index is not a pair.
    static func redactSecretPairs(_ text: String, marker: String, _ counter: Counter? = nil, mode: PairMode = .text) -> String {
        guard !prechecksForTest || text.unicodeScalars.contains(where: { pairChars.contains($0) }) else { return text }
        let ns = text as NSString
        let len = ns.length
        var out = ""
        var last = 0
        var from = 0
        let heads = HeadScanner(text)
        // Dense pair text (`a:a:a:…`) repeats the same names and separator runs: each is judged once per call.
        // D73 F-3, F-8: keyed by UTF-16 units (Swift `String` keys hash and compare by canonical equivalence: slow on
        // long non-ASCII runs, and `≠` would share an entry with `=` + U+0338). A separator run is keyed by its
        // compressed form (each run of `\p{Cf}` as one unit, see `SeparatorRuns`), so a head costs O(its marks).
        var marks: [[UInt16]: Int] = [:]
        var secret: [[UInt16]: Bool] = [:]
        let runs = SeparatorRuns(ns)
        while from <= len, let h = heads.find(from) {
            let name = ns.substring(with: NSRange(location: h.start, length: h.nameEnd - h.start))
            let index = ns.substring(with: NSRange(location: h.nameEnd, length: h.indexEnd - h.nameEnd))
            let nameLen = h.nameEnd - h.start
            let indexLen = h.indexEnd - h.nameEnd
            let (key, offsets) = runs.compressed(h.indexEnd, h.end)
            let end: Int
            if let e = marks[key] { end = e < 0 ? -1 : offsets[e] } else {
                let e = markEnd(String(utf16CodeUnits: key, count: key.count))
                marks[key] = e
                end = e < 0 ? -1 : offsets[e]
            }
            let mStart = h.start
            from = mStart + nameLen + indexLen + Swift.max(end, 1)
            let colonRun = h.end - h.indexEnd == 1 && ns.character(at: h.indexEnd) == 0x3A
            if end < 0 || (mode != .text && colonRun && indexLen == 0 && semanticPrefix.contains(name)) { continue }
            let headKey = Array(name.utf16) + [0] + Array(index.utf16)
            let isSecret: Bool
            if let k = secret[headKey] { isSecret = k } else {
                isSecret = secretHead(name, index)
                secret[headKey] = isSecret
            }
            if !isSecret { continue }
            let start = mStart + nameLen + indexLen + end
            let rest = ns.substring(from: start)
            let restNs = rest as NSString
            var valueLen: Int
            var lead = ""
            var trail = ""
            switch mode {
            case .element:
                lead = restNs.substring(to: elementSlashLead.re.firstMatch(in: rest, range: NSRange(location: 0, length: restNs.length))?.range.length ?? 0)
                // The value ends at `/` or `>`, but a `>` that is part of `=>` or `->` does not end it (D60 item 4).
                let leadLen = (lead as NSString).length
                valueLen = restNs.length
                var k = leadLen
                while k < restNs.length {
                    let c = restNs.character(at: k)
                    if c == 0x2F || (c == 0x3E && !(k > leadLen && (restNs.character(at: k - 1) == 0x3D || restNs.character(at: k - 1) == 0x2D))) {
                        valueLen = k
                        break
                    }
                    k += 1
                }
            case .segment:
                valueLen = restNs.length
            case .text:
                // D62 b: `( [ { - @ $ …` and a string prefix letter may sit before the opening quote; they stay.
                lead = restNs.substring(to: firstMatchLength(pairLead, rest))
                lead += restNs.substring(with: NSRange(location: (lead as NSString).length, length: firstMatchLength(quotePrefix, restNs.substring(from: (lead as NSString).length))))
                lead += restNs.substring(with: NSRange(location: (lead as NSString).length, length: firstMatchLength(escapedQuoteLead, restNs.substring(from: (lead as NSString).length))))
                let leadLen = (lead as NSString).length
                let q = leadLen < restNs.length ? restNs.substring(with: NSRange(location: leadLen, length: 1)) : ""
                let after = restNs.substring(from: leadLen) as NSString
                var close = -1
                if q == "\"" || q == "'", after.length > 1 {
                    let r = after.range(of: q, options: .literal, range: NSRange(location: 1, length: after.length - 1))
                    if r.location != NSNotFound { close = r.location }
                }
                if close > 0 {
                    // A quote may be escaped (`{\"password\":\"x\"}`): the backslashes stay around the marker.
                    let esc = close > 1 && after.character(at: close - 1) == 0x5C ? "\\" : ""
                    valueLen = leadLen + close + 1
                    lead += q
                    trail = esc + q
                } else {
                    // An unclosed quote opens a plain value: it stays, and the value is the next token.
                    if q == "\"" || q == "'" { lead += q }
                    let tail = restNs.substring(from: (lead as NSString).length)
                    let tailNs = tail as NSString
                    // D60: the value stops before the next secret pair inside it (`password=x/token="v"`); that pair is
                    // scanned on its own.
                    let (word, cut) = jsStartsWith(tail, redacted) ? (redacted, false) : valueToken(tail)
                    let wordLen = (word as NSString).length
                    // After an auth scheme word (or an Authorization name) the next token goes too, with the same stop.
                    // D62 a: this chains while the token taken ends in a scheme word (`Authorization=x mode=Bearer t`,
                    // `password=x/Bearer t`). After an Authorization name (not a scheme word) the next token is never a
                    // secret pair itself (`Authorization=x token=Bearer y`); after a scheme word it is the credential.
                    var n = wordLen
                    var cut2 = false
                    var taken = word
                    var first = true
                    while !cut && !cut2 && taken != redacted {
                        let scheme = schemeEnd(taken)
                        if !scheme && !(first && authorizationName.test(name)) { break }
                        let sp = spacesAt.re.firstMatch(in: tail, options: .anchored, range: NSRange(location: n, length: tailNs.length - n))?.range.length ?? 0
                        if sp == 0 || (!scheme && secretPairAt(tail, n + sp)) { break }
                        let (next, c) = valueToken(tail, from: n + sp)
                        if next.isEmpty { break }
                        n += sp + (next as NSString).length
                        cut2 = c
                        taken = next
                        first = false
                    }
                    // D60 item 2, fail closed: a value that ends in a mark right before a quote (`xtoken="v"`) takes that
                    // quoted string too, unless it is a quoted secret key (`"Authorization": "v"`) or the quote opens the
                    // next value (`api_key='v'`).
                    if !cut && !cut2 && word != redacted && endMark.test(tailNs.substring(to: n)),
                       let q2 = quoteAhead.re.firstMatch(in: tail, options: .anchored, range: NSRange(location: n, length: tailNs.length - n)) {
                        let esc = q2.range(at: 1).length
                        let quote = tailNs.substring(with: q2.range(at: 1)) + tailNs.substring(with: q2.range(at: 2))
                        let innerStart = q2.range.location + q2.range.length
                        if let shut = jsIndexOf(tail, quote, from: innerStart), shut > 0 {
                            let close = shut + esc + 1
                            let before = tailNs.substring(with: NSRange(location: Swift.max(0, shut - 32), length: shut - Swift.max(0, shut - 32)))
                            let after = tailNs.substring(with: NSRange(location: close, length: Swift.min(32, tailNs.length - close)))
                            let isKey = separatorAhead.test(after)
                                && secretHead(tailNs.substring(with: NSRange(location: innerStart, length: shut - innerStart)), "")
                            if !markBeforeQuote.test(before) && !isKey { n = close }
                        }
                    }
                    valueLen = (lead as NSString).length + n
                }
            }
            let leadLen = (lead as NSString).length
            let value = restNs.substring(with: NSRange(location: leadLen, length: valueLen - (trail as NSString).length - leadLen))
            if onlyMarker.test(value) { continue }
            counter?.redacted += 1
            out += ns.substring(with: NSRange(location: last, length: start - last)) + lead + marker + trail
            last = start + valueLen
            from = last
        }
        return last > 0 ? out + ns.substring(from: last) : text
    }

    private static let gluedDigits = Re(#"[-_]?\p{Nd}+$"#)
    /// D58 h: a trailing digit run (ASCII or any Nd), optionally after one `_` or `-`, removed from a pair name.
    static func stripGluedDigits(_ name: String) -> String { gluedDigits.replace(name) { _ in "" } }

    /// Token-shaped (D53 e): 8+ characters with a digit, `+ / = _ -`, a lower-then-upper pair, or 20+ characters.
    static func tokenShaped(_ v: String) -> Bool {
        let n = (v as NSString).length
        return n >= 8 && (tokenMark.test(v) || n >= 20)
    }
    private static let tokenMark = Re("[0-9+/=_-]|[a-z][A-Z]")
    /// D73 F-1, tests only: the regex `keyAuthorizationMatches` replaces (exponential on runs after the name).
    static let keyAuthorizationBefore = Re(
        #"\#(b)((?:proxy-)?authorization["'\\\]]*[\#(wsNoNL)]*(?:[:=,](?!redacted)|=>|->)?[\#(wsNoNL)]*["'\\\[]*)(?![^A-Za-z0-9/>]*:redacted)([^/>]+)"#, true)
    private static let headMark = Re("[:=,>]")
    private static let leadingSchemeWord = Re("^(?:bearer|basic|token|digest|apikey|negotiate|ntlm|dpop|hawk)(?![A-Za-z0-9_])", true)
    private static let keyScheme = Re(#"\#(b)(bearer|basic|token|digest|apikey)([\#(wsNoNL)]+)([A-Za-z0-9._~+=-]{8,})"#, true)

    /// Auth schemes in keys (D57 b, c): an Authorization name in any code spelling takes the rest of the segment (with
    /// no separator only before a known scheme word), and a scheme word before a token-shaped value.
    private static func redactKeySchemes(_ key: String, _ counter: Counter?) -> String {
        let k = replaceAuth(key, keyAuthorizationMatches(key)) { _, g, _ in
            let head = g[1] ?? ""
            if !headMark.test(head) && !leadingSchemeWord.test(g[2] ?? "") { return g[0]! }
            counter?.redacted += 1
            return head + ":redacted"
        }
        return keyScheme.replace(k) { g in
            guard tokenShaped(g[3] ?? "") else { return g[0]! }
            counter?.redacted += 1
            return (g[1] ?? "") + (g[2] ?? "") + ":redacted"
        }
    }

    // MARK: - D73 F-1, F-2: Authorization heads without backtracking

    /// One match of an Authorization rule: its range and its groups (nil for a group that did not take part).
    struct AuthMatch {
        let range: NSRange
        let groups: [String?]
    }

    /// `ws` (JavaScript `\s`) or, without [newline], `wsNoNL`, on one UTF-16 unit (every member is in the BMP).
    static func wsUnit(_ c: UInt16, newline: Bool) -> Bool {
        switch c {
        case 0x09, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: return true
        case 0x0A: return newline
        default: return false
        }
    }
    /// ICU's `[A-Za-z0-9_]` under case-insensitive matching: it also holds KELVIN SIGN and LONG S (a test checks every
    /// BMP unit against ICU).
    static func ciWordUnit(_ c: UInt16) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x212A || c == 0x17F
    }
    /// ICU's `[A-Za-z0-9._~+/=-]` under case-insensitive matching (the first unit `authHeader`'s value can take).
    static func ciTokenStartUnit(_ c: UInt16) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x212A || c == 0x17F
            || c == 0x2E || c == 0x5F || c == 0x7E || c == 0x2B || c == 0x2F || c == 0x3D || c == 0x2D
    }
    /// ICU's `[^A-Za-z0-9/>]` under case-insensitive matching (a surrogate unit is in it, as its code point is).
    static func ciKeyAuthGapUnit(_ c: UInt16) -> Bool {
        !((c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x2F || c == 0x3E || c == 0x212A || c == 0x17F)
    }

    /// Whether the ASCII letters of [word] (and its other units exactly) start at [i], case-insensitively (no
    /// non-ASCII unit folds to a letter of `proxy-authorization` or `redacted` in ICU; a test checks it).
    private static func ciWordAt(_ u: [UInt16], _ i: Int, _ word: [UInt16]) -> Bool {
        if i + word.count > u.count { return false }
        for k in 0..<word.count {
            let w = word[k]
            let c = u[i + k]
            if w >= 0x61 && w <= 0x7A { if c | 0x20 != w || c < 0x41 || c > 0x7A { return false } } else if c != w { return false }
        }
        return true
    }
    private static let wordProxyAuthorization = Array("proxy-authorization".utf16)
    private static let wordAuthorization = Array("authorization".utf16)
    private static let wordRedacted = Array("redacted".utf16)

    /// The head both Authorization rules share, `(?:proxy-)?authorization["'\\\]]*[W]*(?:M)?[W]*["'\\\[]*`, after the
    /// name at [p0]: the first head end q (in the order ICU's backtracking tries them, each end once) where [ok] holds.
    /// The four runs are over disjoint classes, so ICU's order of ends (without repeats) is: for each mark option at the
    /// end E1 of the first `W` run (in alternation order), the second quote run's end down to E1's mark end; then the
    /// quote run after E1 down to E1; then every end from E1 - 1 down to p0. An end already tried fails again (what
    /// follows the head depends only on where it ends), so this is ICU's first match, in O(head) calls of [ok].
    private static func firstAuthHeadEnd(
        _ u: [UInt16], _ p0: Int, newline: Bool, keyMarks: Bool, _ ok: (Int) -> Bool
    ) -> Int? {
        let n = u.count
        func c1End(_ i: Int) -> Int { var i = i; while i < n, u[i] == 0x22 || u[i] == 0x27 || u[i] == 0x5C || u[i] == 0x5D { i += 1 }; return i }
        func c2End(_ i: Int) -> Int { var i = i; while i < n, u[i] == 0x22 || u[i] == 0x27 || u[i] == 0x5C || u[i] == 0x5B { i += 1 }; return i }
        func wEnd(_ i: Int) -> Int { var i = i; while i < n, wsUnit(u[i], newline: newline) { i += 1 }; return i }
        func down(_ hi: Int, _ lo: Int) -> Int? {
            var q = hi
            while q >= lo { if ok(q) { return q }; q -= 1 }
            return nil
        }
        let a = c1End(p0)
        let e1 = wEnd(a)
        var marks: [Int] = []
        if e1 < n, u[e1] == 0x3A || u[e1] == 0x3D || u[e1] == 0x2C, !keyMarks || !ciWordAt(u, e1 + 1, wordRedacted) { marks.append(e1 + 1) }
        if e1 + 1 < n, u[e1] == 0x3D, u[e1 + 1] == 0x3E { marks.append(e1 + 2) }
        if e1 + 1 < n, u[e1] == 0x2D, u[e1 + 1] == 0x3E { marks.append(e1 + 2) }
        for m in marks {
            let e2 = wEnd(m)
            if let q = down(c2End(e2), e2) { return q }
            if let q = down(e2 - 1, m) { return q }
        }
        if let q = down(c2End(e1), e1) { return q }
        return down(e1 - 1, p0)
    }

    /// Every match of an Authorization rule, leftmost first and not overlapping, as ICU finds them: a name at a word
    /// boundary, the head (`firstAuthHeadEnd`), then [rest] at the head's end (nil when it does not match there).
    private static func authMatches(
        _ u: [UInt16], newline: Bool, keyMarks: Bool, rest: (Int) -> (end: Int, groups: [NSRange])?
    ) -> [(NSRange, Int, [NSRange])] {
        let n = u.count
        var out: [(NSRange, Int, [NSRange])] = []
        var i = 0
        while i < n {
            let c = u[i] | 0x20
            guard c == 0x61 || c == 0x70, i == 0 || !ciWordUnit(u[i - 1]) else { i += 1; continue }
            let p0: Int
            if ciWordAt(u, i, wordProxyAuthorization) { p0 = i + 19 } else if ciWordAt(u, i, wordAuthorization) { p0 = i + 13 } else { i += 1; continue }
            var found: (end: Int, groups: [NSRange])?
            let q = firstAuthHeadEnd(u, p0, newline: newline, keyMarks: keyMarks) { q in
                found = rest(q)
                return found != nil
            }
            if let q, let f = found {
                out.append((NSRange(location: i, length: f.end - i), q, f.groups))
                i = f.end
            } else {
                i += 1
            }
        }
        return out
    }

    /// `keyAuthorization` (D57 b, c) without backtracking: after the head, a value of `[^/>]+` that is not a gap of
    /// `[^A-Za-z0-9/>]` before `:redacted`. Groups: 1 the head, 2 the value.
    static func keyAuthorizationMatches(_ s: String) -> [AuthMatch] {
        let u = Array(s.utf16)
        let n = u.count
        guard n >= 13 else { return [] }
        var bad: [Bool] = []
        func blocked(_ q: Int) -> Bool {
            if bad.isEmpty {
                // bad[i]: a run of gap units from i reaches `:redacted` (the negative lookahead holds there).
                bad = [Bool](repeating: false, count: n + 1)
                var i = n - 1
                while i >= 0 {
                    bad[i] = (u[i] == 0x3A && ciWordAt(u, i + 1, wordRedacted)) || (ciKeyAuthGapUnit(u[i]) && bad[i + 1])
                    i -= 1
                }
            }
            return bad[q]
        }
        let ns = s as NSString
        return authMatches(u, newline: false, keyMarks: true) { q in
            guard q < n, u[q] != 0x2F, u[q] != 0x3E, !blocked(q) else { return nil }
            var e = q
            while e < n, u[e] != 0x2F, u[e] != 0x3E { e += 1 }
            return (e, [NSRange(location: q, length: e - q)])
        }.map { r, q, g in
            AuthMatch(range: r, groups: [ns.substring(with: r), ns.substring(with: NSRange(location: r.location, length: q - r.location)), ns.substring(with: g[0])])
        }
    }

    /// What follows `authHeader`'s head (groups 2 to 4 of the rule), matched anchored at the head's end.
    private static let authHeaderRest = Re(
        #"(?!REDACTED\])(?:([A-Za-z][A-Za-z0-9-]*)[\#(ws)]+)?(?!REDACTED\]|=|(?:bearer|basic|token|digest|apikey|(?:proxy-)?authorization)(?![A-Za-z0-9_]))([A-Za-z0-9._~+/=-]+[^\#(ws)"'&,;}]*)"#
            + quoteTail,
        true)

    /// `authHeader` (D57 c) without backtracking over its head: groups 1 the head, 2 the scheme word, 3 the token,
    /// 4 a quoted tail.
    static func authHeaderMatches(_ s: String) -> [AuthMatch] {
        let u = Array(s.utf16)
        let n = u.count
        guard n >= 14 else { return [] }
        let ns = NSString(characters: u, length: n)
        let subject = ns as String
        return authMatches(u, newline: true, keyMarks: false) { q in
            guard q < n, ciTokenStartUnit(u[q]),
                  let m = authHeaderRest.re.firstMatch(in: subject, options: [.anchored, .withTransparentBounds], range: NSRange(location: q, length: n - q))
            else { return nil }
            return (m.range.location + m.range.length, (1..<m.numberOfRanges).map { m.range(at: $0) })
        }.map { r, q, g in
            var groups: [String?] = [ns.substring(with: r), ns.substring(with: NSRange(location: r.location, length: q - r.location))]
            for x in g { groups.append(x.location == NSNotFound ? nil : ns.substring(with: x)) }
            return AuthMatch(range: r, groups: groups)
        }
    }

    /// `Re.replaceWithMatch` over precomputed matches.
    private static func replaceAuth(_ s: String, _ ms: [AuthMatch], _ fn: (AuthMatch, [String?], String) -> String) -> String {
        if ms.isEmpty { return s }
        let ns = s as NSString
        var out = ""
        var at = 0
        for m in ms {
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
            out += fn(m, m.groups, s)
            at = m.range.location + m.range.length
        }
        return out + ns.substring(from: at)
    }

    /// Tests only: the old regex's matches in the same shape (range and groups).
    static func authMatchesBefore(_ re: Re, _ s: String) -> [AuthMatch] {
        let ns = s as NSString
        return re.matches(s).map { m in
            AuthMatch(range: m.range, groups: (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? nil : ns.substring(with: m.range(at: $0)) })
        }
    }

    // MARK: - Secret tokens (D45)

    /// D73 F-4: a whole token `local@domain` with a `.` inside the domain that is neither its first nor its last
    /// character: the language of `^[^@ws]+@[^@ws]+\.[^@ws]+$`, written so the domain's runs cannot overlap (the first
    /// `.` after the domain's first character is the split; linear).
    static let strongEmail = "^[^@\(ws)]+@[^@\(ws)][^@\(ws).]*\\.[^@\(ws)]+$"
    /// D73 F-4, tests only: the pattern before.
    static let strongEmailBefore = "^[^@\(ws)]+@[^@\(ws)]+\\.[^@\(ws)]+$"

    private static let strongTokens: [Re] = [
        Re("^(?:otp|pin|cvv|cvc|code|passcode|verification|verify|2fa|mfa)[-_ =:]?[0-9]{3,8}$", true),
        // D73 F-4: `^[^@ws]+@[^@ws]+\.[^@ws]+$` without the `.` overlap of its last two runs (same language).
        Re(strongEmail),
        Re("^\\+[0-9][0-9 -]{7,}$"),
        Re("^eyJ[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]*$"),
        Re("^(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{8,}$|^(?:ghp|gho|ghs|github_pat|xox[abpr]|bct|bcs|bci|AKIA)[A-Za-z0-9_-]{8,}$"),
    ]
    /// A named one-time code anywhere: "Code 482913", "otp: 4821".
    /// D73 F-5: `[ws]*[:=#]?[ws]*` (two runs that can take the same unit) is written `[ws]*(?:[:=#][ws]*)?` (same
    /// language; the match is the keyword through its 3–8 digits either way, so spans and groups are unchanged).
    static let namedCode = Re("\(b)(?:otp|pin|cvv|cvc|code|passcode)[\(ws)]*(?:[:=#][\(ws)]*)?[0-9]{3,8}\(b)", true)
    /// D73 F-5, tests only: the patterns before.
    static let namedCodeBefore = Re("\(b)(?:otp|pin|cvv|cvc|code|passcode)[\(ws)]*[:=#]?[\(ws)]*[0-9]{3,8}\(b)", true)
    static let codePairBefore = Re("\(b)(otp|pin|cvv|cvc|code|passcode)((?:[\(ws)]+(?:is|was|are))?[\(ws)]*[:=#]?[\(ws)]*)[0-9]{3,8}\(b)", true)
    /// An international phone number with spaces, dots or dashes (9+ digits).
    private static let phone = Re(#"\+[0-9]{1,3}(?:[ .\-]{1,2}\(?[0-9]{2,4}\)?){2,5}"#)

    private static func phoneSpans(_ text: String) -> [Range<Int>] {
        let ns = text as NSString
        return phone.matches(text).filter { m in
            ns.substring(with: m.range).utf8.filter { $0 >= 48 && $0 <= 57 }.count >= 9
        }.map { $0.range.location..<($0.range.location + $0.range.length) }
    }

    private static let spelledPassword = Re("p[a@4][s5$]{2}w[o0]rd|passwd", true)
    private static let decoration = Re("[0-9@$]")
    private static let letter = Re(#"\p{L}"#)
    private static let number = Re(#"\p{N}"#)
    private static let symbol = Re(#"[^\p{L}\p{N}\-_.~/:]"#)

    /// D45: one token of 8+ characters (code points) with a letter, a digit and a symbol (not `- _ . ~ / :`).
    static func isPasswordLikeToken(_ token: String) -> Bool {
        token.unicodeScalars.count >= 8 && letter.test(token) && number.test(token) && symbol.test(token)
    }

    /// One whitespace-free token that is a secret by itself (D45 rules 2-4).
    static func isSecretToken(_ token: String) -> Bool {
        // D66 b: no rule below matches fewer than 5 UTF-16 units (the shortest is an email `a@b.c`).
        if prechecksForTest && token.utf16.count < minSecretTokenUnits { return false }
        if strongTokens.contains(where: { $0.test(token) }) { return true }
        if spelledPassword.test(token) && decoration.test(token) { return true }
        return isPasswordLikeToken(token)
    }

    /// A route segment or screen name carrying a secret: a card in any
    /// spelling, a named code, a phone number, or a token that is a secret by
    /// itself. Plain words (`password`, `Step 2: Payment`) are kept.
    static func isSecretSegment(_ seg: String) -> Bool {
        let s = collapseSpaces(seg)
        if s.isEmpty { return false }
        if hasCardNumber(s) { return true }
        if namedCode.test(s) || !phoneSpans(s).isEmpty { return true }
        return jsSplit(s, " ").contains { isSecretToken($0) }
    }

    // MARK: - Free text

    // The backend Redactor's text rules (`src/agents/redaction.ts`).
    /// D60 `NOT_OPENER`: a quote right after a mark opens the next value (`api_key='v'`), so it does not close. The
    /// backend's unbounded lookbehind is bounded here by the quoted text's own limit (256), which is equivalent.
    private static let notOpener = #"(?<![:=>：＝][\#(ws)\p{Cf}]{0,256})"#
    /// D60 `QUOTE_TAIL`: after a token ending in `=`, a closed quoted string (through spaces or default-ignorables).
    private static let quoteTail = #"((?<==)[\#(ws)\p{Cf}]*(?:\\"[^"\n]{0,256}?"# + notOpener + #"\\"|\\'[^'\n]{0,256}?"# + notOpener
        + #"\\'|"[^"\n]{0,256}"# + notOpener + #""|'[^'\n]{0,256}"# + notOpener + #"'))?"#
    private static let keyAfter = Re(#"^[\#(ws)\p{Cf}]*(?:->|[:=])"#)
    private static let quoteEdges = Re(#"^[\#(ws)\p{Cf}]*\\?["']|\\?["']\z"#)
    /// Backend `PAIR_AT`: a name, its optional quotes, spaces or default-ignorables, then `->`, `:` or `=`.
    private static let redactorPairHead = Re(#"(["']?)([A-Za-z0-9_.-]{1,128})\1[\#(ws)\p{Cf}]{0,16}(?:->|[:=])"#)
    private static let redactorEndMark = Re(#"[:=>]\p{Cf}*\z"#)
    private static let redactorQuoteAhead = Re(#"[\#(ws)\p{Cf}]*(\\?)(["'])"#)

    /// D60 (backend `tailIsKey`): a quoted tail is the key of the next pair only when a separator follows it and its
    /// text is a sensitive name (`… "Authorization": "v"`).
    private static func tailIsKey(_ quoted: String, _ after: String) -> Bool {
        let inner = quoteEdges.replace(quoted) { _ in "" }
        return keyAfter.test(after) && sensitiveTextKey.test(stripGluedDigits(inner))
    }

    /// D60 (backend `pairAt`): a sensitive name and `:`, `=` or `->` start exactly at [i].
    private static func redactorPairAt(_ s: String, _ i: Int) -> Bool {
        let ns = s as NSString
        guard i <= ns.length,
              let m = redactorPairHead.re.firstMatch(in: s, options: .anchored, range: NSRange(location: i, length: ns.length - i))
        else { return false }
        // D62 a: the sensitive word must start the name or a word in it (`token`, `x_token`, `user.password`,
        // `accessToken`), so glued text (`qvyuabazksecret-99=>`) is not a next pair.
        let name = stripGluedDigits(ns.substring(with: m.range(at: 2)))
        return sensitiveWordStart.test(name) || sensitiveCamel.test(name)
    }
    private static let sensitiveWordStart = Re(
        "(?:^|[_.-])(?:password|passwd|secret|token|api[_-]?key|authorization|cookie|session[_-]?id|private[_-]?key|credential)", true)
    private static let sensitiveCamel = Re(
        "[a-z0-9](?:Password|Passwd|Secret|Token|Api[_-]?Key|Authorization|Cookie|Session[_-]?Id|Private[_-]?Key|Credential)")

    /// D60 (backend `pairBoundary`): where a value must end because a sensitive pair starts inside it, after a run of
    /// `/ = : > ;` or default-ignorables (`x/token="v"` → 1, `/token="v"` → 0); else -1.
    private static func pairBoundary(_ v: String) -> Int {
        let u = Array(v.utf16)
        var i = 0
        while i < u.count {
            if boundaryAt(u, i) == 0 {
                i += 1
                continue
            }
            var j = i
            while j < u.count, case let w = boundaryAt(u, j), w > 0 { j += w }
            if redactorPairAt(v, j) { return i }
            i = j
        }
        return -1
    }

    private static func slice(_ ns: NSString, _ from: Int, _ to: Int) -> String {
        let a = Swift.max(0, Swift.min(from, ns.length))
        let b = Swift.max(a, Swift.min(to, ns.length))
        return ns.substring(with: NSRange(location: a, length: b - a))
    }

    /// In an Authorization header any value after the scheme is the credential, in any casing and code spelling (D57 c):
    /// `Authorization: Bearer x`, `{\"Authorization\":\"Bearer x\"}`, `addHeader("Authorization", "Bearer x")`, `=>`, `->`,
    /// a tab or no separator (then only before a known scheme word).
    /// D73 F-2, tests only: the regex `authHeaderMatches` replaces (quadratic on runs after the name).
    static let authHeaderBefore = Re(
        #"\#(b)((?:proxy-)?authorization["'\\\]]*[\#(ws)]*(?:[:=,]|=>|->)?[\#(ws)]*["'\\\[]*)(?!REDACTED\])(?:([A-Za-z][A-Za-z0-9-]*)[\#(ws)]+)?(?!REDACTED\]|=|(?:bearer|basic|token|digest|apikey|(?:proxy-)?authorization)(?![A-Za-z0-9_]))([A-Za-z0-9._~+/=-]+[^\#(ws)"'&,;}]*)"#
            + quoteTail,
        true)
    private static let knownScheme = Re(#"^(?:bearer|basic|token|digest|apikey|negotiate|ntlm|dpop|hawk)\z"#, true)
    private static let markerAhead = Re(#"^[\#(ws)]+\[REDACTED\]"#)
    /// Scheme words in any casing (D57 b), only before a token-shaped value (D53 e; the value test is case-sensitive).
    private static let authScheme = Re(#"\#(b)(bearer|basic|token|digest|apikey)[\#(ws)]+([A-Za-z0-9._~+/=-]{8,})"# + quoteTail, true)
    private static let jwt = Re("\(b)eyJ[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]{5,}")
    /// The known key and token forms (backend `KNOWN_KEYS`), one alternative each; the rule is built from this list and
    /// the tests derive their samples from it (D68 a), so a form cannot be added without a test sample.
    static let knownKeyForms = [
        "bc(?:[isawpvt]|pd)_[A-Za-z0-9_-]{20,}", "bcsdk\\.v[0-9]+\\.[A-Za-z0-9_-]{20,}", "gh[pousr]_[A-Za-z0-9]{20,}", "github_pat_[A-Za-z0-9_]{20,}",
        "xox[abprs]-[A-Za-z0-9-]{10,}", "AKIA[0-9A-Z]{16}", "sk-[A-Za-z0-9_-]{20,}", "(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{8,}", "whsec_[A-Za-z0-9]{10,}",
        "AIza[0-9A-Za-z_-]{30,}",
    ]
    private static let knownKeys = Re("\(b)(?:" + knownKeyForms.joined(separator: "|") + ")\(b)")
    private static let urlUserinfo = Re("\(b)([a-z][a-z0-9+.-]{0,31}://)[^\(ws)/@:]+:[^\(ws)/@]+@", true)
    private static let sensitiveTextKey = Re(
        "password|passwd|secret|token|api[_-]?key|authorization|cookie|session[_-]?id|private[_-]?key|credential", true)
    /// The separator may be a run (`:=`, `==`, `=>`, `->`): the value starts after it. D62: the key may be quoted with
    /// escaped quotes, Cf may sit inside `=>` and `->`, and a `QUOTE_PREFIX` (group 4) may sit before the opening quote.
    private static let redactorPrefixClass = #"[^A-Za-z0-9_\#(ws)\p{Cf}"'\\,;&]"#
    private static let redactorPrefix = "(?:" + redactorPrefixClass + "{1,3}|" + redactorPrefixClass + "{0,2}[rubfRUBF])"
    private static let pair = Re(#"((?:\\?["'])?)([A-Za-z0-9_.-]{1,128})\1([\#(ws)\p{Cf}]*(?:-\p{Cf}*>|[:=](?:\p{Cf}*[=>])*)[\#(ws)\p{Cf}]*)("#
        + redactorPrefix + #"(?=\\?["']))?((?:\\?["'])?)(?=[^\#(ws)\p{Cf}"'&,;}=>])"#)
    /// D62 a (backend `NEXT_VALUE`): a spaced mark, then a quoted string (with D62 b openers) or an unquoted token.
    private static let nextValue = Re(#"[\#(ws)\p{Cf}]{1,16}(?:-\p{Cf}*>|[:=](?:\p{Cf}*[=>])*)[\#(ws)\p{Cf}]{0,16}(?:"#
        + redactorPrefix + #"?(?:"[^"\n]{0,256}"|'[^'\n]{0,256}')|[^\#(ws)"'&,;}]{1,256})"#)
    private static let onlyMarks = Re(#"^[:=>]+\z"#)
    /// A pair value that is only markers and punctuation is kept and not counted (D58, item 9).
    /// D70 b: the same language as `^[^\p{L}\p{N}]*(?:(?:\[REDACTED\]|:redacted)[^\p{L}\p{N}]*)+$` (at least one marker,
    /// otherwise no letter or number), which took 2^k steps on k adjacent markers before a letter.
    private static let markerOnlyValue = Re(#"^(?=[\s\S]*(?:\[REDACTED\]|:redacted))(?:[^\p{L}\p{N}]|\[REDACTED\]|:redacted)*$"#)
    static let markerOnlyValueBefore = Re(#"^[^\p{L}\p{N}]*(?:(?:\[REDACTED\]|:redacted)[^\p{L}\p{N}]*)+$"#)
    static func markerOnlyValueForTest(_ s: String, before: Bool) -> Bool { (before ? markerOnlyValueBefore : markerOnlyValue).test(s) }
    private static let spacedCard = Re("\(b)[0-9](?:[ -]?[0-9]){12,18}\(b)")

    // The backend's extra free-text rules.
    /// D62 c (backend `replaceByRun`): these patterns start with a run of `run` characters and match from any word
    /// boundary in it if and only if they match from the first one, so each is tried once per run, anchored at its
    /// first word boundary: linear, with exactly the matches of the global regex.
    private static func replaceByRun(_ s: String, _ re: Re, _ run: (UInt16) -> Bool, _ by: () -> String) -> String {
        let u = Array(s.utf16)
        let ns = s as NSString
        var out = ""
        var last = 0
        var i = 0
        func word(_ c: UInt16) -> Bool { (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F }
        while i < u.count {
            if !run(u[i]) || (i > 0 ? word(u[i - 1]) : false) == word(u[i]) {
                i += 1
                continue
            }
            if let m = re.re.firstMatch(in: s, options: [.anchored, .withTransparentBounds], range: NSRange(location: i, length: u.count - i)),
               m.range.length > 0 {
                out += ns.substring(with: NSRange(location: last, length: i - last)) + by()
                i += m.range.length
                last = i
                continue
            }
            while i < u.count && run(u[i]) { i += 1 }
        }
        return last == 0 ? s : out + ns.substring(from: last)
    }
    private static func emailRun(_ c: UInt16) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x2E || c == 0x5F || c == 0x25 || c == 0x2B || c == 0x2D
    }
    private static func namedSecretRun(_ c: UInt16) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x2D
    }
    private static let email = Re("\(b)[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}\(b)")
    private static let namedSecret = Re(
        "\(b)[A-Za-z0-9_-]*(?:secret|passwd|password|passcode|token|apikey|api_key|privatekey)[-_:=][A-Za-z0-9_-]{3,}\(b)", true)
    static let codePair = Re("\(b)(otp|pin|cvv|cvc|code|passcode)((?:[\(ws)]+(?:is|was|are))?[\(ws)]*(?:[:=#][\(ws)]*)?)[0-9]{3,8}\(b)", true)
    /// Tokens end at whitespace and at `/` (D56 c: `…/otp-482913` is judged as `otp-482913`).
    private static let token = Re("[^\(ws)\\u200B/]+")
    private static let percent = Re("%[0-9a-fA-F]{2}")

    /// Backend Redactor `VALUE_CHAR`: not whitespace and not `" ' & , ; }`.
    private static func redactorValueUnit(_ u: UInt16) -> Bool {
        switch u {
        case 0x22, 0x27, 0x26, 0x2C, 0x3B, 0x7D: return false
        default: return !unitIsJsSpace(u)
        }
    }

    /// D60/D62 (backend `scanValue`): the end of a value from [end]: value characters (up to the closing [q2] when it is
    /// an escaped quote), stopping at a boundary run before a sensitive pair. At the very start of a value ([first]) a
    /// run of only `: = >` belongs to the separator (`access_token::x`), not a boundary.
    private static func scanValue(_ s: String, _ u: [UInt16], _ start: Int, _ q2: String, first: Bool) -> (Int, Bool) {
        let ns = s as NSString
        let q2u = Array(q2.utf16)
        var end = start
        while end < u.count && redactorValueUnit(u[end])
            && !(q2u.count > 1 && end + q2u.count <= u.count && Array(u[end..<(end + q2u.count)]) == q2u) {
            if !q2u.isEmpty || boundaryAt(u, end) == 0 {
                end += 1
                continue
            }
            var j = end
            while j < u.count, case let w = boundaryAt(u, j), w > 0 { j += w }
            if redactorPairAt(s, j) && !(first && end == start && onlyMarks.test(slice(ns, end, j))) { return (end, true) }
            end = j
        }
        return (end, false)
    }

    private static func pairKeyUnit(_ c: UInt16) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x2E || c == 0x2D
    }

    /// The first `pair` match at or after [from], exactly as `pair.re.firstMatch` would find it, in linear time (D62 c).
    /// A match's key is a run of `[A-Za-z0-9_.-]` (at most 128) that ends at the end of its run, or one unit before it
    /// (the `-` of `->`): no other key end is followed by a separator. So in a run only its last 130 start positions
    /// (and a quote, possibly escaped, right before the run) can start a match; they are tried anchored, in order.
    /// ICU otherwise retries every start of a long run with up to 128 key lengths (34 ms on `1-` × 512).
    /// Whether `\p{Cf}` holds for the code point at [i] (as ICU classifies it), and its width; (false, 1) otherwise.
    private static func cfUnit(_ u: [UInt16], _ i: Int) -> (Bool, Int) {
        let c = u[i]
        if c < 0x80 { return (false, 1) }
        var w = 1
        var cp = UInt32(c)
        if c >= 0xD800 && c <= 0xDBFF && i + 1 < u.count && u[i + 1] >= 0xDC00 && u[i + 1] <= 0xDFFF {
            w = 2
            cp = 0x10000 + ((UInt32(c) - 0xD800) << 10) + (UInt32(u[i + 1]) - 0xDC00)
        }
        return (icuClass(cp) { String(utf16CodeUnits: Array(u[i..<(i + w)]), count: w) } & 2 != 0, w)
    }

    /// `\p{Cf}*` then `>` at [p] (the rest of a `->` mark).
    private static func arrowTail(_ u: [UInt16], _ p: Int) -> Bool {
        var k = p
        while k < u.count {
            let (cf, w) = cfUnit(u, k)
            if !cf { break }
            k += w
        }
        return k < u.count && u[k] == 0x3E
    }

    /// After a key that ends at [e]: an optional (escaped) closing quote, spaces or default-ignorables, then `:`, `=`
    /// or `-` … `>` (a superset of what the `pair` separator needs).
    private static func pairMarkCanFollow(_ u: [UInt16], _ e: Int) -> Bool {
        var k = e
        if k < u.count && u[k] == 0x5C { k += 1 }
        if k < u.count && (u[k] == 0x22 || u[k] == 0x27) { k += 1 }
        while k < u.count {
            let c = u[k]
            if c == 0x3A || c == 0x3D { return true }
            if c == 0x2D { return arrowTail(u, k + 1) }
            if unitIsJsSpace(c) {
                k += 1
                continue
            }
            let (cf, w) = cfUnit(u, k)
            if !cf { return false }
            k += w
        }
        return false
    }

    /// Tests only (D68 b differential): the leftmost Redactor `pair` match at or after [from], by the filtered search or
    /// by the plain ICU search, as all its group ranges.
    static func pairMatchSearch(_ s: String, from: Int, linear: Bool) -> [NSRange]? {
        let len = (s as NSString).length
        let m = linear ? nextPairMatch(s, Array(s.utf16), from: from) : pair.re.firstMatch(in: s, range: NSRange(location: from, length: len - from))
        return m.map { m in (0..<m.numberOfRanges).map { m.range(at: $0) } }
    }

    /// Tests only (EA-21p differential): like [pairMatchSearch] with `linear: true`, but every search shares one
    /// dead-end memo, as `pairs` does, in the order of [froms].
    static func pairMatchSearchShared(_ s: String, froms: [Int]) -> [[NSRange]?] {
        let u = Array(s.utf16)
        let dead = PairDeadEnds()
        return froms.map { from in nextPairMatch(s, u, from: from, dead).map { m in (0..<m.numberOfRanges).map { m.range(at: $0) } } }
    }

    /// EA-21p (Android EA-20p `PairStarts` notes): key ends after which the rest of `pair` is known to fail. For an
    /// unquoted start group 1 and `\1` are empty, so what follows the key depends only on where the key ends; and in a
    /// key run ending at E the key can end only at E, or at E-1 when that `-` starts `->` (any other key unit is followed
    /// by a key unit, which starts no mark). So once an anchored attempt from an unquoted start fails, each of those two
    /// ends it could reach fails for every start: they are noted, and a later start that can reach only noted ends is
    /// not tried (it would fail). Quoted starts are always tried and note nothing. The facts hold for the whole string,
    /// so one memo serves every search of a `pairs` pass.
    final class PairDeadEnds {
        var whole = Set<Int>()
        var arrow = Set<Int>()
    }

    private static func nextPairMatch(_ s: String, _ u: [UInt16], from: Int, _ dead: PairDeadEnds = PairDeadEnds()) -> NSTextCheckingResult? {
        let n = u.count
        var i = from
        while i < n {
            while i < n && !pairKeyUnit(u[i]) { i += 1 }
            if i >= n { break }
            let r0 = i
            var r1 = i
            while r1 < n && pairKeyUnit(u[r1]) { r1 += 1 }
            // D68 b (Android `PairStarts`): a key ends at the run's end (then an optional closing quote, spaces or
            // default-ignorables, and `:` `=` or `->`), or one unit before it at a `-` that starts `->`. When neither can
            // follow, no start in the run matches, so none is tried (a run of `_ . -` otherwise cost 130 anchored
            // attempts, each backing off over 128 key lengths).
            if !pairMarkCanFollow(u, r1) && !(u[r1 - 1] == 0x2D && arrowTail(u, r1)) {
                i = r1
                continue
            }
            var starts: [Int] = []
            if r0 - 2 >= from && u[r0 - 2] == 0x5C && (u[r0 - 1] == 0x22 || u[r0 - 1] == 0x27) { starts.append(r0 - 2) }
            if r0 - 1 >= from && (u[r0 - 1] == 0x22 || u[r0 - 1] == 0x27) { starts.append(r0 - 1) }
            starts += Swift.max(r0, r1 - 130)..<r1
            let arrowEnd = u[r1 - 1] == 0x2D && arrowTail(u, r1)
            for p in starts {
                let unquoted = p >= r0
                // The key ends this unquoted start can reach (1...128 units) and that are not yet known to fail.
                let wholeReach = r1 - p <= 128
                let arrowReach = arrowEnd && r1 - 1 - p >= 1 && r1 - 1 - p <= 128
                if unquoted && !(wholeReach && !dead.whole.contains(r1)) && !(arrowReach && !dead.arrow.contains(r1 - 1)) { continue }
                if let m = pair.re.firstMatch(in: s, options: .anchored, range: NSRange(location: p, length: n - p)) { return m }
                if unquoted {
                    if wholeReach { dead.whole.insert(r1) }
                    if arrowReach { dead.arrow.insert(r1 - 1) }
                }
            }
            i = r1
        }
        return nil
    }

    /// `key=value`, `key: value`, `"key": "value"` with a sensitive key (backend `redactPairs`, one linear pass).
    /// D60: an unquoted value stops before the next sensitive pair inside it, after a boundary run; a value that is
    /// exactly a marker is that marker; a value ending in a mark before a closed quote takes the quoted string too.
    private static func pairs(_ s: String, _ n: inout Int) -> String {
        let ns = s as NSString
        let u = Array(s.utf16)
        let len = ns.length
        var out = ""
        var last = 0
        var from = 0
        let dead = PairDeadEnds()
        while from <= len, let m = nextPairMatch(s, u, from: from, dead) {
            func g(_ i: Int) -> String {
                let r = m.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
            let (q, key, sep, pre, q2) = (g(1), g(2), g(3), g(4), g(5))
            let valueStart = m.range.location + m.range.length
            // D58 h: a trailing digit run (with an optional `_`/`-` before it) is not part of the name.
            if !sensitiveTextKey.test(stripGluedDigits(key)) {
                from = m.range.location + max(m.range.length, 1)
                continue
            }
            var end = valueStart
            // A value that already starts with a marker is that marker, unless value text is glued to it
            // (`Authorization: [REDACTED]%20abc` still takes the rest).
            if q2.isEmpty, let mk = [redacted, ":redacted"].first(where: {
                ns.range(of: $0, options: [.literal, .anchored], range: NSRange(location: end, length: len - end)).location != NSNotFound
            }) {
                let a = end + (mk as NSString).length
                if a >= len || !redactorValueUnit(u[a]) || boundaryAt(u, a) > 0 {
                    from = a
                    continue
                }
            }
            var cutHere: Bool
            (end, cutHere) = scanValue(s, u, end, q2, first: true)
            // D62 a: a value that is, or ends in, an auth scheme word takes the token after it too, chaining.
            if q2.isEmpty {
                var lo = valueStart
                while !cutHere && end > lo && schemeEnd(slice(ns, Swift.max(lo, end - 16), end)) {
                    guard let sp = spacesAt.re.firstMatch(in: s, options: .anchored, range: NSRange(location: end, length: len - end))?.range.length,
                          sp > 0 else { break }
                    let (e2, c2) = scanValue(s, u, end + sp, "", first: false)
                    if e2 == end + sp { break }
                    lo = end + sp
                    end = e2
                    cutHere = c2
                }
            }
            // D62 a, fail closed: an unquoted value that is itself a sensitive key before a spaced mark takes that mark
            // and the next value too.
            if q2.isEmpty && !cutHere && end > valueStart && sensitiveTextKey.test(slice(ns, valueStart, end)),
               let nv = nextValue.re.firstMatch(in: s, options: .anchored, range: NSRange(location: end, length: len - end)) {
                end += nv.range.length
            }
            // Nothing before the next pair: no marker for an empty value.
            if end == valueStart && q2.isEmpty {
                from = valueStart
                continue
            }
            // D60, fail closed: a value that ends in a mark right before a quote takes that quoted string too.
            if q2.isEmpty && redactorEndMark.test(slice(ns, valueStart, end)) {
                let window = slice(ns, end, end + 64)
                if let qm = redactorQuoteAhead.re.firstMatch(in: window, options: .anchored, range: NSRange(location: 0, length: (window as NSString).length)) {
                    let wns = window as NSString
                    let esc = qm.range(at: 1).length
                    let quote = wns.substring(with: qm.range(at: 1)) + wns.substring(with: qm.range(at: 2))
                    if let shut = jsIndexOf(s, quote, from: end + qm.range.length), shut > 0 {
                        let close = shut + esc + 1
                        let opener = markBeforeQuote.test(slice(ns, shut - 32, shut))
                        if !opener && !tailIsKey(slice(ns, end, close), slice(ns, close, close + 32)) { end = close }
                    }
                }
            }
            // Already redacted (`token=[REDACTED]`, `password=:redacted`): left as is and not counted again.
            let value = slice(ns, valueStart, end)
            if markerOnlyValue.test(value) {
                from = end
                continue
            }
            let q2Len = (q2 as NSString).length
            let close = q2Len > 0 && end + q2Len <= len && ns.substring(with: NSRange(location: end, length: q2Len)) == q2 ? q2 : ""
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + q + key + q + sep + pre + q2 + redacted + close
            last = end + (close as NSString).length
            from = last
            n += 1
        }
        return last > 0 ? out + ns.substring(from: last) : s
    }

    private static func scrub(_ value: String, max: Int, passwordTokens: Bool) -> (String, Int) {
        // A cut can leave a fragment that is a match by itself (`otp-48291`, `password==`): scrub again until
        // stable (D53 c). Without a cut one pass is already stable. Every pass counts, as on the backend.
        // D62 f″: only a value that really was cut is scrubbed again.
        var (out, n) = scrubOnce(value, passwordTokens: passwordTokens)
        var cut = (out as NSString).length > max
        out = cutWhole(out, max)
        var i = 0
        while i < 3 && cut && (out as NSString).length >= max - (redacted as NSString).length {
            var (next, m) = scrubOnce(out, passwordTokens: passwordTokens)
            cut = (next as NSString).length > max
            next = cutWhole(next, max)
            n += m
            if next == out { break }
            out = next
            i += 1
        }
        return (out, n)
    }

    private static func splitMarkers(_ s: String) -> [String] { jsSplit(s, redacted) }

    private static func scrubOnce(_ value: String, passwordTokens: Bool) -> (String, Int) {
        var n = 0
        var out = value
        if percent.test(out) {
            // Up to two decodings (D49 b); the deeper one shows the most, so it is preferred. A third only for a pair
            // (D58 c': `%25253D`).
            let once = percentDecode(out)
            let twice = percentDecode(once)
            let thrice = percentDecode(twice)
            func hides(_ t: String) -> Bool {
                hasCardNumber(t) || !phoneSpans(t).isEmpty || redactSecretPairs(t, marker: redacted) != t
                    || jsSplit(spaces.re.stringByReplacingMatches(in: t, range: NSRange(location: 0, length: (t as NSString).length), withTemplate: "\u{0}"), "\u{0}")
                    .contains { splitMarkers($0).contains(where: isSecretToken) }
            }
            if thrice != twice && redactSecretPairs(thrice, marker: redacted) != thrice {
                out = thrice
            } else if twice != once && hides(twice) {
                out = twice
            } else if hides(once) {
                out = once
            }
        }
        let cards = cardSpans(out)
        if !cards.isEmpty {
            out = replaceSpans(out, cards, redacted)
            n += cards.count
        }
        let pairCount = Counter()
        out = redactSecretPairs(out, marker: redacted, pairCount)
        n += pairCount.redacted
        let phones = phoneSpans(out)
        if !phones.isEmpty {
            out = replaceSpans(out, phones, redacted)
            n += phones.count
        }
        // The Redactor: cards first (D57), then its text rules (a rule that declines a match does not count), then pairs.
        out = spacedCard.replace(out) { g in
            let d = g[0]!.utf8.filter { $0 >= 48 && $0 <= 57 }.map { $0 - 48 }
            guard (13...19).contains(d.count), luhn(d) else { return g[0]! }
            n += 1
            return redacted
        }
        // D62 a: the scheme rule runs first (as at HEAD), so a scheme word inside a value never hides its token.
        // D68 b: it and the Authorization rule run only when their precheck holds (`precheckHolds`, same output).
        if !prechecksForTest || precheckHolds("authScheme", out) { out = authScheme.replaceWithMatch(out) { m, g, source in
            // D60: the token stops before a sensitive pair inside it; uncut, it takes a quoted string after a trailing `=`.
            let v = g[2] ?? ""
            let b = pairBoundary(v)
            let t = b >= 0 ? (v as NSString).substring(to: b) : v
            let at = m.range.location + m.range.length
            let keep = b >= 0 || (g[3] != nil && tailIsKey(g[3]!, slice(source as NSString, at, at + 32))) ? g[3] ?? "" : ""
            guard tokenShaped(t) else { return g[0]! }
            let by = "\(g[1] ?? "") \(redacted)" + (b >= 0 ? (v as NSString).substring(from: b) : "") + keep
            if by != g[0]! { n += 1 }
            return by
        } }
        if !prechecksForTest || precheckHolds("authHeader", out) { out = replaceAuth(out, authHeaderMatches(out)) { m, g, source in
            let head = g[1] ?? ""
            let sns = source as NSString
            let at = m.range.location + m.range.length
            let after = sns.substring(from: at)
            if (!headMark.test(head) && !knownScheme.test(g[2] ?? "")) || (g[2] == nil && markerAhead.test(after)) { return g[0]! }
            // D60: the token stops before a sensitive pair inside it (`Bearer x/token="v"`); that pair is redacted later.
            let tok = g[3] ?? ""
            let b = pairBoundary(tok)
            if b == 0 { return g[0]! }
            let keep = b > 0 || (g[4] != nil && tailIsKey(g[4]!, slice(sns, at, at + 32))) ? g[4] ?? "" : ""
            let by = head + (g[2].map { $0 + " " } ?? "") + redacted + (b > 0 ? (tok as NSString).substring(from: b) : "") + keep
            if by != g[0]! { n += 1 }
            return by
        } }
        out = jwt.replace(out) { _ in n += 1; return redacted }
        out = knownKeys.replace(out) { _ in n += 1; return redacted }
        // D66 b: each rule below runs only when the text holds a character every match of it needs (same output). The
        // needed characters are [precheckNeeds]; a test checks each rule never matches without them (D68 a).
        let off = !prechecksForTest
        var at = off
        var mark = off
        var namedSep = off
        var digits3 = off
        var run = 0
        for c in out.utf16 {
            switch c {
            case 0x40: at = true
            case 0x3A, 0x3D: mark = true; namedSep = true
            case 0x3E: mark = true
            case 0x2D, 0x5F: namedSep = true
            default: break
            }
            run = c >= 0x30 && c <= 0x39 ? run + 1 : 0
            if run >= 3 { digits3 = true }
        }
        if at { out = urlUserinfo.replace(out) { g in n += 1; return "\(g[1] ?? "")\(redacted)@" } }
        if mark { out = pairs(out, &n) }
        if at { out = replaceByRun(out, email, emailRun) { n += 1; return redacted } }
        if namedSep { out = replaceByRun(out, namedSecret, namedSecretRun) { n += 1; return redacted } }
        if digits3 { out = codePair.replace(out) { g in n += 1; return "\(g[1] ?? "")\(g[2] ?? "")\(redacted)" } }
        if passwordTokens {
            // Each part of a token between markers is judged on its own: `hunter2-Pa55word!/#/password="[REDACTED]"`.
            out = token.replace(out) { g in
                splitMarkers(g[0]!).enumerated().map { i, part -> String in
                    if part.isEmpty || !isSecretToken(part) { return part }
                    n += 1
                    // The quote that closes a quoted marker stays, escaped or not: `"[REDACTED]"…`, `\"[REDACTED]\"…`.
                    let q = (part as NSString).substring(to: firstMatchLength(closingQuote, part))
                    return i > 0 && !q.isEmpty ? q + redacted : redacted
                }.joined(separator: redacted)
            }
        }
        // Adjacent markers are one (`[REDACTED][REDACTED]` would read as a new value next time).
        return (markerRun.replace(out) { _ in redacted }, n)
    }

    private static let markerRun = Re("(?:\\[REDACTED\\]){2,}")

    /// D68 a, tests only: false runs every rule without its precheck (the precheck-on vs precheck-off differential).
    nonisolated(unsafe) static var prechecksForTest = true
    /// The shortest text any `isSecretToken` rule matches (an email `a@b.c`).
    static let minSecretTokenUnits = 5
    /// What each prechecked free-text rule needs: one of these characters (`digits` = 3 ASCII digits in a row).
    static let precheckNeeds: [String: String] = ["urlUserinfo": "@", "email": "@", "pairs": ":=>", "namedSecret": "-_:=", "codePair": "digits"]
    /// D68 b: the two auth rules need a word, not a character. `authScheme` needs its token, a run of 8 units of
    /// `[A-Za-z0-9._~+/=-]`; `authHeader` needs `authorization`. Both match case-insensitively, so the units that ICU
    /// folds to an ASCII letter (KELVIN SIGN, LONG S) count as letters here. ICU does not match dotted or dotless I
    /// (U+0130, U+0131) to `i` (checked by a test), so they are not folded (D70 d: no fold that cannot change an output).
    static let wordPrechecks = ["authScheme", "authHeader"]
    static func precheckHolds(_ name: String, _ s: String) -> Bool {
        func fold(_ c: UInt16) -> UInt16 {
            switch c {
            case 0x41...0x5A: return c + 0x20
            case 0x212A: return 0x6B
            case 0x17F: return 0x73
            default: return c
            }
        }
        switch name {
        case "authScheme":
            var run = 0
            for c in s.utf16 {
                let f = fold(c)
                let ok = (f >= 0x61 && f <= 0x7A) || (f >= 0x30 && f <= 0x39) || f == 0x2E || f == 0x5F || f == 0x7E || f == 0x2B || f == 0x2F
                    || f == 0x3D || f == 0x2D
                run = ok ? run + 1 : 0
                if run >= 8 { return true }
            }
            return false
        case "authHeader":
            let word = Array("authorization".utf16)
            let f = s.utf16.map(fold)
            if f.count < word.count { return false }
            for i in 0...(f.count - word.count) where f[i] == 0x61 {
                var k = 1
                while k < word.count && f[i + k] == word[k] { k += 1 }
                if k == word.count { return true }
            }
            return false
        default:
            return true
        }
    }
    /// Tests only: whether the rule [name] matches anywhere in [s].
    static func precheckRuleMatches(_ name: String, _ s: String) -> Bool {
        switch name {
        case "urlUserinfo": return urlUserinfo.test(s)
        case "email": return email.test(s)
        case "pairs": return nextPairMatch(s, Array(s.utf16), from: 0) != nil
        case "namedSecret": return namedSecret.test(s)
        case "codePair": return codePair.test(s)
        case "authScheme": return authScheme.test(s)
        case "authHeader": return !authHeaderMatches(s).isEmpty
        default: return false
        }
    }
    /// Tests only: whether `isSecretToken` holds without its length precheck.
    static func isSecretTokenWithoutPrecheck(_ t: String) -> Bool {
        let was = prechecksForTest
        prechecksForTest = false
        defer { prechecksForTest = was }
        return isSecretToken(t)
    }
    private static let closingQuote = Re(#"^\\?["']"#)

    /// Cut at [max] UTF-16 units without splitting a surrogate pair, and drop a `:redacted`, `[REDACTED]` or `:id`
    /// the cut would split, so no partial marker is ever left (D53 c).
    static func cutWhole(_ text: String, _ max: Int) -> String {
        let ns = text as NSString
        if ns.length <= max { return text }
        var end = (text.dartPrefix(max) as NSString).length
        for m in [":redacted", redacted, ":id"] {
            var r = ns.range(of: m, options: .literal)
            while r.location != NSNotFound && r.location < end {
                if r.location + r.length > end { end = r.location }
                r = ns.range(of: m, options: .literal, range: NSRange(location: r.location + 1, length: ns.length - r.location - 1))
            }
        }
        return ns.substring(to: end)
    }

    /// Free text (property values, labels): cards in any spelling (also
    /// percent-encoded), phones, the backend Redactor's rules, emails,
    /// secret-named tokens, named codes and password-like tokens become
    /// `[REDACTED]`; then cut to [max] UTF-16 units (D49 c: never before).
    static func scrubText(_ value: String, max: Int = 256, _ counter: Counter? = nil) -> String {
        // D62 f: a value longer than 1,024 UTF-16 units is replaced whole before any rule runs.
        if (value as NSString).length > maxTextUnits {
            counter?.redacted += 1
            return redacted
        }
        let (out, n) = scrub(value, max: max, passwordTokens: true)
        counter?.redacted += n
        return out
    }

    private static let markerThenText = Re(#"(?:\[REDACTED\]|:redacted)[\#(wsNoNL)]*[^\#(ws)"'\])}]"#)

    /// The stored element label (backend `safeLabel`, D56 d, D57): nil (counted) when the scrubber would change it; nil
    /// without a count when it already holds a marker followed by more text; otherwise cut at 40 UTF-16 units without
    /// splitting a pair or a marker.
    static func safeLabel(_ label: String, _ counter: Counter? = nil) -> String? {
        if (label as NSString).length > maxTextUnits {
            counter?.redacted += 1
            return redacted
        }
        if looksSensitive(label) {
            counter?.redacted += 1
            return nil
        }
        if markerThenText.test(label) { return nil }
        return cutWhole(label, 40)
    }

    /// D62 f: free text (a property value, a label) longer than this many UTF-16 units is replaced whole by
    /// `[REDACTED]` before any rule runs; keys are cut to it before their scrub (and to 200 after it).
    static let maxTextUnits = 1024

    /// [s] cut to at most [max] UTF-16 units without splitting a surrogate pair (backend `cutUnits`).
    static func cutUnits(_ s: String, _ max: Int) -> String {
        let ns = s as NSString
        if ns.length <= max { return s }
        let c = ns.character(at: max - 1)
        return ns.substring(to: c >= 0xD800 && c <= 0xDBFF ? max - 1 : max)
    }

    /// Adjacent `[REDACTED]` markers as one (D57 d).
    static func mergeMarkers(_ s: String) -> String { markerRun.replace(s) { _ in redacted } }

    /// True when [scrubText] would change the value (event and outcome names are refused, as the backend does).
    static func looksSensitive(_ value: String) -> Bool {
        // As backend `scrubText`: a value over the D62 f cap is replaced whole, which counts.
        (value as NSString).length > maxTextUnits || scrub(value, max: 100_000, passwordTokens: true).1 > 0
    }


    // MARK: - Ids

    private static let idPatterns: [Re] = [
        Re("^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$", true),
        Re(#"^\p{Nd}+$"#),
        Re("^(?=.*[0-9])[0-9a-f]{8,}$", true),
        // D73 F-4: `^[^@ws]+@[^@ws]+\.[^@ws]+$` without the `.` overlap of its last two runs (same language).
        Re(strongEmail),
        Re("^[0-9]{4}-[0-9]{2}-[0-9]{2}"),
    ]
    private static let opaqueChars = Re("^[A-Za-z0-9_-]+$")
    private static let word = Re("^[A-Za-z]+$")
    private static let shortNumber = Re("^[0-9]{1,4}$")
    private static let asciiLetter = Re("[A-Za-z]")

    /// Opaque tokens: 16+ chars of [A-Za-z0-9_-], 3+ digits, a letter, not made of words and short numbers.
    private static func isOpaqueToken(_ seg: String) -> Bool {
        if seg.utf16.count < 16 || !opaqueChars.test(seg) { return false }
        if seg.utf8.filter({ $0 >= 48 && $0 <= 57 }).count < 3 || !asciiLetter.test(seg) { return false }
        return !seg.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "-" || $0 == "_" })
            .allSatisfy { word.test(String($0)) || shortNumber.test(String($0)) }
    }

    static func isIdLike(_ seg: String) -> Bool { idPatterns.contains { $0.test(seg) } || isOpaqueToken(seg) }

    // MARK: - Screen keys (D46, D47)

    private static let scheme = Re("^[a-z][a-z0-9+.-]*://", true)
    private static let uuidOrHex = Re(
        "^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$|^(?=.*[0-9])(?=.*[a-f])[0-9a-f]{8,}$", true)

    static func isUrlShaped(_ raw: String) -> Bool {
        scheme.test(raw) || jsStartsWith(raw, "/") || jsStartsWith(raw, "#/") || jsStartsWith(raw, "#!/")
    }

    /// The path of a URL-shaped route; `native` and `path` never read the fragment, `hash` does, none infers `#/`.
    /// UTF-16 throughout (a `/`, `#` or `?` before a combining mark still counts, I-P3-5).
    private static func routeOf(_ raw: String, mode: String?) -> String {
        var path = raw
        var frag = ""
        if let m = scheme.re.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) {
            // scheme://authority/path?query#fragment: the authority is not part of the route.
            let rest = (raw as NSString).substring(from: m.range.length) as NSString
            let cut = rest.rangeOfCharacter(from: CharacterSet(charactersIn: "/?#"))
            if cut.location != NSNotFound {
                path = rest.substring(from: cut.location)
                if jsStartsWith(path, "?") || jsStartsWith(path, "#") { path = "/" + path }
            } else {
                path = "/"
            }
        }
        if let hashAt = jsIndexOf(path, "#") {
            frag = (path as NSString).substring(from: hashAt + 1)
            path = (path as NSString).substring(to: hashAt)
        }
        if let q = jsIndexOf(path, "?") { path = (path as NSString).substring(to: q) }
        let hashRoute = mode == "hash" || (mode == nil && (jsStartsWith(frag, "/") || jsStartsWith(frag, "!/")))
        if hashRoute && !frag.isEmpty {
            // A further `#` is an in-route anchor and goes like the query (D56 c).
            let r0 = jsStartsWith(frag, "!") ? (frag as NSString).substring(from: 1) : frag
            let cut = (r0 as NSString).rangeOfCharacter(from: CharacterSet(charactersIn: "?#"))
            let r = cut.location == NSNotFound ? r0 : (r0 as NSString).substring(to: cut.location)
            return jsStartsWith(r, "/") ? r : "/" + r
        }
        return path
    }

    private static func normalizeSegment(_ raw: String, _ counter: Counter?, urlShaped: Bool) -> String {
        // In a URL-shaped key an encoded `#` or `?` stays encoded: decoded it would read as URL syntax next time (D53 c).
        let seg = redactSecretPairs(collapseSpaces(nfc(percentDecode(raw, urlShaped: urlShaped))), marker: ":redacted", counter, mode: .segment)
        if seg.isEmpty { return seg }
        // A UUID or hex id is an id even when its digit groups pass the card check.
        if uuidOrHex.test(seg) { return ":id" }
        let twice = collapseSpaces(percentDecode(seg))
        if isSecretSegment(seg) || (twice != seg && isSecretSegment(twice)) {
            counter?.redacted += 1
            return ":redacted"
        }
        if jsStartsWith(seg, ":") { return seg }
        if isIdLike(seg) { return ":id" }
        if looksSensitive(seg) {
            counter?.redacted += 1
            return ":redacted"
        }
        return seg
    }

    /// Longest stored key, in UTF-16 code units (EA-10h).
    static let keyMaxUnits = 200

    private static let trailingSpaces = Re("[\(ws)\\u180E\\u200B]+$")
    private static let edgeSpaces = Re("^[\(ws)\\u180E\\u200B]+|[\(ws)\\u180E\\u200B]+$")
    /// `edgeSpaces` removed, without the regex (QA EA-33b R-3: its `…+$` branch rescanned a long inner run of spaces,
    /// NBSP or ZWSP from every start, 0.6 s on a 1,024-unit key). As in ICU, `$` also matches before a final line
    /// terminator; the only one outside the set is U+0085, which stays.
    private static func trimEdges(_ s: String) -> String {
        let u = Array(s.utf16)
        let n = u.count
        func edge(_ c: UInt16) -> Bool { c == 0x180E || c == 0x200B || unitIsJsSpace(c) }
        var a = 0
        while a < n && edge(u[a]) { a += 1 }
        if a == n { return a == 0 ? s : "" }
        var e = n
        var keep = n
        if edge(u[n - 1]) {
            while e > a && edge(u[e - 1]) { e -= 1 }
        } else if u[n - 1] == 0x85 {
            e = n - 1
            while e > a && edge(u[e - 1]) { e -= 1 }
            keep = n - 1
        }
        if a == 0 && e == n { return s }
        let ns = s as NSString
        return ns.substring(with: NSRange(location: a, length: e - a)) + ns.substring(with: NSRange(location: keep, length: n - keep))
    }

    /// Tests only: the regex `edgeSpaces` removal that [trimEdges] replaces.
    static func trimEdgesByRegex(_ s: String) -> String { edgeSpaces.replace(s) { _ in "" } }
    static func trimEdgesForTest(_ s: String) -> String { trimEdges(s) }

    /// Cut at 200 UTF-16 units (never splitting a surrogate pair or a marker, D53 c), then drop the
    /// trailing Unicode spaces (and, for screen keys, a trailing `/`) the cut exposes.
    private static func cutKey(_ key: String, screen: Bool) -> String {
        if key.utf16.count <= keyMaxUnits { return key }
        var out = cutWhole(key, keyMaxUnits)
        while true {
            var next = trailingSpaces.replace(out) { _ in "" }
            if screen && next.utf16.count > 1 && next.hasSuffix("/") { next.removeLast() }
            if next == out { break }
            out = next
        }
        return out.isEmpty ? (screen ? "/" : out) : out
    }

    private static let multiSlash = Re("/{2,}")
    private static let slashRun = Re("/{5,}")
    private static let leadingScheme = Re("^([a-z][a-z0-9+.-]*):", true)

    /// The canonical screen key (backend `normalizeScreenKey`): URL-shaped
    /// routes keep their path only; plain names keep `#` and `?` as text.
    /// Each `/` segment is percent-decoded, NFC, whitespace-collapsed (never
    /// `-`), case-preserved; secrets → `:redacted`, ids → `:id`. Repeated and
    /// trailing slashes go; empty → `/`; ≤ 200 UTF-16 units.
    static func normalizeScreenKey(_ raw: String, routeMode: String? = nil, _ counter: Counter? = nil) -> String {
        // The passes after the first mostly see the segments the first one returned: each distinct segment is
        // normalized once per key, and its count replayed (D68 b; the function is pure).
        let memo = SegmentMemo()
        return fixedPoint(cutUnits(raw, maxTextUnits)) { screenKeyOnce($0, routeMode: routeMode, counter, memo) }
    }

    /// Normalizes again until the key stops changing, at most 4 passes in all (D53 c).
    private static func fixedPoint(_ raw: String, _ once: (String) -> String) -> String {
        var key = once(raw)
        for _ in 0..<3 {
            let next = once(key)
            if next == key { break }
            key = next
        }
        return key
    }

    final class SegmentMemo {
        var done: [String: (String, Int)] = [:]
    }

    private static func screenKeyOnce(_ raw: String, routeMode: String?, _ counter: Counter?, _ memo: SegmentMemo? = nil) -> String {
        var s = jsTrim(nfc(raw))
        let urlShaped = isUrlShaped(s)
        if urlShaped { s = routeOf(s, mode: routeMode) }
        // D62 c: a run of 5+ slashes acts exactly like 4, so it is shortened first.
        s = slashRun.replace(s) { _ in "////" }
        let raw0 = jsSplit(s, "/")
        // A card spread over segments (`4111/1111/1111/1111`) redacts every segment it touches.
        let decoded = raw0.map { collapseSpaces(nfc(percentDecodeTwice($0))) }
        let joined = decoded.joined(separator: "/")
        // D62 c: linear. Spans come in order, so one walk over the segment offsets serves them all.
        var cardSegs = Set<Int>()
        let spans = cardSpans(joined)
        var at = 0
        var k = 0
        for (i, d) in decoded.enumerated() {
            if k >= spans.count { break }
            let len = (d as NSString).length
            while k < spans.count && spans[k].upperBound <= at { k += 1 }
            var j = k
            while j < spans.count && spans[j].lowerBound < at + len {
                if spans[j].upperBound > at {
                    cardSegs.insert(i)
                    break
                }
                j += 1
            }
            at += len + 1
        }
        var parts = raw0.enumerated().map { i, p -> String in
            if !cardSegs.contains(i) {
                guard let memo else { return normalizeSegment(p, counter, urlShaped: urlShaped) }
                let key = (urlShaped ? "u" : "n") + p
                if let (seg, c) = memo.done[key] {
                    counter?.redacted += c
                    return seg
                }
                let local = Counter()
                let seg = normalizeSegment(p, local, urlShaped: urlShaped)
                memo.done[key] = (seg, local.redacted)
                counter?.redacted += local.redacted
                return seg
            }
            counter?.redacted += 1
            return ":redacted"
        }
        // `password:/x` (D58 b): a segment that ends in a secret name and its separator run makes the next non-empty
        // segment the value.
        // D62 c: the next non-empty segment of each one, computed once from the right.
        var nextOf = [Int](repeating: -1, count: parts.count)
        if parts.count >= 2 {
            var nx = parts[parts.count - 1].isEmpty ? -1 : parts.count - 1
            for i in stride(from: parts.count - 2, through: 0, by: -1) {
                nextOf[i] = nx
                if !parts[i].isEmpty { nx = i }
            }
        }
        for i in parts.indices {
            let next = nextOf[i]
            guard next >= 0, !parts[i].isEmpty, parts[next] != ":redacted" else { continue }
            let probe = parts[i] + "/v"
            if redactSecretPairs(probe, marker: ":redacted", mode: .element) == probe { continue }
            counter?.redacted += 1
            parts[next] = ":redacted"
        }
        s = parts.joined(separator: "/")
        s = multiSlash.replace(s) { _ in "/" }
        if s.utf16.count > 1 && jsEndsWith(s, "/") { s = (s as NSString).substring(to: (s as NSString).length - 1) }
        if s.isEmpty { s = "/" }
        // A plain name that decoding made URL-shaped (`%23/x` → `#/x`, `https%3A//x`) keeps that character encoded, so
        // the next pass reads it as a plain name again (D56 c).
        if !urlShaped && isUrlShaped(s) {
            if jsStartsWith(s, "#") { s = "%23" + (s as NSString).substring(from: 1) }
            s = leadingScheme.replace(s) { g in (g[1] ?? "") + "%3A" }
        }
        return cutKey(s, screen: true)
    }

    // MARK: - Element keys

    /// The web SDK's structural fallback key (`button:1a2b3c4d`, `a[link]:0f3e9b21`), kept whole (EA-10h). Only an
    /// allow-listed HTML/SVG tag qualifies (D53 b); semantic prefixes (`testid:`, `key:`, …) never do.
    private static let webStructuralKey = Re(
        "^(?:a|abbr|area|article|aside|audio|b|button|canvas|caption|circle|dd|details|dialog|div|dl|dt|em|figure|footer|form|g"
            + "|h[1-6]|header|i|img|input|label|li|main|nav|ol|option|p|path|picture|rect|section|select|small|span|strong|summary"
            + "|svg|td|textarea|th|tr|ul|use|video)(?:\\[[a-z]{1,20}\\])?:[0-9a-f]{8}$")
    private static let keyToken = Re("[A-Za-z0-9@._%+-]{4,}")
    private static let gluedId = Re("^([A-Za-z]+[-_])([0-9a-f]{6,}|[0-9]{3,})$", true)
    private static let asciiDigit = Re("[0-9]")

    static func isStructuralFallbackKey(_ key: String) -> Bool { webStructuralKey.test(key) && !hasCardNumber(key) }

    /// Element keys (backend `normalizeElementKey`): cards → `:redacted` first, then per token word-glued ids
    /// → `word-:id`, secret tokens → `:redacted`, id-like tokens → `:id`.
    static func normalizeElementKey(_ raw: String, _ counter: Counter? = nil) -> String {
        fixedPoint(cutUnits(raw, maxTextUnits)) { elementKeyOnce($0, counter) }
    }

    private static func elementKeyOnce(_ raw: String, _ counter: Counter?) -> String {
        let trimmed = trimEdges(raw)
        if isStructuralFallbackKey(trimmed) { return trimmed }
        // Trimmed again after decoding (`%20id/pay`) and after the cut (D53 c).
        var key = trimEdges(nfc(percentDecode(trimmed)))
        // A card hidden behind a second encoding is found on the twice-decoded key (D49 b).
        let twice = percentDecode(key)
        // The same when it reveals a pair or a scheme token (D57); the deepest of three decodings that reveals one (D58 c').
        func reveals(_ t: String) -> Bool {
            hasCardNumber(t) || redactKeySchemes(redactSecretPairs(t, marker: ":redacted", mode: .element), nil) != t
        }
        let thrice = percentDecode(twice)
        if thrice != twice && reveals(thrice) {
            key = thrice
        } else if twice != key && reveals(twice) {
            key = twice
        }
        let cards = cardSpans(key)
        if !cards.isEmpty {
            key = replaceSpans(key, cards, ":redacted")
            counter?.redacted += cards.count
        }
        key = redactKeySchemes(redactSecretPairs(key, marker: ":redacted", counter, mode: .element), counter)
        let out = keyToken.replace(key) { g in
            let tok = g[0]!
            // A secret first (`otp-482913` is a code, not an id, D56 c); then ids glued to a word keep the word.
            if isSecretSegment(tok) {
                counter?.redacted += 1
                return ":redacted"
            }
            if let m = gluedId.re.firstMatch(in: tok, range: NSRange(location: 0, length: (tok as NSString).length)) {
                let head = (tok as NSString).substring(with: m.range(at: 1))
                let tail = (tok as NSString).substring(with: m.range(at: 2))
                if asciiDigit.test(tail) || tail.utf16.count >= 8 { return head + ":id" }
            }
            if isIdLike(tok) { return ":id" }
            if looksSensitive(tok) {
                counter?.redacted += 1
                return ":redacted"
            }
            return tok
        }
        return trimEdges(cutKey(out, screen: false))
    }

    // MARK: - Numbers (D49 d)

    /// An integer whose decimal string is a card number (13–19 digits, Luhn) becomes `[REDACTED]`.
    static func scrubNumber(_ value: Int) -> BugCapsuleExperienceValue {
        let digits = String(value.magnitude)
        return (13...19).contains(digits.count) && luhn(digits) ? .string(redacted) : .int(value)
    }

    /// A double is checked only when it holds an integer of 13+ digits (JavaScript `Number.isInteger`).
    static func scrubNumber(_ value: Double) -> BugCapsuleExperienceValue {
        guard value.isFinite, value.rounded(.towardZero) == value, abs(value) >= 1e12, abs(value) < 1e20 else { return .double(value) }
        let digits = String(format: "%.0f", abs(value))
        return (13...19).contains(digits.count) && luhn(digits) ? .string(redacted) : .double(value)
    }
}
