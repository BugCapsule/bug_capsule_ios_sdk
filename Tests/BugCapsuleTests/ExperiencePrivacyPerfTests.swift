import Foundation
import XCTest
@testable import BugCapsule

/// v9 (D62 c, f) cost gates on the device normalizer, with the spec's fixed adversarial inputs (QA EA-31b P2-1). Times
/// are the best of 3 runs, in whatever build the suite runs (a debug build is allowed by the spec).
final class ExperiencePrivacyPerfTests: XCTestCase {
    /// Best thread CPU time of [runs] runs, in ms: the SDK's own cost, which other processes on a shared host do not
    /// inflate as they do wall time.
    private func bestCpu(_ runs: Int = 3, _ body: () -> Void) -> Double {
        var t = Double.infinity
        for _ in 0..<runs {
            let s = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            body()
            t = min(t, Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - s) / 1e6)
        }
        return t
    }

    private func best(_ runs: Int = 3, _ body: () -> Void) -> Double {
        var t = Double.infinity
        for _ in 0..<runs {
            let s = DispatchTime.now().uptimeNanoseconds
            body()
            t = min(t, Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6)
        }
        return t
    }

    /// `u` repeated to exactly [len] UTF-16 units (JavaScript `u.repeat(⌈len / u.length⌉).slice(0, len)`).
    private func repeated(_ u: String, _ len: Int) -> String {
        let n = (u as NSString).length
        let s = String(repeating: u, count: (len + n - 1) / n)
        return (s as NSString).substring(to: len)
    }

    private static let gateUnits = [
        "%25", "%25253D", "%2525", "%253D", "%25x", "%", "pin1234", "a", "4 ", "1-", "&#61;", "1, ", "\u{0664}\u{0661}",
        "4111&nbsp;", "=\u{200F}", "token=\u{200F}", "a/", ";/", "1.", "b-",
    ]

    /// The surfaces a value takes on the device: the shared rules alone (as the backend gate measures them) and the full
    /// engine path (shared rules, then the device Redactor step, then the cut).
    private var surfaces: [(String, (String) -> Void)] {
        let device = Redactor()
        return [
            ("prop", { _ = EaPrivacy.scrubText($0) }),
            ("label", { _ = EaPrivacy.safeLabel($0) }),
            ("element", { _ = EaPrivacy.normalizeElementKey($0) }),
            ("screen", { _ = EaPrivacy.normalizeScreenKey("/" + $0, routeMode: "path") }),
            ("prop sent", { _ = EaNormalize.cleanProps([("plan", .string($0))], allowlist: ["plan"], scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false }) }),
            ("label sent", { _ = EaNormalize.label($0, scrub: device.scrubTextAfterShared) }),
            ("element sent", { _ = EaNormalize.elementKey($0) }),
            ("screen sent", { _ = EaNormalize.screenKey("/" + $0) }),
        ]
    }

    /// D62 f gate: every QA EA-31b P2-1 unit at 1,024 and 65,536 units costs ≤ 50 ms per value on every surface.
    func testAdversarialValuesCostAtMost50msEach() {
        var slow: [String] = []
        var worst = (0.0, "")
        for len in [1024, 65_536] {
            for u in Self.gateUnits {
                let s = repeated(u, len)
                for (name, fn) in surfaces {
                    let t = best { fn(s) }
                    if t > worst.0 { worst = (t, "\(name) \(u.debugDescription) x \(len)") }
                    if t > 50 { slow.append(String(format: "%@ %@ x %d: %.1f ms", name, u.debugDescription, len, t)) }
                }
            }
        }
        print(String(format: "D62 f gate worst: %.1f ms (%@)", worst.0, worst.1))
        XCTAssertEqual(slow, [])
    }

    /// D62 f: a value over 1,024 units is replaced whole before any rule; keys are cut to 1,024 before and 200 after.
    func testOversizedValuesAreReplacedWhole() {
        let c = EaPrivacy.Counter()
        XCTAssertEqual(EaPrivacy.scrubText(String(repeating: "x", count: 1025), max: 256, c), "[REDACTED]")
        XCTAssertEqual(c.redacted, 1)
        XCTAssertEqual(EaPrivacy.scrubText(String(repeating: "x", count: 1024)), String(repeating: "x", count: 256))
        XCTAssertEqual(EaPrivacy.safeLabel("Pay " + String(repeating: "x", count: 1021)), "[REDACTED]")
        XCTAssertEqual(EaNormalize.label("Pay " + String(repeating: "x", count: 1021), scrub: Redactor().scrubTextAfterShared), "[REDACTED]")
        let (props, _) = EaNormalize.cleanProps(
            [("plan", .string(String(repeating: "ok ", count: 342)))], allowlist: ["plan"], scrub: Redactor().scrubTextAfterShared, isSensitiveKey: { _ in false })
        XCTAssertEqual(props["plan"]?.stringValue, "[REDACTED]")
        XCTAssertLessThanOrEqual(EaPrivacy.normalizeElementKey("id/" + String(repeating: "1-", count: 40_000)).utf16.count, 200)
        // The 1,024 pre-cut never splits a surrogate pair: a trailing high surrogate is dropped.
        XCTAssertEqual(EaPrivacy.cutUnits(String(repeating: "a", count: 1023) + "😀", 1024), String(repeating: "a", count: 1023))
    }

    /// D62 c: the vectors' 7,600-slash route normalizes in under 100 ms.
    func testSlowPathRouteUnder100ms() throws {
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: ExperiencePrivacyVectorsTests.vendored)) as? [String: Any])
        let row = try XCTUnwrap((doc["routes"] as? [[String: Any]])?.first { (($0["input"] as? String)?.utf16.count ?? 0) > 7000 })
        let input = try XCTUnwrap(row["input"] as? String)
        var out = ""
        let t = best { out = EaPrivacy.normalizeScreenKey(input, routeMode: row["routeMode"] as? String) }
        XCTAssertEqual(out, row["expected"] as? String)
        XCTAssertLessThan(t, 100, "slow-path key took \(t) ms")
    }

    /// D62 c: 250 adversarial slash keys cost at most 1.5× a benign batch of the same size (warm-up once, best of 3).
    func testSlashBatchCostsAtMostOneAndAHalfTimesBenign() {
        func batch(_ key: (Int) -> String) -> Double {
            let keys = (0..<250).map(key)
            let s = DispatchTime.now().uptimeNanoseconds
            for k in keys { _ = EaPrivacy.normalizeScreenKey(k, routeMode: "path") }
            return Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6
        }
        let benignKey = { (i: Int) in "/a/" + String(repeating: "b", count: 7597) + "\(i)" }
        let slashKey = { (i: Int) in "/a/password=x" + String(repeating: "/", count: 7587) + "\(i)" }
        _ = batch(benignKey)
        var ratio = Double.infinity
        for _ in 0..<3 where ratio > 1.5 {
            let benign = batch(benignKey)
            let slashes = batch(slashKey)
            ratio = min(ratio, slashes / max(benign, 1))
        }
        XCTAssertLessThanOrEqual(ratio, 1.5)
    }

    /// D62 c: any 2-character unit repeated to 7,600 characters takes under 100 ms on every surface.
    func testTwoCharacterRepeatsUnder100ms() {
        var slow: [String] = []
        for u in ["b-", "b.", "1-", ";/", "ab-", "a/", "1.", "-_", "=:", "%2", "/=", ".-", "1,", "a=", "x/"] {
            let s = repeated(u, 7600)
            for (name, fn) in surfaces {
                let t = best { fn(s) }
                if t >= 100 { slow.append(String(format: "%@ %@: %.1f ms", name, u.debugDescription, t)) }
            }
        }
        XCTAssertEqual(slow, [])
    }

    /// QA EA-31b DoS batch: 30 near-8 KB props of `1-`, `%25` or `1, ` cost at most 1.5× the benign `ok ` batch.
    func testAdversarialPropBatchCostsLikeABenignOne() {
        let device = Redactor()
        func batch(_ unit: String) -> Double {
            let props = (0..<30).map { ("p\($0)", BugCapsuleExperienceValue.string(repeated(unit, 8000))) }
            let keys = Set(props.map(\.0))
            return best { _ = EaNormalize.cleanProps(props, allowlist: keys, scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false }) }
        }
        _ = batch("ok ")
        let benign = batch("ok ")
        for u in ["1-", "%25", "1, "] {
            XCTAssertLessThanOrEqual(batch(u), max(benign, 1) * 1.5, u)
        }
    }

    // MARK: D66 (QA EA-32b B-1, R-1)

    /// QA EA-32b B-1: a long run of one character class followed by a separator (up to 123 ms on iOS before D66 a).
    static let b1Inputs: [String] = [
        String(repeating: "\u{FF11}", count: 1020) + "%3Dx",
        String(repeating: "\u{FF11}", count: 1022) + ":x",
        String(repeating: "\u{0661}", count: 1020) + "%3Dx",
        String(repeating: "\u{0967}", count: 1021) + " =x",
        String(repeating: "a", count: 1022) + "\u{FF1D}x",
        String(repeating: "1", count: 1021) + " =x",
    ]

    /// QA EA-32b `dosgen3.mjs`: every run unit × separator, the value cut to 1,024 units (352 inputs).
    static var runPlusSeparatorSet: [(String, String)] {
        let runs = [
            "a", "B", "1", "\u{0661}", "\u{FF11}", "\u{0967}", "\u{FF41}", "\u{00E9}", "\u{00DF}", "\u{2170}", "_", ".", "-", " ", "/", "%", "&",
            "#", "\"", "\\", "\u{200F}", "\u{0664}\u{0661}", "a1", "a_", "a.", "a-", "1_", "1.", "aB", "\u{0644}", "\u{6F22}", "e\u{0301}",
        ]
        let seps = ["=x", " =x", ":x", "\u{FF1D}x", " = x", "=>x", "&#61;x", "%3Dx", "=\"x\"", "\u{200F}=\u{200F}x", "-x"]
        var rows: [(String, String)] = []
        for u in runs {
            for sp in seps {
                let n = 1024 - (sp as NSString).length
                let un = (u as NSString).length
                var s = (String(repeating: u, count: (n + un - 1) / un + 1) as NSString).substring(to: n)
                if let last = s.utf16.last, last >= 0xD800 && last <= 0xDBFF { s = (s as NSString).substring(to: n - 1) }
                rows.append(("run \(u.debugDescription) + \(sp.debugDescription)", s + sp))
            }
        }
        return rows
    }

    /// D66 a gate: each QA B-1 value costs at most 50 ms on every surface (screens also as `"/" + s`).
    func testRunPlusSeparatorB1ValuesCostAtMost50msEach() {
        var slow: [String] = []
        var worst = (0.0, "")
        for (i, s) in Self.b1Inputs.enumerated() {
            for (name, fn) in surfaces + [("screen bare", { _ = EaNormalize.screenKey($0) })] {
                let t = best { fn(s) }
                if t > worst.0 { worst = (t, "\(name) B-1 #\(i)") }
                if t > 50 { slow.append(String(format: "%@ B-1 #%d: %.1f ms", name, i, t)) }
            }
        }
        print(String(format: "D66 a B-1 worst: %.1f ms (%@)", worst.0, worst.1))
        XCTAssertEqual(slow, [])
    }

    /// D66 a gate: QA's run + separator search set (352 values) on every surface; a value over 50 ms on the first run
    /// is re-measured as the best of 3.
    func testRunPlusSeparatorSearchSetCostsAtMost50msEach() {
        var slow: [String] = []
        var worst = (0.0, "")
        for (label, s) in Self.runPlusSeparatorSet {
            for (name, fn) in surfaces {
                var t = best(1) { fn(s) }
                if t > 50 { t = best { fn(s) } }
                if t > worst.0 { worst = (t, "\(name) \(label)") }
                if t > 50 { slow.append(String(format: "%@ %@: %.1f ms", name, label, t)) }
            }
        }
        print(String(format: "D66 a run+separator worst: %.1f ms (%@)", worst.0, worst.1))
        XCTAssertEqual(slow, [])
    }

    private func activeRig(allow: [String]) -> EngineRig {
        let rig = EngineRig()
        rig.startActive(BackendConfig.with { o in
            o["propertyAllowlist"] = .array(allow.map { .string($0) })
            BackendConfig.set(&o, ["analytics", "maxEventsPerSession"], .int(100_000))
        })
        return rig
    }

    /// D66 a gate: `track()` with the 3 always-accepted reserved props (QA: 348 ms) costs at most 50 ms on the engine
    /// queue for every B-1 value, and no prop is dropped by the budget (the scrub is fast, not cut).
    func testTrackWithThreeReservedPropsCostsAtMost50ms() {
        let rig = activeRig(allow: [])
        var slow: [String] = []
        for (i, v) in Self.b1Inputs.enumerated() {
            let t = best {
                rig.clock.advance(50)
                rig.engine.track("qa_ev", props: [("value", .string(v)), ("currency", .string(v)), ("step", .string(v))], mono: rig.m, wall: rig.w)
            }
            if t > 50 { slow.append(String(format: "B-1 #%d: %.1f ms", i, t)) }
        }
        XCTAssertEqual(slow, [])
        XCTAssertEqual(rig.engine.stats.propsDroppedBudget, 0)
    }

    /// D66 b: a benign 50-prop event (47 allowlisted + 3 reserved) never hits the engine budget; every prop is kept,
    /// up to 50 values of the longest stored length (256 units; measured about 15 ms in a debug build).
    func testBenignFiftyPropEventDoesNotHitTheBudget() {
        let allow = (0..<47).map { "p\($0)" }
        let rig = activeRig(allow: allow)
        let sentence = "Customer chose the Pro annual plan with 2 seats; coupon SPRING applied at step 3 of 4 (payment), total 49.99 USD. "
        for v in ["Pro annual plan", String(String(repeating: sentence, count: 3).prefix(256)), String(repeating: "ok ", count: 85)] {
            rig.engine.track("qa_benign", props: (allow + ["value", "currency", "step"]).map { ($0, .string(v)) }, mono: rig.m, wall: rig.w)
        }
        XCTAssertEqual(rig.engine.stats.propsDroppedBudget, 0)
        rig.flush()
        // The short event is sent whole (the long ones are over the 8 KB event limit, whose props the engine strips).
        let ev = rig.transport.events().first { $0["props"]?.objectValue?["name"]?.stringValue == "qa_benign" }
        XCTAssertEqual(ev?["props"]?.objectValue?.count, 51)
        // Every prop of the long values is kept by the budgeted normalization itself.
        let device = Redactor()
        let long = String(String(repeating: sentence, count: 3).prefix(256))
        let budget = EaScrubBudget(ms: EaScrubBudget.queueMs)
        let (props, _) = EaNormalize.cleanProps(
            (allow + ["value", "currency", "step"]).map { ($0, .string(long)) }, allowlist: Set(allow), scrub: device.scrubTextAfterShared,
            isSensitiveKey: device.isSensitiveKey, budget: budget)
        XCTAssertEqual(props.count, 50)
        XCTAssertEqual(budget.dropped, 0)
    }

    /// A budget clock that moves [stepMs] on every read after the first [free] reads.
    private func steppingClock(stepMs: Double, free: Int = 1) -> () -> UInt64 {
        final class Box: @unchecked Sendable {
            var t: UInt64 = 1_000_000_000
            var reads = 0
        }
        let b = Box()
        return {
            b.reads += 1
            if b.reads > free { b.t += UInt64(stepMs * 1e6) }
            return b.t
        }
    }

    /// D66 b: once the budget is spent the remaining props are dropped (fail closed) and counted; earlier ones stay.
    func testSpentBudgetDropsTheRemainingProps() {
        let budget = EaScrubBudget(ms: 50, now: steppingClock(stepMs: 30))
        let (props, dropped) = EaNormalize.cleanProps(
            [("plan", .string("pro")), ("note", .string("password=hunter2")), ("ref", .string("x")), ("step", .int(3))],
            allowlist: ["plan", "note", "ref"], scrub: Redactor().scrubTextAfterShared, isSensitiveKey: { _ in false }, budget: budget)
        // Reads: start (t0), before plan (+30), before note (+60 > 50: dropped), ref and step dropped.
        XCTAssertEqual(props.keys.sorted(), ["plan"])
        XCTAssertEqual(dropped, [])
        XCTAssertEqual(budget.dropped, 3)
        XCTAssertFalse(String(describing: props).contains("hunter2"))
    }

    /// D66 b on the engine queue: the dropped props of a spent `track()` budget are counted locally and never sent; a
    /// screen name or element key whose normalization ran past the budget drops the event; a label is not sent.
    func testEngineBudgetDropsAreCountedAndNeverSent() {
        let rig = activeRig(allow: ["plan", "note"])
        rig.screen("home")
        defer { EaScrubBudget.testClock = nil }
        EaScrubBudget.testClock = steppingClock(stepMs: 300)
        rig.engine.track("qa_budget", props: [("plan", .string("qaBudgetPlan")), ("note", .string("qaBudgetNote"))], mono: rig.m, wall: rig.w)
        XCTAssertNil(rig.engine.setScreenName("checkout/qaBudgetScreen", mono: rig.m, wall: rig.w))
        rig.engine.interaction(
            "ui.tap", target: EaTarget(element: ["key": "id/qaBudgetTap", "label": "Pay now", "tag": "UIButton"], x: 0.5, y: 0.5, relX: nil, relY: nil),
            props: nil, mono: rig.m, wall: rig.w)
        EaScrubBudget.testClock = nil
        // track: both props dropped (2); setScreenName: 1; tap: 1.
        XCTAssertEqual(rig.engine.stats.propsDroppedBudget, 4)
        XCTAssertTrue(rig.host.logs.contains { $0.contains("ea_props_dropped_budget") })
        rig.flush()
        let wire = rig.wire
        XCTAssertTrue(wire.contains("qa_budget"))
        for leak in ["qaBudgetPlan", "qaBudgetNote", "qaBudgetScreen", "qaBudgetTap", "ea_props_dropped_budget"] {
            XCTAssertFalse(wire.contains(leak), leak)
        }
        XCTAssertEqual(rig.engine.screen?.key, "home")
        // A tap whose key fits the budget but whose label would start after it keeps the event without the label.
        EaScrubBudget.testClock = steppingClock(stepMs: 150)
        rig.engine.interaction(
            "ui.tap", target: EaTarget(element: ["key": "id/qaBudgetKept", "label": "Pay qaBudgetLabel", "tag": "UIButton"], x: 0.5, y: 0.5, relX: nil, relY: nil),
            props: nil, mono: rig.m, wall: rig.w)
        EaScrubBudget.testClock = nil
        XCTAssertEqual(rig.engine.stats.propsDroppedBudget, 5)
        rig.flush()
        XCTAssertTrue(rig.wire.contains("qaBudgetKept"))
        XCTAssertFalse(rig.wire.contains("qaBudgetLabel"))
    }

    /// D70 a: the wall-clock backstop (1,000 ms) stops an event whose CPU budget is not spent: the remaining props are
    /// dropped (fail closed), counted and never sent, like the CPU budget.
    func testWallClockBackstopDropsAndCounts() {
        let rig = activeRig(allow: ["plan", "note"])
        rig.screen("home")
        defer { EaScrubBudget.testWallClock = nil }
        EaScrubBudget.testWallClock = steppingClock(stepMs: 1_100)
        rig.engine.track("qa_wall", props: [("plan", .string("qaWallPlan")), ("note", .string("qaWallNote"))], mono: rig.m, wall: rig.w)
        EaScrubBudget.testWallClock = nil
        XCTAssertEqual(rig.engine.stats.propsDroppedBudget, 2)
        rig.flush()
        XCTAssertTrue(rig.wire.contains("qa_wall"))
        XCTAssertFalse(rig.wire.contains("qaWallPlan"))
        XCTAssertFalse(rig.wire.contains("qaWallNote"))
        // Under 1,000 ms of wall time and 250 ms of CPU nothing is dropped.
        let budget = EaScrubBudget(ms: 250, now: steppingClock(stepMs: 100), wallNow: steppingClock(stepMs: 400))
        XCTAssertFalse(budget.exhausted)
        XCTAssertFalse(budget.exhausted)
        XCTAssertTrue(budget.exhausted)
    }

    /// D66 a, D68 b: the `pairHead` scanner finds exactly the plain regex's matches (all groups): the leftmost match
    /// from every start (the unanchored search) and the anchored match at every start, on seeded random strings over
    /// the characters that matter (name-class punctuation and U+00AD, separators and encoded marks, index groups,
    /// default-ignorables including astral ones, astral letters, digits and emoji, markers) and on long runs around the
    /// 64 code point / 128 unit name limits.
    func testLinearPairHeadSearchMatchesTheRegexSearch() {
        let alphabet: [String] = [
            "a", "Z", "1", "_", ".", "-", "\u{00AD}", "\u{00AD}\u{00AD}", "=", ":", "\u{FF1A}", "\u{FF1D}", ">", "/", "\n", " ", "\t", "[", "]",
            "[i]", "[REDACTED]", "\u{200F}", "\u{200B}", "\u{2060}", "\u{FEFF}", "\u{1D173}", "\u{E0001}", "&#61;", "&#x3a;", "&equals;",
            "\\u003d", "\\x3d", "%3D", "\"", "'", "\u{0661}", "\u{FF11}", "\u{0967}", "\u{1D400}", "\u{1D7CE}", "\u{1F600}", "\u{1F469}\u{200D}\u{1F4BB}",
            "token", "password", "REDACTED", ":redacted", ":id", "->", "=>", "-\u{200F}>", "é", "e\u{0301}", "\u{0644}", "\u{6F22}",
        ]
        var seed: UInt32 = 0xD68B
        func next() -> UInt32 {
            seed &+= 0x6D2B79F5
            var t = seed
            t = (t ^ (t >> 15)) &* (t | 1)
            t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
            return t ^ (t >> 14)
        }
        var checks = 0
        var diffs: [String] = []
        func compare(_ s: String, _ from: Int) {
            checks += 2
            let a = EaPrivacy.pairHeadSearch(s, from: from, linear: true)
            let b = EaPrivacy.pairHeadSearch(s, from: from, linear: false)
            if a != b && diffs.count < 10 { diffs.append("find \(s.debugDescription) from \(from): \(String(describing: a)) vs \(String(describing: b))") }
            let c = EaPrivacy.pairHeadAt(s, from, linear: true)
            let d = EaPrivacy.pairHeadAt(s, from, linear: false)
            if c != d && diffs.count < 10 { diffs.append("at \(s.debugDescription) at \(from): \(String(describing: c)) vs \(String(describing: d))") }
        }
        // One scanner asked at every place in turn (valueToken's use): its prepared path after 8 places.
        func compareEach(_ s: String) {
            let a = EaPrivacy.pairHeadAtEach(s, linear: true)
            let b = EaPrivacy.pairHeadAtEach(s, linear: false)
            checks += a.count
            for k in a.indices where a[k] != b[k] && diffs.count < 10 { diffs.append("each \(s.debugDescription) at \(k): \(String(describing: a[k])) vs \(String(describing: b[k]))") }
        }
        for _ in 0..<2000 {
            var s = ""
            let n = Int(next() % 36)
            for _ in 0..<n { s += alphabet[Int(next() % UInt32(alphabet.count))] }
            for from in 0...(s as NSString).length { compare(s, from) }
            compareEach(s)
        }
        // Long runs before, after and between separators, where names are cut at 64 code points.
        for u in ["a", "1", "\u{FF11}", "\u{1D400}", "a_", "a.", "\u{00AD}", "_", ".", "-", "a\u{00AD}", "\u{200F}"] {
            for sep in ["=x", ":x", "\u{FF1D}x", " =x", "[i]=x", "&#61;x", ">x", "->x", "\u{00AD}=x"] {
                for k in [60, 63, 64, 65, 66, 129, 140] {
                    let run = String(repeating: u, count: k)
                    for s in [run + sep, sep + run, "k" + run + sep + run] {
                        if k == 66 || k == 140 { compareEach(s) }
                        let len = (s as NSString).length
                        for from in [0, 1, 2, 63, 64, 65, 70, len - 3] where from >= 0 && from <= len { compare(s, from) }
                    }
                }
            }
        }
        print("D68 b pairHead differential: \(checks) checks")
        XCTAssertEqual(diffs, [])
    }

    // MARK: D70 d (QA EA-34c R-1 … R-4): witnesses that make every precheck, threshold and gate load-bearing

    /// Each row: input, then the exact outputs as a prop (shared rules), label, element key (`id/` + input), path
    /// screen key (`/` + input) and the value as sent (device step). Each row needs one gate or threshold: the `:` (and
    /// `=`, `-`, `_`) of the glued secret-word precheck (R-1), the 13-digit `cardSpans` threshold in every digit
    /// script and spelling (R-2), its 19-digit upper bound, the auth-scheme fold of KELVIN SIGN and LONG S, the digit
    /// run of the code rule and the gates of the userinfo, pairs and email rules. A mutant that changes one of them
    /// changes a row (checked by `evidence/ea21n/mutants.py`).
    static let gateWitnesses: [[String]] = [
            ["prepasscode:abcqyprecheck", "[REDACTED]", "<nil>", "id/prepasscode:abcqyprecheck", "/:redacted", "[REDACTED]"],
            ["mypasscode:qyhunt1", "[REDACTED]", "<nil>", "id/mypasscode:qyhunt1", "/:redacted", "[REDACTED]"],
            ["mypasscode=qyhunt1", "[REDACTED]", "<nil>", "id/mypasscode=qyhunt1", "/:redacted", "[REDACTED]"],
            ["my-passcode qyhunt1", "my-passcode qyhunt1", "my-passcode qyhunt1", "id/my-passcode qyhunt1", "/my-passcode qyhunt1", "my-passcode qyhunt1"],
            ["mypasscode-qyhunt1", "[REDACTED]", "<nil>", "id/:redacted", "/:redacted", "[REDACTED]"],
            ["mypasscode_qyhunt1", "[REDACTED]", "<nil>", "id/:redacted", "/:redacted", "[REDACTED]"],
            ["4200000000002", "[REDACTED]", "<nil>", "id/:redacted", "/:redacted", "[REDACTED]"],
            ["card 4200 0000 00002", "card [REDACTED]", "<nil>", "id/card :redacted", "/:redacted", "card [REDACTED]"],
            ["\u{664}\u{662}\u{660}\u{660}\u{660}\u{660}\u{660}\u{660}\u{660}\u{660}\u{660}\u{660}\u{662}", "[REDACTED]", "<nil>", "id/:redacted", "/:redacted", "[REDACTED]"],
            ["\u{FF14}\u{FF12}\u{FF10}\u{FF10}\u{FF10}\u{FF10}\u{FF10}\u{FF10}\u{FF10}\u{FF10}\u{FF10}\u{FF10}\u{FF12}", "[REDACTED]", "<nil>", "id/:redacted", "/:redacted", "[REDACTED]"],
            ["4200.0000.00002", "[REDACTED]", "<nil>", "id/:redacted", "/:redacted", "[REDACTED]"],
            ["ref 4200000000002 ok", "ref [REDACTED] ok", "<nil>", "id/ref :redacted ok", "/:redacted", "ref [REDACTED] ok"],
            ["4200000000000000002", "[REDACTED]", "<nil>", "id/:redacted", "/:redacted", "[REDACTED]"],
            ["4200 0000 0000 0000 002", "[REDACTED] 002", "<nil>", "id/:redacted 002", "/:redacted", "[REDACTED] 002"],
            ["420000000000", "420000000000", "420000000000", "id/:id", "/:id", "420000000000"],
            ["42000000000000000000", "42000000000000000000", "42000000000000000000", "id/:id", "/:id", "42000000000000000000"],
            ["Bearer \u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}\u{212A}", "Bearer [REDACTED]", "<nil>", "id/Bearer :redacted", "/:redacted", "Bearer [REDACTED]"],
            ["Ba\u{17F}ic abcdefgh12345", "Ba\u{17F}ic [REDACTED]", "<nil>", "id/Ba\u{17F}ic :redacted", "/:redacted", "Ba\u{17F}ic [REDACTED]"],
            ["Bearer \u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}\u{17F}", "Bearer [REDACTED]", "<nil>", "id/Bearer :redacted", "/:redacted", "Bearer [REDACTED]"],
            // Corpus and targeted rows for the namedSep `=`, the digit run (a code of only 9s), and the gates of the
            // userinfo, pairs and email rules and the auth-scheme `=` (D70 d, survivors of the first mutation pass).
            ["prepasscode=abcqyprecheck", "[REDACTED]", "<nil>", "id/prepasscode=abcqyprecheck", "/:redacted", "[REDACTED]"],
            ["Pay prepasscode=abcqyprecheck", "Pay [REDACTED]", "<nil>", "id/Pay prepasscode=abcqyprecheck", "/:redacted", "Pay [REDACTED]"],
            ["pin 999", "pin [REDACTED]", "<nil>", "id/pin 999", "/:redacted", "pin [REDACTED]"],
            ["Your OTP is 999", "Your OTP is [REDACTED]", "<nil>", "id/Your OTP is 999", "/:redacted", "Your OTP is [REDACTED]"],
            ["ref otp 989 x", "ref otp [REDACTED] x", "<nil>", "id/ref otp 989 x", "/:redacted", "ref otp [REDACTED] x"],
            ["https://qyhunt:pw@host/p", "https://[REDACTED]@host/p", "<nil>", "id/https://qyhunt:pw@host/p", "/https:/qyhunt:pw@host/p", "https://[REDACTED]@host/p"],
            ["see HTTPS://U:qyhunt@H ok", "see HTTPS://[REDACTED]@H ok", "<nil>", "id/see HTTPS://U:qyhunt@H ok", "/see HTTPS:/U:qyhunt@H ok", "see HTTPS://[REDACTED]@H ok"],
            ["password:/ qyleakvalue", "password:[REDACTED] qyleakvalue", "<nil>", "id/password:/:redacted", "/password:/:redacted", "password:[REDACTED] qyleakvalue"],
            ["note password:/ qygfxtbxtk end", "note password:[REDACTED] qygfxtbxtk end", "<nil>", "id/note password:/:redacted", "/note password:/:redacted", "note password:[REDACTED] qygfxtbxtk end"],
            ["Pay password=([{(\"qyleakvalue\")}])", "Pay password=[REDACTED]\"qyleakvalue\")}])", "<nil>", "id/Pay password=:redacted", "/Pay password=:redacted", "Pay password=[REDACTED]\"qyleakvalue\")}])"],
            ["q=a%40b.co", "q=[REDACTED]", "<nil>", "id/q=:redacted", "/:redacted", "q=[REDACTED]"],
            ["<qyhunt@ex.co>", "<[REDACTED]>", "<nil>", "id/<:redacted>", "/:redacted", "<[REDACTED]>"],
            ["<qyhunt.user@example.com>", "<[REDACTED]>", "<nil>", "id/<:redacted>", "/:redacted", "<[REDACTED]>"],
            ["Bearer abc=def=ghi=", "Bearer [REDACTED]", "<nil>", "id/Bearer :redacted", "/:redacted", "Bearer [REDACTED]"],
            ["Bearer abcdefg=h", "Bearer [REDACTED]", "<nil>", "id/Bearer :redacted", "/:redacted", "Bearer [REDACTED]"],
    ]

    /// The fold of the auth prechecks matches ICU's case-insensitive matching exactly for the letters it could
    /// matter for: KELVIN SIGN and LONG S match `k` and `s`; dotted and dotless I never match `i`.
    func testAuthFoldMatchesIcuD70() throws {
        func m(_ p: String, _ s: String) -> Bool {
            (try! NSRegularExpression(pattern: p, options: [.caseInsensitive])).firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
        }
        XCTAssertTrue(m("^[a-z]$", "\u{212A}"))
        XCTAssertTrue(m("^[a-z]$", "\u{17F}"))
        XCTAssertFalse(m("^[a-z]$", "\u{130}"))
        XCTAssertFalse(m("^[a-z]$", "\u{131}"))
        XCTAssertFalse(m("authorization", "author\u{130}zation"))
        XCTAssertFalse(m("authorization", "author\u{131}zation"))
        XCTAssertTrue(EaPrivacy.precheckHolds("authScheme", String(repeating: "\u{212A}", count: 8)))
        XCTAssertTrue(EaPrivacy.precheckHolds("authScheme", String(repeating: "\u{17F}", count: 8)))
        XCTAssertFalse(EaPrivacy.precheckHolds("authHeader", "author\u{130}zation"))
    }

    /// D70 d: the word prechecks are sound for every BMP code unit. Wherever the auth-scheme rule matches a scheme
    /// word followed by 8 copies of one unit (and a digit), its precheck holds; wherever the Authorization rule matches with one letter
    /// of `authorization` replaced by a unit ICU matches case-insensitively, its precheck holds. (A precheck that drops
    /// a unit of the rule's class, or a fold, fails here even where a later rule hides the difference in the output.)
    func testWordPrechecksAreSoundForEveryUnitD70() {
        var letters: [UInt16: [UInt16]] = [:]  // ASCII lower-case letter -> every unit ICU matches to it
        let letterRes = (0x61...0x7A).map { try! NSRegularExpression(pattern: "^\\u00\(String($0, radix: 16))$", options: [.caseInsensitive]) }
        var missed: [String] = []
        for u in 0...0xFFFF where !(0xD800...0xDFFF).contains(u) {
            let c = String(utf16CodeUnits: [UInt16(u)], count: 1)
            let ns = c as NSString
            for (i, re) in letterRes.enumerated() where re.firstMatch(in: c, range: NSRange(location: 0, length: ns.length)) != nil {
                letters[UInt16(0x61 + i), default: []].append(UInt16(u))
            }
            // The rule ends at a word boundary, so a run of punctuation is tested with a word character after it.
            for run in ["Bearer " + String(repeating: c, count: 8), "Bearer " + String(repeating: c, count: 8) + "1"]
            where EaPrivacy.precheckRuleMatches("authScheme", run) && !EaPrivacy.precheckHolds("authScheme", run) {
                missed.append(String(format: "authScheme U+%04X", u))
            }
        }
        XCTAssertTrue(EaPrivacy.precheckRuleMatches("authScheme", "Bearer ........1"))
        XCTAssertTrue(EaPrivacy.precheckRuleMatches("authScheme", "Bearer ========1"))
        XCTAssertEqual(letters[0x6B]?.contains(0x212A), true)
        XCTAssertEqual(letters[0x73]?.contains(0x17F), true)
        let word = Array("authorization".utf16)
        for i in word.indices {
            for u in letters[word[i]] ?? [] {
                var w = word
                w[i] = u
                let text = String(utf16CodeUnits: w, count: w.count) + ": Bearer qa1Synthetic2Token"
                if EaPrivacy.precheckRuleMatches("authHeader", text) && !EaPrivacy.precheckHolds("authHeader", text) {
                    missed.append(String(format: "authHeader %d U+%04X", i, u))
                }
            }
        }
        XCTAssertEqual(missed, [])
    }

    func testPrecheckAndThresholdWitnessesD70() {
        let device = Redactor()
        for row in Self.gateWitnesses {
            let w = row[0]
            XCTAssertEqual(EaPrivacy.scrubText(w), row[1], "prop \(w.debugDescription)")
            XCTAssertEqual(EaPrivacy.safeLabel(w) ?? "<nil>", row[2], "label \(w.debugDescription)")
            XCTAssertEqual(EaPrivacy.normalizeElementKey("id/" + w), row[3], "element \(w.debugDescription)")
            XCTAssertEqual(EaPrivacy.normalizeScreenKey("/" + w, routeMode: "path"), row[4], "screen \(w.debugDescription)")
            XCTAssertEqual(device.scrubTextAfterShared(EaPrivacy.scrubText(w)), row[5], "sent \(w.debugDescription)")
        }
    }

    /// R-3: integer props are cards from 13 to 19 digits (Luhn), not at 12 or 20.
    func testNumericCardThresholdsD70() {
        let device = Redactor()
        func sent(_ n: Int) -> JSONValue? {
            EaNormalize.cleanProps([("amount", .int(n))], allowlist: ["amount"], scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false }).0["amount"]
        }
        XCTAssertEqual(sent(4_200_000_000_002), .string("[REDACTED]"))
        XCTAssertEqual(sent(5_000_000_000_005), .string("[REDACTED]"))
        XCTAssertEqual(sent(4_200_000_000_000_000_002), .string("[REDACTED]"))
        XCTAssertEqual(sent(420_000_000_000), .int(420_000_000_000))
        XCTAssertEqual(sent(4_200_000_000_003), .int(4_200_000_000_003))  // not Luhn
        // A double holding an integer is a card from 13 digits too (`scrubNumber(Double)`), directly and as a prop.
        XCTAssertEqual(EaPrivacy.scrubNumber(4_200_000_000_002.0), .string("[REDACTED]"))
        XCTAssertEqual(EaPrivacy.scrubNumber(420_000_000_000.0), .double(420_000_000_000))
        XCTAssertEqual(EaPrivacy.scrubNumber(4_200_000_000_002.5), .double(4_200_000_000_002.5))
        let (p, _) = EaNormalize.cleanProps([("amount", .double(4_200_000_000_002))], allowlist: ["amount"], scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false })
        XCTAssertEqual(p["amount"], .string("[REDACTED]"))
    }

    /// R-4: the main thread keeps 1,025 units (the cap plus one), so a longer value is still over the 1,024-unit cap
    /// on the queue and replaced whole, never cut to a fragment; a value of exactly 1,024 units is scrubbed as is.
    func testCaptureBoundaryKeepsOverCapValuesOverCapD70() {
        XCTAssertEqual(EaNormalize.captureUnits, EaPrivacy.maxTextUnits + 1)
        let long = String(repeating: "a", count: 3_000)
        XCTAssertEqual(EaNormalize.capture(long).utf16.count, 1_025)
        XCTAssertEqual(EaNormalize.capture(String(repeating: "b", count: 1_024)).utf16.count, 1_024)
        let device = Redactor()
        func sent(_ s: String) -> JSONValue? {
            let captured = EaNormalize.capture([("plan", .string(s))])
            return EaNormalize.cleanProps(captured, allowlist: ["plan"], scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false }).0["plan"]
        }
        XCTAssertEqual(sent(long), .string("[REDACTED]"))
        XCTAssertEqual(sent(String(repeating: "a", count: 1_025)), .string("[REDACTED]"))
        XCTAssertEqual(sent(String(repeating: "b", count: 1_024)), .string(String(repeating: "b", count: 256)))
        // Labels take the same capture (the tap inspector), with the same whole replacement.
        XCTAssertEqual(EaNormalize.label(EaNormalize.capture(long), scrub: device.scrubTextAfterShared), "[REDACTED]")
        XCTAssertNotEqual(EaNormalize.label(String(repeating: "a", count: 1_024), scrub: device.scrubTextAfterShared), "[REDACTED]")
    }

    // MARK: D70 b (QA EA-34c B-2)

    /// Code points that are both JavaScript whitespace (`ws`) and ICU `\p{Cf}`. ICU puts only U+FEFF in both; the test
    /// derives the list so a Unicode update that adds one is covered.
    static var wsAndCf: [String] {
        let ws: [UInt32] = [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680] + Array(0x2000...0x200A) + [0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF]
        let cf = try! NSRegularExpression(pattern: #"^\p{Cf}\z"#)
        return ws.map { String(Character(Unicode.Scalar($0)!)) }.filter { cf.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil }
    }

    /// D70 b grid: runs (n = 16 … 1,024) of every code point in both `ws` and `\p{Cf}`, alone and mixed with a space or
    /// another default-ignorable, after and before the shapes that reach the whitespace-or-Cf runs of the pair rules.
    static var feffGrid: [(String, String)] {
        let heads = ["word=", "Pay token: ", "a=", "password=", "pwd:", "\"k\": ", "Authorization: ", "token=\"", "otp", "x", "k->", "k=>",
                     "[REDACTED]", "api_key='"]
        let tails = ["", "&b=c", "x", "=x", "\"", "1234", ": v"]
        var rows: [(String, String)] = []
        for c in wsAndCf {
            for unit in [c, c + " ", c + "\u{200B}"] {
                for n in [16, 22, 64, 256, 1024] {
                    let reps = n / (unit as NSString).length
                    let run = String(repeating: unit, count: reps)
                    for h in heads {
                        for t in tails {
                            rows.append(("\(h.debugDescription) + \(unit.debugDescription)×\(reps) + \(t.debugDescription)", h + run + t))
                        }
                    }
                }
            }
        }
        return rows
    }

    /// D70 b gate: each value costs at most 10 ms (thread CPU, best of 3) on every surface. Before the fix,
    /// `word=` + 22 × U+FEFF took 5 s as a prop and 13 s as a label (2ⁿ paths through `(?:[ws]|\p{Cf})*`).
    func testWhitespaceAndCfRunsAreLinearD70() {
        XCTAssertEqual(Self.wsAndCf, ["\u{FEFF}"])
        let all = surfaces + [("screen bare", { _ = EaNormalize.screenKey($0) }), ("class screen", { _ = EaNormalize.classScreen($0) })]
        var slow: [String] = []
        var worst = (0.0, "")
        for (label, s) in Self.feffGrid {
            for (name, fn) in all {
                var t = bestCpu(1) { fn(s) }
                if t > 10 { t = bestCpu { fn(s) } }
                if t > worst.0 { worst = (t, "\(name) \(label)") }
                if t > 10 { slow.append(String(format: "%@ %@: %.1f ms CPU", name, label, t)) }
            }
        }
        print(String(format: "D70 b ws∩Cf grid worst: %.1f ms CPU (%@), %d cases", worst.0, worst.1, Self.feffGrid.count * all.count))
        XCTAssertEqual(slow, [])
    }

    /// D70 b audit: runs of every multi-unit token the rules know (markers, encoded and spelled separators, escapes,
    /// quotes, index groups, scheme words) after a secret name or alone, ending so that the match fails, up to 1,024
    /// units. The audit found `onlyMarker` (`[REDACTED]` also parsed as `[` + `REDACTED` + `]`): 2^k paths for k markers.
    static var tokenRunGrid: [(String, String)] {
        let tokens = ["[REDACTED]", ":redacted", "REDACTED", ":id", "[REDACTED] ", "&#61;", "&colon;", "&equals;", "\\u003d", "\\x3d", "%3D",
                      "%253D", "->", "=>", "&nbsp;", "\\u0020", "&#32;", "1 ", "1-", "a=", "a:", "\"\"", "''", "\\\"", "[i]", "@", "a@", "://",
                      "Bearer ", "eyJ", "otp ", "pin:", "\u{FEFF} ", "\u{200B}=", "=\u{200F}", "＝", "：", "-\u{200F}>"]
        var rows: [(String, String)] = []
        for t in tokens {
            for head in ["", "password=", "pwd:", "token: \""] {
                for tail in ["", "a", "=x", "\""] {
                    for n in [64, 256, 1024] {
                        let k = max(1, (n - (head as NSString).length - (tail as NSString).length) / (t as NSString).length)
                        rows.append(("\(head.debugDescription) + \(t.debugDescription)×\(k) + \(tail.debugDescription)", head + String(repeating: t, count: k) + tail))
                    }
                }
            }
        }
        return rows
    }

    func testTokenRunsAreLinearD70() {
        let all = surfaces + [("screen bare", { _ = EaNormalize.screenKey($0) }), ("class screen", { _ = EaNormalize.classScreen($0) })]
        var slow: [String] = []
        var worst = (0.0, "")
        for (label, s) in Self.tokenRunGrid {
            for (name, fn) in all {
                var t = bestCpu(1) { fn(s) }
                if t > 10 { t = bestCpu { fn(s) } }
                if t > worst.0 { worst = (t, "\(name) \(label)") }
                // An audit for superlinear paths: 20 ms (linear 1,024-unit card-like runs cost up to about 8 ms).
                if t > 20 { slow.append(String(format: "%@ %@: %.1f ms CPU", name, label, t)) }
            }
        }
        print(String(format: "D70 b token-run grid worst: %.1f ms CPU (%@), %d cases", worst.0, worst.1, Self.tokenRunGrid.count * all.count))
        XCTAssertEqual(slow, [])
    }

    /// The unambiguous `onlyMarker` accepts exactly what the old pattern accepted.
    func testOnlyMarkerRewriteIsEquivalentD70() {
        let alphabet = ["[REDACTED]", "REDACTED", ":redacted", "redacted", "[", "]", ":", " ", "-", "a", "1", "\u{0661}", "\u{FEFF}", "\n", "R", "EDACTED", "::"]
        var seed: UInt32 = 0xD70B
        func next() -> UInt32 { seed = seed &* 1_664_525 &+ 1_013_904_223; return seed >> 8 }
        var diffs: [String] = []
        for _ in 0..<30_000 {
            var s = ""
            for _ in 0..<Int(next() % 8) { s += alphabet[Int(next() % UInt32(alphabet.count))] }
            if EaPrivacy.onlyMarkerForTest(s, before: true) != EaPrivacy.onlyMarkerForTest(s, before: false) && diffs.count < 10 { diffs.append(s.debugDescription) }
            if EaPrivacy.markerOnlyValueForTest(s, before: true) != EaPrivacy.markerOnlyValueForTest(s, before: false) && diffs.count < 10 { diffs.append("value " + s.debugDescription) }
            let r = Redactor.markerOnly.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
            if r != EaPrivacy.markerOnlyValueForTest(s, before: true) && diffs.count < 10 { diffs.append("redactor " + s.debugDescription) }
        }
        XCTAssertEqual(diffs, [])
    }

    // MARK: D68 b (QA EA-33b B-3)

    static let b3CodePoints = ["\u{00AD}", "_", ".", "-"]
    static let b3Separators = [":", "=", ">", "->", "=>", "\u{FF1D}", "\u{FF1A}", ":=", "==", "&#61;", "&#x3a;", "&equals;", "\\u003d", "\\x3d"]

    /// D68 b grid: every non-letter/number name-class character × every separator form × prefix / suffix / between /
    /// named positions, each value exactly 1,024 UTF-16 units.
    static var b3Grid: [(String, String)] {
        var rows: [(String, String)] = []
        for c in b3CodePoints {
            for sep in b3Separators {
                func fill(_ fixed: String) -> Int { 1024 - (fixed as NSString).length }
                let pre = sep + "x"
                rows.append(("\(c.debugDescription) prefix \(sep)", String(repeating: c, count: fill(pre)) + pre))
                rows.append(("\(c.debugDescription) suffix \(sep)", pre + String(repeating: c, count: fill(pre))))
                let half = fill("k" + sep + "x") / 2
                let between = "k" + String(repeating: c, count: half) + sep + String(repeating: c, count: fill("k" + sep + "x") - half) + "x"
                rows.append(("\(c.debugDescription) between \(sep)", between))
                let named = "pass" + String(repeating: c, count: fill("pass" + "word" + sep + "hunter2")) + "word" + sep + "hunter2"
                rows.append(("\(c.debugDescription) named \(sep)", named))
            }
        }
        return rows
    }

    /// D68 b gate: each grid value costs at most 10 ms warm (best of 3) on every surface: the shared rules, the values
    /// as sent (device step), element keys, screen keys (path route and native) and class names.
    func testNameClassRunsCostAtMost10msOnEverySurfaceB3() {
        let all = surfaces + [("screen bare", { _ = EaNormalize.screenKey($0) }), ("class screen", { _ = EaNormalize.classScreen($0) })]
        for (_, fn) in all { fn("warm up password=abc 4111 1111 1111 1111") }
        var slow: [String] = []
        var worst = (0.0, "")
        var worstCpu = (0.0, "")
        var wallOver = 0
        for (label, s) in Self.b3Grid {
            for (name, fn) in all {
                var t = best(1) { fn(s) }
                if t > 10 { t = best { fn(s) } }
                if t > worst.0 { worst = (t, "\(name) \(label)") }
                let c = bestCpu { fn(s) }
                if c > worstCpu.0 { worstCpu = (c, "\(name) \(label)") }
                // The gate is the SDK's own time (thread CPU, best of 3); wall time over 10 ms is counted and printed,
                // as other processes on a shared host inflate it.
                if t > 10 { wallOver += 1 }
                if c > 10 { slow.append(String(format: "%@ %@: %.1f ms CPU, %.1f ms wall", name, label, c, t)) }
            }
        }
        print(String(format: "D68 b grid worst: %.1f ms CPU (%@), %.1f ms wall (%@), %d cases, %d over 10 ms wall", worstCpu.0, worstCpu.1,
                     worst.0, worst.1, Self.b3Grid.count * all.count, wallOver))
        XCTAssertEqual(slow, [])
    }

    /// D68 b: the filtered Redactor `pair` search finds exactly the plain regex's leftmost match (all groups) from every
    /// start, on seeded random strings of key characters, quotes (escaped too), spaces, default-ignorables (astral too),
    /// marks and arrows, and on long `_ . -` runs.
    func testFilteredPairSearchMatchesTheRegexSearch() {
        let alphabet: [String] = [
            "a", "Z", "1", "_", ".", "-", "-", "token", "password", "api_key", "=", ":", ">", "->", "-\u{200F}>", "=>", " ", "\t", "\n",
            "\"", "'", "\\\"", "\\'", "\u{200F}", "\u{00AD}", "\u{FEFF}", "\u{E0001}", "\u{1D400}", "&", ",", ";", "}", "(", "@", "r", "$", "é",
        ]
        var seed: UInt32 = 0xD68C
        func next() -> UInt32 {
            seed &+= 0x6D2B79F5
            var t = seed
            t = (t ^ (t >> 15)) &* (t | 1)
            t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
            return t ^ (t >> 14)
        }
        var checks = 0
        var diffs: [String] = []
        func compare(_ s: String, _ from: Int) {
            checks += 1
            let a = EaPrivacy.pairMatchSearch(s, from: from, linear: true)
            let b = EaPrivacy.pairMatchSearch(s, from: from, linear: false)
            if a != b && diffs.count < 10 { diffs.append("\(s.debugDescription) from \(from): \(String(describing: a)) vs \(String(describing: b))") }
        }
        for _ in 0..<3000 {
            var s = ""
            let n = Int(next() % 30)
            for _ in 0..<n { s += alphabet[Int(next() % UInt32(alphabet.count))] }
            for from in 0...(s as NSString).length { compare(s, from) }
        }
        for u in ["_", ".", "-", "a_", "a-", "-a", "a.b"] {
            for sep in ["=x", ":x", " = x", "->x", "-\u{200F}>x", "\"=x", "\\\"=x", ">x", "x"] {
                for k in [60, 64, 65, 127, 128, 129, 130, 131, 200] {
                    for s in [String(repeating: u, count: k) + sep, "\"" + String(repeating: u, count: k) + sep, sep + String(repeating: u, count: k)] {
                        compare(s, 0)
                        compare(s, 1)
                    }
                }
            }
        }
        print("D68 b pair differential: \(checks) checks")
        XCTAssertEqual(diffs, [])
    }

    /// QA EA-33b R-3: element keys with long inner runs of ZWSP, NBSP, spaces or tabs (0.15–1.2 s before) cost at most
    /// 10 ms warm, and the manual edge trim equals the regex it replaces on seeded random strings.
    func testLongSpaceRunsInElementKeysAreLinearR3() {
        var slow: [String] = []
        for c in ["\u{200B}", "\u{00A0}", " ", "\t", "\u{180E}", "\u{3000}", "\u{2028}"] {
            for v in [
                "x://" + String(repeating: c, count: 1016) + ":p@h", String(repeating: c, count: 510) + "=x" + String(repeating: c, count: 510) + "=x",
                String(repeating: c, count: 510) + "123" + String(repeating: c, count: 510) + "123", "a" + String(repeating: c, count: 1020) + "\u{85}",
            ] {
                for key in [v, "id/" + v] {
                    let t = best { _ = EaNormalize.elementKey(key) }
                    if t > 10 { slow.append(String(format: "%@: %.1f ms", key.prefix(12).debugDescription, t)) }
                }
            }
        }
        XCTAssertEqual(slow, [])
    }

    /// R-3: `trimEdges` equals the `edgeSpaces` regex removal it replaces, also before a final U+0085 (split from the
    /// timing test above so it runs with the correctness tests, D70 d).
    func testTrimEdgesMatchesTheRegexR3() {
        let alphabet = ["a", " ", "\t", "\n", "\r", "\u{85}", "\u{200B}", "\u{180E}", "\u{00A0}", "\u{2028}", "\u{FEFF}", "\u{3000}", "é", "\u{1F600}", "/"]
        var seed: UInt32 = 0xD68E
        var diffs: [String] = []
        for _ in 0..<20_000 {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            var x = seed
            var s = ""
            for _ in 0..<Int(x % 12) {
                x = x &* 1_664_525 &+ 1_013_904_223
                s += alphabet[Int((x >> 8) % UInt32(alphabet.count))]
            }
            if EaPrivacy.trimEdgesForTest(s) != EaPrivacy.trimEdgesByRegex(s) && diffs.count < 5 { diffs.append(s.debugDescription) }
        }
        XCTAssertEqual(diffs, [])
    }

    // MARK: D68 a (prechecks)

    /// A redactable sample per known key form. Keyed by the form itself, so a form added to the rule without a sample
    /// here fails the test.
    static let knownKeySamples: [String: String] = [
        "bc(?:[isawpvt]|pd)_[A-Za-z0-9_-]{20,}": "bcs_qyKeyA1b2C3d4E5f6G7h8I9", "bcsdk\\.v[0-9]+\\.[A-Za-z0-9_-]{20,}": "bcsdk.v2.qyKeyA1b2C3d4E5f6G7h8",
        "gh[pousr]_[A-Za-z0-9]{20,}": "ghp_qyKeyA1b2C3d4E5f6G7h8I9", "github_pat_[A-Za-z0-9_]{20,}": "github_pat_11QYKEY0a1b2c3d4e5f6_g7h8i9",
        "xox[abprs]-[A-Za-z0-9-]{10,}": "xoxb-12345-qyKeyA1b2", "AKIA[0-9A-Z]{16}": "AKIAQYKEY0123456789A", "sk-[A-Za-z0-9_-]{20,}": "sk-qyKeyA1b2C3d4E5f6G7h8I9",
        "(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{8,}": "rk_live_qyKey12345678", "whsec_[A-Za-z0-9]{10,}": "whsec_qyKey123456789",
        "AIza[0-9A-Za-z_-]{30,}": "AIzaQyKeyA1b2C3d4E5f6G7h8I9j0K1l2M3",
    ]

    /// The value on every free-text and key surface, as sent.
    private func allSurfaces(_ s: String) -> [String] {
        let device = Redactor()
        let (props, _) = EaNormalize.cleanProps([("plan", .string(s))], allowlist: ["plan"], scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false })
        return [
            EaPrivacy.scrubText(s, max: 2000), EaPrivacy.safeLabel(s) ?? "<nil>", EaPrivacy.normalizeElementKey(s),
            EaPrivacy.normalizeScreenKey("/" + s, routeMode: "path"), props["plan"]?.stringValue ?? "<nil>",
            EaNormalize.label(s, scrub: device.scrubTextAfterShared) ?? "<nil>", EaNormalize.elementKey("id/" + s) ?? "<nil>",
            EaNormalize.screenKey("/" + s) ?? "<nil>", EaPrivacy.looksSensitive(s) ? "1" : "0",
        ]
    }

    private func withoutPrechecks<T>(_ body: () -> T) -> T {
        EaPrivacy.prechecksForTest = false
        defer { EaPrivacy.prechecksForTest = true }
        return body()
    }

    /// D68 a: every known key form (from the rule's own list) is redacted on every surface, prechecks on or off.
    func testEveryKnownKeyFormIsRedactedOnEverySurface() {
        XCTAssertEqual(Set(Self.knownKeySamples.keys), Set(EaPrivacy.knownKeyForms))
        for (form, key) in Self.knownKeySamples {
            for text in ["ref=" + key, "token is \(key) ok", key] {
                let on = allSurfaces(text)
                XCTAssertEqual(on, withoutPrechecks { allSurfaces(text) }, form)
                XCTAssertFalse(on.contains { $0.contains(key) }, "\(form): \(on)")
            }
        }
    }

    /// D68 a: each prechecked rule never matches text without the characters its precheck looks for (seeded random
    /// text over the rule's own vocabulary), and `isSecretToken` never holds under its minimum length.
    func testPrecheckedRulesNeverMatchWithoutTheirCharacters() {
        let alphabet = [
            "a", "Z", "x", "1", "2", "3", "4", "0", "@", ":", "=", ">", "-", "_", ".", "/", "//", "://", " ", "\t", "#", "%", "+", "&", "'", "\"",
            "\u{17F}", "\u{212A}", "\u{131}", "\u{FF1D}", "\u{FF1A}", "\u{200F}", "\u{00AD}", "\u{1D400}", "\u{0661}", "otp", "pin", "code", "cvv",
            "passcode", "password", "passwd", "secret", "token", "apikey", "api_key", "privatekey", "is", "was", "https", "mail", "com", "user",
        ]
        var seed: UInt32 = 0xD68A
        func next() -> UInt32 {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return seed >> 8
        }
        var bad: [String] = []
        for (rule, needs) in EaPrivacy.precheckNeeds {
            let banned = needs == "digits" ? "" : needs
            for _ in 0..<4000 {
                var s = ""
                for _ in 0..<Int(next() % 14) {
                    let piece = alphabet[Int(next() % UInt32(alphabet.count))]
                    if piece.contains(where: { banned.contains($0) }) { continue }
                    s += piece
                }
                if needs == "digits" {
                    var run = 0
                    var three = false
                    for c in s.utf16 {
                        run = c >= 0x30 && c <= 0x39 ? run + 1 : 0
                        if run >= 3 { three = true }
                    }
                    if three { continue }
                }
                if EaPrivacy.precheckRuleMatches(rule, s) && bad.count < 10 { bad.append("\(rule): \(s.debugDescription)") }
            }
        }
        // The word prechecks of the two auth rules (D68 b): pieces near both words, in every case and with the units
        // ICU folds to ASCII letters, and long runs that cross the 8-unit token length.
        let words = [
            "authorization", "Authorization", "AUTHORIZATION", "AUTHOR\u{130}ZATION", "author\u{131}zation", "author", "ization", "Author",
            "proxy-", "Proxy-", "bearer", "Bearer", "BEARER", "basic", "Ba\u{17F}ic", "token", "TO\u{212A}EN", "digest", "apikey", "ApiKey",
            "abcdefgh", "abcd", "1234567", "x.y_z~+/=-", " ", "  ", "\t", ":", "=", ": ", "=\"", "'", "\u{00AD}", "\u{200F}", "\u{0661}",
            "\u{17F}", "\u{212A}", "\u{130}", "\u{131}", "a", "Z", "9", "-", "[REDACTED]", "Bearer abcdefgh123", "Authorization: Basic ",
        ]
        for rule in EaPrivacy.wordPrechecks {
            for _ in 0..<6000 {
                var s = ""
                for _ in 0..<Int(next() % 9) { s += words[Int(next() % UInt32(words.count))] }
                if !EaPrivacy.precheckHolds(rule, s) && EaPrivacy.precheckRuleMatches(rule, s) && bad.count < 10 { bad.append("\(rule): \(s.debugDescription)") }
            }
        }
        for _ in 0..<4000 {
            var s = ""
            while (s as NSString).length < EaPrivacy.minSecretTokenUnits - 1 {
                let piece = alphabet[Int(next() % UInt32(alphabet.count))]
                if (s + piece as NSString).length >= EaPrivacy.minSecretTokenUnits { break }
                s += piece
            }
            if EaPrivacy.isSecretTokenWithoutPrecheck(s) && bad.count < 10 { bad.append("isSecretToken: \(s.debugDescription)") }
        }
        XCTAssertEqual(bad, [])
    }

    /// D68 a gate: prechecks on and off give byte-identical output on every surface, for every vector string and
    /// 4,000 seeded strings (ſ, Kelvin, dotless i, key forms, encodings, Cf and astral characters).
    func testPrechecksNeverChangeAnOutput() throws {
        let doc = try JSONSerialization.jsonObject(with: Data(contentsOf: ExperiencePrivacyVectorsTests.vendored))
        var inputs: [String] = []
        func collect(_ v: Any) {
            if let d = v as? [String: Any] {
                for (k, x) in d { if k == "input", let t = x as? String { inputs.append(t) } else { collect(x) } }
            } else if let a = v as? [Any] {
                for x in a { collect(x) }
            }
        }
        collect(doc)
        let parts = [
            "password", "passcode", "otp", "pin", "token", "secret", "api_key", "Authorization", "Bearer ", "basic ", "=", ":", "：", "＝", "=>", "->", "@",
            "%3D", "%253D", "&#61;", "&equals;", "\\u003d", "\"", "'", " ", "/", "?", "#", "&", "-", "_", ".", "1234", "4111 1111 1111 1111", "482913",
            "\u{17F}ecret", "to\u{212A}en", "p\u{131}n", "\u{200F}", "\u{00AD}", "\u{E0001}", "\u{1D400}", "\u{1F600}", "a@b.co", "https://u:p@h",
            "eyJabcde.eyJfghij.sigabc", "ghp_", "github_pat_", "sk_live_", "AKIA", "xoxb-", "x", "Z9",
        ]
        var seed: UInt32 = 0xD68D
        for _ in 0..<4000 {
            var s = ""
            seed = seed &* 1_664_525 &+ 1_013_904_223
            var x = seed
            for _ in 0..<Int((x >> 8) % 10) {
                x = x &* 1_664_525 &+ 1_013_904_223
                s += parts[Int((x >> 8) % UInt32(parts.count))]
            }
            inputs.append(s)
        }
        var diffs: [String] = []
        for s in inputs where allSurfaces(s) != withoutPrechecks({ allSurfaces(s) }) {
            if diffs.count < 10 { diffs.append(s.debugDescription) }
        }
        print("D68 a precheck differential: \(inputs.count) inputs × 9 surfaces")
        XCTAssertEqual(diffs, [])
    }

    /// D68 c: the budget counts the scrubbing thread's CPU time; time the thread is not running (preempted, or here
    /// asleep) does not use it up, work does.
    func testBudgetCountsThreadCpuTimeNotWallTime() {
        let budget = EaScrubBudget(ms: 20)
        Thread.sleep(forTimeInterval: 0.06)
        XCTAssertFalse(budget.exhausted)
        let start = EaScrubBudget.threadCpuNs()
        var x: UInt64 = 0
        while EaScrubBudget.threadCpuNs() - start < 30_000_000 { x &+= 1 }
        XCTAssertTrue(x > 0)
        XCTAssertTrue(budget.exhausted)
    }

    // MARK: D68 c (benign gate)

    static var benignShapes: [(String, String)] {
        let sentence = "Customer chose the Pro annual plan with 2 seats; coupon SPRING applied at step 3 of 4 (payment), total 49.99 USD. "
        let ar = "اختار العميل الخطة السنوية الاحترافية مع مقعدين؛ تم تطبيق القسيمة في الخطوة ٣ من ٤ (الدفع)، الإجمالي ٤٩٫٩٩ دولار. "
        let mixed = "Order #A-20931 for Mona (القاهرة) — 3× 🍕 + 2× 🥤, deliver to Building 12, floor 4; note: ring twice, ありがとう. "
        let mix4 = "Pay now ادفع الآن 💳 立即付款 · Checkout الدفع 🛒 结账 · "
        func cut(_ s: String, _ n: Int) -> String { String(String(repeating: s, count: n / max(1, s.count) + 2).prefix(n)) }
        return [
            ("short", "Pro annual plan"), ("sentence256", cut(sentence, 256)), ("arabic256", cut(ar, 256)), ("mixed256", cut(mixed, 250)),
            ("ok85", String(repeating: "ok ", count: 85)), ("words256", cut("alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu ", 256)),
            ("url256", cut("https://shop.example.com/catalog/shoes/running?color=blue&size=42&page=3&sort=price_asc ", 256)),
            ("json256", cut("{\"plan\":\"pro\",\"seats\":2,\"coupon\":\"SPRING\",\"step\":3,\"items\":[{\"sku\":\"A-1\",\"qty\":1}]} ", 256)),
            ("kv256", cut("plan=pro; seats=2; region=eu-west; tier=gold; ref=campaign_spring_2026; ", 256)),
            ("digits256", cut("Order 2026-12-22 total 1234.50 items 7 ref 98765 ", 256)), ("cjk256", cut("顾客选择了专业年度计划，两个席位，第三步优惠券已应用。", 256)),
            ("emoji256", cut("great 👍🏽 fast 🚀 love it ❤️ ", 256)), ("latin-arabic-emoji-cjk256", cut(mix4, 256)),
        ]
    }

    /// D68 c gate: a benign 50-prop event (47 allowlisted + 3 reserved props, 256-unit values of every shape QA
    /// EA-33b listed plus a Latin/Arabic/emoji/CJK mix) never hits the 250 ms queue budget, over 5 `track` runs each.
    func testBenignFiftyPropEventsAreNeverDroppedD68() {
        let allow = (0..<47).map { "p\($0)" }
        let keys = allow + ["value", "currency", "step"]
        var report: [String] = []
        var drops = 0
        for (name, v) in Self.benignShapes {
            let rig = activeRig(allow: allow)
            var worst = 0.0
            for _ in 0..<5 {
                rig.clock.advance(10)
                let t = best(1) { rig.engine.track("qa_benign", props: keys.map { ($0, .string(v)) }, mono: rig.m, wall: rig.w) }
                worst = max(worst, t)
            }
            drops += rig.engine.stats.propsDroppedBudget
            report.append(String(format: "%@ %.1f ms drops %d", name, worst, rig.engine.stats.propsDroppedBudget))
        }
        print("D68 c benign: " + report.joined(separator: "; "))
        XCTAssertEqual(drops, 0, report.joined(separator: "; "))
    }
}
