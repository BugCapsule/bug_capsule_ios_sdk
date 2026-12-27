import Foundation
import XCTest

@testable import BugCapsule

/// EA-21d: the shared privacy and screen-key vectors (decisions D44, D45, D46,
/// D47, D49, D50; backend `test/fixtures/experience/privacy-vectors.json`,
/// vendored in `test-fixtures/experience/`), and QA EA-24 I-P2-1, I-P2-2,
/// I-P3-1, I-P3-2 and I-P3-3. Synthetic strings only.
final class ExperiencePrivacyVectorsTests: XCTestCase {
    static let vendored = TestPaths.repo.appendingPathComponent("test-fixtures/experience/privacy-vectors.json")
    static let upstream = TestPaths.repo.deletingLastPathComponent()
        .appendingPathComponent("bug_capsule_backend/test/fixtures/experience/privacy-vectors.json")

    private lazy var doc: JSONObject = {
        let data = try! Data(contentsOf: Self.vendored)
        return try! JSON.parse(data).objectValue!
    }()

    private func list(_ name: String) -> [JSONObject] { (doc[name]?.arrayValue ?? []).compactMap(\.objectValue) }
    private func q(_ s: String?) -> String { s.map { JSON.encode(.string($0)) } ?? "nil" }

    /// Fails with every mismatch at once, so a drift shows the whole picture.
    private func check(_ what: String, _ cases: [(String, Bool)], file: StaticString = #filePath, line: UInt = #line) {
        let bad = cases.filter { !$0.1 }.map(\.0)
        XCTAssertTrue(bad.isEmpty, "\(what): \(bad.count) mismatches:\n\(bad.joined(separator: "\n"))", file: file, line: line)
    }

    /// The sync check: the vendored copy is byte-identical to the backend's (skipped without a sibling checkout).
    func testVendoredVectorsMatchTheBackendCopy() throws {
        guard FileManager.default.fileExists(atPath: Self.upstream.path) else { throw XCTSkip("backend checkout not next to this repo") }
        let mine = try Data(contentsOf: Self.vendored)
        let theirs = try Data(contentsOf: Self.upstream)
        XCTAssertEqual(mine, theirs, "privacy-vectors.json differs from the backend's: copy it again (test-fixtures/experience/)")
    }

    func testVectorFileHasEveryCategory() {
        XCTAssertGreaterThanOrEqual(doc["version"]?.intValue ?? 0, 7, "v7 or later (D58)")
        for k in ["secretNames", "secretRoutes", "keptNames", "routes", "elementKeys", "redactionCounts", "propertyValues", "numericPropertyValues", "deviceModels"] {
            XCTAssertFalse(list(k).isEmpty, "\(k) is empty")
        }
    }

    func testSecretNamesAndRoutesAreRedactedOnTheDevice() {
        var cases: [(String, Bool)] = []
        for v in list("secretNames") + list("secretRoutes") {
            let input = v["input"]!.stringValue!
            let want = v["expected"]!.stringValue!
            let port = EaPrivacy.normalizeScreenKey(input)
            let sdk = EaNormalize.screenKey(input)
            cases.append(("port \(q(input)) -> \(q(port)) want \(q(want))", port == want))
            cases.append(("screenKey \(q(input)) -> \(q(sdk)) want \(q(want))", sdk == want))
            if let seg = v["isSecretSegment"]?.boolValue {
                cases.append(("isSecretSegment \(q(input))", EaPrivacy.isSecretSegment(EaPrivacy.percentDecode(input)) == seg))
            }
        }
        check("secrets", cases)
    }

    /// D45: legitimate names are kept, spaces stay spaces (I-P2-2).
    func testLegitimateNamesAreKept() {
        var cases: [(String, Bool)] = []
        for v in list("keptNames") {
            let input = v["input"]!.stringValue!
            let want = v["expected"]!.stringValue!
            cases.append(("port \(q(input)) -> \(q(EaPrivacy.normalizeScreenKey(input))) want \(q(want))", EaPrivacy.normalizeScreenKey(input) == want))
            cases.append(("screenKey \(q(input)) -> \(q(EaNormalize.screenKey(input))) want \(q(want))", EaNormalize.screenKey(input) == want))
        }
        check("kept names", cases)
    }

    /// D46: routes follow the canonical normalization; what the SDK sends (native) is a backend fixed point.
    func testRoutesFollowTheCanonicalNormalization() {
        var cases: [(String, Bool)] = []
        for v in list("routes") {
            let input = v["input"]!.stringValue!
            let mode = v["routeMode"]?.stringValue
            let want = v["expected"]!.stringValue!
            let out = EaPrivacy.normalizeScreenKey(input, routeMode: mode)
            cases.append(("port \(q(input)) mode=\(mode ?? "-") -> \(q(out)) want \(q(want))", out == want))
            let sdk = EaNormalize.screenKey(input)
            if let sdk {
                let again = EaPrivacy.normalizeScreenKey(sdk, routeMode: "native")
                cases.append(("fixed point \(q(input)) -> \(q(sdk)) -> \(q(again))", again == sdk))
            }
            let hashInferred = mode == "hash" || (mode == nil && input.range(of: #"#!?/"#, options: .regularExpression) != nil)
            if !hashInferred && !input.trimmingCharacters(in: .whitespaces).isEmpty {
                cases.append(("screenKey \(q(input)) -> \(q(sdk)) want \(q(want))", sdk == want))
            }
        }
        check("routes", cases)
        XCTAssertNil(EaNormalize.screenKey(""), "a blank name is ignored on the device")
        XCTAssertNil(EaNormalize.screenKey(" \u{00A0}\t"))
    }

    func testEveryKeyTheSdkSendsIsABackendFixedPoint() {
        let inputs = (list("secretNames") + list("secretRoutes") + list("keptNames") + list("routes")).compactMap { $0["input"]?.stringValue }
        let cases: [(String, Bool)] = inputs.compactMap { input in
            guard let k = EaNormalize.screenKey(input) else { return nil }
            let again = EaPrivacy.normalizeScreenKey(k, routeMode: "native")
            return ("\(q(input)) -> \(q(k)) -> \(q(again))", again == k)
        }
        check("fixed point", cases)
    }

    func testElementKeysMatchTheBackend() {
        let cases: [(String, Bool)] = list("elementKeys").map { v in
            let input = v["input"]!.stringValue!
            let want = v["expected"]!.stringValue!
            let out = EaNormalize.elementKey(input)
            return ("\(q(input)) -> \(q(out)) want \(q(want))", out == want)
        }
        check("element keys", cases)
    }

    /// Free text: redacted in place like the backend (N-4 parity), before the 256 cut (D49 c).
    func testPropertyValuesAreScrubbedLikeTheBackend() {
        let core = Redactor()
        var cases: [(String, Bool)] = []
        for v in list("propertyValues") {
            let input = v["input"]!.stringValue!
            let want = v["expected"]!.stringValue!
            let out = EaPrivacy.scrubText(input)
            let (props, _) = EaNormalize.cleanProps(
                [("plan", .string(input))], allowlist: ["plan"], scrub: { core.scrubTextAfterShared($0) }, isSensitiveKey: { core.isSensitiveKey($0) })
            cases.append(("scrub \(q(input)) -> \(q(out)) want \(q(want))", out == want))
            cases.append(("sensitive \(q(input))", EaPrivacy.looksSensitive(input) == v["sensitive"]?.boolValue))
            cases.append(("cleanProps \(q(input)) -> \(q(props["plan"]?.stringValue)) want \(q(want))", props["plan"]?.stringValue == want))
        }
        check("property values", cases)
    }

    /// D49 d: integers that are card numbers are redacted; other numbers stay numbers (I-P3-1).
    func testNumericPropertyValuesAreChecked() {
        let core = Redactor()
        var cases: [(String, Bool)] = []
        for v in list("numericPropertyValues") {
            let input: BugCapsuleExperienceValue
            switch v["input"]! {
            case .int(let i): input = .int(i)
            case .double(let d): input = .double(d)
            default:
                XCTFail("not a number: \(v)")
                continue
            }
            let (props, _) = EaNormalize.cleanProps(
                [("amount", input)], allowlist: ["amount"], scrub: { core.scrubTextAfterShared($0) }, isSensitiveKey: { core.isSensitiveKey($0) })
            cases.append(("cleanProps \(input) -> \(String(describing: props["amount"])) want \(v["expected"]!)", props["amount"] == v["expected"]))
        }
        check("numeric values", cases)
    }

    /// Device models: the free-text rule is unchanged (the backend exempts Apple model ids for device.model only).
    func testDeviceModelsAgreeWithTheFreeTextRule() {
        let cases: [(String, Bool)] = list("deviceModels").map { v in
            let input = v["input"]!.stringValue!
            return ("\(q(input)) sensitiveAsFreeText=\(EaPrivacy.looksSensitive(input))", EaPrivacy.looksSensitive(input) == v["sensitiveAsFreeText"]?.boolValue)
        }
        check("device models", cases)
    }

    // MARK: QA EA-24 findings

    /// I-P2-1: an OTP in a screen name is redacted, never rewritten into a dashed form the backend misses.
    func testOtpInAScreenNameIsRedacted() {
        XCTAssertEqual(EaNormalize.screenKey("otp is 482913"), ":redacted")
        XCTAssertEqual(EaNormalize.screenKey("Code 482913"), ":redacted")
        XCTAssertEqual(EaNormalize.screenKey("verify/otp is 482913"), "verify/:redacted")
        XCTAssertEqual(EaNormalize.screenKey("Order Details"), "Order Details", "spaces stay spaces")
        XCTAssertEqual(EaNormalize.screenKey("Step 2: Payment"), "Step 2: Payment")
        XCTAssertEqual(EaNormalize.screenKey("Order #A12 Summary"), "Order #A12 Summary")
    }

    /// I-P2-2: QA's 21 DB names give the same key as Android and the backend (expected values from the backend port).
    func testCrossPlatformScreenNames() {
        let cases: [(String, String)] = [
            ("Order Details", "Order Details"), ("Step 2: Payment", "Step 2: Payment"), ("Order #A12 Summary", "Order #A12 Summary"),
            ("Checkout \u{2013} Step 2 of 3", "Checkout \u{2013} Step 2 of 3"), ("Cart (3)", "Cart (3)"), ("Wallet: $25.00", "Wallet: $25.00"),
            ("Top 10 Deals!", "Top 10 Deals!"), ("50% Off Sale", "50% Off Sale"), ("summer-sale-2026", "summer-sale-2026"),
            ("4111/1111/1111/1111", ":redacted/:redacted/:redacted/:redacted"), ("orders/12345", "orders/:id"),
            ("طلب رقم ١٢٣٤٥", "طلب رقم ١٢٣٤٥"), ("orders/١٢٣٤٥", "orders/:id"), ("Help & Support 24/7", "Help & Support 24/:id"),
        ]
        for (input, want) in cases {
            XCTAssertEqual(EaNormalize.screenKey(input), want, input)
            XCTAssertEqual(EaPrivacy.normalizeScreenKey(want, routeMode: "native"), want, "fixed point \(input)")
        }
    }

    /// I-P3-1: non-ASCII digit cards, doubly encoded cards, integer cards and free-text secrets never leave the device.
    func testD49FormsAreScrubbedBeforeSending() {
        XCTAssertEqual(EaNormalize.screenKey("/pay/٤١١١-١١١١-١١١١-١١١١"), "/pay/:redacted")
        XCTAssertEqual(EaNormalize.screenKey("pay/۴۱۱۱ ۱۱۱۱ ۱۱۱۱ ۱۱۱۱"), "pay/:redacted")
        XCTAssertEqual(EaNormalize.screenKey("pay/４１１１ １１１１ １１１１ １１１１"), "pay/:redacted")
        XCTAssertEqual(EaNormalize.screenKey("card/4111%25201111%25201111%25201111"), "card/:redacted")
        XCTAssertFalse((EaNormalize.elementKey("key:pay.٤١١١ ١١١١ ١١١١ ١١١١") ?? "").contains("١١١١"))
        XCTAssertEqual(EaPrivacy.scrubText("mail jane@example.com"), "mail [REDACTED]")
        XCTAssertEqual(EaPrivacy.scrubText("your OTP is 482913"), "your OTP is [REDACTED]")
        XCTAssertEqual(EaPrivacy.scrubNumber(4_111_111_111_111_111), .string("[REDACTED]"))
        XCTAssertEqual(EaPrivacy.scrubNumber(5_555_555_555_554_444), .string("[REDACTED]"))
        XCTAssertEqual(EaPrivacy.scrubNumber(378_282_246_310_005), .string("[REDACTED]"))
        XCTAssertEqual(EaPrivacy.scrubNumber(1_734_567_890_123), .int(1_734_567_890_123), "fails Luhn: stays a number")
    }

    /// I-P3-2: a card straddling the 256-character cut is redacted before the cut (no PAN digits stored).
    func testCardStraddlingTheCutIsRedactedFirst() {
        let core = Redactor()
        let value = String(repeating: "x", count: 250) + " 4111 1111 1111 1111"
        let (props, _) = EaNormalize.cleanProps(
            [("plan", .string(value))], allowlist: ["plan"], scrub: { core.scrubTextAfterShared($0) }, isSensitiveKey: { core.isSensitiveKey($0) })
        let out = props["plan"]?.stringValue ?? ""
        // D53 c: the cut drops the marker it would split, so no partial `[REDA` is stored.
        XCTAssertEqual(out, String(repeating: "x", count: 250) + " ")
        XCTAssertFalse(out.contains("4111"))
        XCTAssertEqual(EaPrivacy.scrubText(value), String(repeating: "x", count: 250) + " ")
    }

    /// I-P3-3: separator runs of 4+ characters are not joined (backend and Android agree; D49 residual risk).
    func testLongSeparatorRunsMatchTheBackend() {
        XCTAssertEqual(EaNormalize.screenKey("pay 4111 -- 1111 -- 1111 -- 1111"), "pay 4111 -- 1111 -- 1111 -- 1111")
        XCTAssertEqual(EaNormalize.screenKey("pay 4111 - 1111 - 1111 - 1111"), ":redacted", "3-character separators still join")
    }

    /// What leaves the device: batches say `routeMode: native`; names carrying secrets are not sent; props and
    /// labels are redacted in place; screen keys keep spaces; nothing the backend would have to scrub.
    func testWireOutputIsCanonicalAndSaysNative() throws {
        let rig = EngineRig()
        rig.startActive()
        rig.engine.setScreenName("Step 2: Payment", mono: rig.m, wall: rig.w)
        rig.engine.setScreenName("otp is 482913", mono: rig.m, wall: rig.w)
        rig.engine.setScreenName("Card 4111\u{00A0}1111\u{00A0}1111\u{00A0}1111", mono: rig.m, wall: rig.w)
        rig.engine.setScreenName("pay/٤١١١ ١١١١ ١١١١ ١١١١", mono: rig.m, wall: rig.w)
        rig.engine.setScreenName("Order #A12 Summary", mono: rig.m, wall: rig.w)
        rig.engine.track(
            "checkout_step",
            props: [
                ("plan", .string("pw \(Canaries.password)")), ("step", .string("۴۱۱۱-۱۱۱۱-۱۱۱۱-۱۱۱۱")), ("amount", .int(4_111_111_111_111_111)),
                ("coupon_applied", .string("pay 4111%25C2%25A01111%25C2%25A01111%25C2%25A01111")),
            ], mono: rig.m, wall: rig.w)
        rig.engine.track("pay 4111.1111.1111.1111", props: nil, mono: rig.m, wall: rig.w)
        rig.engine.outcome("pay-4111-1111-1111-1111", status: .success, props: nil, mono: rig.m, wall: rig.w)
        rig.engine.outcome("checkout", status: .failure, props: [("plan", .string("your OTP is 482913"))], mono: rig.m, wall: rig.w)
        rig.engine.interaction(
            "ui.tap",
            target: EaTarget(element: ["key": .string("key:pay.4111.1111.1111.1111"), "tag": "UIButton", "label": .string("Pay \(Canaries.password)")], x: 0.5, y: 0.5),
            props: nil, mono: rig.m, wall: rig.w)
        rig.flush()
        let docs = rig.transport.docs()
        XCTAssertFalse(docs.isEmpty)
        for d in docs { XCTAssertEqual(d["routeMode"]?.stringValue, "native") }
        let wire = rig.wire
        Canaries.assertAbsent(wire, "wire")
        // Short digit canaries are checked without the random ids (a UUID can hold `4111` by chance, EA-21n).
        let text = rig.wireWithoutIds
        for leak in ["482913", "Pa55word", "4111", "٤١١١", "۴۱۱۱", "4111%25"] { XCTAssertFalse(text.contains(leak), "leak of \(leak)") }
        let ev = rig.transport.events()
        let views = ev.filter { $0["type"]?.stringValue == "screen.view" }.compactMap { $0["screenKey"]?.stringValue }
        XCTAssertEqual(views, ["Step 2: Payment", ":redacted", "pay/:redacted", "Order #A12 Summary"], "the second :redacted is the same screen")
        let custom = ev.filter { $0["type"]?.stringValue == "custom" }.compactMap { $0["props"]?.objectValue }
        XCTAssertEqual(custom.map { $0["name"]?.stringValue }, ["checkout_step"], "a name with a card is not sent")
        XCTAssertEqual(custom.first?["plan"]?.stringValue, "pw [REDACTED]")
        XCTAssertEqual(custom.first?["step"]?.stringValue, "[REDACTED]")
        XCTAssertEqual(custom.first?["amount"]?.stringValue, "[REDACTED]")
        XCTAssertEqual(custom.first?["coupon_applied"]?.stringValue, "pay [REDACTED]")
        let outcomes = ev.filter { $0["type"]?.stringValue == "outcome" }.compactMap { $0["props"]?.objectValue }
        XCTAssertEqual(outcomes.map { $0["name"]?.stringValue }, ["checkout"])
        XCTAssertEqual(outcomes.first?["plan"]?.stringValue, "your OTP is [REDACTED]")
        let tap = try XCTUnwrap(ev.first { $0["type"]?.stringValue == "ui.tap" }?["element"]?.objectValue)
        XCTAssertEqual(tap["key"]?.stringValue, "key:pay.:redacted")
        XCTAssertNil(tap["label"], "a label carrying a secret is not sent (v6 labels, D56 d)")
        for (i, b) in rig.transport.batchList.enumerated() { ContractFixtures.write("batch-ios-ea21d-privacy-\(i).json", b) }
    }

    /// EA-10h: keys are cut at 200 UTF-16 units, never inside a surrogate pair, with exposed trailing spaces
    /// (and a screen key's trailing `/`) dropped; iOS keys never take the web fallback shape `tag:8hex`.
    func testKeyLengthAndFallbackShape() {
        let emoji = String(repeating: "a", count: 199) + "😀tail"
        let cut = EaPrivacy.normalizeScreenKey(emoji)
        XCTAssertEqual(cut, String(repeating: "a", count: 199), "the pair is not split")
        XCTAssertLessThanOrEqual(cut.utf16.count, 200)
        let spaced = String(repeating: "b", count: 199) + "  c"  // collapses to 201 units; the cut leaves a trailing space
        XCTAssertEqual(EaPrivacy.normalizeScreenKey(spaced), String(repeating: "b", count: 199), "trailing space dropped after the cut")
        let slash = String(repeating: "d", count: 199) + "/e"
        XCTAssertEqual(EaPrivacy.normalizeScreenKey(slash), String(repeating: "d", count: 199), "trailing / dropped after the cut")
        XCTAssertEqual(EaPrivacy.normalizeScreenKey(EaPrivacy.normalizeScreenKey(slash)), EaPrivacy.normalizeScreenKey(slash), "idempotent")
        XCTAssertEqual(EaNormalize.elementKey("UIButton[2]>id/pay"), "UIButton[2]>id/pay")
        XCTAssertLessThanOrEqual((EaNormalize.elementKey("id/" + String(repeating: "x", count: 300)) ?? "").utf16.count, 200)
        for k in ["id/pay", "id/button:1a2b3c4d", "UIView[0]>UIButton[1]", "UIButton[2]>id/pay", "id/checkout.pay"] {
            XCTAssertFalse(EaPrivacy.isStructuralFallbackKey(k), "\(k) must not look like a web fallback key")
        }
    }

    // MARK: D51 (v4)

    /// The backend's redaction counts per surface: secret pairs count once, markers are never counted again.
    /// D53 c: every idempotence row gives `expected` with its count, and `expected` is a fixed point with 0 count.
    func testIdempotenceRowsAreFixedPoints() {
        func run(_ surface: String, _ input: String, _ c: EaPrivacy.Counter) -> String? {
            switch surface {
            case "elementKey": return EaPrivacy.normalizeElementKey(input, c)
            case "screenKey": return EaPrivacy.normalizeScreenKey(input, routeMode: nil, c)
            case "propertyValue": return EaPrivacy.scrubText(input, max: 256, c)
            default: return nil
            }
        }
        let cases: [(String, Bool)] = list("idempotence").map { v in
            let surface = v["surface"]!.stringValue!
            let input = v["input"]!.stringValue!
            let want = v["expected"]!.stringValue!
            let n = v["redactions"]!.intValue!
            let c1 = EaPrivacy.Counter(), c2 = EaPrivacy.Counter()
            guard let out = run(surface, input, c1), let again = run(surface, want, c2) else { return ("unknown surface \(surface)", false) }
            let partial = [":redact", "[REDAC"].contains { out.hasSuffix($0) } && !out.hasSuffix(":redacted")
            return ("\(surface) \(q(input)) -> \(q(out)) counted \(c1.redacted) want \(q(want)) \(n); again \(q(again)) +\(c2.redacted)",
                    out == want && c1.redacted == n && again == want && c2.redacted == 0 && !partial)
        }
        XCTAssertEqual(cases.count, list("idempotence").count)
        XCTAssertFalse(cases.isEmpty)
        check("idempotence", cases)
    }

    /// D53 a and e: the pair spellings and auth-scheme rules, on every surface the SDK scrubs.
    func testPairSpellingsAndAuthSchemes() {
        XCTAssertEqual(EaPrivacy.normalizeElementKey("id/user[password]=hunter2x"), "id/user[password]=:redacted")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("id/password=\"qaGap7leak\""), "id/password=:redacted")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("testid:password:hunter2x"), "testid:password::redacted")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("testid:checkout"), "testid:checkout")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("testid:3f2a9c1b"), "testid::id")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("svg:deadbeef"), "svg:deadbeef")
        XCTAssertEqual(EaPrivacy.scrubText("pin＝4829"), "pin＝[REDACTED]")
        XCTAssertEqual(EaPrivacy.scrubText("password==[REDACTED]"), "password==[REDACTED]")
        for kept in ["Token balance", "Basic Settings", "Bearer instructions", "ApiKey management", "Token abcdefgh"] {
            XCTAssertEqual(EaPrivacy.scrubText(kept), kept)
        }
        XCTAssertEqual(EaPrivacy.scrubText("Bearer abc123def456"), "Bearer [REDACTED]")
        XCTAssertEqual(EaPrivacy.scrubText("Authorization: Bearer abcdefghijkl"), "Authorization: [REDACTED]")
        XCTAssertEqual(EaPrivacy.scrubText("Proxy-Authorization=Basic abcdefgh"), "Proxy-Authorization=[REDACTED]")
        let device = Redactor()
        XCTAssertEqual(EaNormalize.scrubFreeText("Token balance", max: 256) { device.scrubTextAfterShared($0) }, "Token balance")
        XCTAssertEqual(EaNormalize.scrubFreeText("password==hunter2x", max: 256) { device.scrubTextAfterShared($0) }, "password==[REDACTED]")
        XCTAssertEqual(EaNormalize.scrubFreeText("Bearer abc123def456", max: 256) { device.scrubTextAfterShared($0) }, "Bearer [REDACTED]")
        // App rules still apply to the kept words.
        let app = Redactor(patterns: [try! NSRegularExpression(pattern: "balance")])
        XCTAssertEqual(EaNormalize.scrubFreeText("Token balance", max: 256) { app.scrubTextAfterShared($0) }, "Token [REDACTED]")
    }

    /// D53 on the wire: the new pair spellings never leave the device, kept auth words stay, and every sent value is
    /// a backend fixed point (0 server re-scrubs).
    func testD53SpellingsNeverReachTheWire() throws {
        let rig = EngineRig()
        rig.startActive()
        rig.engine.setScreenName("account/user[password]=qaGap7leak", mono: rig.m, wall: rig.w)
        rig.engine.track("checkout_step", props: [
            ("plan", .string("pin＝4829 and password==hunter2x")),
            ("step", .string("Token balance")),
            ("value", .string("Authorization: Bearer abcdefghijkl")),
        ], mono: rig.m, wall: rig.w)
        for key in ["id/password=\"qaGap7leak\"", "testid:api_key:live123zz", "input[user%5Bpassword%5D=qaGap7leak]", "  id/pay  "] {
            rig.engine.interaction(
                "ui.tap", target: EaTarget(element: ["key": .string(key), "tag": "UIButton"], x: 0.5, y: 0.5),
                props: nil, mono: rig.m, wall: rig.w)
        }
        rig.flush()
        let text = rig.wireWithoutIds  // a UUID can hold `4829` by chance (EA-21n)
        for secret in ["qaGap7leak", "hunter2x", "4829", "live123zz", "abcdefghijkl"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
        let ev = rig.transport.events()
        XCTAssertEqual(ev.first { $0["type"]?.stringValue == "screen.view" }?["screenKey"]?.stringValue, "account/user[password]=:redacted")
        let props = try XCTUnwrap(ev.first { $0["type"]?.stringValue == "custom" }?["props"]?.objectValue)
        XCTAssertEqual(props["plan"]?.stringValue, "pin＝[REDACTED] and password==[REDACTED]")
        XCTAssertEqual(props["step"]?.stringValue, "Token balance")
        XCTAssertEqual(props["value"]?.stringValue, "Authorization: [REDACTED]")
        let keys = ev.filter { $0["type"]?.stringValue == "ui.tap" }.compactMap { $0["element"]?["key"]?.stringValue }
        XCTAssertEqual(keys, ["id/password=:redacted", "testid:api_key::redacted", "input[user[password]=:redacted", "id/pay"])
        for k in keys {
            let c = EaPrivacy.Counter()
            XCTAssertEqual(EaPrivacy.normalizeElementKey(k, c), k)
            XCTAssertEqual(c.redacted, 0, k)
        }
        for (_, v) in props {
            guard let str = v.stringValue else { continue }
            let c = EaPrivacy.Counter()
            XCTAssertEqual(EaPrivacy.scrubText(str, max: 256, c), str)
            XCTAssertEqual(c.redacted, 0, str)
        }
        for (i, b) in rig.transport.batchList.enumerated() { ContractFixtures.write("batch-ios-ea21f-d53-\(i).json", b) }
    }

    /// v6 `labels` (backend `safeLabel`, D56 d, D57): what the SDK sends is what the server stores, through the
    /// production device step.
    func testLabelsMatchTheBackend() {
        let device = Redactor()
        let cases: [(String, Bool)] = list("labels").map { v in
            let input = v["input"]!.stringValue!
            let want = v["expected"]?.stringValue
            let n = v["redactions"]!.intValue!
            let c = EaPrivacy.Counter()
            let pure = EaPrivacy.safeLabel(input, c)
            let sent = EaNormalize.label(input, scrub: device.scrubTextAfterShared)
            let stored = sent.flatMap { EaPrivacy.safeLabel($0) }
            return ("label \(q(input)) -> pure \(q(pure)) sent \(q(sent)) stored \(q(stored)) count \(c.redacted) want \(q(want)) \(n)",
                    pure == want && sent == want && stored == want && c.redacted == n)
        }
        XCTAssertEqual(cases.count, list("labels").count)
        check("labels", cases)
    }

    /// X-P3-5: the idempotence and property-value rows through the production path (`cleanProps` with the device step)
    /// equal the backend value, and what is sent is a backend fixed point with 0 count and no adjacent markers.
    func testPropRowsThroughTheDeviceStepStayCanonical() {
        let device = Redactor()
        var rows = list("idempotence").filter { $0["surface"]?.stringValue == "propertyValue" }.map { ($0["input"]!.stringValue!, $0["expected"]!.stringValue!) }
        rows += list("propertyValues").map { ($0["input"]!.stringValue!, $0["expected"]!.stringValue!) }
        let cases: [(String, Bool)] = rows.map { input, want in
            let (props, _) = EaNormalize.cleanProps(
                [("plan", .string(input))], allowlist: ["plan"], scrub: device.scrubTextAfterShared, isSensitiveKey: device.isSensitiveKey)
            let sent = props["plan"]?.stringValue ?? "<dropped>"
            let c = EaPrivacy.Counter()
            let again = EaPrivacy.scrubText(sent, max: 256, c)
            let stable = device.scrubTextAfterShared(sent) == sent
            return ("cleanProps \(q(input)) -> \(q(sent)) want \(q(want)); server \(q(again)) +\(c.redacted); device again stable \(stable)",
                    sent == want && again == sent && c.redacted == 0 && stable && !sent.contains("[REDACTED][REDACTED]"))
        }
        XCTAssertGreaterThan(cases.count, 140)
        check("prop rows through the device step", cases)
    }

    /// I-P2-3 / D57 e: app redact patterns apply to Experience props and labels, also across the space after a scheme
    /// word; the shared rules keep the plain phrase when the app has no such pattern.
    func testAppPatternsApplyAcrossSchemeWords() throws {
        let app = Redactor(extraKeys: ["favcolor"], patterns: [
            try NSRegularExpression(pattern: "Token [a-z]+"), try NSRegularExpression(pattern: "(?i)bearer\\s+\\S+"),
            try NSRegularExpression(pattern: "^Basic Settings$"), try NSRegularExpression(pattern: "Digest\\s(?:emails|weekly)"),
            try NSRegularExpression(pattern: "ApiKey\\x20management"),
        ])
        let plain = Redactor()
        for input in ["Token mysecretz", "Bearer abcdefghijkl", "Basic Settings", "Digest weekly", "ApiKey management", "bearer instructions"] {
            let (props, _) = EaNormalize.cleanProps([("plan", .string(input))], allowlist: ["plan"], scrub: app.scrubTextAfterShared, isSensitiveKey: app.isSensitiveKey)
            let prop = try XCTUnwrap(props["plan"]?.stringValue)
            XCTAssertFalse(prop.contains(String(input.split(separator: " ").last!)), "\(input) -> \(prop)")
            XCTAssertEqual(prop, EaPrivacy.mergeMarkers(prop))
            let label = EaNormalize.label(input, scrub: app.scrubTextAfterShared)
            XCTAssertFalse(label?.contains(String(input.split(separator: " ").last!)) ?? false, "label \(input) -> \(String(describing: label))")
            // Without app patterns the phrase is kept, as the backend keeps it.
            let (kept, _) = EaNormalize.cleanProps([("plan", .string(input))], allowlist: ["plan"], scrub: plain.scrubTextAfterShared, isSensitiveKey: plain.isSensitiveKey)
            XCTAssertEqual(kept["plan"]?.stringValue, input)
        }
        // App extra keys still apply, and a scheme value is one value (A-P3-6 on iOS).
        let (props, _) = EaNormalize.cleanProps([("plan", .string("favcolor=Token abcdefghij"))], allowlist: ["plan"], scrub: app.scrubTextAfterShared, isSensitiveKey: app.isSensitiveKey)
        XCTAssertEqual(props["plan"]?.stringValue, "favcolor=[REDACTED]")
        // The device step never emits adjacent markers and is stable on a second pass (D57 d).
        for v in ["API_KEY :'[REDACTED]'", "password=[REDACTED][REDACTED]", "secret: x [REDACTED]", "user[password]=[REDACTED]/password==[REDACTED]"] {
            let once = plain.scrubTextAfterShared(v)
            XCTAssertFalse(once.contains("[REDACTED][REDACTED]"), once)
            XCTAssertEqual(plain.scrubTextAfterShared(once), once)
        }
    }

    /// I-P3-5: a `/` (or ` `) followed by a combining mark still separates, as in JavaScript (UTF-16, not graphemes).
    func testCombiningMarksAfterSeparators() {
        XCTAssertEqual(EaPrivacy.normalizeScreenKey("/orders/\u{301}12345", routeMode: "native"), "/orders/\u{301}12345")
        XCTAssertEqual(EaPrivacy.normalizeScreenKey("/x/\u{301}hunter2-Pa55word!/y", routeMode: "native"), "/x/:redacted/y")
        let c = EaPrivacy.Counter()
        XCTAssertEqual(EaPrivacy.normalizeScreenKey("4111/\u{301}1111/1111/1111", routeMode: "native", c), ":redacted/:redacted/:redacted/:redacted")
        XCTAssertEqual(c.redacted, 4)
        XCTAssertEqual(EaPrivacy.normalizeScreenKey("a/\u{301}b", routeMode: "native"), "a/\u{301}b")
        XCTAssertEqual(EaPrivacy.normalizeScreenKey(":\u{301}x/y", routeMode: "native"), ":\u{301}x/y")
    }

    /// v7 item 10 (D58 f): no `[REDACTED]` or `:redacted` is followed (through `\`, spaces or Cf) by a quote and then a
    /// value from the input, on the device-step output and on the stored output, over propertyValues, labels,
    /// elementKeys and routes; also QA EA-30 X-P2-3 (`session=\u{200F}"bluebirdqx"`).
    ///
    /// v8 (D60 note): the checker is the backend's `AFTER` (a quoted marker is not a marker followed by a value; input
    /// text of 3+ characters stands in for its canaries), with one
    /// exemption: quoted text that is a secret *name* keying the next pair, whose value is redacted
    /// (`… "Authorization": "[REDACTED]"`). Exactly the 2 v8 item-2 exception rows and 2 v9 rows of the same class use it.
    func testMarkerIsNeverFollowedByTheHiddenValue() throws {
        let device = Redactor()
        let after = try NSRegularExpression(pattern: #"(?<!["']\\?)(?:\[REDACTED\]|:redacted)\\?(?:\s|\p{Cf})*["']([^"'\s\[\]:]{3,})"#)
        let keyedPair = try NSRegularExpression(
            pattern: #"[^"'\s]+\\?["'](?:\s|\p{Cf})*(?:=>|->|[:=：＝])(?:\s|\p{Cf})*\\?["']?(?:\[REDACTED\]|:redacted)"#)
        var exempt: [String] = []
        func hidden(_ out: String, _ input: String) -> String? {
            let ns = out as NSString
            for m in after.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                let v = ns.substring(with: m.range(at: 1))
                guard input.contains(v) else { continue }
                let at = m.range(at: 1).location
                if EaPrivacy.secretPairAt(out, at),
                   keyedPair.firstMatch(in: out, options: .anchored, range: NSRange(location: at, length: ns.length - at)) != nil {
                    exempt.append(input)
                    continue
                }
                return v
            }
            return nil
        }
        var cases: [(String, Bool)] = []
        func add(_ surface: String, _ input: String, _ sent: String?, _ stored: String?) {
            let leak = [sent, stored].compactMap { $0 }.compactMap { hidden($0, input) }.first
            cases.append(("\(surface) \(q(input)) sent \(q(sent)) stored \(q(stored)) hidden \(q(leak))", leak == nil))
        }
        var props = list("propertyValues").map { $0["input"]!.stringValue! }
        props += ["session=\u{200F}\"bluebirdqx\"", "Pay session=\u{200F}\"bluebirdqx\"", "key=\u{200F}\"bluebirdqx\"", "favcolor=\u{200F}\"blue sky\""]
        let app = Redactor(extraKeys: ["favcolor"])
        for input in props {
            for r in [device, app] {
                let (out, _) = EaNormalize.cleanProps([("plan", .string(input))], allowlist: ["plan"], scrub: r.scrubTextAfterShared, isSensitiveKey: { _ in false })
                let sent = out["plan"]?.stringValue
                add("prop", input, sent, sent.map { EaPrivacy.scrubText($0) })
            }
        }
        for v in list("labels") {
            let input = v["input"]!.stringValue!
            let sent = EaNormalize.label(input, scrub: device.scrubTextAfterShared)
            add("label", input, sent, sent.flatMap { EaPrivacy.safeLabel($0) })
        }
        for v in list("elementKeys") {
            let input = v["input"]!.stringValue!
            let sent = EaNormalize.elementKey(input)
            add("element", input, sent, sent.map { EaPrivacy.normalizeElementKey($0) })
        }
        for v in list("routes") {
            let input = v["input"]!.stringValue!
            let sent = EaPrivacy.normalizeScreenKey(input, routeMode: v["routeMode"]?.stringValue)
            add("route", input, sent, EaPrivacy.normalizeScreenKey(sent, routeMode: v["routeMode"]?.stringValue))
        }
        XCTAssertGreaterThan(cases.count, 600)
        check("marker followed by the hidden value", cases)
        // v8: the 2 item-2 exception rows; v9 adds 2 rows of the same class (`Authorization: Bearer x9="Authorization": …`).
        // Each gives 4 hits (sent and stored, two Redactor configs).
        XCTAssertEqual(exempt.count, 16, "\(exempt)")
        XCTAssertEqual(Set(exempt), [
            "Bearer abc123def456= \"Authorization\": \"Basic 605db17x\"", "password=xtoken='Qz' 'token': 'Qz2'",
            "Authorization: Bearer x9=\"Authorization\": \"Qzkleak\"", "Authorization: Bearer x9=\\\"Authorization\\\": \"Qzkleak\"",
        ])
        // The X-P2-3 rows, exactly.
        let (x, _) = EaNormalize.cleanProps([("plan", .string("session=\u{200F}\"bluebirdqx\""))], allowlist: ["plan"], scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false })
        XCTAssertEqual(x["plan"]?.stringValue, "session=\u{200F}\"[REDACTED]\"")
        XCTAssertNil(EaNormalize.label("Pay session=\u{200F}\"bluebirdqx\"", scrub: device.scrubTextAfterShared))
        // A pair only a device (app) rule finds is redacted through the end of its quoted value.
        XCTAssertEqual(app.scrubTextAfterShared("favcolor=\u{200F}\"blue sky\" ok"), "favcolor=\u{200F}[REDACTED] ok")
    }

    /// QA EA-29 `rlm-repro29` grid on the iOS production path: 6 marks × 4 values × 3 shapes = 72 cases, each as a prop
    /// (`cleanProps` with the device step) and as a label; the value never leaves the device.
    func testRlmRepro29Grid() {
        let device = Redactor()
        let marks = ["\u{200F}", "\u{200E}", "\u{200B}", "\u{2060}", "\u{061C}", ""]
        var cases: [(String, Bool)] = []
        for m in marks {
            for v in ["bluebirdq", "hunter2x", "ab12", "CorrectHorseBatteryStaple"] {
                for s in ["password=\(m)\"\(v)\"", "pwd:\(m)'\(v)'", "note token=\(m)\"\(v)\" end"] {
                    let (props, _) = EaNormalize.cleanProps([("plan", .string(s))], allowlist: ["plan"], scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false })
                    let prop = props["plan"]?.stringValue ?? ""
                    let label = EaNormalize.label("Pay \(s)", scrub: device.scrubTextAfterShared) ?? ""
                    cases.append(("\(q(s)) prop \(q(prop)) label \(q(label))", !prop.contains(v) && !label.contains(v) && prop == EaPrivacy.scrubText(s)))
                }
            }
        }
        XCTAssertEqual(cases.count, 72)
        check("rlm-repro29", cases)
    }

    /// v7 D58 c, c', g, b: encoded marks, three decodings, card escapes, `name:/value`.
    func testD58Forms() {
        XCTAssertEqual(EaPrivacy.normalizeElementKey("id/password&#61;bluebirdqx"), "id/password&#61;:redacted")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("id/password%25253D\"x\"ok"), "id/password=:redacted")
        XCTAssertEqual(EaPrivacy.scrubText("note password%25253D\"a b\" ok"), "note password=\"[REDACTED]\" ok")
        XCTAssertEqual(EaPrivacy.scrubText("100%252525 done"), "100%252525 done")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("id/pay 4111&nbsp;1111&nbsp;1111&nbsp;1111"), "id/pay :redacted")
        XCTAssertEqual(EaPrivacy.scrubText("card ٤١١١\\u0020١١١١\\u0020١١١١\\u0020١١١١"), "card [REDACTED]")
        for kept in ["see&nbsp;you", "id/a\\u0020b", "id/v1&#32;2"] { XCTAssertEqual(EaPrivacy.normalizeElementKey(kept), kept) }
        XCTAssertEqual(EaPrivacy.normalizeElementKey("testid:password:/x"), "testid:password:/:redacted")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("id/password:/x/y"), "id/password:/:redacted/y")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("id/password:/"), "id/password:/")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("key:/checkout"), "key:/checkout")
        let c = EaPrivacy.Counter()
        XCTAssertEqual(EaPrivacy.normalizeScreenKey("/fz/password:/x/next", routeMode: "native", c), "/fz/password:/:redacted/next")
        XCTAssertEqual(c.redacted, 1)
        XCTAssertEqual(EaPrivacy.normalizeScreenKey("Password: /Reset", routeMode: "native"), "Password:/:redacted")
    }

    /// v9 (D62 a, b′, h): the scheme chain, the gap-P quote prefix (also for app keys, D54), and the wider D60 boundary set
    /// (by code point).
    func testD62Forms() {
        let rows: [(String, String)] = [
            ("Authorization: x mode=Bearer abc123def456", "Authorization: [REDACTED]"),
            ("Authorization=abc mode=Bearer abc123def456", "Authorization=[REDACTED]"),
            ("password=x/Bearer abc123def456", "password=[REDACTED]"),
            ("note token=x Basic dXNlcjpwYXNz end", "note token=[REDACTED] Basic [REDACTED] end"),
            ("Authorization: x mode=Bearer abc123def456 ok/token=Qzkleak", "Authorization: [REDACTED] ok/token=[REDACTED]"),
            ("password=(\"Qzkleak\")", "password=(\"[REDACTED]\")"),
            ("{\"password\": [\"Qzkleak\"]}", "{\"password\": [\"[REDACTED]\"]}"),
            ("pwd:-\"Qzkleak\"", "pwd:-\"[REDACTED]\""),
            ("password=r\"Qzkleak\"", "password=r\"[REDACTED]\""),
            ("password=b'Qzkleak'", "password=b'[REDACTED]'"),
            ("password = @\"Qzkleak\"", "password = @\"[REDACTED]\""),
            ("secret=~\"Qzk leak\" ok", "secret=~\"[REDACTED]\" ok"),
            ("mode=(\"dark\")", "mode=(\"dark\")"),
            ("mode=@\"dark\"", "mode=@\"dark\""),
            ("password=,\"next\"", "password=,\"next\""),
            ("password=abc|token = Qzkleak", "password=[REDACTED]|token = [REDACTED]"),
            ("pin=Token abc1|PASSWD = Qzkleak", "pin=[REDACTED]|PASSWD = [REDACTED]"),
            ("pwd=abc\u{1D173}api_key = Qzkleak", "pwd=[REDACTED]\u{1D173}api_key = [REDACTED]"),
            ("mode=a|b+c#d?e", "mode=a|b+c#d?e"),
        ]
        let device = Redactor()
        for (input, want) in rows {
            XCTAssertEqual(EaPrivacy.scrubText(input), want, input)
            let (props, _) = EaNormalize.cleanProps([("plan", .string(input))], allowlist: ["plan"], scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false })
            XCTAssertEqual(props["plan"]?.stringValue, want, "device step: \(input)")
        }
        for j in ["|", "+", "#", "?", "\t", "\u{1D173}", "\u{E0001}"] {
            XCTAssertFalse(EaPrivacy.scrubText("password=abc\(j)token = Qz9leak").contains("Qz9leak"), j.debugDescription)
            XCTAssertFalse(EaPrivacy.scrubText("note pwd=abc\(j)api_key = Qz9leak end").contains("Qz9leak"), j.debugDescription)
        }
        XCTAssertNil(EaPrivacy.safeLabel("Pay pwd=(\"Qzkleak\")"))
        XCTAssertNil(EaPrivacy.safeLabel("Pay {\"password\": [\"Qzkleak\"]}"))
        // App keys (D54): the same quote prefix; the quotes stay around the marker. (The spec's `favcolor=("blue1")` is
        // replaced whole before the device step: the shared D45 rule reads `favcolor=("blue1")` as one password-like
        // token, letter + digit + symbol. That is over-redaction, so a letters-only value exercises the device rule.)
        let app = Redactor(extraKeys: ["favcolor"])
        XCTAssertEqual(EaNormalize.cleanProps([("plan", .string("favcolor=(\"blue1\")"))], allowlist: ["plan"], scrub: app.scrubTextAfterShared, isSensitiveKey: { _ in false }).0["plan"]?.stringValue, "[REDACTED]")
        for (input, want) in [
            ("favcolor=(\"bluesky\")", "favcolor=(\"[REDACTED]\")"), ("favcolor=@\"bluesky\"", "favcolor=@\"[REDACTED]\""),
            ("favcolor=r'bluesky' ok", "favcolor=r'[REDACTED]' ok"), ("favcolor=([{\\\"bluesky\\\"}])", "favcolor=([{\\\"[REDACTED]\\\"}])"),
        ] {
            let (props, _) = EaNormalize.cleanProps([("plan", .string(input))], allowlist: ["plan"], scrub: app.scrubTextAfterShared, isSensitiveKey: { _ in false })
            XCTAssertEqual(props["plan"]?.stringValue, want, input)
            XCTAssertEqual(props["plan"]?.stringValue.map { app.scrubTextAfterShared($0) }, want, "stable: \(input)")
            XCTAssertFalse(EaNormalize.label("Pay \(input)", scrub: app.scrubTextAfterShared)?.contains("bluesky") ?? false, input)
        }
    }

    /// v9 (D62 b′) generated gap P, the backend's generator extended with `@ $ * ~ ! < + %` prefixes: secret names × v7
    /// separators × prefixes × quotes, on prop, sentence and label surfaces (shared and through the device step); no
    /// value survives and `scrubText` is a fixed point.
    func testGapPGenerated() {
        let names = ["password", "pwd", "token", "secret", "api_key", "pin", "otp", "refresh_token", "Authorization"]
        let seps = ["=", ": ", ":", " = ", "=>", "->", "\u{FF1D}", "&#61;"]
        let pres = ["(", "[", "{", "-", "([", "[{", "({[", "r", "u", "b", "f", "R", "B", "(r", "[u", "-b", "([",
                    "@", "$", "*", "~", "!", "<", "+", "%", "@r", "$(", "*[", "~u"]
        let quotes = ["\"", "'", "\\\""]
        let device = Redactor()
        let app = Redactor(extraKeys: ["favcolor"])
        var n = 0
        var failures: [String] = []
        for name in names {
            for sep in seps {
                for pre in pres {
                    for q in quotes {
                        let v = "Qz\(n)leakv"
                        n += 1
                        let opens = pre.filter { !"rubfRUBF-".contains($0) }.count
                        let x = "\(name)\(sep)\(pre)\(q)\(v)\(q)\(String(")]}".prefix(opens))) ok"
                        let outs: [(String, String?)] = [
                            ("prop", EaPrivacy.scrubText(x)), ("propSentence", EaPrivacy.scrubText("note \(x) end")),
                            ("label", EaPrivacy.safeLabel("Pay \(x)")),
                            ("prop sent", EaNormalize.cleanProps([("plan", .string(x))], allowlist: ["plan"], scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false }).0["plan"]?.stringValue),
                            ("label sent", EaNormalize.label("Pay \(x)", scrub: device.scrubTextAfterShared)),
                        ]
                        for (surface, out) in outs where out?.contains(v) ?? false { failures.append("\(surface) keeps \(v): \(x) -> \(out ?? "nil")") }
                        let once = EaPrivacy.scrubText(x)
                        if EaPrivacy.scrubText(once) != once { failures.append("not a fixed point: \(x)") }
                        // App keys (D54) with the same prefixes.
                        let a = "favcolor\(sep.hasPrefix(" ") || sep == "\u{FF1D}" || sep == "&#61;" || sep == "=>" || sep == "->" ? "=" : sep)\(pre)\(q)\(v)\(q) ok"
                        let sentApp = EaNormalize.cleanProps([("plan", .string(a))], allowlist: ["plan"], scrub: app.scrubTextAfterShared, isSensitiveKey: { _ in false }).0["plan"]?.stringValue
                        if sentApp?.contains(v) ?? false { failures.append("app keeps \(v): \(a) -> \(sentApp ?? "nil")") }
                    }
                }
            }
        }
        XCTAssertEqual(n, names.count * seps.count * pres.count * quotes.count)
        XCTAssertTrue(failures.isEmpty, "\(failures.count) failures:\n" + failures.prefix(20).joined(separator: "\n"))
    }

    /// v8 (D60): an unquoted value stops before the next secret pair, which is redacted on its own; a value ending in a
    /// mark before a closed quote takes that quoted string too (fail closed). Also the device step.
    func testD60Forms() {
        let text: [(String, String)] = [
            ("password=x/token=\"Qzkleak\"", "password=[REDACTED]/token=\"[REDACTED]\""),
            ("pin=1/secret=\"Qzk leak\" ok", "pin=[REDACTED]/secret=\"[REDACTED]\" ok"),
            ("token&colon;Qzk/pwd:\u{200F}'Qzk9 Leak'", "token&colon;[REDACTED]/pwd:\u{200F}'[REDACTED]'"),
            ("password=x\u{200F}token=\"Qzkleak\"", "password=[REDACTED]\u{200F}token=\"[REDACTED]\""),
            ("password:/token=\"Qzkleak\"", "password:/token=\"[REDACTED]\""),
            ("password=x/y/z ok", "password=[REDACTED] ok"),
            ("password=abc/mode=\"dark\"", "password=[REDACTED]"),
            ("password=xtoken=\"Qzkleak\"", "password=[REDACTED]"),
            ("refresh_token := Qzk9Leakpwd:\u{200F}'Qzk9 Leak'/", "refresh_token := [REDACTED]/"),
            ("password=xpwd\\u003d\"Qzkleak\" ok", "password=[REDACTED] ok"),
            ("Authorization: Bearer x/token=\"Qzkleak\"", "Authorization: [REDACTED]/token=\"[REDACTED]\""),
            ("Authorization: Bearer token=\"Qzkleak\"", "Authorization: [REDACTED]"),
            ("Bearer abc123def/token=\"Qzkleak\"", "Bearer [REDACTED]/token=\"[REDACTED]\""),
            ("Token balancepin='4821' ok", "Token [REDACTED] ok"),
            ("x//Bearer abc123def456pin='4821'/y", "x//Bearer [REDACTED]/y"),
            ("Token balance ok", "Token balance ok"),
        ]
        let device = Redactor()
        let app = Redactor(extraKeys: ["favcolor"])
        for (input, want) in text {
            let c = EaPrivacy.Counter()
            XCTAssertEqual(EaPrivacy.scrubText(input), want, input)
            XCTAssertEqual(EaPrivacy.scrubText(want, max: 256, c), want, "fixed point: \(input)")
            XCTAssertEqual(c.redacted, 0, input)
            for r in [device, app] {
                let (props, _) = EaNormalize.cleanProps([("plan", .string(input))], allowlist: ["plan"], scrub: r.scrubTextAfterShared, isSensitiveKey: { _ in false })
                XCTAssertEqual(props["plan"]?.stringValue, want, "device step: \(input)")
            }
        }
        XCTAssertNil(EaPrivacy.safeLabel("Pay password=x/token=\"Qzkleak\""))
        // Element keys: a `>` of `=>` or `->` does not end the value (D60 item 4).
        XCTAssertFalse(EaPrivacy.normalizeElementKey("id/password=>'Qzkleak'").contains("Qzkleak"))
        // The device step applies the same boundary to pairs it finds on its own (app keys): never `[REDACTED]"value"`.
        for (input, want) in [
            ("favcolor=x/token=\"Qzkleak\"", "favcolor=[REDACTED]/token=\"[REDACTED]\""),
            ("favcolor=x/favcolor=\"Qzkleak\"", "favcolor=[REDACTED]/favcolor=[REDACTED]"),
        ] {
            let out = EaNormalize.cleanProps([("plan", .string(input))], allowlist: ["plan"], scrub: app.scrubTextAfterShared, isSensitiveKey: { _ in false }).0["plan"]?.stringValue
            XCTAssertEqual(out, want, input)
            XCTAssertEqual(out.map { app.scrubTextAfterShared($0) }, out, "device step stable: \(input)")
        }
        // The device step alone on raw text (no shared rules first) leaks nothing either.
        XCTAssertFalse(app.scrubTextAfterShared("password=x/token=\"Qzkleak\"").contains("Qzkleak"))
    }

    /// v8 (D60) generated chains, the backend's generator with its fixed seed (`test/experience-unit.test.ts`): 3,000 inputs
    /// × 4 surfaces, no secret value on any surface or after a marker, on the shared result, through the device step
    /// (two Redactor configs) and as stored by the server; property values are fixed points with no new count.
    func testD60GeneratedChains() throws {
        var seed: Int32 = 0xd60
        func ushr(_ x: Int32, _ n: UInt32) -> Int32 { Int32(bitPattern: UInt32(bitPattern: x) >> n) }
        func rand() -> Double {
            seed = seed &+ 0x6d2b79f5
            var t = (seed ^ ushr(seed, 15)) &* (1 | seed)
            t = (t &+ ((t ^ ushr(t, 7)) &* (61 | t))) ^ t
            return Double(UInt32(bitPattern: t ^ ushr(t, 14))) / 4294967296
        }
        func pick(_ a: [String]) -> String { a[Int(floor(rand() * Double(a.count)))] }
        let names = ["password", "pwd", "token", "secret", "pin", "otp", "api_key", "session_id", "cvv", "pin1234", "refresh_token", "mode", "page", "Authorization"]
        let seps = ["=", ":", "==", ": ", "=\u{200F}", ":=", "=>", "&#61;", "\u{FF1D}"]
        let between = ["/", "=", ":", ">", ";", "\u{200F}", "\u{2060}", "/\u{200B}", " ", "&", ",", " and "]
        let after = try NSRegularExpression(pattern: #"(?<!["']\\?)(?:\[REDACTED\]|:redacted)\\?(?:\s|\p{Cf})*["']([^"'\s]+)"#)
        let device = Redactor()
        let app = Redactor(extraKeys: ["page"])
        var checks = 0
        var first = ""
        var failures: [String] = []
        func check(_ surface: String, _ x: String, _ out: String?, _ secrets: [String]) {
            guard let out else { return }
            if let v = secrets.first(where: { out.contains($0) }) { failures.append("\(surface) keeps \(v): \(x) -> \(out)") }
            let ns = out as NSString
            for m in after.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                let t = ns.substring(with: m.range(at: 1))
                if secrets.contains(where: { t.contains($0) }) { failures.append("\(surface) marker then value: \(x) -> \(out)") }
            }
        }
        for i in 0..<3000 {
            var secrets: [String] = []
            var x = pick(["", "note ", "x/"])
            var glued = false
            let n = 2 + Int(floor(rand() * 3))
            for j in 0..<n {
                let name = pick(names)
                let v = "Qz\(i)k\(j)leak"
                if name != "mode" && name != "page" { secrets.append(v) }
                let value = pick([v, "\"\(v)\"", "'\(v) two'", "\\\"\(v)\\\"", "Bearer \(v)9x"])
                let quoted = value.hasPrefix("\"") || value.hasPrefix("'") || value.hasPrefix("\\\"") || value.hasPrefix("\\'")
                let glue = j > 0 ? pick(quoted ? between + ["", ""] : between) : ""
                if j > 0 && glue.isEmpty { glued = true }
                x += glue + name + pick(seps) + value
            }
            if i == 0 { first = x }
            let prop = EaPrivacy.scrubText(x)
            checks += 4
            check("prop", x, prop, secrets)
            check("label", x, EaPrivacy.safeLabel("Pay \(x)"), secrets)
            // D60 is a text rule: a secret name glued to the previous value is not a pair in keys (as in v7).
            if !glued {
                check("element", x, EaPrivacy.normalizeElementKey("id/\(x)"), secrets)
                check("screen", x, EaPrivacy.normalizeScreenKey("/a/\(x)"), secrets)
                let sent = EaNormalize.elementKey("id/\(x)")
                check("element sent", x, sent, secrets)
                check("element stored", x, sent.map { EaPrivacy.normalizeElementKey($0) }, secrets)
            }
            let c = EaPrivacy.Counter()
            if EaPrivacy.scrubText(prop, max: 256, c) != prop || c.redacted != 0 { failures.append("prop not a fixed point: \(x)") }
            for r in [device, app] {
                let sent = EaNormalize.cleanProps([("plan", .string(x))], allowlist: ["plan"], scrub: r.scrubTextAfterShared, isSensitiveKey: { _ in false }).0["plan"]?.stringValue
                check("prop sent", x, sent, secrets)
                check("prop stored", x, sent.map { EaPrivacy.scrubText($0) }, secrets)
                let label = EaNormalize.label("Pay \(x)", scrub: r.scrubTextAfterShared)
                check("label sent", x, label, secrets)
                check("label stored", x, label.flatMap { EaPrivacy.safeLabel($0) }, secrets)
            }
        }
        XCTAssertEqual(checks, 12000)
        XCTAssertFalse(first.isEmpty)
        print("D60 first generated input: \(first)")
        XCTAssertTrue(failures.isEmpty, "\(failures.count) failures:\n" + failures.prefix(20).joined(separator: "\n"))
    }

    /// D58 h: digits glued to a secret name do not hide it; benign names with digits stay.
    func testDigitsGluedToSecretNames() {
        XCTAssertEqual(EaPrivacy.scrubText("pin1234=5678"), "pin[REDACTED]=[REDACTED]")
        XCTAssertEqual(EaPrivacy.scrubText("otp_1=9"), "otp_1=[REDACTED]")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("id/pin1234=5678"), "id/:redacted=:redacted")
        XCTAssertEqual(EaPrivacy.normalizeElementKey("key1:abc123"), "key1::redacted")
        for s in ["password2: x9leak", "token-３=abcxyz", "user.pin-1=4821"] { XCTAssertNotEqual(EaPrivacy.scrubText(s), s, s) }
        for s in ["v2=3", "page2=5", "id1=7", "123=456"] { XCTAssertEqual(EaPrivacy.scrubText(s), s, s) }
        let device = Redactor()
        let (props, _) = EaNormalize.cleanProps([("plan", .string("note pin1234=5678 ok"))], allowlist: ["plan"], scrub: device.scrubTextAfterShared, isSensitiveKey: { _ in false })
        XCTAssertFalse(props["plan"]?.stringValue?.contains("5678") ?? true)
    }

    func testRedactionCountsMatchTheBackend() {
        let cases: [(String, Bool)] = list("redactionCounts").map { v in
            let surface = v["surface"]!.stringValue!
            let input = v["input"]!.stringValue!
            let want = v["redactions"]!.intValue!
            let c = EaPrivacy.Counter()
            let out: String
            switch surface {
            case "elementKey": out = EaPrivacy.normalizeElementKey(input, c)
            case "screenKey": out = EaPrivacy.normalizeScreenKey(input, routeMode: nil, c)
            case "propertyValue": out = EaPrivacy.scrubText(input, max: 256, c)
            default: return ("unknown surface \(surface)", false)
            }
            return ("\(surface) \(q(input)) -> \(q(out)) counted \(c.redacted) want \(want)", c.redacted == want)
        }
        XCTAssertFalse(cases.isEmpty)
        check("redaction counts", cases)
    }

    /// D51 on every surface: the name stays, the value goes; bare names are kept; markers stay as they are.
    func testSecretPairsOnEverySurface() throws {
        XCTAssertEqual(EaNormalize.elementKey("id/password=hunter2x"), "id/password=:redacted")
        XCTAssertEqual(EaNormalize.elementKey("a[data-pin=1234]"), "a[data-pin=:redacted", "v6: the rest of the segment")
        XCTAssertEqual(EaNormalize.elementKey("id/sms.code=4821"), "id/sms.code=:redacted")
        XCTAssertEqual(EaNormalize.elementKey("id/password"), "id/password", "a bare name is kept (D45)")
        XCTAssertEqual(EaNormalize.elementKey("id/mode=dark"), "id/mode=dark")
        XCTAssertEqual(EaNormalize.elementKey("id/token=:redacted"), "id/token=:redacted")
        XCTAssertEqual(EaNormalize.screenKey("/reset/password=hunter2x"), "/reset/password=:redacted")
        XCTAssertEqual(EaNormalize.screenKey("/account/password"), "/account/password")
        XCTAssertEqual(EaPrivacy.scrubText("password=hunter2x"), "password=[REDACTED]")
        XCTAssertEqual(EaPrivacy.scrubText("token=[REDACTED]"), "token=[REDACTED]")
        XCTAssertEqual(EaPrivacy.scrubText("password=:redacted"), "password=:redacted")
        // The device redactor must not turn a marker into another marker (the value stays a backend fixed point).
        let core = Redactor()
        for v in ["password=:redacted", "pin=[REDACTED]", "token=[REDACTED]", "mode=dark", "card=visa"] {
            let (props, _) = EaNormalize.cleanProps(
                [("plan", .string(v))], allowlist: ["plan"], scrub: { core.scrubTextAfterShared($0) }, isSensitiveKey: { core.isSensitiveKey($0) })
            let out = try XCTUnwrap(props["plan"]?.stringValue)
            XCTAssertEqual(EaPrivacy.scrubText(out), out, "\(v) -> \(out) is a fixed point")
            let c = EaPrivacy.Counter()
            _ = EaPrivacy.scrubText(out, max: 256, c)
            XCTAssertEqual(c.redacted, 0, "\(v) -> \(out): the backend finds nothing to redact")
        }
        // Through the engine: tap keys and labels, screen names and props.
        let rig = EngineRig()
        rig.startActive()
        rig.engine.setScreenName("reset/password=hunter2x", mono: rig.m, wall: rig.w)
        rig.engine.track("checkout_step", props: [("plan", .string("password=hunter2x"))], mono: rig.m, wall: rig.w)
        rig.engine.interaction(
            "ui.tap", target: EaTarget(element: ["key": .string("id/password=hunter2x"), "tag": "UIButton", "label": .string("pin=4821")], x: 0.5, y: 0.5),
            props: nil, mono: rig.m, wall: rig.w)
        rig.flush()
        XCTAssertFalse(rig.wire.contains("hunter2x"))
        // Not a bare "4821": random hex ids on the wire can contain those digits by chance.
        XCTAssertFalse(rig.wire.contains("pin=4821"))
        let ev = rig.transport.events()
        XCTAssertFalse(ev.contains { JSON.encode(.object($0)).contains("=4821") })
        XCTAssertEqual(ev.first { $0["type"]?.stringValue == "screen.view" }?["screenKey"]?.stringValue, "reset/password=:redacted")
        XCTAssertEqual(ev.first { $0["type"]?.stringValue == "custom" }?["props"]?["plan"]?.stringValue, "password=[REDACTED]")
        let tap = try XCTUnwrap(ev.first { $0["type"]?.stringValue == "ui.tap" }?["element"]?.objectValue)
        XCTAssertEqual(tap["key"]?.stringValue, "id/password=:redacted")
        XCTAssertNil(tap["label"], "v6: a label carrying a secret is not sent")
        for (i, b) in rig.transport.batchList.enumerated() { ContractFixtures.write("batch-ios-ea21e-d51-\(i).json", b) }
    }
}
