import Foundation

/// On-device redaction applied before anything is recorded (port of the
/// Dart reference `redaction.dart`; conformance: `redaction.json`).
///
/// * by name: JSON keys, header names, query/fragment parameter names and
///   tracked-text ids that look sensitive;
/// * by shape: `scrubText` finds credentials inside free text;
/// * by app rules: extra keys, headers and patterns from the config.
///
/// Word boundaries are ASCII (`[A-Za-z0-9_]`) lookarounds, as in Dart.
public final class Redactor: @unchecked Sendable {
    public static let placeholder = "[REDACTED]"

    static let defaultHeaders: Set<String> = [
        "authorization", "cookie", "set-cookie", "proxy-authorization", "x-api-key", "x-auth-token",
    ]
    static let exactKeys: Set<String> = ["pin", "pan", "otp", "ssn", "cvv", "cvc", "passcode", "iban"]
    static let substringKeys: [String] = [
        "password", "passwd", "token", "secret", "apikey", "authorization", "cookie", "cardnumber", "creditcard",
        "privatekey", "sessionid",
    ]
    static let exactQueryKeys: Set<String> = ["code", "sig", "key", "auth", "sid", "session"]
    static let substringQueryKeys: [String] = ["signature", "credential"]

    /// Keys and headers the app added (config and remote config), as given.
    public let extraKeys: [String]
    public let extraHeaders: [String]
    private let normalizedExtraKeys: Set<String>
    private let headers: Set<String>
    private let patterns: [NSRegularExpression]

    public init(extraKeys: [String] = [], extraHeaders: [String] = [], patterns: [NSRegularExpression] = []) {
        self.extraKeys = Self.dedupe(extraKeys)
        self.extraHeaders = Self.dedupe(extraHeaders)
        normalizedExtraKeys = Set(extraKeys.map(Self.normalize))
        headers = Self.defaultHeaders.union(extraHeaders.map { $0.lowercased() })
        self.patterns = patterns
    }

    private static func dedupe(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    /// A redactor with these rules plus [keys], [headers] and [patterns].
    public func extend(keys: [String] = [], headers: [String] = [], patterns: [NSRegularExpression] = []) -> Redactor {
        Redactor(extraKeys: extraKeys + keys, extraHeaders: extraHeaders + headers, patterns: self.patterns + patterns)
    }

    private static let normalizeChars = try! NSRegularExpression(pattern: "[_\\-\\s.]")

    static func normalize(_ key: String) -> String {
        Regex.replaceAll(normalizeChars, in: key.lowercased(), with: "")
    }

    public func isSensitiveKey(_ key: String) -> Bool {
        let n = Self.normalize(key)
        if Self.exactKeys.contains(n) || normalizedExtraKeys.contains(n) { return true }
        return Self.substringKeys.contains { n.contains($0) }
    }

    /// Like `isSensitiveKey`, plus names that are only secret inside URLs.
    public func isSensitiveQueryKey(_ key: String) -> Bool {
        if isSensitiveKey(key) { return true }
        let n = Self.normalize(key)
        if Self.exactQueryKeys.contains(n) { return true }
        return Self.substringQueryKeys.contains { n.contains($0) }
    }

    public func isSensitiveHeader(_ name: String) -> Bool {
        headers.contains(name.lowercased()) || isSensitiveKey(name)
    }

    // MARK: JSON

    static let maxDepth = 64
    static let maxEmbeddedJSON = 64 * 1024

    /// Deep copy: values under sensitive keys replaced, strings scrubbed,
    /// strings holding a JSON object/array redacted recursively.
    public func redactJSON(_ value: JSONValue) -> JSONValue { redact(value, depth: 0).0 }

    private func redact(_ value: JSONValue, depth: Int) -> (JSONValue, Bool) {
        if depth > Self.maxDepth { return (.string(Self.placeholder), true) }
        switch value {
        case .string(let s): return redactString(s, depth: depth)
        case .object(let o):
            var changed = false
            var out = JSONObject()
            for (k, v) in o {
                if !v.isNull && isSensitiveKey(k) {
                    out[k] = .string(Self.placeholder)
                    changed = true
                } else {
                    let (r, c) = redact(v, depth: depth + 1)
                    out[k] = r
                    changed = changed || c
                }
            }
            return (.object(out), changed)
        case .array(let a):
            var changed = false
            var out: [JSONValue] = []
            out.reserveCapacity(a.count)
            for v in a {
                let (r, c) = redact(v, depth: depth + 1)
                out.append(r)
                changed = changed || c
            }
            return (.array(out), changed)
        default:
            return (value, false)
        }
    }

    private func redactString(_ value: String, depth: Int) -> (JSONValue, Bool) {
        let trimmed = dartTrimLeft(value)
        if trimmed.dartLength >= 2 && value.dartLength <= Self.maxEmbeddedJSON
            && (trimmed.hasPrefix("{") || trimmed.hasPrefix("["))
        {
            if let decoded = try? JSON.parse(value) {
                switch decoded {
                case .object, .array:
                    let (r, changed) = redact(decoded, depth: depth + 1)
                    return changed ? (.string(JSON.encode(r)), true) : (.string(value), false)
                default: break
                }
            }
        }
        let scrubbed = scrubText(value)
        return (.string(scrubbed), scrubbed != value)
    }

    // MARK: free text

    static let authScheme = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])(Bearer|Basic|Token|Digest)\s+[A-Za-z0-9\-._~+/]{6,}=*"#,
        options: [.caseInsensitive])
    static let jwt = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*"#)
    static let knownKeys = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])(?:(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{8,}|AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{20,}|xox[abprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{30,}|bc(?:[isawpvt]|pd)_[A-Za-z0-9_-]{20,}|bcsdk\.v[0-9]+\.[A-Za-z0-9_-]{20,})"#
    )
    static let quotedPair = try! NSRegularExpression(
        pattern: #"(["'])([^"'\\]{1,100})\1(\s*[:=]\s*)(["'])((?:[^"'\\]|\\.)*)\4"#)
    static let equalsPair = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_\-.\[\]])([A-Za-z0-9_\-.\[\]]{1,100})=([^&\s"'#;,)<>]+)"#)
    static let colonPair = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_\-.])([A-Za-z0-9_\-.]{2,100})(\s*:\s*)([^,\s}{\]\[]+)"#)
    static let cardDigits = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])[2-6][0-9](?:[ -]?[0-9]){11,17}(?![A-Za-z0-9_])"#)

    /// Removes credentials from free text; returns the input unchanged when
    /// nothing matched.
    public func scrubText(_ text: String) -> String {
        if text.dartLength < 5 { return text }
        let p = Self.placeholder
        var out = text
        out = Regex.replaceAll(Self.authScheme, in: out) { g in "\(g[1]!) \(p)" }
        out = Regex.replaceAll(Self.jwt, in: out, with: p)
        out = Regex.replaceAll(Self.knownKeys, in: out, with: p)
        out = Regex.replaceAll(Self.quotedPair, in: out) { g in
            if !self.isSensitiveQueryKey(g[2]!) || g[5] == p { return g[0]! }
            return "\(g[1]!)\(g[2]!)\(g[1]!)\(g[3]!)\(g[4]!)\(p)\(g[4]!)"
        }
        out = Regex.replaceAll(Self.equalsPair, in: out) { g in
            if !self.isSensitiveQueryKey(g[1]!) || g[2] == p { return g[0]! }
            return "\(g[1]!)=\(p)"
        }
        out = Regex.replaceAll(Self.colonPair, in: out) { g in
            let value = g[3]!
            if value.hasPrefix("//") || !self.isSensitiveKey(g[1]!) || value.contains(p) { return g[0]! }
            return "\(g[1]!)\(g[2]!)\(p)"
        }
        out = Regex.replaceAll(Self.cardDigits, in: out) { g in Self.luhn(g[0]!) ? p : g[0]! }
        for pattern in patterns {
            out = Regex.replaceAll(pattern, in: out, with: p)
        }
        return out == text ? text : out
    }

    // MARK: Experience values after the shared rules (D54, D57 e)

    /// The name and separator of the device pair rules; the value is found by [pairValue] (D58 f).
    static let equalsHeadShared = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_\-.\[\]])([A-Za-z0-9_\-.\[\]]{1,100})="#)
    static let colonHeadShared = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_\-.])([A-Za-z0-9_\-.]{2,100})(\s*:\s*)"#)
    /// The rest of a separator run (`:=`, `==`, `=>`), spaces and default-ignorables (`\p{Cf}`) before a value, then
    /// `\` before a quote: never the value itself.
    private static let valueLead = try! NSRegularExpression(
        pattern: #"^(?:[=＝>]|:(?!redacted))*[\t\u000B\f\r \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\p{Cf}]*(?:\\(?=["']))?"#)
    /// An unquoted value: up to whitespace or `, ; & ) ] }`; a default-ignorable never ends it.
    private static let valueToken = try! NSRegularExpression(pattern: #"^(?:\[REDACTED\]|[^\s,;&)\]}])+"#)
    /// D62 b′ (backend `QUOTE_PREFIX`), before an opening quote that may be escaped.
    private static let quotePrefix = try! NSRegularExpression(
        pattern: #"^(?:[^A-Za-z0-9_\t\n\u000B\f\r \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF"'\\,;&]{1,3}|[^A-Za-z0-9_\t\n\u000B\f\r \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF"'\\,;&]{0,2}[rubfRUBF])(?=\\?["'])"#)
    private static let schemeWordShared = try! NSRegularExpression(
        pattern: #"^(?:bearer|basic|token|digest|apikey|negotiate|ntlm|dpop|hawk)$"#, options: [.caseInsensitive])
    private static let schemeTailShared = try! NSRegularExpression(pattern: #"^[ \t]+(?:\[REDACTED\]|[^\s,;&)\]}])+"#)
    private static let sharedMarker = try! NSRegularExpression(pattern: #"\[REDACTED\]|:redacted"#)
    /// Only markers (at least one) and no letter or number; unambiguous, so linear (D70 b).
    static let markerOnly = try! NSRegularExpression(pattern: #"^(?=[\s\S]*(?:\[REDACTED\]|:redacted))(?:[^\p{L}\p{N}]|\[REDACTED\]|:redacted)*$"#)
    private static let markerRun = try! NSRegularExpression(pattern: #"(?:\[REDACTED\]){2,}"#)

    private static func matchLength(_ re: NSRegularExpression, _ s: String) -> Int {
        re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length))?.range.length ?? 0
    }

    /// The value of a device pair whose separator ends at [at] (D58 f): spaces and `\p{Cf}` are skipped (they stay);
    /// a closed quote is the value, quotes included; otherwise the token up to whitespace or `, ; & ) ] }` (a scheme
    /// word takes its token too). Returns the lead kept in the output, the value's UTF-16 range (quotes included) and
    /// the value text (inside the quotes); nil when there is no value.
    /// D60: an unquoted value stops before a run of `/ = : > ;` or default-ignorables that [nextPair] says starts a
    /// pair this rule redacts on its own (`password=x/token="v"` → `x`); a value cut to nothing is no value.
    private static func pairValue(
        _ ns: NSString, at: Int, nextPair: (Int) -> Bool = { _ in false }
    ) -> (lead: String, range: NSRange, text: String, quoted: Bool)? {
        let rest = ns.substring(from: at) as NSString
        var v = matchLength(valueLead, rest as String)
        // D62 b′ (app keys, D54): up to 3 punctuation characters, or up to 2 and an r/u/b/f string prefix letter, may sit
        // before an opening quote (`favcolor=("v")`, `favcolor=@"v"`); they stay, and the quoted value keeps its quotes.
        var prefixed = false
        if v < rest.length, rest.character(at: v) != 0x22, rest.character(at: v) != 0x27, rest.character(at: v) != 0x5C {
            let p = matchLength(quotePrefix, rest.substring(from: v))
            if p > 0 {
                v += p
                prefixed = true
                if v + 1 < rest.length, rest.character(at: v) == 0x5C, rest.character(at: v + 1) == 0x22 || rest.character(at: v + 1) == 0x27 { v += 1 }
            }
        }
        let fullLead = rest.substring(to: v)
        var lead = fullLead
        if lead.hasSuffix("\\") { lead.removeLast() }
        if v < rest.length {
            let q = rest.character(at: v)
            if q == 0x22 || q == 0x27, v + 1 < rest.length {
                let close = rest.range(of: String(UnicodeScalar(q)!), options: .literal, range: NSRange(location: v + 1, length: rest.length - v - 1))
                if close.location != NSNotFound {
                    // A backslash-escaped quote pair (`\"x\"`) is taken whole, backslashes included.
                    let start = (lead as NSString).length
                    var inner = rest.substring(with: NSRange(location: v + 1, length: close.location - v - 1))
                    if inner.hasSuffix("\\") { inner.removeLast() }
                    if prefixed {
                        // The quotes (and an escaping backslash) stay around the marker: `favcolor=@"[REDACTED]"`.
                        let innerEnd = close.location - (rest.character(at: close.location - 1) == 0x5C && close.location - 1 > v ? 1 : 0)
                        return (rest.substring(to: v + 1), NSRange(location: at + v + 1, length: innerEnd - v - 1), inner, true)
                    }
                    return (lead, NSRange(location: at + start, length: close.location + 1 - start), inner, true)
                }
            }
        }
        let tail = rest.substring(from: v)
        var len = matchLength(valueToken, tail)
        if len == 0 { return nil }
        let word = (tail as NSString).substring(to: len)
        if schemeWordShared.firstMatch(in: word, range: NSRange(location: 0, length: (word as NSString).length)) != nil {
            len += matchLength(schemeTailShared, (tail as NSString).substring(from: len))
        }
        do {
            let u = Array((tail as NSString).substring(to: len).utf16)
            var i = 0
            while i < u.count {
                if !EaPrivacy.boundaryUnit(u[i]) {
                    i += 1
                    continue
                }
                var j = i
                while j < u.count && EaPrivacy.boundaryUnit(u[j]) { j += 1 }
                if nextPair(at + v + j) {
                    if i == 0 { return nil }
                    len = i
                    break
                }
                i = j
            }
        }
        return (fullLead, NSRange(location: at + v, length: len), (tail as NSString).substring(to: len), false)
    }

    /// A device pair rule after the shared rules (D58 f). A value the shared rules already redacted (it starts with a
    /// marker, or is only markers and punctuation) is left alone; otherwise the value is redacted through its end
    /// (a quoted value with its quotes), or up to a marker inside it. Never `session=[REDACTED]"value"`.
    private func redactDevicePairs(_ text: String, head: NSRegularExpression, sensitive: (String) -> Bool, url: Bool) -> String {
        let ns = text as NSString
        let p = Self.placeholder
        var out = ""
        var last = 0
        var from = 0
        while from < ns.length, let m = head.firstMatch(in: text, range: NSRange(location: from, length: ns.length - from)) {
            let headEnd = m.range.location + m.range.length
            from = Swift.max(headEnd, m.range.location + 1)
            guard sensitive(ns.substring(with: m.range(at: 1))),
                  let v = Self.pairValue(ns, at: headEnd, nextPair: { self.devicePairAt(text, $0) })
            else { continue }
            let bare = String(v.text.drop { $0 == "=" || $0 == "\u{FF1D}" || $0 == "\"" || $0 == "'" })
            let vt = v.text as NSString
            if bare.hasPrefix(p) || bare.hasPrefix(":redacted")
                || Self.markerOnly.firstMatch(in: v.text, range: NSRange(location: 0, length: vt.length)) != nil
                || (url && v.text.utf16.starts(with: "//".utf16)) {
                from = v.range.location + v.range.length
                continue
            }
            var end = v.range.location + v.range.length
            if !v.quoted {
                let r = Self.sharedMarker.rangeOfFirstMatch(in: v.text, range: NSRange(location: 0, length: vt.length))
                if r.location != NSNotFound { end = v.range.location + r.location }
            }
            out += ns.substring(with: NSRange(location: last, length: headEnd - last)) + v.lead + p
            last = end
            from = end
        }
        return last > 0 ? out + ns.substring(from: last) : text
    }

    /// D60 on the device: a pair starts at [j] that is redacted on its own, so a value before it stops at the boundary
    /// run. Either a shared secret pair (the shared rules ran first, so its value is already a marker) or a pair one of
    /// the device pair rules redacts.
    private func devicePairAt(_ text: String, _ j: Int) -> Bool {
        if EaPrivacy.secretPairAt(text, j) { return true }
        let ns = text as NSString
        let rules: [(NSRegularExpression, (String) -> Bool, Bool)] = [
            (Self.equalsHeadShared, { self.isSensitiveQueryKey($0) }, false), (Self.colonHeadShared, { self.isSensitiveKey($0) }, true),
        ]
        for (head, sensitive, url) in rules {
            guard j < ns.length,
                  let n = head.firstMatch(in: text, options: [.anchored, .withTransparentBounds], range: NSRange(location: j, length: ns.length - j)),
                  sensitive(ns.substring(with: n.range(at: 1))),
                  let next = Self.pairValue(ns, at: n.range.location + n.range.length)
            else { continue }
            if url && next.text.utf16.starts(with: "//".utf16) { continue }
            return true
        }
        return false
    }

    /// Experience labels and property values, which the shared Experience rules (`EaPrivacy.scrubText`, the backend's
    /// canonical form) already scrubbed. Every device rule and app rule (extra keys, patterns) still runs, except the
    /// built-in auth-scheme rule, which the shared D53 (e) rule replaces (so `Token balance` stays a plain phrase).
    /// Pairs the shared rules already redacted are left alone; a pair a device rule finds on its own is redacted through
    /// the end of its value (D58 f). Adjacent markers merge, so the output is a fixed point of a second pass (D57 d, e).
    /// Public `scrubText` is unchanged.
    func scrubTextAfterShared(_ text: String) -> String {
        var out = text
        for _ in 0..<4 {
            let next = scrubAfterSharedOnce(out)
            if next == out { break }
            out = next
        }
        return out == text ? text : out
    }

    private func scrubAfterSharedOnce(_ text: String) -> String {
        if text.dartLength < 5 { return text }
        let p = Self.placeholder
        var out = text
        out = Regex.replaceAll(Self.jwt, in: out, with: p)
        out = Regex.replaceAll(Self.knownKeys, in: out, with: p)
        out = Regex.replaceAll(Self.quotedPair, in: out) { g in
            let v = g[5]!
            let bare = String(v.drop { $0 == "=" || $0 == "\u{FF1D}" })
            if !self.isSensitiveQueryKey(g[2]!) || bare.hasPrefix(p) || bare.hasPrefix(":redacted") || v.isEmpty
                || Self.markerOnly.firstMatch(in: v, range: NSRange(location: 0, length: (v as NSString).length)) != nil {
                return g[0]!
            }
            return "\(g[1]!)\(g[2]!)\(g[1]!)\(g[3]!)\(g[4]!)\(p)\(g[4]!)"
        }
        out = redactDevicePairs(out, head: Self.equalsHeadShared, sensitive: { self.isSensitiveQueryKey($0) }, url: false)
        out = redactDevicePairs(out, head: Self.colonHeadShared, sensitive: { self.isSensitiveKey($0) }, url: true)
        out = Regex.replaceAll(Self.cardDigits, in: out) { g in Self.luhn(g[0]!) ? p : g[0]! }
        for pattern in patterns {
            out = Regex.replaceAll(pattern, in: out, with: p)
        }
        out = Regex.replaceAll(Self.markerRun, in: out, with: p)
        return out
    }

    static func luhn(_ candidate: String) -> Bool {
        let digits = candidate.utf8.filter { $0 != 0x20 && $0 != 0x2D }
        if digits.count < 13 || digits.count > 19 { return false }
        var sum = 0
        var alt = false
        for c in digits.reversed() {
            var d = Int(c) - 48
            if alt {
                d *= 2
                if d > 9 { d -= 9 }
            }
            sum += d
            alt.toggle()
        }
        return sum % 10 == 0
    }

    // MARK: headers and URLs

    /// Lower-cased names; sensitive values replaced, others scrubbed.
    public func redactHeaders(_ headers: [(String, String)]) -> JSONObject {
        var out = JSONObject()
        for (name, value) in headers {
            out[name.lowercased()] = .string(isSensitiveHeader(name) ? Self.placeholder : scrubText(value))
        }
        return out
    }

    /// `redactHeaders` for a JSON object of header values (strings or lists).
    public func redactHeaders(_ headers: JSONObject) -> JSONObject {
        redactHeaders(
            headers.map { k, v -> (String, String) in
                switch v {
                case .string(let s): return (k, s)
                case .array(let a): return (k, a.map { $0.stringValue ?? JSON.encode($0) }.joined(separator: ", "))
                default: return (k, v.stringValue ?? JSON.encode(v))
                }
            })
    }

    /// Redacts user info, sensitive query parameters and sensitive
    /// `key=value` pairs in the fragment. The path is kept.
    func redactURI(_ uri: DartURI) -> DartURI {
        do {
            return try redactURIOrThrow(uri)
        } catch {
            // Malformed escapes make the query unreadable: drop it.
            return DartURI(scheme: uri.scheme, userInfo: nil, host: uri.host, port: uri.port, path: uri.path, query: nil, fragment: nil)
        }
    }

    private func redactURIOrThrow(_ uri: DartURI) throws -> DartURI {
        var result = uri
        if let info = uri.userInfo, !info.isEmpty { result.userInfo = "REDACTED" }
        if uri.query != nil {
            var changed = false
            var params: [(String, [String])] = []
            for (key, values) in try uri.queryParametersAll() {
                if isSensitiveQueryKey(key) {
                    changed = true
                    params.append((key, [Self.placeholder]))
                } else {
                    let scrubbed = values.map { scrubText($0) }
                    if scrubbed != values { changed = true }
                    params.append((key, scrubbed))
                }
            }
            if changed {
                var parts: [String] = []
                for (k, vs) in params {
                    for v in vs {
                        let ek = DartURI.encodeQueryComponent(k)
                        parts.append(v.isEmpty ? ek : ek + "=" + DartURI.encodeQueryComponent(v))
                    }
                }
                result.query = parts.joined(separator: "&")
            }
        }
        if let fragment = uri.fragment, fragment.contains("=") {
            let scrubbed = Regex.replaceAll(Self.equalsPair, in: fragment) { g in
                self.isSensitiveQueryKey(g[1]!) ? "\(g[1]!)=\(Self.placeholder)" : g[0]!
            }
            if scrubbed != fragment { result.fragment = DartURI.normalize(scrubbed, allowed: DartURI.queryChars) }
        }
        return result
    }

    /// Redacts a URL string; unchanged URLs are returned as given.
    public func redactURL(_ url: String) -> String {
        let uri = DartURI.parse(url)
        let redacted = redactURI(uri)
        return redacted == uri ? url : redacted.string
    }

    /// Tracked text: the whole value when the id looks sensitive or the
    /// field is marked sensitive (secure entry), otherwise scrubbed.
    public func redactText(fieldId: String, value: String, sensitive: Bool = false) -> String {
        sensitive || isSensitiveKey(fieldId) ? Self.placeholder : scrubText(value)
    }
}
