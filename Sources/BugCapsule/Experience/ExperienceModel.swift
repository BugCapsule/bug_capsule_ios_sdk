import CryptoKit
import Foundation

// Experience Analytics wire model (contract v1 with run decisions D19–D31:
// visual media is "recording", never "replay"). Mirrors what the backend's
// `src/experience/validate.ts` and `recording.ts` accept. Additive: nothing in
// the capsule or monitoring protocols changes.

enum Ea {
    static let schema = 1
    static let platform = "ios"

    // Contract §2.1 limits (backend BATCH_LIMITS / RECORDING_LIMITS).
    static let maxEventsPerBatch = 500
    static let maxEventBytes = 8 * 1024
    /// Raw batch size before gzip; the wire limit is 256 KiB compressed, 2 MiB inflated.
    static let maxBatchRawBytes = 1024 * 1024
    static let maxChunkWireBytes = 1024 * 1024
    static let maxFramesPerChunk = 20
    static let maxFrameBytes = 200 * 1024
    static let maxPropKeys = 50
    static let maxPropString = 256
    static let maxScreenKey = 200
    static let maxElementKey = 200

    /// Events buffered in memory before they are sealed into a persisted batch.
    static let sealAt = 50
    /// Events kept while waiting for the project config (nothing leaves the device meanwhile).
    static let maxPending = 200
    /// D70 a: data events (track, outcome, screens, taps, swipes, scrolls) waiting on the Experience queue at most;
    /// more are dropped (fail closed) and counted, as Flutter's 512.
    static let maxInFlight = 512
    /// Idle gaps longer than this do not count as active dwell.
    static let idleMs = 30_000

    static let eventTypes: Set<String> = [
        "session.start", "session.end", "app.lifecycle", "screen.view", "screen.leave",
        "ui.tap", "ui.double_tap", "ui.long_press", "ui.swipe", "ui.scroll", "ui.input", "ui.response",
        "nav.change", "nav.reload", "error", "freeze", "custom", "outcome", "identity.identify", "identity.reset",
    ]

    /// Session-level events kept even when the per-session event budget is used up.
    static func isControl(_ type: String) -> Bool { type.hasPrefix("session.") || type.hasPrefix("identity.") }
}

/// Recording states a device may report (backend CLIENT_RECORDING_STATES).
enum EaRecordingState: String, Sendable {
    case recording
    case recorded
    case partial
    case notSampled = "not_sampled"
    case ruleSkipped = "rule_skipped"
    case disabled
    case consentDenied = "consent_denied"
    case unsupportedPlatform = "unsupported_platform"
    case uploadFailed = "upload_failed"
    /// Device budget (sessions per day, bytes per session) or a server `stop`:
    /// reported as not_sampled/partial (the server alone sets `budget_exceeded`).
    case budgetExceeded = "budget_exceeded"
}

/// One event (contract §3.1). [seq] is assigned when the event enters the session.
final class EaEvent: @unchecked Sendable {
    let eventId: String
    let type: String
    /// Monotonic ms at the event (session clock source).
    let mono: Int
    var ts: Int
    var seq = -1
    var t = 0
    var screenKey: String?
    var screenVisitId: String?
    var element: JSONObject?
    var layoutRev: String?
    var pos: JSONObject?
    var view: JSONObject?
    var errorEventId: String?
    var traceId: String?
    var capsuleId: String?
    var props: JSONObject?

    init(eventId: String = uuidV4(), type: String, mono: Int, ts: Int) {
        self.eventId = eventId
        self.type = type
        self.mono = mono
        self.ts = ts
    }

    var json: JSONObject {
        var m = JSONObject()
        m["eventId"] = .string(eventId)
        m["seq"] = .int(seq)
        m["type"] = .string(type)
        m["t"] = .int(t)
        m["ts"] = .int(ts)
        if let screenKey { m["screenKey"] = .string(screenKey) }
        if let screenVisitId { m["screenVisitId"] = .string(screenVisitId) }
        if let element { m["element"] = .object(element) }
        if let layoutRev { m["layoutRev"] = .string(layoutRev) }
        if let pos { m["pos"] = .object(pos) }
        if let view { m["view"] = .object(view) }
        if let errorEventId { m["errorEventId"] = .string(errorEventId) }
        if let traceId { m["traceId"] = .string(traceId) }
        if let capsuleId { m["capsuleId"] = .string(capsuleId) }
        if let props, !props.isEmpty { m["props"] = .object(props) }
        return m
    }

    func encoded() -> String { JSON.encode(.object(json)) }
}

/// A compiled pattern that tests a whole string or finds a match.
struct EaPattern: @unchecked Sendable {
    let re: NSRegularExpression

    init(_ pattern: String, caseInsensitive: Bool = false) {
        re = try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }

    func matches(_ s: String) -> Bool {
        let r = NSRange(location: 0, length: (s as NSString).length)
        guard let m = re.firstMatch(in: s, options: [.anchored], range: r) else { return false }
        return m.range.length == r.length
    }

    func found(in s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }
}

/// Normalization shared by autocapture and the public API (contract §3.2, §3.5, §3.6).
/// D66 b, D68 c: the scrub budget of one event (`track`, screen, tap). All normalization runs on the Experience
/// queue (the main thread only captures, D68 c), with [queueMs] per event. A step that starts within the budget
/// completes (no scrub is cut short); props that would start after it are dropped (fail closed), and a screen or
/// element key whose normalization ends past it drops the event. [dropped] feeds the local
/// `ea_props_dropped_budget` counter.
/// The budget counts the CPU time of the thread that scrubs (the Experience queue's thread for the whole event): it
/// bounds the SDK's own work, and time the thread spends preempted by the app or other processes does not count, so a
/// busy device does not drop benign values. A budget is created and checked on that one thread.
final class EaScrubBudget {
    static let queueMs = 250.0
    /// D70 a: the wall-clock backstop of one event. CPU time does not count time the thread is preempted or waits, so
    /// an event also stops at 1,000 ms of wall time (fail closed, counted like the CPU budget).
    static let wallBackstopMs = 1000.0
    /// The D66 main-thread budget. Unused since D68 c (nothing is scrubbed on the main thread); kept for test probes.
    static let mainThreadMs = 16.0

    private let start: UInt64
    private let limitNs: UInt64
    private let now: () -> UInt64
    private let wallStart: UInt64
    private let wallLimitNs: UInt64
    private let wallNow: () -> UInt64

    /// Tests only: replaces the wall clock of budgets created without one.
    nonisolated(unsafe) static var testWallClock: (() -> UInt64)?
    private(set) var dropped = 0

    /// Tests only: replaces the thread CPU clock of budgets created without one.
    nonisolated(unsafe) static var testClock: (() -> UInt64)?

    /// The calling thread's CPU time in nanoseconds.
    static func threadCpuNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

    init(ms: Double, now: (() -> UInt64)? = nil, wallMs: Double = EaScrubBudget.wallBackstopMs, wallNow: (() -> UInt64)? = nil) {
        let fallback: () -> UInt64 = EaScrubBudget.testClock ?? EaScrubBudget.threadCpuNs
        self.now = now ?? fallback
        start = self.now()
        limitNs = UInt64(max(ms, 0) * 1e6)
        let wallFallback: () -> UInt64 = EaScrubBudget.testWallClock ?? { DispatchTime.now().uptimeNanoseconds }
        self.wallNow = wallNow ?? wallFallback
        wallStart = self.wallNow()
        wallLimitNs = UInt64(max(wallMs, 0) * 1e6)
    }

    /// Whether the budget has run out: its CPU time, or the wall-clock backstop.
    var exhausted: Bool {
        let t = now()
        if t > start && t - start > limitNs { return true }
        let w = wallNow()
        return w > wallStart && w - wallStart > wallLimitNs
    }

    func drop(_ n: Int = 1) { dropped += n }
}

enum EaNormalize {
    /// D68 c: what a caller thread keeps of a raw value: a copy cut to the D62 f cap plus one unit, so a longer value
    /// is still over the cap (and replaced whole) when it is scrubbed on the Experience queue.
    static let captureUnits = 1025

    /// Tests only (D68 c): called with the surface name (`screen`, `class`, `element`, `label`, `props`) whenever a
    /// value is normalized, so a test can check that no rule runs on the main thread.
    nonisolated(unsafe) static var normalizeObserver: ((String) -> Void)?

    static func capture(_ s: String) -> String {
        s.utf16.count <= captureUnits ? s : (s as NSString).substring(to: captureUnits)
    }

    static func capture(_ props: [(String, BugCapsuleExperienceValue)]) -> [(String, BugCapsuleExperienceValue)] {
        props.map { k, v in
            if case .string(let s) = v { return (k, .string(capture(s))) }
            return (k, v)
        }
    }

    /// D68 c: a tap element as the main thread captured it (`key`, `rawTag`, `rawRole`, `rawLabel`, all raw), normalized
    /// on the Experience queue: the key (nil when nothing is left, or when it ran past the [budget]: the event is
    /// dropped), tag, role and label (not sent when the budget is spent before it).
    static func capturedElement(_ raw: JSONObject, scrub: (String) -> String, budget: EaScrubBudget?) -> JSONObject? {
        var el = raw
        for k in ["rawTag", "rawRole", "rawLabel"] { el[k] = nil }
        if let k = raw["key"]?.stringValue {
            guard let key = elementKey(k) else { return nil }
            if let budget, budget.exhausted {
                budget.drop()
                return nil
            }
            el["key"] = .string(key)
        }
        if let t = raw["rawTag"]?.stringValue, let tag = tag(t) { el["tag"] = .string(tag) }
        if let r = raw["rawRole"]?.stringValue, let role = role(r) { el["role"] = .string(role) }
        if let text = raw["rawLabel"]?.stringValue {
            if let budget, budget.exhausted {
                budget.drop()
            } else if let clean = label(text, scrub: scrub) {
                // Judged on the whole text, then cut (D49 c); a label carrying a secret is not sent (D56 d, D57).
                el["label"] = .string(clean)
            }
        }
        return el
    }

    /// Id-like segments: the backend's rules (UUID, number in any script, hex, email, date, opaque token).
    static func isIdLike(_ segment: String) -> Bool { EaPrivacy.isIdLike(segment) }

    /// True when the backend's free-text scrubber would change [value] (D44, D45, D49): names carrying it are
    /// refused and screen segments become `:redacted`.
    static func looksSensitive(_ value: String) -> Bool { EaPrivacy.looksSensitive(value) }

    /// Free text (labels, property values) carrying a secret anywhere in it; same rule as [looksSensitive].
    static func looksSensitiveText(_ text: String) -> Bool { EaPrivacy.looksSensitive(text) }

    /// D44/D49: a card number in any spelling and digit script, also behind up to two percent-encodings.
    static func containsCardNumber(_ text: String) -> Bool {
        EaPrivacy.hasCardNumber(text) || EaPrivacy.hasCardNumber(EaPrivacy.percentDecodeTwice(text))
    }

    private static let propKey = EaPattern(#"^[A-Za-z_][A-Za-z0-9_.]{0,63}$"#)
    private static let eventName = EaPattern(#"^[A-Za-z0-9_.:\- ]{1,100}$"#)
    private static let outcomeName = EaPattern(#"^[A-Za-z0-9_.:-]{1,100}$"#)
    private static let tagPattern = EaPattern(#"^[A-Za-z][A-Za-z0-9_.:-]{0,29}$"#)
    private static let rolePattern = EaPattern(#"^[A-Za-z][A-Za-z0-9_-]{0,29}$"#)
    private static let templateArg = try! NSRegularExpression(pattern: #"\{[^{}/]*\}"#)
    static let reservedPropKeys: Set<String> = ["value", "currency", "step"]
    /// Free text longer than this is cut before it is scrubbed (then cut to its field limit after redaction). The shared
    /// rules replace anything over 1,024 units whole before any regex runs (D62 f), so this only bounds the copy.
    static let maxScrubInput = 64 * 1024

    /// Event names: the backend's character rule; a name carrying a secret is not sent.
    static func isEventName(_ name: String) -> Bool {
        eventName.matches(name) && name.trimmingCharacters(in: .whitespaces) == name && !looksSensitive(name)
    }

    static func isOutcomeName(_ name: String) -> Bool { outcomeName.matches(name) && !looksSensitive(name) }
    static func isPropKey(_ key: String) -> Bool { propKey.matches(key) }

    /// A route / screen name in the backend's canonical form (D46, D47;
    /// `normalizeScreenKey` with `routeMode: native`): URL-shaped routes keep
    /// their path only, plain names keep `#` and `?` as text; every `/`
    /// segment is percent-decoded, NFC, whitespace-collapsed to one space
    /// (never `-`), case kept; secrets become `:redacted`, ids and `{arg}`
    /// placeholders `:id`. The backend re-normalizes it to the same key. Nil
    /// when nothing is left.
    static func screenKey(_ raw: String?) -> String? {
        normalizeObserver?("screen")
        // D62 f′: the 1,024-unit key cut comes before any regex runs.
        guard let raw = raw.map({ EaPrivacy.cutUnits($0, EaPrivacy.maxTextUnits) }) else { return nil }
        let s = templateArg.stringByReplacingMatches(in: raw, range: NSRange(location: 0, length: (raw as NSString).length), withTemplate: ":id")
        if EaPrivacy.collapseSpaces(s).isEmpty { return nil }
        return EaPrivacy.normalizeScreenKey(s, routeMode: EaPrivacy.routeModeNative)
    }

    /// A view controller class name as a screen: generic arguments and a
    /// module prefix dropped (`Shop.CheckoutViewController<X>` → `CheckoutViewController`).
    static func classScreen(_ name: String?) -> String? {
        normalizeObserver?("class")
        guard var n = name?.trimmingCharacters(in: .whitespaces), !n.isEmpty else { return nil }
        if let lt = n.firstIndex(of: "<") { n = String(n[..<lt]) }
        if let dot = n.lastIndex(of: ".") { n = String(n[n.index(after: dot)...]) }
        return screenKey(n)
    }

    /// A tag name the backend accepts (leading underscores of private UIKit classes dropped).
    static func tag(_ name: String?) -> String? {
        guard let name else { return nil }
        var n = String(name.drop(while: { $0 == "_" }))
        if let lt = n.firstIndex(of: "<") { n = String(n[..<lt]) }
        if let dot = n.lastIndex(of: ".") { n = String(n[n.index(after: dot)...]) }
        n = String(n.prefix(30))
        return tagPattern.matches(n) ? n : nil
    }

    static func role(_ name: String?) -> String? {
        guard let name else { return nil }
        let n = String(name.prefix(30))
        return rolePattern.matches(n) ? n : nil
    }

    /// Element keys in the backend's canonical form: cards in any spelling and secret tokens `:redacted`, id-like
    /// tokens `:id`. Nil when nothing is left.
    static func elementKey(_ raw: String) -> String? {
        normalizeObserver?("element")
        let key = EaPrivacy.normalizeElementKey(raw)
        return key.trimmingCharacters(in: .whitespaces).isEmpty ? nil : key
    }

    /// Free text (labels, property values) as sent: the backend's free-text rules first (cards in any spelling,
    /// password-like tokens, codes, emails; D45, D49), then the device redactor, then the cut (D49 c).
    static func scrubFreeText(_ value: String, max: Int, scrub: (String) -> String) -> String {
        let shared = EaPrivacy.scrubText(value.dartPrefix(maxScrubInput), max: max)
        // The cut never leaves a partial marker (D53 c).
        return EaPrivacy.cutWhole(deviceScrub(shared, scrub), max)
    }

    /// An element label as sent (backend `safeLabel`, D56 d, D57): nil when the shared rules would change it or it holds
    /// a marker followed by more text (the server would drop it); then the device step (app rules); then cut at 40 UTF-16
    /// units without splitting a pair or a marker. A label the server would not store as sent is not sent.
    static func label(_ raw: String, scrub: (String) -> String) -> String? {
        normalizeObserver?("label")
        guard let shared = EaPrivacy.safeLabel(raw.dartPrefix(maxScrubInput)) else { return nil }
        let out = EaPrivacy.cutWhole(deviceScrub(shared, scrub), 40)
        guard !EaPrivacy.jsTrim(out).isEmpty, EaPrivacy.safeLabel(out) == out else { return nil }
        return out
    }

    /// The device step after the shared rules (D54, D57 e). In the SDK [scrub] is the host's
    /// `Redactor.scrubTextAfterShared`: every device and app rule except the old auth-scheme rule, markers left alone.
    /// For any other scrub function the guard stays: when its only change would be to turn a `:redacted` marker into
    /// `[REDACTED]`, the shared result is kept. Adjacent markers merge (D57 d).
    static func deviceScrub(_ shared: String, _ scrub: (String) -> String) -> String {
        let device = scrub(shared)
        if device == shared { return shared }
        if shared.contains(":redacted") && device == shared.replacingOccurrences(of: ":redacted", with: EaPrivacy.redacted) {
            return shared
        }
        return EaPrivacy.mergeMarkers(device)
    }

    /// Typed custom properties: ≤ 50 keys matching the key rule; values
    /// string (≤ 256, secrets replaced by `[REDACTED]` before the cut),
    /// finite number (an integer that is a card number becomes
    /// `[REDACTED]`, D49 d), boolean or null. Sensitive keys and keys off the
    /// allowlist (except value/currency/step) are dropped. Returns kept props
    /// and dropped key names.
    static func cleanProps(
        _ input: [(String, BugCapsuleExperienceValue)]?, allowlist: Set<String>, scrub: (String) -> String,
        isSensitiveKey: (String) -> Bool, budget: EaScrubBudget? = nil
    ) -> (JSONObject, [String]) {
        var props = JSONObject()
        var dropped: [String] = []
        guard let input else { return (props, dropped) }
        normalizeObserver?("props")
        for (key, raw) in input {
            if !isPropKey(key) || isSensitiveKey(key) || (!reservedPropKeys.contains(key) && !allowlist.contains(key))
                || props.count >= Ea.maxPropKeys
            {
                dropped.append(key)
                continue
            }
            // D66 b: once the event's budget is spent, the remaining props are not scrubbed but dropped.
            if let budget, budget.exhausted {
                budget.drop()
                continue
            }
            switch raw {
            case .null: props[key] = .null
            case .bool(let b): props[key] = .bool(b)
            case .int(let i): props[key] = json(EaPrivacy.scrubNumber(i))
            case .double(let d):
                guard d.isFinite else {
                    dropped.append(key)
                    continue
                }
                props[key] = json(EaPrivacy.scrubNumber(d))
            case .string(let s):
                props[key] = .string(scrubFreeText(s, max: Ea.maxPropString, scrub: scrub))
            }
        }
        return (props, dropped)
    }

    private static func json(_ v: BugCapsuleExperienceValue) -> JSONValue {
        switch v {
        case .int(let i): return .int(i)
        case .double(let d): return .double(d)
        case .string(let s): return .string(s)
        case .bool(let b): return .bool(b)
        case .null: return .null
        }
    }

    /// `<layoutVersion>:<direction>:<orientation>:<widthBucket>` (contract §3.6), widths in points.
    static func layoutRev(_ version: String, direction: String, w: Int, h: Int) -> String {
        let bucket = w < 480 ? "<480" : w < 768 ? "<768" : w < 1024 ? "<1024" : w < 1440 ? "<1440" : ">=1440"
        return "\(version.prefix(40)):\(direction):\(h >= w ? "portrait" : "landscape"):\(bucket)".dartPrefix(64)
    }

    static func layoutVersion(_ v: String?) -> String {
        String((v ?? "").unicodeScalars.filter { CharacterSet(charactersIn: "._-").contains($0) || ($0.isASCII && CharacterSet.alphanumerics.contains($0)) }
            .map(Character.init)).dartPrefix(40)
    }

    /// 4 decimals in 0..1 (positions and boxes).
    static func unit(_ v: Double) -> Double {
        guard v.isFinite else { return 0 }
        return (min(max(v, 0), 1) * 10_000).rounded() / 10_000
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// FNV-1a 64 of the user id salted with the device id: detects account switches locally, never sent.
    static func identityHash(_ userId: String, salt: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in "\(salt)|\(userId)".utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return String(h, radix: 16)
    }
}

/// A recording rule from the project (contract §9.2); conditions this SDK
/// can't evaluate make the rule invalid (never widened to every session).
struct EaRecordingRule: Sendable, Equatable {
    var id: String
    var action: String
    var sampleRate: Double
    var screenKey: String?
    var event: String?
    var outcomeName: String?
    var outcomeStatus: String?
    var error: Bool?
    var freeze: Bool?
    var release: String?
    var platform: String?

    var isTrigger: Bool { event != nil || outcomeName != nil || error == true || freeze == true }
}

/// The `experience` block of `/v1/sdk/config` (backend `sdkExperienceConfig`).
/// A missing or malformed block means off; bad fields fall back to safe values.
struct EaRemoteExperience: Sendable, Equatable {
    struct Autocapture: Sendable, Equatable {
        var screens = true
        var taps = true
        var gestures = true
        var scroll = true
        var navigation = true
        var errors = true
        var freezes = true
    }

    struct Recording: Sendable, Equatable {
        var enabled = false
        var sampleRate = 0.0
        var maskAllText = true
        var rules: [EaRecordingRule] = []
        var bufferSeconds = 30
        var maxSessionsPerDevicePerDay = 5
        var maxBytesPerSession = 10 * 1024 * 1024
        var maxDurationMinutes = 60
        var wifiOnly = false
        var fps = 2.0
        var quality = "standard"
    }

    var enabled: Bool
    var version: Int
    var reason: String?
    var analyticsSampleRate: Double
    var backgroundTimeoutSeconds: Int
    var autocapture: Autocapture
    var maxEventsPerSession: Int
    var flushIntervalSeconds: Int
    var elementText: Bool
    var identityEnabled: Bool
    var propertyAllowlist: [String]
    var offlineQueueBytes: Int
    var maxUploadBytesPerDevicePerDay: Int
    var recording: Recording

    private static let ruleKeys: Set<String> = ["screenKey", "event", "release", "platform", "error", "freeze", "outcome"]

    private static func num(_ v: JSONValue?, _ d: Double, _ lo: Double, _ hi: Double) -> Double {
        guard let n = v?.doubleValue, n.isFinite else { return d }
        return min(max(n, lo), hi)
    }

    private static func bool(_ v: JSONValue?, _ d: Bool) -> Bool { v?.boolValue ?? d }

    private static func str(_ v: JSONValue?, _ max: Int) -> String? {
        guard let s = v?.stringValue, !s.isEmpty, s.dartLength <= max else { return nil }
        return s
    }

    private static func rule(_ v: JSONValue) -> EaRecordingRule? {
        guard let r = v.objectValue, let id = str(r["id"], 64) else { return nil }
        let action = r["action"]?.stringValue
        guard action == "record" || action == "skip" else { return nil }
        let w = r["when"]?.objectValue ?? JSONObject()
        if w.isEmpty || w.keys.contains(where: { !ruleKeys.contains($0) }) { return nil }
        let outcome = w["outcome"]?.objectValue ?? JSONObject()
        let rule = EaRecordingRule(
            id: id, action: action!, sampleRate: num(r["sampleRate"], 1, 0, 1), screenKey: str(w["screenKey"], 200),
            event: str(w["event"], 100), outcomeName: str(outcome["name"], 100), outcomeStatus: str(outcome["status"], 20),
            error: w["error"]?.boolValue, freeze: w["freeze"]?.boolValue, release: str(w["release"], 200),
            platform: str(w["platform"], 20))
        // A condition with an invalid value invalidates the rule.
        var set = 0
        for present in [
            rule.screenKey != nil, rule.event != nil, rule.release != nil, rule.platform != nil, rule.error != nil,
            rule.freeze != nil, rule.outcomeName != nil,
        ] where present { set += 1 }
        return set == w.count ? rule : nil
    }

    /// Parses the block; nil (off) when absent or not an object.
    static func parse(_ block: JSONObject?) -> EaRemoteExperience? {
        guard let block else { return nil }
        let a = block["analytics"]?.objectValue ?? JSONObject()
        let ac = a["autocapture"]?.objectValue ?? JSONObject()
        let r = block["recording"]?.objectValue ?? JSONObject()
        let budgets = block["budgets"]?.objectValue ?? JSONObject()
        let uploadOn = r["uploadOn"]?.stringValue
        return EaRemoteExperience(
            enabled: block["enabled"]?.boolValue == true,
            version: Int(num(block["version"], 0, 0, Double(Int32.max))),
            reason: str(block["reason"], 64),
            analyticsSampleRate: num(a["sampleRate"], 1, 0, 1),
            backgroundTimeoutSeconds: Int(num(a["backgroundTimeoutSeconds"], 30, 1, 7200)),
            autocapture: Autocapture(
                screens: bool(ac["screens"], true), taps: bool(ac["taps"], true), gestures: bool(ac["gestures"], true),
                scroll: bool(ac["scroll"], true), navigation: bool(ac["navigation"], true), errors: bool(ac["errors"], true),
                freezes: bool(ac["freezes"], true)),
            maxEventsPerSession: Int(num(a["maxEventsPerSession"], 5000, 0, 100_000)),
            flushIntervalSeconds: Int(num(a["flushIntervalSeconds"], 10, 1, 300)),
            elementText: bool(block["capture"]?["elementText"], false),
            identityEnabled: bool(block["identity"]?["enabled"], false),
            propertyAllowlist: (block["propertyAllowlist"]?.arrayValue ?? []).compactMap(\.stringValue)
                .filter { !$0.isEmpty && $0.dartLength <= 64 }.prefix(200).map { $0 },
            offlineQueueBytes: Int(num(budgets["offlineQueueMb"], 5, 0, 100) * 1024 * 1024),
            maxUploadBytesPerDevicePerDay: Int(num(budgets["maxUploadBytesPerDevicePerDay"], 20 * 1024 * 1024, 0, 1024 * 1024 * 1024)),
            recording: Recording(
                enabled: r["enabled"]?.boolValue == true,
                sampleRate: num(r["sampleRate"], 0, 0, 1),
                maskAllText: bool(r["maskAllText"], true),
                rules: (r["rules"]?.arrayValue ?? []).prefix(50).compactMap(rule),
                bufferSeconds: Int(num(r["bufferSeconds"], 30, 5, 120)),
                maxSessionsPerDevicePerDay: Int(num(r["maxSessionsPerDevicePerDay"], 5, 0, 1000)),
                maxBytesPerSession: Int(num(r["maxBytesPerSession"], 10 * 1024 * 1024, 0, 100 * 1024 * 1024)),
                maxDurationMinutes: Int(num(r["maxDurationMinutes"], 60, 1, 24 * 60)),
                // Backend: 'any' | 'wifi'; the web SDK spells it 'unmetered'.
                wifiOnly: uploadOn == "wifi" || uploadOn == "unmetered",
                fps: num(r["fps"], 2, 0.2, 2),
                quality: r["quality"]?.stringValue == "low" ? "low" : "standard"))
    }
}

/// What applies now: `app ∧ remote` for switches, `min` for rates (the existing narrowing rule).
struct EaEffective: Sendable {
    let remote: EaRemoteExperience
    let analyticsRate: Double
    let recordingAllowed: Bool
    let recordingRate: Double
    let autocapture: EaRemoteExperience.Autocapture
    let propertyAllowlist: Set<String>
    let elementText: Bool
    /// Text is always masked in recordings (D3); the project setting can't unmask in this release.
    let maskAllText = true
    let wifiOnly: Bool
    let backgroundTimeoutMs: Int

    init(remote: EaRemoteExperience, app: BugCapsuleExperienceOptions) {
        self.remote = remote
        analyticsRate = min(min(max(app.analyticsSampleRate, 0), 1), remote.analyticsSampleRate)
        recordingAllowed = remote.recording.enabled && app.recordingEnabled
        recordingRate = min(min(max(app.recordingSampleRate, 0), 1), remote.recording.sampleRate)
        let r = remote.autocapture
        autocapture = EaRemoteExperience.Autocapture(
            screens: r.screens && app.autocaptureScreens, taps: r.taps && app.autocaptureTaps,
            gestures: r.gestures && app.autocaptureGestures, scroll: r.scroll && app.autocaptureScroll,
            navigation: r.navigation && app.autocaptureScreens, errors: r.errors && app.autocaptureErrors,
            freezes: r.freezes && app.autocaptureErrors)
        propertyAllowlist = Set(remote.propertyAllowlist.filter { app.propertyAllowlist == nil || app.propertyAllowlist!.contains($0) })
        elementText = remote.elementText && app.captureElementText
        wifiOnly = remote.recording.wifiOnly || app.recordingWifiOnly
        backgroundTimeoutMs = remote.backgroundTimeoutSeconds * 1000
    }
}

/// A logical gesture made of raw touches (contract §4), in window points.
/// iOS thresholds (configured for mobile, not copied from the web): tap =
/// down→up < 500 ms within 10 pt; long press ≥ 500 ms within 10 pt; double
/// tap = a second tap starting ≤ 300 ms after the first ended, ≤ 20 pt away
/// (emitted in addition to that second tap); a drag beyond the slop is a
/// `drag`, which the UIKit glue turns into a scroll (a scroll view under it)
/// or a swipe. Multi-touch (pinch, rotate) produces nothing.
enum EaGesture: Equatable, Sendable {
    case tap(x: Double, y: Double, downT: Int, upT: Int)
    case doubleTap(x: Double, y: Double, downT: Int)
    case longPress(x: Double, y: Double, downT: Int, durationMs: Int)
    case drag(x: Double, y: Double, downT: Int, dx: Double, dy: Double, durationMs: Int)

    var point: (Double, Double) {
        switch self {
        case .tap(let x, let y, _, _), .doubleTap(let x, let y, _), .longPress(let x, let y, _, _), .drag(let x, let y, _, _, _, _):
            return (x, y)
        }
    }

    static func direction(dx: Double, dy: Double) -> String {
        abs(dx) >= abs(dy) ? (dx < 0 ? "left" : "right") : (dy < 0 ? "up" : "down")
    }
}

final class EaGestureClassifier: @unchecked Sendable {
    static let tapSlop = 10.0
    static let longPressMs = 500
    static let doubleMaxMs = 300
    static let doubleSlop = 20.0
    static let dragMin = 24.0
    /// A drag faster than this (and not over a scroll view) is a swipe.
    static let swipeMaxMs = 1000

    private final class Down {
        let x: Double, y: Double, t: Int
        var maxDist: Double
        init(x: Double, y: Double, t: Int, maxDist: Double) {
            self.x = x
            self.y = y
            self.t = t
            self.maxDist = maxDist
        }
    }

    private var downs: [Int: Down] = [:]
    private var multi = false
    private var lastTap: (x: Double, y: Double, t: Int)?
    private var lastTapPaired = false

    func down(_ id: Int, x: Double, y: Double, t: Int) {
        if !downs.isEmpty {
            // A second concurrent touch: pinch/rotate, never a tap or swipe.
            multi = true
            for d in downs.values { d.maxDist = .infinity }
        }
        downs[id] = Down(x: x, y: y, t: t, maxDist: multi ? .infinity : 0)
    }

    func move(_ id: Int, x: Double, y: Double) {
        guard let d = downs[id] else { return }
        let dist = hypot(x - d.x, y - d.y)
        if dist > d.maxDist { d.maxDist = dist }
    }

    func cancel() {
        downs.removeAll()
        multi = false
    }

    /// The gestures this touch-up completes (0, 1 or 2: a tap and a double tap).
    func up(_ id: Int, x: Double, y: Double, t: Int) -> [EaGesture] {
        guard let d = downs.removeValue(forKey: id) else { return [] }
        let dist = max(d.maxDist, hypot(x - d.x, y - d.y))
        let wasMulti = multi
        if downs.isEmpty { multi = false }
        if wasMulti || !dist.isFinite { return [] }
        let held = t - d.t
        if dist <= Self.tapSlop {
            if held >= Self.longPressMs {
                lastTap = nil
                return [.longPress(x: d.x, y: d.y, downT: d.t, durationMs: held)]
            }
            var out: [EaGesture] = [.tap(x: d.x, y: d.y, downT: d.t, upT: t)]
            if let prev = lastTap, !lastTapPaired, d.t - prev.t <= Self.doubleMaxMs,
                hypot(d.x - prev.x, d.y - prev.y) <= Self.doubleSlop
            {
                out.append(.doubleTap(x: d.x, y: d.y, downT: d.t))
                lastTapPaired = true
            } else {
                lastTapPaired = false
            }
            lastTap = (d.x, d.y, t)
            return out
        }
        lastTap = nil
        let dx = x - d.x
        let dy = y - d.y
        if hypot(dx, dy) < Self.dragMin { return [] }
        return [.drag(x: d.x, y: d.y, downT: d.t, dx: dx, dy: dy, durationMs: held)]
    }
}

/// The SDK identity in batches (aliases: the host's own `sdkName` property would shadow the globals).
let eaSdkName = sdkName
let eaSdkVersion = sdkVersion

/// Mobile document geometry (r2-contract v0.13, D133). The document is the nearest vertical scroll container under the
/// touch, mapped into the window frame: the fixed chrome above and below the container counts once, so
/// `(scrollY + window h) / docH` is 1 at the end of the content. Numbers only (points); never text, never a key.
enum EaDocGeometry {
    /// What the container declares about its scroll axis (a table is vertical, a horizontal flow layout is not).
    enum Axis: Sendable { case vertical, horizontal, unknown }

    /// The document part of a tap: `view.scrollY`, `view.docH` (window frame) and `pos.docY` (0...1).
    struct Tap: Equatable, Sendable {
        var scrollY: Int
        var docH: Int
        var docY: Double
    }

    /// The document part of a `ui.scroll`: the container's own frame (`view.h` = its height).
    struct Scroll: Equatable, Sendable {
        var scrollY: Int
        var h: Int
        var docH: Int
    }

    /// True when a scroll view is a vertical document: scrolling on, not a text view, and either declared vertical,
    /// or (undeclared) taller content or a vertical bounce without wider content. A horizontal carousel never is.
    static func isVertical(
        scrollEnabled: Bool, textView: Bool, declared: Axis, bounceVertical: Bool,
        contentW: Double, contentH: Double, boundsW: Double, boundsH: Double
    ) -> Bool {
        guard scrollEnabled, !textView, boundsH > 0, contentH.isFinite, contentW.isFinite else { return false }
        switch declared {
        case .vertical: return true
        case .horizontal: return false
        case .unknown: return contentH > boundsH + 1 || (bounceVertical && contentW <= boundsW + 1)
        }
    }

    private static func int(_ v: Double, _ lo: Int, _ hi: Int) -> Int { min(max(Int(v.rounded()), lo), hi) }

    /// A tap at window y [touchY] inside a container whose frame in the window starts at [containerTop] and is
    /// [containerH] high. [content] = content height plus the top and bottom insets; [offset] = content offset plus
    /// the top inset (0 at the top). Nil when the touch is outside the container (fixed chrome) or a size is unusable.
    static func tap(windowH: Double, containerTop: Double, containerH: Double, content: Double, offset: Double, touchY: Double) -> Tap? {
        guard [windowH, containerTop, containerH, content, offset, touchY].allSatisfy(\.isFinite), windowH > 0, containerH > 0
        else { return nil }
        guard touchY >= containerTop, touchY <= containerTop + containerH else { return nil }
        let total = max(content, containerH)
        let off = min(max(offset, 0), total - containerH)
        let docH = total + max(windowH - containerH, 0)
        return Tap(scrollY: int(off, 0, 100_000_000), docH: int(docH, 1, 100_000_000), docY: EaNormalize.unit((off + touchY) / docH))
    }

    /// A settled scroll of a vertical container: offset from its minimum extent, its height and its content height.
    static func scroll(containerH: Double, content: Double, offset: Double) -> Scroll? {
        guard [containerH, content, offset].allSatisfy(\.isFinite), containerH > 0 else { return nil }
        let total = max(content, containerH)
        let off = min(max(offset, 0), total - containerH)
        return Scroll(scrollY: int(off, 0, 100_000_000), h: int(containerH, 1, 20_000), docH: int(total, 1, 100_000_000))
    }
}

/// Repeated rows (r2-contract v0.16, D152). An element inside a table or collection view cell is the row (or a control
/// in it): its key is a template with the cell step as `*`. There is no index, index path, per-row identifier or text:
/// below the cell only framework class names with sibling positions inside the cell. Pure, so it runs anywhere.
enum EaRowKey {
    enum Kind: Sendable { case cell, list, other }

    /// One view of the chain from the touched element up to (not including) the window.
    struct Node: Sendable, Equatable {
        var kind: Kind
        /// Framework class name (`UIButton`, `UITableViewCell`), never an app class or text.
        var name: String
        /// Position among same-class siblings.
        var index: Int
        /// `id/<accessibilityIdentifier>` when the view has one.
        var id: String?

        init(_ kind: Kind, _ name: String, _ index: Int, id: String? = nil) {
            self.kind = kind
            self.name = name
            self.index = index
            self.id = id
        }

        var step: String { "\(name)[\(index)]" }
    }

    /// Steps kept below the cell (the nearest ones to the element).
    static let maxBelow = 6

    /// The template key of `chain[0]` when it is inside a cell of a list, else nil (the usual key applies). A key over
    /// the cap keeps the steps nearest the element (`EaKeyFit`, D165 b).
    static func key(_ chain: [Node]) -> String? { keySteps(chain).map(EaKeyFit.join) }

    static func keySteps(_ chain: [Node]) -> [String]? {
        guard let c = chain.firstIndex(where: { $0.kind == .cell }),
            let l = chain[(c + 1)...].firstIndex(where: { $0.kind == .list })
        else { return nil }
        let list = Array(chain[l...])
        let listSteps = keySteps(list) ?? structuralSteps(list)
        let below = chain[0..<min(c, maxBelow)].reversed().map(\.step)
        return listSteps + ["\(chain[c].name)[*]"] + below
    }

    /// D158 b: the key of a declared element (`bugCapsuleElement`): the row template [row] when it sits in a list
    /// row, else `id/<declared>`. Inside a row the declared name is never used, whatever its shape (per-row, shared, a
    /// UUID): stripping ids from it would be fragile.
    static func markerKey(declared: String, row: String?) -> String { row ?? "id/\(declared)" }

    /// The usual structural key (`ExperienceUIKit` `key`): the identifier, else ≤ 4 steps up to an identified ancestor.
    static func structural(_ chain: [Node]) -> String { chain.isEmpty ? "view" : EaKeyFit.join(structuralSteps(chain)) }

    static func structuralSteps(_ chain: [Node]) -> [String] {
        guard let first = chain.first else { return ["view"] }
        if let id = first.id { return [id] }
        var parts: [String] = []
        for i in 0..<min(4, chain.count) {
            parts.append(chain[i].step)
            if i + 1 < chain.count, let pid = chain[i + 1].id {
                parts.append(pid)
                break
            }
        }
        return parts.reversed()
    }
}

/// D165 b (QA EA-60i K-1): element keys fit the 200-unit key cap without losing the steps that tell elements apart.
/// Pure; numbers and class names only.
enum EaKeyFit {
    /// The element key cap (`EaPrivacy.keyMaxUnits`, the backend's): a longer key would be cut mid-step there.
    static let cap = 200
    /// `~` + 8 letters.
    static let hashUnits = 9

    /// A mangled Swift class name of SwiftUI (`_TtGC7SwiftUI21UIKitPlatformViewHost…`, which carries the app's view
    /// types in a hash) as `SwiftUI`; any other name as is.
    static func className(_ name: String) -> String { name.hasPrefix("_Tt") && name.contains("SwiftUI") ? "SwiftUI" : name }

    /// 8 lowercase letters from FNV-1a (64-bit) over the UTF-16 units: stable across runs and builds, and not id-like
    /// (no digits), so key normalization keeps it.
    static func hash(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for u in s.utf16 {
            h ^= UInt64(u)
            h = h &* 0x0000_0100_0000_01B3
        }
        var out = ""
        for _ in 0..<8 {
            out.unicodeScalars.append(Unicode.Scalar(UInt8(97 + h % 26)))
            h /= 26
        }
        return out
    }

    /// The steps joined with `>`. Under the cap: unchanged. Over it: the longest run of whole steps nearest the
    /// element that fits after `~<hash of the dropped head>>`; when not even the last step fits, `~<hash of the key>`.
    static func join(_ steps: [String]) -> String {
        let all = steps.joined(separator: ">")
        if all.utf16.count <= cap { return all }
        var kept = 0
        var len = 0
        for s in steps.reversed() {
            let add = s.utf16.count + 1
            if hashUnits + len + add > cap { break }
            len += add
            kept += 1
        }
        if kept == 0 { return "~" + hash(all) }
        let head = steps[0..<(steps.count - kept)].joined(separator: ">")
        return (["~" + hash(head)] + steps[(steps.count - kept)...]).joined(separator: ">")
    }
}
