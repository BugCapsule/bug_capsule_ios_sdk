import CoreGraphics
import Foundation
import XCTest

@testable import BugCapsule

/// Normalization, gestures, remote config, masked frames and the payloads
/// handed to the backend contract check (synthetic data only).
final class ExperienceModelTests: XCTestCase {
    // MARK: normalization

    func testScreenKeysNeverCarryIds() {
        XCTAssertEqual(EaNormalize.screenKey("/product/12345?ref=mail#top"), "/product/:id")
        XCTAssertEqual(EaNormalize.screenKey("order/{orderId}/receipt"), "order/:id/receipt")
        XCTAssertEqual(EaNormalize.screenKey("user/3f2b8c1e-9d4a-4c1b-8e2f-1a2b3c4d5e6f"), "user/:id")
        XCTAssertEqual(EaNormalize.screenKey("profile/someone@example.com"), "profile/:redacted", "an email is a secret token (backend)")
        XCTAssertEqual(EaNormalize.screenKey("myapp://host/cart/ord_9X2k77QqA8f3a91c2"), "/cart/:id", "an opaque token (16+ chars)")
        XCTAssertEqual(EaNormalize.screenKey("myapp://host/cart/ord_9X2k77QqA"), "/cart/ord_9X2k77QqA", "shorter: kept, as the backend does")
        XCTAssertEqual(EaNormalize.screenKey("checkout/payment"), "checkout/payment")
        XCTAssertNil(EaNormalize.screenKey("   "))
        XCTAssertEqual(EaNormalize.classScreen("Shop.CheckoutViewController<Item>"), "CheckoutViewController")
    }

    /// EA-15 X-1: secrets in route arguments never leave the device.
    func testScreenKeySegmentsCarryingSecretsAreRedacted() {
        XCTAssertEqual(EaNormalize.screenKey("checkout/4111 1111 1111 1111"), "checkout/:redacted")
        XCTAssertEqual(EaNormalize.screenKey("checkout/4111-1111-1111-1111/confirm"), "checkout/:redacted/confirm")
        XCTAssertEqual(EaNormalize.screenKey("account/hunter2-Pa55word!"), "account/:redacted")
        XCTAssertTrue(["debug/:redacted", "debug/:id"].contains(EaNormalize.screenKey("debug/CANARY-SECRET-7f3a") ?? ""))
        XCTAssertEqual(EaNormalize.screenKey("verify/otp 482913"), "verify/:redacted")
        XCTAssertEqual(EaNormalize.screenKey("reset/password=abc123"), "reset/password=:redacted", "D51: the name stays, the value goes")
        XCTAssertEqual(EaNormalize.screenKey("pay/4111%201111%201111%201111"), "pay/:redacted")
        // Ordinary routes keep their shape.
        XCTAssertEqual(EaNormalize.screenKey("summer-sale/landing"), "summer-sale/landing")
        XCTAssertEqual(EaNormalize.screenKey("checkout/step 2"), "checkout/step 2", "spaces are never rewritten to dashes (D46)")
        XCTAssertEqual(EaNormalize.screenKey("CheckoutViewController"), "CheckoutViewController")
        for raw in ["checkout/4111 1111 1111 1111", "account/hunter2-Pa55word!", "x/CANARY-SECRET-7f3a", "otp 482913"] {
            Canaries.assertAbsent(EaNormalize.screenKey(raw) ?? "", "screen key")
        }
        XCTAssertFalse(EaNormalize.isEventName("CANARY-SECRET-7f3a"))
        XCTAssertFalse(EaNormalize.isOutcomeName("password=hunter2"))
        XCTAssertEqual(EaNormalize.elementKey("id/hunter2-Pa55word!"), "id/:redacted!")
    }

    func testElementKeysAndTags() {
        XCTAssertEqual(EaNormalize.elementKey("id/checkout.pay"), "id/checkout.pay")
        XCTAssertEqual(EaNormalize.elementKey("id/cart.list>UIControl[1]"), "id/cart.list>UIControl[1]")
        XCTAssertEqual(EaNormalize.elementKey("UIView[0]>UIStackView[2]>UIButton[0]"), "UIView[0]>UIStackView[2]>UIButton[0]")
        XCTAssertEqual(EaNormalize.elementKey("id/row-48213"), "id/row-:id")
        XCTAssertEqual(EaNormalize.elementKey("id/4111111111111111"), "id/:redacted")
        XCTAssertEqual(EaNormalize.tag("_UIButtonBarButton"), "UIButtonBarButton")
        XCTAssertEqual(EaNormalize.tag("SwiftUI.Button<Text>"), "Button")
        XCTAssertNil(EaNormalize.tag("9bad"))
    }

    func testPropsDropSensitiveKeysAndScrubValues() {
        let redactor = Redactor()
        let (props, dropped) = EaNormalize.cleanProps(
            [("plan", "pro"), ("password", .string(Canaries.password)), ("otp", .string(Canaries.otp)),
             ("coupon_applied", .string("card \(Canaries.card)")), ("not_allowed", 1)],
            allowlist: ["plan", "coupon_applied", "password", "otp"], scrub: redactor.scrubText, isSensitiveKey: redactor.isSensitiveKey)
        XCTAssertEqual(props["plan"]?.stringValue, "pro")
        XCTAssertNil(props["password"])
        XCTAssertNil(props["otp"])
        XCTAssertNil(props["not_allowed"])
        XCTAssertTrue(dropped.contains("not_allowed"))
        Canaries.assertAbsent(JSON.encode(.object(props)), "props")
    }

    // MARK: gestures

    func testTapVsScrollVsSwipe() {
        let c = EaGestureClassifier()
        c.down(1, x: 100, y: 100, t: 0)
        c.move(1, x: 103, y: 102)
        XCTAssertEqual(c.up(1, x: 103, y: 102, t: 80), [.tap(x: 100, y: 100, downT: 0, upT: 80)])

        // A finger that moves 200 pt is a drag (scroll or swipe), never a tap.
        c.down(2, x: 100, y: 500, t: 1000)
        c.move(2, x: 100, y: 300)
        let drag = c.up(2, x: 100, y: 300, t: 1300)
        XCTAssertEqual(drag, [.drag(x: 100, y: 500, downT: 1000, dx: 0, dy: -200, durationMs: 300)])
        if case .drag(_, _, _, let dx, let dy, _) = drag[0] { XCTAssertEqual(EaGesture.direction(dx: dx, dy: dy), "up") }

        // Moved beyond slop but back: still not a tap.
        c.down(3, x: 100, y: 100, t: 2000)
        c.move(3, x: 150, y: 100)
        XCTAssertEqual(c.up(3, x: 101, y: 100, t: 2200), [])
    }

    func testDoubleTapLongPressAndPinch() {
        let c = EaGestureClassifier()
        _ = { c.down(1, x: 50, y: 50, t: 0) }()
        XCTAssertEqual(c.up(1, x: 50, y: 50, t: 50).count, 1)
        c.down(2, x: 52, y: 51, t: 200)
        let second = c.up(2, x: 52, y: 51, t: 240)
        XCTAssertEqual(second.count, 2)
        XCTAssertEqual(second.last, .doubleTap(x: 52, y: 51, downT: 200))
        // A third quick tap does not make another double tap.
        c.down(3, x: 52, y: 51, t: 400)
        XCTAssertEqual(c.up(3, x: 52, y: 51, t: 430).count, 1)

        c.down(4, x: 10, y: 10, t: 5000)
        XCTAssertEqual(c.up(4, x: 11, y: 10, t: 5700), [.longPress(x: 10, y: 10, downT: 5000, durationMs: 700)])

        c.down(5, x: 10, y: 10, t: 9000)
        c.down(6, x: 200, y: 200, t: 9010)
        XCTAssertEqual(c.up(5, x: 10, y: 10, t: 9100), [])
        XCTAssertEqual(c.up(6, x: 200, y: 200, t: 9100), [])
    }

    // MARK: remote config

    func testRemoteConfigKeepsExperienceBlockAndOlderCacheBytes() throws {
        let without = try RemoteCaptureConfig(json: ["enabled": true, "configTtlSeconds": 300])
        XCTAssertNil(without.experience)
        XCTAssertFalse(JSON.encode(without.json).contains("experience"), "cache of projects without the feature is unchanged")

        var j: JSONObject = ["enabled": true, "configTtlSeconds": 300]
        j["experience"] = .object(BackendConfig.experience)
        let with = try RemoteCaptureConfig(json: j)
        XCTAssertEqual(with.experience?["version"]?.intValue, 7)
        let round = try RemoteCaptureConfig(json: with.json.objectValue!)
        XCTAssertEqual(round.experience, with.experience)

        let bad = try RemoteCaptureConfig(json: ["enabled": true, "experience": "nope"])
        XCTAssertNil(bad.experience)
        XCTAssertNil(EaRemoteExperience.parse(nil))
        XCTAssertEqual(EaRemoteExperience.parse(BackendConfig.killed)?.enabled, false)
        let parsed = try XCTUnwrap(EaRemoteExperience.parse(BackendConfig.experience))
        XCTAssertTrue(parsed.enabled)
        XCTAssertEqual(parsed.backgroundTimeoutSeconds, 30)
        XCTAssertEqual(parsed.recording.fps, 2)
    }

    func testEffectiveSettingsNeverExceedTheProject() throws {
        let remote = try XCTUnwrap(EaRemoteExperience.parse(BackendConfig.with {
            BackendConfig.set(&$0, ["recording", "sampleRate"], 0.2)
            BackendConfig.set(&$0, ["capture", "elementText"], true)
        }))
        var app = BugCapsuleExperienceOptions()
        app.recordingSampleRate = 1
        app.captureElementText = false
        let e = EaEffective(remote: remote, app: app)
        XCTAssertFalse(e.recordingAllowed, "recording needs the app's opt-in")
        XCTAssertEqual(e.recordingRate, 0.2)
        XCTAssertFalse(e.elementText)
        XCTAssertTrue(e.maskAllText)
    }

    // MARK: frames

    /// A frame with a "secret" region painted bright red, masked before encoding.
    private func maskedFrame(width: Int = 120, height: Int = 240) -> (CGImage, CGRect) {
        let ctx = TestImages.context(width: width, height: height)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let secret = CGRect(x: 20, y: 40, width: 80, height: 30)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(secret)
        EaFrameImage.paintMasks([secret], in: ctx)
        return (ctx.makeImage()!, secret)
    }

    func testFractionalMaskCoversEveryDownsampledEdgePixel() throws {
        let context = TestImages.context(width: 128, height: 128)
        context.scaleBy(x: 0.32, y: 0.32)
        let secret = CGRect(x: 30.9, y: 10.2, width: 167.3, height: 80.7)
        let outer = context.convertToDeviceSpace(secret).integral.insetBy(dx: -1, dy: -1)
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(context.convertToUserSpace(outer))
        EaFrameImage.paintMasks([secret], in: context)
        let (_, _, bytes) = TestImages.pixels(try XCTUnwrap(context.makeImage()))
        XCTAssertFalse(stride(from: 0, to: bytes.count, by: 4).contains { bytes[$0] > bytes[$0 + 1] })
    }

    func testMasksArePaintedBeforeEncoding() throws {
        let (image, secret) = maskedFrame()
        let jpeg = try XCTUnwrap(EaFrameImage.jpeg(image, quality: 60))
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8])
        let decoded = try XCTUnwrap(TestImages.decodeJPEG(jpeg))
        let (w, h, px) = TestImages.pixels(decoded)
        XCTAssertEqual(w, 120)
        XCTAssertEqual(h, 240)
        // No red survives anywhere inside the masked box.
        var red = 0
        for y in Int(secret.minY) + 2..<Int(secret.maxY) - 2 {
            for x in Int(secret.minX) + 2..<Int(secret.maxX) - 2 {
                let i = ((h - 1 - y) * w + x) * 4  // CG origin bottom-left in the bitmap context
                let r = Int(px[i]), g = Int(px[i + 1])
                if r - g > 40 { red += 1 }
            }
        }
        XCTAssertEqual(red, 0)
    }

    func testEncodeStaysWithinTheFrameLimit() throws {
        // Noise compresses badly: the encoder lowers quality, then fails closed.
        let side = 480
        let ctx = TestImages.context(width: side, height: side * 2)
        var g = SystemRandomNumberGenerator()
        for y in stride(from: 0, to: side * 2, by: 2) {
            for x in stride(from: 0, to: side, by: 2) {
                ctx.setFillColor(CGColor(srgbRed: .random(in: 0...1, using: &g), green: .random(in: 0...1, using: &g), blue: .random(in: 0...1, using: &g), alpha: 1))
                ctx.fill(CGRect(x: x, y: y, width: 2, height: 2))
            }
        }
        if let (data, q) = EaFrameImage.encodeWithinLimit(ctx.makeImage()!, quality: 80) {
            XCTAssertLessThanOrEqual(data.count, Ea.maxFrameBytes)
            XCTAssertGreaterThanOrEqual(q, 30)
        }
    }

    func testSinkChunksCarryVerifiableSha() throws {
        let host = SinkHost()
        let sink = EaFrameSink(host: host, live: true)
        let (image, _) = maskedFrame()
        for i in 0..<3 { XCTAssertTrue(sink.add(image, t: i * 500)) }
        XCTAssertTrue(sink.close())
        XCTAssertEqual(host.stored.count, 1)
        let text = String(decoding: try Gzip.decompress(host.stored[0], maxBytes: 4 << 20), as: UTF8.self)
        let doc = try XCTUnwrap(try JSON.parse(text).objectValue)
        XCTAssertEqual(doc["kind"]?.stringValue, "mobile.frames")
        let data = try XCTUnwrap(doc["data"])
        // The backend recomputes sha256(JSON.stringify(data)); JSON.encode is the same serialization here.
        XCTAssertEqual(EaNormalize.sha256Hex(JSON.encode(data)), doc["sha256"]?.stringValue)
        let frames = try XCTUnwrap(data["frames"]?.arrayValue)
        XCTAssertEqual(frames.count, 3)
        XCTAssertTrue(frames.allSatisfy { $0["masked"]?.boolValue == true && $0["format"]?.stringValue == "jpeg" })
        Canaries.assertAbsent(text, "chunk")
        ContractFixtures.write("chunk-ios-frames-0.json", text)
    }

    func testPreTriggerRingOnlyUploadsAfterPromotion() throws {
        let host = SinkHost()
        let sink = EaFrameSink(host: host, live: false)
        let (image, _) = maskedFrame(width: 40, height: 80)
        for i in 0..<5 { sink.add(image, t: i * 1000) }
        sink.close()
        XCTAssertTrue(host.stored.isEmpty, "buffered frames are not stored before a trigger")
        sink.promote()
        XCTAssertEqual(host.stored.count, 1)
        sink.discard()
    }

    func testIdenticalFramesShareAFingerprint() {
        let (a, _) = maskedFrame()
        let (b, _) = maskedFrame()
        XCTAssertEqual(EaFrameImage.fingerprint(a), EaFrameImage.fingerprint(b))
        let other = TestImages.flat(width: 120, height: 240, gray: 0.1)
        XCTAssertNotEqual(EaFrameImage.fingerprint(a), EaFrameImage.fingerprint(other))
    }

    // MARK: D44 card numbers with any separator

    /// D44 (vectors of qa/ea18/scripts/routes18.mts): a card number grouped by any separator is redacted in route
    /// segments, element keys, event/outcome names and property text; separators are never rewritten into a form
    /// that keeps the number.
    func testCardNumbersWithAnySeparatorAreRedacted() {
        let groupings = [
            "4111-1111-1111-1111", "4111.1111.1111.1111", "4111+1111+1111+1111", "4111\u{2013}1111\u{2013}1111\u{2013}1111",
            "4111\u{2014}1111\u{2014}1111\u{2014}1111", "4111%C2%A01111%C2%A01111%C2%A01111", "4111  1111  1111  1111",
            "4111\u{00A0}1111\u{00A0}1111\u{00A0}1111", "4111\u{2009}1111\u{2009}1111\u{2009}1111", "4111\t1111\t1111\t1111",
            "4111%201111%201111%201111", "4111%252D1111%252D1111%252D1111", "4111111111111111", "5500 0000 0000 0004",
        ]
        for g in groupings {
            let route = EaNormalize.screenKey("/pay/\(g)")
            XCTAssertEqual(route, "/pay/:redacted", "route \(g.debugDescription)")
            XCTAssertFalse((route ?? "").contains("1111"), "no digits kept for \(g.debugDescription)")
            let element = EaNormalize.elementKey("key:pay.\(g)") ?? ""
            XCTAssertFalse(element.contains("1111") || element.contains("0000"), "element \(g.debugDescription) -> \(element)")
            XCTAssertFalse(EaNormalize.isEventName("paid \(g)"), "event name \(g.debugDescription)")
            XCTAssertFalse(EaNormalize.isOutcomeName("paid.\(g)"), "outcome name \(g.debugDescription)")
            XCTAssertTrue(EaNormalize.looksSensitiveText("card is \(g) thanks"), "text \(g.debugDescription)")
            let (props, _) = EaNormalize.cleanProps(
                [("note", .string("paid with \(g)"))], allowlist: ["note"], scrub: { $0 }, isSensitiveKey: { _ in false })
            XCTAssertEqual(props["note"]?.stringValue, "paid with [REDACTED]", "property value \(g.debugDescription) is redacted in place")
        }
        // Not cards: short or non-Luhn digit runs, ordinary names and dates stay.
        XCTAssertEqual(EaNormalize.screenKey("/token/:id"), "/token/:id")
        XCTAssertEqual(EaNormalize.screenKey("/checkout/step-2"), "/checkout/step-2")
        XCTAssertEqual(EaNormalize.elementKey("key:Checkout"), "key:Checkout")
        XCTAssertFalse(EaNormalize.containsCardNumber("1234 5678 9012 3456"), "fails Luhn")
        XCTAssertFalse(EaNormalize.containsCardNumber("order 12 of 40"))
        XCTAssertTrue(EaNormalize.isEventName("checkout_completed"))
    }

    // MARK: hangs (EA-15 I-3)

    /// The hang tracker reports how long the main thread was blocked, not the detection threshold.
    func testHangTrackerReportsMeasuredDuration() throws {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var seconds: Double?
        }
        let box = Box()
        let hung = expectation(description: "hang detected")
        let ended = expectation(description: "hang ended")
        let tracker = AppHangTracker(
            threshold: 0.2, mainThread: NativeCrashHandler.currentThreadPort, isForeground: { true },
            onHang: { _ in hung.fulfill() },
            onHangEnd: { s in
                box.lock.locked { box.seconds = s }
                ended.fulfill()
            })
        tracker.start()
        // Let the main run loop turn (as an app's does) and the watchdog settle into its ping cadence.
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        Thread.sleep(forTimeInterval: 1.5)  // the main thread is blocked
        wait(for: [hung, ended], timeout: 5)
        tracker.stop()
        let s = try XCTUnwrap(box.lock.locked { box.seconds })
        // EA-17 N-5: measured from when the block began, not from the next ping (~0.3 s short before).
        XCTAssertGreaterThanOrEqual(s, 1.5 * 0.95, "measured from the hang's start, not the 0.2 s threshold")
        XCTAssertLessThan(s, 1.5 + 0.25)
    }

    /// The hang start is the main run loop's last activity, bounded by the answered and unanswered pings.
    func testHangStartIsBoundedByPings() {
        XCTAssertEqual(AppHangTracker.hangStart(lastActivity: 10.2, lastResponse: 10.0, pinged: 10.5), 10.2)
        XCTAssertEqual(AppHangTracker.hangStart(lastActivity: 9.0, lastResponse: 10.0, pinged: 10.5), 10.0, "never before the last answered ping")
        XCTAssertEqual(AppHangTracker.hangStart(lastActivity: 11.0, lastResponse: 10.0, pinged: 10.5), 10.5, "never after the unanswered ping")
        XCTAssertEqual(AppHangTracker.hangStart(lastActivity: 0, lastResponse: 10.0, pinged: 10.5), 10.5, "no observer: the ping")
    }

    // MARK: overhead

    /// Engine cost per event and wire bytes per event (EA21-PERF lines in the test log).
    func testEngineOverhead() throws {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("feed")
        let n = 4000
        let t0 = DispatchTime.now().uptimeNanoseconds
        for i in 0..<n {
            rig.clock.advance(50)
            rig.engine.interaction(
                "ui.tap", target: EaTarget(element: ["key": .string("id/feed.item"), "tag": "UIButton", "role": "button"], x: 0.5, y: Double(i % 100) / 100),
                props: nil, mono: rig.m, wall: rig.w)
        }
        let addNs = DispatchTime.now().uptimeNanoseconds - t0
        let t1 = DispatchTime.now().uptimeNanoseconds
        rig.flush()
        let flushNs = DispatchTime.now().uptimeNanoseconds - t1
        let raw = rig.transport.batchList.reduce(0) { $0 + $1.utf8.count }
        let gz = try rig.transport.batchList.reduce(0) { $0 + (try Gzip.compress(Data($1.utf8))).count }
        let events = rig.transport.events().count
        print(String(format: "EA21-PERF engine: %.1f us/event add, %.1f us/event seal+send(fake), %d B/event raw, %d B/event gzip, %d events",
            Double(addNs) / Double(n) / 1000, Double(flushNs) / Double(events) / 1000, raw / events, gz / events, events))
        XCTAssertLessThan(Double(addNs) / Double(n), 200_000, "under 0.2 ms per event")
    }

    // MARK: contract fixtures (validated by the backend's own parsers)

    func testExportContractFixtures() throws {
        var o = recordingOptions()
        o.propertyAllowlist = nil
        let rig = EngineRig(options: o, recorder: true)
        rig.recording = true
        rig.answered = true
        rig.startActive()
        rig.screen("checkout/cart")
        rig.engine.interaction(
            "ui.tap",
            target: EaTarget(element: ["key": "id/cart.checkout", "tag": "UIButton", "role": "button", "interactive": true], x: 0.5, y: 0.9, relX: 0.4, relY: 0.6),
            props: nil, mono: rig.m, wall: rig.w)
        rig.clock.advance(400)
        rig.screen("checkout/payment")
        rig.engine.interaction(
            "ui.double_tap", target: EaTarget(element: ["key": "UIView[0]>UIImageView[0]", "tag": "UIImageView"], x: 0.3, y: 0.3),
            props: nil, mono: rig.m, wall: rig.w)
        rig.engine.interaction(
            "ui.long_press", target: EaTarget(element: ["key": "id/card.number", "tag": "UITextField", "role": "textbox"], x: 0.5, y: 0.4),
            props: ["durationMs": 700], mono: rig.m, wall: rig.w)
        rig.engine.swipe(x: 0.8, y: 0.5, direction: "left", distance: 0.4, mono: rig.m, wall: rig.w)
        rig.engine.scroll(maxDepth: 0.75, view: ["w": 393, "h": 852, "dpr": 3.0, "orientation": "portrait", "scrollY": 900, "docH": 2400], mono: rig.m, wall: rig.w)
        rig.engine.track("coupon_applied", props: [("plan", "pro"), ("amount", 49.5), ("password", .string(Canaries.password))], mono: rig.m, wall: rig.w)
        rig.engine.error(
            eventId: "11111111-2222-4333-8444-555555555555", traceId: "0af7651916cd43dd8448eb211c80319c", capsuleId: nil,
            handled: true, kind: "exception", mono: rig.m, wall: rig.w)
        rig.engine.freeze(durationMs: 2000, kind: "hang", mono: rig.m, wall: rig.w)
        rig.engine.onBackground(mono: rig.m, wall: rig.w)
        rig.clock.advance(15_000)
        rig.engine.onForeground(mono: rig.m, wall: rig.w)
        rig.engine.outcome("checkout_completed", status: .success, props: [("step", 3)], mono: rig.m, wall: rig.w)
        rig.engine.identify("synthetic-user-1", mono: rig.m, wall: rig.w)
        rig.screen("checkout/cart", kind: "pop")
        rig.recorders[0].emit()
        rig.flush()
        rig.engine.reset(mono: rig.m, wall: rig.w)
        rig.flush()
        XCTAssertGreaterThanOrEqual(rig.transport.batchList.count, 3)
        Canaries.assertAbsent(rig.wire, "contract payloads")
        for (i, b) in rig.transport.batchList.enumerated() { ContractFixtures.write("batch-ios-engine-\(i).json", b) }
        for (i, c) in rig.transport.chunkList.enumerated() { ContractFixtures.write("chunk-ios-engine-\(i).json", c) }

        // Negative fixtures: the backend must refuse them.
        var doc = try XCTUnwrap(rig.transport.docs().first)
        doc["platform"] = "plan9"
        ContractFixtures.write("reject-batch-platform.json", JSON.encode(.object(doc)))
        var unmasked = try XCTUnwrap(try JSON.parse(rig.transport.chunkList[0]).objectValue)
        var data = unmasked["data"]!.objectValue!
        var frames = data["frames"]!.arrayValue!
        var f = frames[0].objectValue!
        f["masked"] = false
        frames[0] = .object(f)
        data["frames"] = .array(frames)
        unmasked["data"] = .object(data)
        ContractFixtures.write("reject-chunk-unmasked.json", JSON.encode(.object(unmasked)))
    }
}

/// Recorder host for sink tests.
final class SinkHost: EaRecorderHost, @unchecked Sendable {
    let maskAllText = true
    let quality = 60
    let fps = 2.0
    let bufferMs = 30_000
    let sessionId = "0f8fad5b-d9cb-469f-a165-70867728950f"
    private(set) var stored: [Data] = []
    private var next = 0
    func t(_ mono: Int) -> Int { mono }
    func screenVisitId() -> String? { "2c1f1c4e-8a7e-4d0e-9b1a-3f5e6d7c8b9a" }
    func nextChunkIndex() -> Int {
        defer { next += 1 }
        return next
    }
    func store(_ gzipped: Data, chunkIndex: Int) -> Bool {
        stored.append(gzipped)
        return true
    }
    func active() -> Bool { true }
    func log(_ message: String) {}
}
