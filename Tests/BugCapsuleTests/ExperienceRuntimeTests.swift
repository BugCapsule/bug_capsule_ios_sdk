import Foundation
import XCTest

@testable import BugCapsule

/// Experience Analytics through the public API, the real SDK session and
/// the real HTTP transport against a local test server (synthetic data).
@MainActor
final class ExperienceRuntimeTests: XCTestCase {
    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        var experience: JSONValue? = .object(BackendConfig.experience)
        var batchStatus = 200
        private var _requests: [(String, Data, String?)] = []
        func add(_ path: String, _ body: Data, _ auth: String?) { lock.locked { _requests.append((path, body, auth)) } }
        var requests: [(String, Data, String?)] { lock.locked { _requests } }
        var batches: [String] {
            requests.filter { $0.0 == "/v1/experience/batch" }.map { r in
                let raw = Gzip.isGzip(r.1) ? ((try? Gzip.decompress(r.1, maxBytes: 8 << 20)) ?? Data()) : r.1
                return String(decoding: raw, as: UTF8.self)
            }
        }
        var experienceRequests: Int { requests.filter { $0.0.hasPrefix("/v1/experience") }.count }
    }

    var server: TestHTTPServer!
    var box: Box!
    var dir: URL!

    override func setUp() async throws {
        await BugCapsule.resetForTesting()
        let box = Box()
        self.box = box
        dir = tempDirectory()
        server = try TestHTTPServer { req in
            box.add(req.path, req.body, req.headers["authorization"])
            switch req.path {
            case "/v1/sdk/config":
                var o: JSONObject = ["enabled": true, "sampleRate": 1, "configTtlSeconds": 300]
                if let e = box.experience { o["experience"] = e }
                return .init(status: 200, body: JSON.encodeData(.object(o)))
            case "/v1/experience/batch":
                if box.batchStatus == 403 { return .init(status: 403, body: Data(#"{"code":"capture_disabled"}"#.utf8)) }
                if box.batchStatus != 200 { return .init(status: box.batchStatus, body: Data(#"{"code":"unavailable"}"#.utf8)) }
                return .init(status: 200, body: Data(#"{"accepted":1,"duplicates":0,"rejected":[],"session":{"recording":"stop"},"configVersion":7}"#.utf8))
            default:
                return .init(status: 202, body: Data("{}".utf8))
            }
        }
    }

    override func tearDown() async throws {
        BugCapsuleExperience.testOverrides = nil
        await BugCapsule.resetForTesting()
        server.stop()
    }

    private func startSDK(collectionEnabled: Bool = true) {
        var config = BugCapsuleConfig(
            appVersion: "2.4.0", appBuild: "240", mode: .production,
            backend: BugCapsuleBackendConfig(url: server.baseURL, ingestKey: "bci_test_synthetic"))
        config.collectionEnabled = collectionEnabled
        BugCapsule.start(config, overrides: BugCapsuleTestOverrides(storageDirectory: dir))
    }

    private func startExperience(consent: Bool = true) {
        var o = ExperienceTestOverrides()
        o.uikit = false
        BugCapsuleExperience.testOverrides = o
        if consent { BugCapsuleExperience.setConsent(analytics: true) }
        _ = BugCapsuleExperience.start()
    }

    func waitUntil(_ timeout: TimeInterval = 8, _ cond: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    private var experienceDir: URL { dir.appendingPathComponent("experience") }

    // MARK: -

    /// A stalled upload owns the engine queue. Killing the process at any point
    /// before it resumes must leave no affirmative answer on disk.
    func testWithdrawalIsDurableWithSuspendedEngineAndImmediateRestart() async throws {
        startSDK()
        let stalled = TaskScheduler(clock: FakeClock())
        var overrides = ExperienceTestOverrides()
        overrides.uikit = false
        overrides.scheduler = stalled
        BugCapsuleExperience.testOverrides = overrides
        BugCapsuleExperience.setConsent(analytics: true, recording: true)
        BugCapsuleExperience.start()
        stalled.drain()
        let store = ExperienceStore(root: experienceDir)
        XCTAssertEqual(store.get(ExperienceEngine.consentAnalytics), "1")
        XCTAssertEqual(store.get(ExperienceEngine.consentRecording), "1")
        BugCapsuleExperience.setConsent(analytics: nil, recording: false)
        XCTAssertEqual(store.get(ExperienceEngine.consentRecording), "0")
        XCTAssertEqual(store.get(ExperienceEngine.consentAnalytics), "1")
        BugCapsuleExperience.setConsent(analytics: true, recording: true)
        BugCapsuleExperience.setConsent(analytics: false)
        XCTAssertEqual(store.get(ExperienceEngine.consentAnalytics), "0")
        XCTAssertEqual(store.get(ExperienceEngine.consentRecording), "0")
        BugCapsuleExperience.stop()
        let next = TaskScheduler(clock: FakeClock())
        overrides.scheduler = next
        BugCapsuleExperience.testOverrides = overrides
        BugCapsuleExperience.start()
        next.drain()
        XCTAssertEqual(BugCapsuleExperience.status.state, .consentRequired)
        XCTAssertFalse(BugCapsuleExperience.consent.analytics)
        XCTAssertFalse(BugCapsuleExperience.consent.recording)
        // Even a newly granted answer cannot be overwritten by a delayed
        // consent write from the stopped controller.
        BugCapsuleExperience.setConsent(analytics: true, recording: false)
        next.drain()
        stalled.drain()
        XCTAssertEqual(store.get(ExperienceEngine.consentAnalytics), "1")
        XCTAssertEqual(store.get(ExperienceEngine.consentRecording), "0")
    }

    func testRegrantBeforeAsyncPurgeDoesNotRestoreOldQueue() async throws {
        startSDK()
        let stalled = TaskScheduler(clock: FakeClock())
        var overrides = ExperienceTestOverrides()
        overrides.uikit = false
        overrides.scheduler = stalled
        BugCapsuleExperience.testOverrides = overrides
        BugCapsuleExperience.setConsent(analytics: true, recording: true)
        BugCapsuleExperience.start()
        stalled.drain()
        let store = ExperienceStore(root: experienceDir)
        store.put(ExperienceEngine.anonKey, "previous-id")
        let previous = experienceDir.appendingPathComponent("batches/previous.batch")
        let previousChunk = experienceDir.appendingPathComponent("chunks/previous.chunk")
        try Data("synthetic".utf8).write(to: previous)
        try Data("synthetic".utf8).write(to: previousChunk)
        BugCapsuleExperience.setConsent(analytics: false)
        BugCapsuleExperience.setConsent(analytics: true, recording: true)
        XCTAssertFalse(try XCTUnwrap(BugCapsuleExperience.controller).consentSnapshot().analytics)
        XCTAssertEqual(store.get(ExperienceStore.analyticsPurge), "1")
        XCTAssertEqual(store.get(ExperienceStore.recordingPurge), "1")
        BugCapsuleExperience.stop()
        let next = TaskScheduler(clock: FakeClock())
        overrides.scheduler = next
        BugCapsuleExperience.testOverrides = overrides
        BugCapsuleExperience.start()
        next.drain()
        XCTAssertTrue(BugCapsuleExperience.consent.analytics)
        XCTAssertTrue(BugCapsuleExperience.consent.recording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: previousChunk.path))
        XCTAssertNotEqual(store.get(ExperienceEngine.anonKey), "previous-id")
        XCTAssertNil(store.get(ExperienceStore.analyticsPurge))
        XCTAssertNil(store.get(ExperienceStore.recordingPurge))
        stalled.drain()
    }

    func testWithdrawalPrecedesPendingStartupAndSurvivesOldQueue() async throws {
        startSDK()
        let queue = TaskScheduler(clock: FakeClock())
        var overrides = ExperienceTestOverrides()
        overrides.uikit = false
        overrides.scheduler = queue
        BugCapsuleExperience.testOverrides = overrides
        BugCapsuleExperience.setConsent(analytics: true, recording: true)
        BugCapsuleExperience.start()
        BugCapsuleExperience.setConsent(analytics: false)
        let store = ExperienceStore(root: experienceDir)
        XCTAssertEqual(store.get(ExperienceEngine.consentAnalytics), "0")
        XCTAssertEqual(store.get(ExperienceEngine.consentRecording), "0")
        queue.drain()
        XCTAssertEqual(store.get(ExperienceEngine.consentAnalytics), "0")
        XCTAssertEqual(store.get(ExperienceEngine.consentRecording), "0")
        XCTAssertEqual(BugCapsuleExperience.status.state, .consentRequired)
    }

    func testWithdrawalDuringStartupWinsOverStoredGrant() async throws {
        startSDK()
        BugCapsuleExperience.setConsent(analytics: true, recording: true)
        startExperience(consent: false)
        BugCapsuleExperience.setConsent(analytics: false)
        let store = ExperienceStore(root: experienceDir)
        await waitUntil { store.get(ExperienceEngine.consentRecording) == "0" }
        XCTAssertEqual(store.get(ExperienceEngine.consentAnalytics), "0")
        XCTAssertEqual(store.get(ExperienceEngine.consentRecording), "0")
        XCTAssertFalse(BugCapsuleExperience.status.analyticsConsent)
        XCTAssertFalse(BugCapsuleExperience.status.recordingConsent)
    }

    func testNotStartedChangesNothing() async throws {
        startSDK()
        await waitUntil { self.box.requests.contains { $0.0 == "/v1/sdk/config" } }
        try? await Task.sleep(nanoseconds: 300_000_000)
        BugCapsuleExperience.track("checkout_started")
        BugCapsuleExperience.setScreenName("checkout")
        await BugCapsuleExperience.flush()
        XCTAssertEqual(box.experienceRequests, 0)
        XCTAssertEqual(BugCapsuleExperience.status.state, .off)
        XCTAssertFalse(FileManager.default.fileExists(atPath: experienceDir.path))
        XCTAssertTrue(BugCapsule.isCollectionEnabled)
        XCTAssertNotEqual(BugCapsule.status.connection.state, .disabled)
    }

    /// D68 c: the public API and the navigation hooks only capture on the calling (main) thread; every
    /// normalization runs on the Experience queue, and the events still arrive. Also reports the caller-thread cost.
    func testNoRuleRunsOnTheCallingThreadD68() async throws {
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var _calls: [(String, Bool)] = []
            func add(_ c: (String, Bool)) { lock.withLock { _calls.append(c) } }
            var calls: [(String, Bool)] { lock.withLock { _calls } }
        }
        let seen = Seen()
        EaNormalize.normalizeObserver = { surface in
            seen.add((surface, Thread.isMainThread))
        }
        defer { EaNormalize.normalizeObserver = nil }
        startSDK()
        startExperience()
        await waitUntil { BugCapsuleExperience.status.state == .active }
        XCTAssertTrue(Thread.isMainThread)
        let longClass = String(repeating: "=\u{200F}", count: 32_768)
        let shy = ":x" + String(repeating: "\u{AD}", count: 1022)
        var costs: [String] = []
        func timed(_ name: String, _ body: () -> Void) {
            let t = DispatchTime.now().uptimeNanoseconds
            body()
            costs.append(String(format: "%@ %.3f ms", name, Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6))
        }
        timed("setScreenName") { BugCapsuleExperience.setScreenName("checkout/" + shy) }
        timed("route") { BugCapsuleExperience.onRouteDeclared("/orders/" + shy, action: nil) }
        timed("classScreen 65,536") { BugCapsuleExperience.onRouteDeclared(longClass, action: nil) }
        timed("track") { BugCapsuleExperience.track("qa_d68", ["plan": .string(shy), "value": .string(shy)]) }
        timed("outcome") { BugCapsuleExperience.outcome("qa_d68_done", status: .success, ["plan": .string(shy)]) }
        print("D68 c caller thread: " + costs.joined(separator: "; "))
        await waitUntil { BugCapsuleExperience.status.recorded >= 5 }
        await BugCapsuleExperience.flush()
        let calls = seen.calls
        XCTAssertFalse(calls.isEmpty)
        XCTAssertEqual(calls.filter { $0.1 }.map(\.0), [])
        XCTAssertTrue(Set(calls.map(\.0)).isSuperset(of: ["screen", "class", "props"]))
    }

    /// D70 a gate (QA EA-34c B-1): while the Experience queue scrubs 20 adversarial 50-prop events and then 20 benign
    /// heavy ones, every main-thread read (`capturing`, `effective`, `screen`, `status`) costs at most 2 ms. Before,
    /// they waited for the engine lock: 2–3 s per call. A call counts as slow only when it and 2 immediate repeats are
    /// all over 2 ms, so a lone preemption of the test thread on a shared host is not read as a lock wait.
    func testMainThreadNeverWaitsForTheScrubD70() async throws {
        let allow = (0..<47).map { "p\($0)" }
        box.experience = .object(BackendConfig.with { o in
            o["propertyAllowlist"] = .array(allow.map { .string($0) })
            BackendConfig.set(&o, ["analytics", "maxEventsPerSession"], .int(1_000_000))
        })
        startSDK()
        startExperience()
        await waitUntil { BugCapsuleExperience.status.state == .active }
        let c = try XCTUnwrap(BugCapsuleExperience.controller)
        let e = try XCTUnwrap(c.engine)
        let adversarial = [String(repeating: "a=", count: 512), String(repeating: "\u{00AD}", count: 1020) + ">x",
                           "word=" + String(repeating: "\u{FEFF}", count: 22), String(repeating: "[REDACTED]", count: 100) + "a"]
        let mixed = String(String(repeating: "Order #A-20931 for Mona (القاهرة) — 3× 🍕 + 2× 🥤, deliver to Building 12, floor 4; note: ring twice, ありがとう. ", count: 3).utf16.prefix(250))!
        var report: [String] = []
        var slow: [String] = []
        for (label, values) in [("adversarial", adversarial), ("benign mixed256", [mixed])] {
            let before = e.stats.propsDroppedBudget
            for k in 0..<20 {
                let list: [(String, BugCapsuleExperienceValue)] = (0..<50).map { j in
                    (j < 47 ? "p\(j)" : ["value", "currency", "step"][j - 47], .string(values[(k * 50 + j) % values.count]))
                }
                let captured = EaNormalize.capture(list)
                let (m, w) = c.now()
                c.post(droppable: true) { $0.track("qa_lock", props: captured, mono: m, wall: w) }
            }
            final class Done: @unchecked Sendable {
                private let l = NSLock()
                private var _done = false
                func set() { l.withLock { _done = true } }
                var done: Bool { l.withLock { _done } }
            }
            let done = Done()
            c.post { _ in done.set() }
            let t0 = DispatchTime.now().uptimeNanoseconds
            var worst: [String: Double] = [:]
            var samples = 0
            func ms(_ body: () -> Void) -> Double {
                let t = DispatchTime.now().uptimeNanoseconds
                body()
                return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
            }
            let reads: [(String, () -> Void)] = [
                ("capturing", { _ = c.capturing }), ("effective", { _ = e.effective?.elementText }),
                ("screen", { _ = e.screen?.visitId }), ("status", { _ = BugCapsuleExperience.status }),
            ]
            while !done.done && DispatchTime.now().uptimeNanoseconds - t0 < 60_000_000_000 {
                for (name, read) in reads {
                    let t = ms(read)
                    worst[name] = max(worst[name] ?? 0, t)
                    // D73 T-1: one read over the single-read bound fails (a read that waits on a scrub takes the whole
                    // value's scrub, tens of ms); a read over 2 ms three times in a row fails too.
                    if t > Self.singleReadBoundMs || (t > 2 && ms(read) > 2 && ms(read) > 2) {
                        slow.append(String(format: "%@ %@ %.2f ms", label, name, t))
                    }
                }
                samples += 1
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            let drain = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
            report.append(String(format: "%@: drain %.0f ms, %d samples, worst capturing %.3f / effective %.3f / screen %.3f / status %.3f ms, budget drops %d",
                                 label, drain, samples, worst["capturing"] ?? 0, worst["effective"] ?? 0, worst["screen"] ?? 0, worst["status"] ?? 0,
                                 e.stats.propsDroppedBudget - before))
        }
        print("D70 a main thread: " + report.joined(separator: "; "))
        XCTAssertEqual(slow, [])
        // The events are still recorded in order after the scrub.
        await BugCapsuleExperience.flush()
        XCTAssertGreaterThanOrEqual(e.stats.recorded, 40)
    }

    /// D73 T-1: the longest a single main-thread read may take in `testMainThreadNeverWaitsForTheScrubD70` (a frame at
    /// 60 Hz; a read takes microseconds when it does not wait on the engine).
    static let singleReadBoundMs = 16.0

    /// D70 a: at most 512 data events wait on the Experience queue; the rest are dropped (fail closed), counted in
    /// `dropped` and logged, and the events that were admitted are still recorded in order.
    func testQueueCapDropsDataEventsPastTheLimit() async throws {
        startSDK()
        startExperience()
        await waitUntil { BugCapsuleExperience.status.state == .active }
        let c = try XCTUnwrap(BugCapsuleExperience.controller)
        let e = try XCTUnwrap(c.engine)
        let droppedBefore = e.stats.dropped
        let recordedBefore = e.stats.recorded
        let gate = DispatchSemaphore(value: 0)
        c.post { _ in gate.wait() }
        for i in 0..<(Ea.maxInFlight + 88) { BugCapsuleExperience.track("qa_cap", ["step": .int(i)]) }
        gate.signal()
        await waitUntil { e.stats.recorded - recordedBefore >= Ea.maxInFlight }
        await BugCapsuleExperience.flush()
        XCTAssertEqual(e.stats.dropped - droppedBefore, 88)
        XCTAssertEqual(e.stats.recorded - recordedBefore, Ea.maxInFlight)
        let all = box.batches.joined(separator: "\n")
        XCTAssertTrue(all.contains(#""step":511"#))
        XCTAssertFalse(all.contains(#""step":512"#))
        // D73 T-3: the queue drops reach the backend in the batch header's `dropped` count.
        let reported = box.batches.compactMap { try? JSON.parse($0).objectValue?["dropped"]?.intValue }.reduce(0, +)
        XCTAssertEqual(reported, 88)
    }

    /// D73 T-2: freeze, error and background events are never dropped by the D70 a queue cap (only data events are).
    func testFreezeErrorAndBackgroundAreNeverDroppedPastTheCapD73() async throws {
        box.experience = .object(BackendConfig.with { o in BackendConfig.set(&o, ["analytics", "maxEventsPerSession"], .int(1_000_000)) })
        startSDK()
        startExperience()
        await waitUntil { BugCapsuleExperience.status.state == .active }
        let c = try XCTUnwrap(BugCapsuleExperience.controller)
        let e = try XCTUnwrap(c.engine)
        let droppedBefore = e.stats.dropped
        let gate = DispatchSemaphore(value: 0)
        c.post { _ in gate.wait() }
        for i in 0..<(Ea.maxInFlight + 40) { BugCapsuleExperience.track("qa_cap_t2", ["step": .int(i)]) }
        c.onHang(durationMs: 1500)
        c.onFailure(eventId: nil, traceId: nil, capsuleId: nil, handled: true, kind: "qa_error_t2", fatal: false)
        c.onLifecycle("paused")
        gate.signal()
        await waitUntil { e.stats.dropped - droppedBefore >= 40 && e.stats.recorded > 0 }
        await BugCapsuleExperience.flush()
        XCTAssertEqual(e.stats.dropped - droppedBefore, 40)
        let events = box.batches.compactMap { try? JSON.parse($0).objectValue?["events"]?.arrayValue }.flatMap { $0 }
        func count(_ type: String, _ match: (JSONValue) -> Bool = { _ in true }) -> Int {
            events.filter { $0["type"]?.stringValue == type && match($0) }.count
        }
        XCTAssertEqual(count("freeze"), 1)
        XCTAssertEqual(count("error"), 1)
        XCTAssertEqual(count("app.lifecycle") { $0["props"]?["state"]?.stringValue == "background" }, 1)
    }

    func testEndToEndBatchOverHTTP() async throws {
        startSDK()
        startExperience()
        await waitUntil { BugCapsuleExperience.status.state == .active }
        XCTAssertEqual(BugCapsuleExperience.status.state, .active)
        BugCapsuleExperience.setScreenName("checkout/payment")
        BugCapsuleExperience.track("coupon_applied", ["plan": "pro", "password": .string(Canaries.password)])
        BugCapsuleExperience.outcome("checkout_completed", status: .success, ["amount": 49.5])
        await waitUntil { BugCapsuleExperience.status.recorded >= 4 }
        await BugCapsuleExperience.flush()
        await waitUntil { self.box.batches.joined().contains("checkout_completed") }
        let batches = box.batches
        let all = batches.joined(separator: "\n")
        XCTAssertTrue(all.contains("checkout_completed"))
        Canaries.assertAbsent(all, "HTTP batches")
        let req = try XCTUnwrap(box.requests.first { $0.0 == "/v1/experience/batch" })
        XCTAssertEqual(req.2, "Bearer bci_test_synthetic")
        let doc = try XCTUnwrap(try JSON.parse(try XCTUnwrap(batches.last)).objectValue)
        XCTAssertEqual(doc["platform"]?.stringValue, "ios")
        XCTAssertEqual(doc["sdk"]?["name"]?.stringValue, "bugcapsule-ios")
        #if os(iOS)
            XCTAssertEqual(doc["session"]?["device"]?["os"]?.stringValue, "iOS")
        #endif
        // Production mode: the capsule sampling decision of this session (random at 10 %).
        XCTAssertTrue(["sampled_out", "scheduled"].contains(doc["session"]?["sampling"]?["capsule"]?["decision"]?.stringValue ?? ""))
        for (i, b) in batches.enumerated() { ContractFixtures.write("batch-ios-runtime-\(i).json", b) }
    }

    func testCollectionOffStopsPurgesAndPersists() async throws {
        startSDK()
        box.batchStatus = 503
        startExperience()
        await waitUntil { BugCapsuleExperience.status.state == .active }
        BugCapsuleExperience.setScreenName("home")
        await BugCapsuleExperience.flush()
        await waitUntil { BugCapsuleExperience.status.queuedBatches > 0 }
        XCTAssertGreaterThan(BugCapsuleExperience.status.queuedBatches, 0)
        BugCapsule.setCollectionEnabled(false)
        await waitUntil { BugCapsuleExperience.status.state == .collectionDisabled }
        XCTAssertEqual(BugCapsuleExperience.status.state, .collectionDisabled)
        XCTAssertEqual(BugCapsuleExperience.status.queuedBatches, 0)
        XCTAssertFalse(BugCapsule.isCollectionEnabled)
        XCTAssertEqual(BugCapsule.status.connection.state, .disabled)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("collection_choice"), encoding: .utf8), "0")

        // The choice survives a relaunch and wins over the config default.
        await BugCapsule.resetForTesting()
        startSDK(collectionEnabled: true)
        XCTAssertFalse(BugCapsule.isCollectionEnabled)
        XCTAssertEqual(BugCapsule.status.connection.state, .disabled)
        let before = box.experienceRequests
        startExperience()
        BugCapsuleExperience.track("x_seen")
        await BugCapsuleExperience.flush()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(box.experienceRequests, before)

        BugCapsule.setCollectionEnabled(true)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("collection_choice"), encoding: .utf8), "1")
    }

    func testCollectionChoiceBeforeStart() async throws {
        BugCapsule.setCollectionEnabled(false)
        XCTAssertFalse(BugCapsule.isCollectionEnabled)
        startSDK()
        XCTAssertFalse(BugCapsule.isCollectionEnabled)
        XCTAssertEqual(BugCapsule.status.connection.state, .disabled)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(box.requests.isEmpty, "nothing is fetched or sent with collection off")
    }

    /// EA-15 I-4: the choice is persisted even when the session has no store (capture disabled, replay, during start).
    func testCollectionChoicePersistsWithoutAStore() async throws {
        var config = BugCapsuleConfig(appVersion: "1", appBuild: "1", mode: .production, enabled: false)
        config.collectionEnabled = true
        BugCapsule.start(config, overrides: BugCapsuleTestOverrides(storageDirectory: dir))
        XCTAssertNil(BugCapsuleSession.current?.store)
        BugCapsule.setCollectionEnabled(false)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("collection_choice"), encoding: .utf8), "0")
        await BugCapsule.resetForTesting()
        startSDK(collectionEnabled: true)
        XCTAssertFalse(BugCapsule.isCollectionEnabled)
    }

    func testConsentWithdrawalPurgesViaPublicAPI() async throws {
        startSDK()
        box.batchStatus = 503
        startExperience()
        await waitUntil { BugCapsuleExperience.status.state == .active }
        BugCapsuleExperience.setScreenName("home")
        await BugCapsuleExperience.flush()
        await waitUntil { BugCapsuleExperience.status.queuedBatches > 0 }
        XCTAssertGreaterThan(BugCapsuleExperience.status.queuedBatches, 0)
        BugCapsuleExperience.setConsent(analytics: false)
        await waitUntil { BugCapsuleExperience.status.state == .consentRequired }
        XCTAssertEqual(BugCapsuleExperience.status.queuedBatches, 0)
        XCTAssertFalse(BugCapsuleExperience.consent.analytics)
    }

    /// D38: a withdrawal before start() is persisted at once and deletes what an earlier run queued.
    func testWithdrawalBeforeStartPersistsAndPurges() async throws {
        startSDK()
        box.batchStatus = 503
        startExperience()
        await waitUntil { BugCapsuleExperience.status.state == .active }
        BugCapsuleExperience.setScreenName("home")
        await BugCapsuleExperience.flush()
        await waitUntil { BugCapsuleExperience.status.queuedBatches > 0 }
        XCTAssertGreaterThan(BugCapsuleExperience.status.queuedBatches, 0)
        // The process ends with data queued.
        BugCapsuleExperience.testOverrides = nil
        await BugCapsule.resetForTesting()
        let batches = experienceDir.appendingPathComponent("batches")
        XCTAssertFalse(((try? FileManager.default.contentsOfDirectory(atPath: batches.path)) ?? []).isEmpty)

        // Next launch: the user withdraws before the app starts Experience Analytics.
        box.batchStatus = 200
        startSDK()
        BugCapsuleExperience.setConsent(analytics: false)
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: batches.path)) ?? []).isEmpty)
        let consent = try String(contentsOf: experienceDir.appendingPathComponent("state/consent_analytics"), encoding: .utf8)
        XCTAssertEqual(consent, "0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: experienceDir.appendingPathComponent("state/anonymous_id").path))
        let before = box.experienceRequests
        var o = ExperienceTestOverrides()
        o.uikit = false
        BugCapsuleExperience.testOverrides = o
        _ = BugCapsuleExperience.start()
        await BugCapsuleExperience.flush()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(BugCapsuleExperience.status.state, .consentRequired)
        XCTAssertEqual(box.experienceRequests, before)
    }

    func testKillSwitchFromConfigAndRefusal() async throws {
        box.experience = .object(BackendConfig.killed)
        startSDK()
        startExperience()
        await waitUntil { BugCapsuleExperience.status.state == .disabled }
        XCTAssertEqual(BugCapsuleExperience.status.state, .disabled)
        BugCapsuleExperience.track("x_seen")
        await BugCapsuleExperience.flush()
        XCTAssertEqual(box.experienceRequests, 0)
    }

    func testServer403StopsAndPurges() async throws {
        box.batchStatus = 403
        startSDK()
        startExperience()
        await waitUntil { BugCapsuleExperience.status.state == .disabled }
        XCTAssertEqual(BugCapsuleExperience.status.state, .disabled)
        XCTAssertEqual(BugCapsuleExperience.status.queuedBatches, 0)
    }

    func testOlderBackendWithoutBlockStaysOff() async throws {
        box.experience = nil
        startSDK()
        startExperience()
        await waitUntil { self.box.requests.contains { $0.0 == "/v1/sdk/config" } }
        await waitUntil { BugCapsuleExperience.status.state == .disabled }
        XCTAssertEqual(BugCapsuleExperience.status.state, .disabled)
        XCTAssertEqual(box.experienceRequests, 0)
    }
}
