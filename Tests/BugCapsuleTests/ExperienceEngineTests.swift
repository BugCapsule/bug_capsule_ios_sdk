import Foundation
import XCTest

@testable import BugCapsule

/// The Experience Analytics engine with fakes (synthetic data only).
final class ExperienceEngineTests: XCTestCase {
    private func recordingOn(_ rate: Double = 1) -> JSONObject {
        BackendConfig.with { BackendConfig.set(&$0, ["recording", "sampleRate"], .double(rate)) }
    }

    // MARK: off by default, consent, collection

    /// D70 a: the published snapshot is safe to read from any thread while the engine works. Four reader threads
    /// read `state`, `capturing`, `effective`, `screen`, `stats` and `snapshot` while one thread tracks, taps and
    /// changes screens; every read is a value the engine published (a known screen, monotonic counts), and the
    /// snapshot after the last write matches the engine's own state. (Also run under the thread sanitizer.)
    func testSnapshotReadsAreSafeFromAnyThreadD70() {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("home")
        let e = rig.engine!
        let screens: Set<String> = ["home", "cart", "checkout", "done"]
        final class Bad: @unchecked Sendable {
            private let l = NSLock()
            private var _items: [String] = []
            func add(_ s: String) { l.withLock { _items.append(s) } }
            var items: [String] { l.withLock { _items } }
        }
        let bad = Bad()
        let group = DispatchGroup()
        final class Flag: @unchecked Sendable {
            private let l = NSLock()
            private var _on = true
            var on: Bool { l.withLock { _on } }
            func off() { l.withLock { _on = false } }
        }
        let flag = Flag()
        for _ in 0..<4 {
            group.enter()
            Thread.detachNewThread {
                var lastRecorded = 0
                while flag.on {
                    let snap = e.snapshot
                    if let k = e.screen?.key, !screens.contains(k) { bad.add("screen \(k)") }
                    if snap.stats.recorded < lastRecorded { bad.add("recorded went back \(snap.stats.recorded) < \(lastRecorded)") }
                    lastRecorded = snap.stats.recorded
                    if e.capturing != (e.state == .active || e.state == .pending) && e.state == snap.state { bad.add("capturing") }
                    _ = e.effective?.elementText
                    _ = e.stats.dropped
                }
                group.leave()
            }
        }
        for i in 0..<2_000 {
            e.track("qa_snap", props: [("step", .int(i))], mono: rig.m, wall: rig.w)
            if i % 7 == 0 { rig.tap() }
            if i % 50 == 0 { rig.screen(["cart", "checkout", "done", "home"][(i / 50) % 4]) }
        }
        flag.off()
        group.wait()
        XCTAssertEqual(bad.items, [])
        XCTAssertEqual(e.snapshot.state, .active)
        XCTAssertEqual(e.snapshot.screen?.key, "home")  // i = 1,950: (1950 / 50) % 4 = 3
        XCTAssertGreaterThanOrEqual(e.stats.recorded, 2_000)
    }

    /// D70 a: the store's cached record counts (read by `status` on the main thread) always equal the files on
    /// disk after enqueue, eviction, expiry, delete and purge.
    func testStoreCountsMatchTheQueueD70() {
        let dir = tempDirectory()
        final class Clock: @unchecked Sendable { var t = 1_700_000_000_000 }
        let clk = Clock()
        let store = ExperienceStore(root: dir, now: { clk.t })
        let limits = EaQueueLimits(maxCount: 3, maxBytes: 1 << 20, maxAgeMs: 60_000)
        func check(_ line: UInt = #line) {
            for k in EaQueueKind.allCases {
                let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent(k == .batch ? "batches" : "chunks").path)) ?? []
                XCTAssertEqual(store.count(k), files.count, "\(k)", line: line)
                XCTAssertEqual(store.count(k), store.list(k).count, "\(k)", line: line)
            }
        }
        let sid = "6f2d3b1e-9a4c-4c1e-8e7a-2b5d9c0f1a3e"
        check()
        for _ in 0..<5 { store.enqueue(.batch, sessionId: sid, bytes: Data("{}".utf8), limits: limits); check() }
        XCTAssertEqual(store.count(.batch), 3)
        store.enqueue(.chunk, sessionId: sid, bytes: Data("c".utf8), limits: limits)
        check()
        store.delete(store.list(.batch)[0]); check()
        let gone = store.list(.batch)[0]
        store.delete(gone); store.delete(gone); check()
        clk.t += 120_000
        _ = store.expire(.batch, limits); check()
        XCTAssertEqual(store.count(.batch), 0)
        store.purge(); check()
        XCTAssertEqual(store.count(.chunk), 0)
        // A new store on the same directory starts from the files there.
        store.enqueue(.chunk, sessionId: sid, bytes: Data("c".utf8), limits: limits)
        XCTAssertEqual(ExperienceStore(root: dir, now: { clk.t }).count(.chunk), 1)
    }

    func testNothingHappensUntilConsentAndConfig() {
        let rig = EngineRig()
        rig.analytics = false
        rig.startActive()
        XCTAssertEqual(rig.engine.state, .consentRequired)
        rig.screen("checkout")
        rig.tap()
        rig.flush()
        XCTAssertTrue(rig.transport.batchList.isEmpty)
        XCTAssertEqual(rig.engine.queued().0, 0)

        let noBackend = EngineRig()
        noBackend.engine.start()
        noBackend.scheduler.drain()
        XCTAssertEqual(noBackend.engine.state, .notConfigured)

        // Older backends (no `experience` block) and projects with the feature off: off.
        let older = EngineRig()
        older.startActive(JSONObject())
        XCTAssertEqual(older.engine.state, .disabled)
        older.flush()
        XCTAssertTrue(older.transport.batchList.isEmpty)
    }

    func testActiveSessionSendsValidShape() throws {
        let rig = EngineRig()
        rig.startActive()
        XCTAssertEqual(rig.engine.state, .active)
        rig.screen("checkout/cart")
        rig.tap()
        rig.flush()
        let docs = rig.transport.docs()
        XCTAssertFalse(docs.isEmpty)
        let d = try XCTUnwrap(docs.first)
        XCTAssertEqual(d["platform"]?.stringValue, "ios")
        XCTAssertEqual(d["schema"]?.intValue, 1)
        XCTAssertGreaterThan(d["sentAt"]?.intValue ?? 0, 0)
        XCTAssertEqual(d["session"]?["consent"]?["analytics"]?.stringValue, "granted")
        XCTAssertEqual(d["session"]?["monitoringSid"]?.stringValue, rig.host.sid)
        XCTAssertNil(d["session"]?["userId"])
        XCTAssertEqual(rig.transport.types(), ["session.start", "screen.view", "ui.tap"])
        let tap = rig.transport.events()[2]
        XCTAssertEqual(tap["screenKey"]?.stringValue, "checkout/cart")
        XCTAssertNotNil(tap["screenVisitId"]?.stringValue)
        XCTAssertNotNil(tap["layoutRev"]?.stringValue)
        XCTAssertEqual(tap["element"]?["key"]?.stringValue, "id/checkout.pay")
    }

    func testWithdrawingAnalyticsConsentPurgesEverything() {
        let rig = EngineRig(options: recordingOptions(), recorder: true)
        rig.recording = true
        rig.answered = true
        rig.transport.batchAnswers = [.retry("HTTP 503", retryAfterMs: nil)]
        rig.startActive(recordingOn())
        rig.screen("checkout")
        rig.tap()
        rig.flush()
        XCTAssertGreaterThan(rig.engine.queued().0, 0)
        rig.analytics = false
        rig.engine.onAnalyticsConsentWithdrawn()
        XCTAssertEqual(rig.engine.state, .consentRequired)
        XCTAssertEqual(rig.engine.queued().0, 0)
        XCTAssertEqual(rig.engine.queued().1, 0)
        XCTAssertNil(rig.engine.session)
        XCTAssertEqual(rig.recorders.count, 1)
        XCTAssertTrue(rig.recorders.allSatisfy(\.stopped))
        // Nothing more is sent after a retry window passes.
        let before = rig.transport.batchList.count
        rig.scheduler.advance(120_000)
        XCTAssertEqual(rig.transport.batchList.count, before)
    }

    /// EA-15 X-2: the pseudonymous device id does not survive a withdrawal.
    func testWithdrawalDeletesTheAnonymousId() {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("home")
        rig.flush()
        let first = rig.transport.docs().first?["session"]?["anonymousId"]?.stringValue
        XCTAssertNotNil(rig.store.get(ExperienceEngine.anonKey))
        rig.analytics = false
        rig.engine.onAnalyticsConsentWithdrawn()
        XCTAssertNil(rig.store.get(ExperienceEngine.anonKey))
        rig.analytics = true
        rig.engine.evaluate()
        rig.screen("home")
        rig.flush()
        let second = rig.transport.docs().last?["session"]?["anonymousId"]?.stringValue
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first, second, "re-consent starts a new pseudonymous id")

        rig.host.collectingValue = false
        rig.engine.onCollectionDisabled()
        XCTAssertNil(rig.store.get(ExperienceEngine.anonKey))
    }

    /// EA-15 X-1 end to end: route arguments carrying secrets are absent from every batch.
    func testSecretsInScreenNamesNeverReachTheWire() {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("checkout/4111 1111 1111 1111")
        rig.screen("account/hunter2-Pa55word!")
        rig.engine.setScreenName("verify/otp 482913", mono: rig.m, wall: rig.w)
        rig.engine.track("CANARY-SECRET-7f3a", props: nil, mono: rig.m, wall: rig.w)
        rig.engine.track(
            "checkout_step",
            props: [("plan", .string(Canaries.secret)), ("step", "pw hunter2-Pa55word!"), ("coupon_applied", .string(Canaries.card)), ("amount", "otp 482913")],
            mono: rig.m, wall: rig.w)
        rig.engine.interaction(
            "ui.tap", target: EaTarget(element: ["key": "id/pay", "label": "Pay 4111-1111-1111-1111"], x: 0.5, y: 0.5), props: nil,
            mono: rig.m, wall: rig.w)
        rig.flush()
        XCTAssertFalse(rig.wire.contains("4111-1111-1111-1111"))
        Canaries.assertAbsent(rig.wire, "batches")
        let keys = rig.transport.events().compactMap { $0["screenKey"]?.stringValue }
        XCTAssertTrue(keys.contains("checkout/:redacted"))
        XCTAssertTrue(keys.contains("account/:redacted"))
    }

    func testWithdrawingRecordingConsentKeepsAnalytics() {
        let rig = EngineRig(options: recordingOptions(), recorder: true)
        rig.recording = true
        rig.answered = true
        rig.startActive(recordingOn())
        rig.screen("checkout")
        XCTAssertEqual(rig.recorders.first?.started, true)
        rig.transport.chunkAnswers = [.retry("HTTP 503", retryAfterMs: nil)]
        rig.recorders[0].emit()
        rig.flush()
        rig.recording = false
        rig.engine.onRecordingConsentWithdrawn()
        XCTAssertEqual(rig.engine.state, .active)
        XCTAssertEqual(rig.engine.queued().1, 0)
        XCTAssertTrue(rig.recorders[0].stopped)
        rig.tap()
        rig.flush()
        let last = rig.transport.docs().last
        XCTAssertEqual(last?["session"]?["sampling"]?["recording"]?["state"]?.stringValue, "consent_denied")
        XCTAssertEqual(last?["session"]?["consent"]?["recording"]?.stringValue, "denied")
    }

    func testCollectionOffPurges() {
        let rig = EngineRig()
        rig.transport.batchAnswers = [.retry("HTTP 503", retryAfterMs: nil)]
        rig.startActive()
        rig.screen("home")
        rig.flush()
        XCTAssertGreaterThan(rig.engine.queued().0, 0)
        rig.host.collectingValue = false
        rig.engine.onCollectionDisabled()
        XCTAssertEqual(rig.engine.state, .collectionDisabled)
        XCTAssertEqual(rig.engine.queued().0, 0)
        rig.engine.evaluate()
        XCTAssertEqual(rig.engine.state, .collectionDisabled)
    }

    // MARK: kill switch and refusal

    func testKillSwitchFormsStopAndPurge() {
        // 1. Remote experience block `enabled:false, reason:kill_switch`.
        let a = EngineRig()
        a.transport.batchAnswers = [.retry("HTTP 503", retryAfterMs: nil)]
        a.startActive()
        a.screen("home")
        a.flush()
        XCTAssertGreaterThan(a.engine.queued().0, 0)
        a.host.setRemote(BackendConfig.killed)
        a.engine.evaluate()
        XCTAssertEqual(a.engine.state, .disabled)
        XCTAssertEqual(a.engine.queued().0, 0)

        // 2. The project's global kill switch (config enabled:false).
        let b = EngineRig()
        b.startActive()
        b.host.setRemote(BackendConfig.experience, enabled: false)
        b.engine.evaluate()
        XCTAssertEqual(b.engine.state, .disabled)

        // 3. 403 capture_disabled from the ingest endpoint: purge, refresh config.
        let c = EngineRig()
        c.transport.batchAnswers = [.disabled("capture_disabled")]
        c.startActive()
        c.screen("home")
        c.flush()
        XCTAssertEqual(c.engine.state, .disabled)
        XCTAssertEqual(c.engine.queued().0, 0)
        XCTAssertEqual(c.host.refreshes, 1)
        // Stays off for this process even when the config still says on.
        c.engine.evaluate()
        XCTAssertEqual(c.engine.state, .disabled)
    }

    func testOlderBackend404KeepsQueue() {
        let rig = EngineRig()
        rig.transport.batchAnswers = [.unsupported("HTTP 404")]
        rig.startActive()
        rig.screen("home")
        rig.flush()
        XCTAssertEqual(rig.engine.state, .unsupported)
        XCTAssertGreaterThan(rig.engine.queued().0, 0)
    }

    func testStaleCachedConfigFailsClosed() {
        let rig = EngineRig()
        rig.host.setRemote(BackendConfig.experience, fresh: false)
        rig.engine.start()
        rig.scheduler.drain()
        XCTAssertEqual(rig.engine.state, .pending)
        rig.screen("home")
        rig.flush()
        XCTAssertTrue(rig.transport.batchList.isEmpty)
        // The fetch lands: the held events go out in the session.
        rig.host.setRemote(BackendConfig.experience)
        rig.engine.evaluate()
        rig.flush()
        XCTAssertEqual(rig.transport.types(), ["session.start", "screen.view"])
    }

    // MARK: transport

    func testBackoffWithJitterAndRetryAfter() {
        let rig = EngineRig()
        rig.randoms = [0.5, 0.5, 0.5]
        rig.transport.batchAnswers = [.retry("HTTP 503", retryAfterMs: nil), .retry("HTTP 429", retryAfterMs: 30_000)]
        rig.startActive()
        XCTAssertEqual(rig.transport.batchList.count, 1)
        XCTAssertEqual(rig.engine.backoffMs(.batch), 2_000)
        rig.scheduler.advance(2_000)
        XCTAssertEqual(rig.transport.batchList.count, 2)
        XCTAssertEqual(rig.engine.backoffMs(.batch), 30_000)
        rig.scheduler.advance(30_000)
        XCTAssertEqual(rig.transport.batchList.count, 3)
        XCTAssertEqual(rig.engine.queued().0, 0)
    }

    func testQueueIsBoundedAndCarriesDropped() {
        var o = BugCapsuleExperienceOptions()
        o.queueMaxBatches = 3
        let rig = EngineRig(options: o)
        rig.transport.batchAnswers = Array(repeating: .retry("HTTP 503", retryAfterMs: nil), count: 50)
        rig.startActive()
        rig.screen("feed")
        for i in 0..<5 {
            rig.engine.track("feed_item_seen", props: [("step", .int(i))], mono: rig.m, wall: rig.w)
            rig.engine.sealSync()
        }
        XCTAssertLessThanOrEqual(rig.engine.queued().0, 3)
        rig.transport.batchAnswers = []
        rig.scheduler.advance(10 * 60_000)
        let dropped = rig.transport.docs().compactMap { $0["dropped"]?.intValue }.reduce(0, +)
        XCTAssertGreaterThan(dropped, 0)
    }

    func testQueueTTLExpiresOldBatches() {
        var o = BugCapsuleExperienceOptions()
        o.queueMaxAge = 60
        let rig = EngineRig(options: o)
        rig.transport.batchAnswers = [.retry("HTTP 503", retryAfterMs: nil)]
        rig.startActive()
        XCTAssertEqual(rig.engine.queued().0, 1)
        rig.clock.advance(61_000)
        rig.transport.batchAnswers = []
        rig.engine.flushNow()
        XCTAssertEqual(rig.engine.queued().0, 0)
        XCTAssertEqual(rig.transport.batchList.count, 1, "the expired batch is never sent")
    }

    // MARK: identity

    func testIdentifyIsForwardOnlyAndAccountSwitchSplits() throws {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("login")
        rig.tap("id/login.submit")
        rig.engine.identify("user-a", mono: rig.m, wall: rig.w)
        rig.tap("id/home.open")
        rig.flush()
        let docs = rig.transport.docs()
        let preLogin = docs.filter { d in (d["events"]?.arrayValue ?? []).contains { $0["element"]?["key"]?.stringValue == "id/login.submit" } }
        XCTAssertFalse(preLogin.isEmpty)
        XCTAssertTrue(preLogin.allSatisfy { $0["session"]?["userId"] == nil }, "pre-login events are never linked")
        let post = try XCTUnwrap(docs.last)
        XCTAssertEqual(post["session"]?["userId"]?.stringValue, "user-a")
        let firstSession = post["session"]?["id"]?.stringValue
        let firstAnon = post["session"]?["anonymousId"]?.stringValue

        rig.engine.identify("user-b", mono: rig.m, wall: rig.w)
        rig.tap("id/home.open")
        rig.flush()
        let after = try XCTUnwrap(rig.transport.docs().last)
        XCTAssertNotEqual(after["session"]?["id"]?.stringValue, firstSession)
        XCTAssertNotEqual(after["session"]?["anonymousId"]?.stringValue, firstAnon)
        XCTAssertEqual(after["session"]?["userId"]?.stringValue, "user-b")
        XCTAssertNil(after["session"]?["continuationOf"], "an account switch never links sessions")
        // The previous session ended with reason reset and kept user-a only.
        let ends = rig.transport.docs().filter { d in
            (d["events"]?.arrayValue ?? []).contains { $0["type"]?.stringValue == "session.end" }
        }
        XCTAssertEqual(ends.first?["session"]?["id"]?.stringValue, firstSession)
        XCTAssertFalse(rig.wire.contains(#""userId":"user-b""#) && ends.first.map { JSON.encode(.object($0)).contains("user-b") } == true)
    }

    /// D39: identify while the config is pending never stamps earlier buffered events; identity.identify is emitted.
    func testIdentifyWhilePendingIsForwardOnly() throws {
        let rig = EngineRig()
        rig.host.setRemote(BackendConfig.experience, fresh: false)
        rig.engine.start()
        rig.scheduler.drain()
        XCTAssertEqual(rig.engine.state, .pending)
        rig.screen("catalog")
        rig.engine.track("pre_login_browse", props: nil, mono: rig.m, wall: rig.w)
        rig.engine.identify("user-a", mono: rig.m, wall: rig.w)
        rig.engine.track("post_login", props: nil, mono: rig.m, wall: rig.w)
        rig.host.setRemote(BackendConfig.experience)
        rig.engine.evaluate()
        rig.flush()
        var stamped: [String] = []
        var unstamped: [String] = []
        for d in rig.transport.docs() {
            let names = (d["events"]?.arrayValue ?? []).map { e in e["props"]?["name"]?.stringValue ?? e["type"]?.stringValue ?? "" }
            if d["session"]?["userId"]?.stringValue == "user-a" { stamped += names } else { unstamped += names }
        }
        XCTAssertTrue(unstamped.contains("pre_login_browse"))
        XCTAssertTrue(unstamped.contains("screen.view"))
        XCTAssertTrue(unstamped.contains("session.start"))
        XCTAssertFalse(stamped.contains("pre_login_browse"))
        XCTAssertTrue(stamped.contains("post_login"))
        XCTAssertTrue(rig.transport.types().contains("identity.identify"))
    }

    /// EA-17 N-1: reset while the config is pending drops everything the previous user did (counted in
    /// `dropped`) and rotates the device id; nothing of user A lands in user B's session.
    func testResetWhilePendingDropsPreviousUsersBufferedEvents() throws {
        let rig = EngineRig()
        rig.host.setRemote(BackendConfig.experience, fresh: false)
        rig.engine.start()
        rig.scheduler.drain()
        XCTAssertEqual(rig.engine.state, .pending)
        rig.screen("account/private")
        rig.engine.track("user_a_private", props: [("plan", .string("gold"))], mono: rig.m, wall: rig.w)
        rig.engine.identify("user-a", mono: rig.m, wall: rig.w)
        rig.engine.track("user_a_after_login", props: nil, mono: rig.m, wall: rig.w)
        let droppedBefore = rig.engine.stats.dropped
        rig.engine.reset(mono: rig.m, wall: rig.w)
        XCTAssertGreaterThanOrEqual(rig.engine.stats.dropped - droppedBefore, 4, "screen, two tracks and identify are dropped")
        rig.engine.track("user_b_browse", props: nil, mono: rig.m, wall: rig.w)
        rig.engine.identify("user-b", mono: rig.m, wall: rig.w)
        rig.engine.track("user_b_checkout", props: nil, mono: rig.m, wall: rig.w)
        rig.host.setRemote(BackendConfig.experience)
        rig.engine.evaluate()
        rig.flush()
        let wire = rig.wire
        for leaked in ["user_a_private", "user_a_after_login", "user-a", "account/private", "gold"] {
            XCTAssertFalse(wire.contains(leaked), "\(leaked) must not reach the next user's session")
        }
        XCTAssertTrue(wire.contains("user_b_browse"))
        XCTAssertTrue(wire.contains("user_b_checkout"))
        let docs = rig.transport.docs()
        XCTAssertEqual(Set(docs.compactMap { $0["session"]?["anonymousId"]?.stringValue }).count, 1)
        let reported = docs.compactMap { $0["dropped"]?.intValue }.reduce(0, +)
        XCTAssertGreaterThanOrEqual(reported, 4, "the drop is reported in the batch's dropped count")
    }

    /// EA-17 N-1: the device id rotates on a pending reset.
    func testResetWhilePendingRotatesDeviceId() throws {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("home")
        rig.flush()
        let before = try XCTUnwrap(rig.transport.docs().first?["session"]?["anonymousId"]?.stringValue)
        let rig2 = EngineRig(dir: rig.dir)
        rig2.host.setRemote(BackendConfig.experience, fresh: false)
        rig2.engine.start()
        rig2.scheduler.drain()
        XCTAssertEqual(rig2.engine.state, .pending)
        rig2.tap()
        rig2.engine.reset(mono: rig2.m, wall: rig2.w)
        rig2.host.setRemote(BackendConfig.experience)
        rig2.engine.evaluate()
        rig2.screen("home")
        rig2.flush()
        XCTAssertNotEqual(rig2.transport.docs().last?["session"]?["anonymousId"]?.stringValue, before)
    }

    /// D39: identify before anything is captured applies when a session starts, with its event, forward only.
    func testIdentifyBeforeConsentAppliesForwardWithEvent() throws {
        let rig = EngineRig()
        rig.analytics = false
        rig.startActive()
        rig.engine.identify("user-a", mono: rig.m, wall: rig.w)
        rig.analytics = true
        rig.engine.evaluate()
        rig.screen("home")
        rig.flush()
        let docs = rig.transport.docs()
        let start = try XCTUnwrap(docs.first { d in (d["events"]?.arrayValue ?? []).contains { $0["type"]?.stringValue == "session.start" } })
        XCTAssertNil(start["session"]?["userId"])
        XCTAssertTrue(rig.transport.types().contains("identity.identify"))
        XCTAssertEqual(docs.last?["session"]?["userId"]?.stringValue, "user-a")
    }

    /// D41: HTTP status semantics shared by the SDKs.
    func testHTTPStatusSemantics() {
        func c(_ status: Int, _ json: JSONObject? = nil, _ ra: Int? = nil) -> EaSendResult {
            EaSendResult.classify(status: status, json: json, retryAfterMs: ra)
        }
        if case .retry = c(401) {} else { XCTFail("401 retries (a credential may rotate)") }
        if case .disabled = c(403, ["code": "capture_disabled"]) {} else { XCTFail("403 stops and purges") }
        if case .unsupported = c(404) {} else { XCTFail("404 keeps the queue") }
        if case .rejected = c(413) {} else { XCTFail("413 drops the batch") }
        if case .rejected = c(422) {} else { XCTFail("422 drops the batch") }
        XCTAssertEqual(c(507), .rejected("quota_exceeded"), "507 ends the recording")
        XCTAssertEqual(c(503, nil, 5_000), .retry("HTTP 503", retryAfterMs: 5_000))
        XCTAssertEqual(c(429, ["code": "rate_limited"], 60_000), .retry("rate_limited", retryAfterMs: 60_000))
        XCTAssertEqual(c(500), .retry("HTTP 500", retryAfterMs: nil))
    }

    /// EA-17 N-6: Retry-After as delay-seconds or as an HTTP-date, clamped to one day.
    func testRetryAfterParsesSecondsAndHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_445_412_400)  // Wed, 21 Oct 2015 07:26:40 GMT
        XCTAssertEqual(EaSendResult.retryAfterMs("120", now: now), 120_000)
        XCTAssertEqual(EaSendResult.retryAfterMs(" 0 ", now: now), 0)
        XCTAssertEqual(EaSendResult.retryAfterMs("999999", now: now), 86_400_000)
        XCTAssertEqual(EaSendResult.retryAfterMs("Wed, 21 Oct 2015 07:28:00 GMT", now: now), 80_000, "IMF-fixdate")
        XCTAssertEqual(EaSendResult.retryAfterMs("Wednesday, 21-Oct-15 07:28:00 GMT", now: now), 80_000, "RFC 850")
        XCTAssertEqual(EaSendResult.retryAfterMs("Wed Oct 21 07:28:00 2015", now: now), 80_000, "asctime")
        XCTAssertEqual(EaSendResult.retryAfterMs("Tue, 20 Oct 2015 07:28:00 GMT", now: now), 0, "a past date retries now")
        XCTAssertEqual(EaSendResult.retryAfterMs("Fri, 20 Nov 2015 07:28:00 GMT", now: now), 86_400_000, "capped at a day")
        XCTAssertNil(EaSendResult.retryAfterMs("soon", now: now))
        XCTAssertNil(EaSendResult.retryAfterMs(nil, now: now))
        XCTAssertNil(EaSendResult.retryAfterMs("", now: now))
    }

    func testRejectedBatchIsDroppedAnd507EndsRecording() {
        let rig = EngineRig(options: recordingOptions(), recorder: true)
        rig.recording = true
        rig.answered = true
        rig.transport.batchAnswers = [.ok(["accepted": 1, "session": ["recording": "continue"]]), EaSendResult.classify(status: 422, json: ["code": "invalid"], retryAfterMs: nil)]
        rig.startActive(BackendConfig.with { BackendConfig.set(&$0, ["recording", "sampleRate"], 1.0) })
        rig.screen("checkout")
        rig.flush()
        XCTAssertEqual(rig.engine.queued().0, 0, "a 422 batch is dropped, not retried")
        rig.transport.chunkAnswers = [EaSendResult.classify(status: 507, json: nil, retryAfterMs: 3_600_000)]
        rig.recorders[0].emit()
        rig.flush()
        XCTAssertTrue(rig.recorders[0].stopped)
        XCTAssertEqual(rig.engine.queued().1, 0)
        rig.tap()
        rig.flush()
        XCTAssertNotEqual(rig.transport.docs().last?["session"]?["sampling"]?["recording"]?["state"]?.stringValue, "recording")
    }

    func testIdentityOffNeverSendsUserId() {
        let rig = EngineRig()
        rig.startActive(BackendConfig.with { BackendConfig.set(&$0, ["identity", "enabled"], false) })
        rig.screen("home")
        rig.engine.identify("user-a", mono: rig.m, wall: rig.w)
        rig.tap()
        rig.flush()
        XCTAssertFalse(rig.wire.contains("user-a"))
    }

    func testResetRotatesAnonymousIdAndSession() {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("home")
        rig.flush()
        let anon = rig.transport.docs().first?["session"]?["anonymousId"]?.stringValue
        rig.engine.reset(mono: rig.m, wall: rig.w)
        rig.tap()
        rig.flush()
        let last = rig.transport.docs().last
        XCTAssertNotEqual(last?["session"]?["anonymousId"]?.stringValue, anon)
        XCTAssertTrue(rig.transport.types().contains("identity.reset"))
    }

    // MARK: lifecycle

    func testShortBackgroundKeepsSessionLongOneContinues() throws {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("checkout/payment")
        rig.engine.onBackground(mono: rig.m, wall: rig.w)
        rig.clock.advance(20_000)  // an external payment app, back within 30 s
        rig.engine.onForeground(mono: rig.m, wall: rig.w)
        rig.tap()
        rig.flush()
        let ids = Set(rig.transport.docs().compactMap { $0["session"]?["id"]?.stringValue })
        XCTAssertEqual(ids.count, 1)

        rig.engine.onBackground(mono: rig.m, wall: rig.w)
        rig.clock.advance(45_000)
        rig.engine.onForeground(mono: rig.m, wall: rig.w)
        rig.tap()
        rig.flush()
        let last = try XCTUnwrap(rig.transport.docs().last)
        XCTAssertEqual(last["session"]?["continuationOf"]?.stringValue, ids.first)
        let end = rig.transport.events().first { $0["type"]?.stringValue == "session.end" }
        XCTAssertEqual(end?["props"]?["reason"]?.stringValue, "background")
    }

    func testRelaunchWithinTimeoutResumesAndOrphanIsClosed() {
        let dir = tempDirectory()
        let a = EngineRig(dir: dir)
        a.startActive()
        a.screen("home")
        a.engine.onBackground(mono: a.m, wall: a.w)
        a.scheduler.drain()
        let first = a.engine.session?.id
        a.engine.dispose()

        // Relaunch 10 s later (same device boot): same session.
        let b = EngineRig(dir: dir)
        b.clock.advance(a.clock.wall() - b.clock.wall() + 10_000)
        b.startActive()
        XCTAssertEqual(b.engine.session?.id, first)
        b.engine.onBackground(mono: b.m, wall: b.w)
        b.engine.dispose()

        // Relaunch 10 min later: a new session, the old one is ended.
        let c = EngineRig(dir: dir)
        c.clock.advance(b.clock.wall() - c.clock.wall() + 600_000)
        c.startActive()
        XCTAssertNotEqual(c.engine.session?.id, first)
        c.flush()
        let end = c.transport.docs().first { d in
            d["session"]?["id"]?.stringValue == first
                && (d["events"]?.arrayValue ?? []).contains { $0["type"]?.stringValue == "session.end" }
        }
        XCTAssertNotNil(end)
    }

    func testCrashSealsErrorAndEndSynchronously() {
        let dir = tempDirectory()
        let rig = EngineRig(dir: dir)
        rig.transport.batchAnswers = Array(repeating: .retry("HTTP 503", retryAfterMs: nil), count: 10)
        rig.startActive()
        rig.screen("checkout")
        rig.engine.crash(
            eventId: "11111111-2222-4333-8444-555555555555", traceId: "0af7651916cd43dd8448eb211c80319c",
            capsuleId: nil, mono: rig.m, wall: rig.w)
        let next = EngineRig(dir: dir)
        next.clock.advance(rig.clock.wall() - next.clock.wall() + 1_000)
        next.startActive()
        next.flush()
        let error = next.transport.events().first { $0["type"]?.stringValue == "error" }
        XCTAssertEqual(error?["props"]?["kind"]?.stringValue, "crash")
        XCTAssertEqual(error?["errorEventId"]?.stringValue, "11111111-2222-4333-8444-555555555555")
        XCTAssertEqual(error?["traceId"]?.stringValue, "0af7651916cd43dd8448eb211c80319c")
        let end = next.transport.events().first { $0["type"]?.stringValue == "session.end" }
        XCTAssertEqual(end?["props"]?["reason"]?.stringValue, "crashed")
    }

    func testRecorderFinishingAfterEngineReleaseDropsFrames() throws {
        let rig = EngineRig(options: recordingOptions(), recorder: true)
        rig.recording = true
        rig.answered = true
        rig.startActive(recordingOn())
        let late = try XCTUnwrap(rig.recorders.first)
        rig.engine.stop()
        rig.scheduler.drain()
        rig.scheduler.releaseCancelledTimers()
        weak var previous = rig.engine
        rig.engine = nil
        XCTAssertNil(previous)
        XCTAssertFalse(late.h.active())
        XCTAssertNil(late.h.screenVisitId())
        XCTAssertFalse(late.emit())
        late.h.log("late checkpoint")
    }

    // MARK: sampling and recording

    func testAnalyticsSampledOutSendsNothing() {
        let rig = EngineRig()
        rig.randoms = [0.9]
        rig.startActive(BackendConfig.with { BackendConfig.set(&$0, ["analytics", "sampleRate"], 0.5) })
        XCTAssertEqual(rig.engine.state, .sampledOut)
        rig.screen("home")
        rig.flush()
        XCTAssertTrue(rig.transport.batchList.isEmpty)
    }

    func testRecordingIsIndependentlySampledAndOptIn() {
        // App did not opt in (recordingEnabled false): disabled whatever the project says.
        let a = EngineRig(recorder: true)
        a.recording = true
        a.startActive(recordingOn())
        a.screen("home")
        a.flush()
        XCTAssertTrue(a.recorders.isEmpty)
        XCTAssertEqual(a.transport.docs().last?["session"]?["sampling"]?["recording"]?["state"]?.stringValue, "disabled")

        var o = BugCapsuleExperienceOptions()
        o.recordingEnabled = true
        // No recording consent: consent_denied / unknown.
        let b = EngineRig(options: o, recorder: true)
        b.startActive(recordingOn())
        b.flush()
        XCTAssertEqual(b.transport.docs().last?["session"]?["sampling"]?["recording"]?["state"]?.stringValue, "consent_denied")
        XCTAssertEqual(b.transport.docs().last?["session"]?["consent"]?["recording"]?.stringValue, "unknown")

        // Not sampled at 10 %: analytics continue, no recorder.
        let c = EngineRig(options: o, recorder: true)
        c.recording = true
        c.answered = true
        c.randoms = [0.1, 0.5]
        c.startActive(recordingOn(0.1))
        c.flush()
        XCTAssertEqual(c.engine.state, .active)
        XCTAssertTrue(c.recorders.isEmpty)
        let rec = c.transport.docs().last?["session"]?["sampling"]?["recording"]
        XCTAssertEqual(rec?["state"]?.stringValue, "not_sampled")
        XCTAssertEqual(rec?["reason"]?.stringValue, "random")
        XCTAssertEqual(rec?["rate"]?.doubleValue, 0.1)
    }

    func testChunksUploadOnlyAfterRecordingBatchAckAndStopDirective() {
        var o = BugCapsuleExperienceOptions()
        o.recordingEnabled = true
        let rig = EngineRig(options: o, recorder: true)
        rig.recording = true
        rig.answered = true
        rig.transport.batchAnswers = [.retry("HTTP 503", retryAfterMs: nil)]
        rig.startActive(recordingOn())
        rig.screen("checkout")
        rig.recorders[0].emit()
        rig.scheduler.drain()
        XCTAssertTrue(rig.transport.chunkList.isEmpty, "no chunk before the server acked a recording batch")
        rig.scheduler.advance(5_000)
        rig.flush()
        XCTAssertEqual(rig.transport.chunkList.count, 1)
        // Server stop: recorder stops, unsent chunks are deleted.
        rig.transport.batchAnswers = [.ok(["accepted": 1, "session": ["recording": "stop"]])]
        rig.recorders[0].emit()
        rig.transport.chunkAnswers = [.retry("HTTP 503", retryAfterMs: nil)]
        rig.scheduler.drain()
        rig.tap()
        rig.flush()
        XCTAssertTrue(rig.recorders[0].stopped)
        XCTAssertEqual(rig.engine.queued().1, 0)
        rig.tap()
        rig.flush()
        XCTAssertEqual(rig.transport.docs().last?["session"]?["sampling"]?["recording"]?["state"]?.stringValue, "partial")
    }

    func testWifiOnlyHoldsChunks() {
        var o = BugCapsuleExperienceOptions()
        o.recordingEnabled = true
        o.recordingWifiOnly = true
        let rig = EngineRig(options: o, recorder: true)
        rig.host.unmeteredValue = false
        rig.recording = true
        rig.answered = true
        rig.startActive(recordingOn())
        rig.screen("checkout")
        rig.recorders[0].emit()
        rig.flush()
        XCTAssertTrue(rig.transport.chunkList.isEmpty)
        XCTAssertEqual(rig.engine.queued().1, 1)
        rig.host.unmeteredValue = true
        rig.flush()
        XCTAssertEqual(rig.transport.chunkList.count, 1)
    }

    func testDailyRecordingBudgetReportsNotSampled() {
        var o = BugCapsuleExperienceOptions()
        o.recordingEnabled = true
        let dir = tempDirectory()
        let cfg = BackendConfig.with { BackendConfig.set(&$0, ["recording", "maxSessionsPerDevicePerDay"], 1) }
        let a = EngineRig(options: o, recorder: true, dir: dir)
        a.recording = true
        a.answered = true
        a.startActive(cfg)
        XCTAssertEqual(a.recorders.count, 1)
        a.engine.reset(mono: a.m, wall: a.w)  // a new session the same day
        a.flush()
        XCTAssertEqual(a.recorders.count, 1)
        XCTAssertEqual(a.transport.docs().last?["session"]?["sampling"]?["recording"]?["state"]?.stringValue, "not_sampled")
    }

    // MARK: events

    func testPropsAllowlistAndOutcomeAreUntrusted() {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("checkout")
        rig.engine.track("coupon_applied", props: [("plan", "pro"), ("email", .string("a@example.com")), ("amount", 49.5)], mono: rig.m, wall: rig.w)
        rig.engine.outcome("checkout_completed", status: .success, props: [("step", 3), ("card", .string(Canaries.card))], mono: rig.m, wall: rig.w)
        rig.engine.track("Bad Name!", props: nil, mono: rig.m, wall: rig.w)
        rig.flush()
        let ev = rig.transport.events()
        let custom = ev.first { $0["type"]?.stringValue == "custom" }
        XCTAssertEqual(custom?["props"]?["plan"]?.stringValue, "pro")
        XCTAssertEqual(custom?["props"]?["amount"]?.doubleValue, 49.5)
        XCTAssertNil(custom?["props"]?["email"])
        let outcome = ev.first { $0["type"]?.stringValue == "outcome" }
        XCTAssertEqual(outcome?["props"]?["status"]?.stringValue, "success")
        XCTAssertNil(outcome?["props"]?["trusted"])
        XCTAssertEqual(ev.filter { $0["type"]?.stringValue == "custom" }.count, 1)
        Canaries.assertAbsent(rig.wire, "batches")
        XCTAssertFalse(rig.wire.contains("a@example.com"))
    }

    func testPopIsReportedAsBackAndTapResponse() {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("cart")
        rig.tap("id/cart.checkout")
        rig.screen("checkout/payment", kind: "push")
        rig.screen("cart", kind: "pop")
        rig.flush()
        let navs = rig.transport.events().filter { $0["type"]?.stringValue == "nav.change" }
        XCTAssertEqual(navs.map { $0["props"]?["kind"]?.stringValue }, ["push", "pop"])
        XCTAssertTrue(rig.transport.types().contains("ui.response"))
        let leaves = rig.transport.events().filter { $0["type"]?.stringValue == "screen.leave" }
        XCTAssertEqual(leaves.count, 2)
    }

    func testErrorAndFreezeLinkIds() {
        let rig = EngineRig()
        rig.startActive()
        rig.screen("checkout")
        rig.engine.error(
            eventId: "11111111-2222-4333-8444-555555555555", traceId: "not-a-trace", capsuleId: "cap_bad id",
            handled: true, kind: "exception", mono: rig.m, wall: rig.w)
        rig.engine.freeze(durationMs: 2000, kind: "hang", mono: rig.m, wall: rig.w)
        rig.flush()
        let err = rig.transport.events().first { $0["type"]?.stringValue == "error" }
        XCTAssertEqual(err?["errorEventId"]?.stringValue, "11111111-2222-4333-8444-555555555555")
        XCTAssertNil(err?["traceId"], "malformed ids are dropped")
        XCTAssertNil(err?["capsuleId"])
        let fr = rig.transport.events().first { $0["type"]?.stringValue == "freeze" }
        XCTAssertEqual(fr?["props"]?["kind"]?.stringValue, "hang")
        XCTAssertEqual(fr?["props"]?["durationMs"]?.intValue, 2000)
    }

    func testStopPurgesAndEventsAreIgnored() {
        let rig = EngineRig()
        rig.transport.batchAnswers = [.retry("HTTP 503", retryAfterMs: nil)]
        rig.startActive()
        rig.screen("home")
        rig.engine.stop()
        XCTAssertEqual(rig.engine.state, .off)
        XCTAssertEqual(rig.engine.queued().0, 0)
        rig.tap()
        rig.engine.track("x_seen", props: nil, mono: rig.m, wall: rig.w)
        XCTAssertEqual(rig.engine.buffered(), 0)
    }

    func testMaxEventsPerSessionCountsDropped() {
        let rig = EngineRig()
        rig.startActive(BackendConfig.with { BackendConfig.set(&$0, ["analytics", "maxEventsPerSession"], 5) })
        rig.screen("feed")
        for _ in 0..<20 { rig.tap() }
        rig.flush()
        XCTAssertLessThanOrEqual(rig.transport.events().filter { $0["type"]?.stringValue == "ui.tap" }.count, 5)
        XCTAssertGreaterThan(rig.transport.docs().compactMap { $0["dropped"]?.intValue }.reduce(0, +), 0)
    }
}
