import Foundation
import Network

#if canImport(UIKit)
    import UIKit
#endif

/// A typed custom event / outcome property value.
public enum BugCapsuleExperienceValue: Sendable, Equatable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral, ExpressibleByNilLiteral
{
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null

    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(nilLiteral: ()) { self = .null }
}

/// Status of a business outcome seen by the app (always stored as untrusted).
public enum BugCapsuleOutcomeStatus: String, Sendable {
    case success
    case failure
    case abandoned
}

/// Why Experience Analytics is (not) capturing.
public enum BugCapsuleExperienceState: String, Sendable {
    /// `BugCapsuleExperience.start` not called, or `stop` called.
    case off
    /// The user has not granted the `analytics` purpose (`setConsent`).
    case consentRequired = "consent_required"
    /// Waiting for the project config (nothing leaves the device until it arrives).
    case pending
    case active
    /// This session was not selected by the analytics sample rate.
    case sampledOut = "sampled_out"
    /// The project or server has Experience Analytics off, or a kill switch fired.
    case disabled
    /// `BugCapsule.setCollectionEnabled(false)` or `BugCapsuleConfig.enabled == false`.
    case collectionDisabled = "collection_disabled"
    /// No backend configured (no token / backend).
    case notConfigured = "not_configured"
    /// The backend does not support Experience Analytics (404): off for this process.
    case unsupported
}

/// What the app allows Experience Analytics to do (`BugCapsuleExperience.start`).
/// Every value defaults to the strictest setting; the project settings
/// (`/v1/sdk/config` `experience`) can only narrow them: switches are
/// `app ∧ project`, rates `min(app, project)`.
public struct BugCapsuleExperienceOptions: Sendable {
    /// Upper bound of the analytics sample rate (default 1: the project rate applies).
    public var analyticsSampleRate: Double
    /// Screen visits from observed navigation, `.bugCapsuleRoute`, `screenWillAppear` and the top view controller.
    public var autocaptureScreens: Bool
    public var autocaptureTaps: Bool
    /// Double taps, long presses and swipes.
    public var autocaptureGestures: Bool
    public var autocaptureScroll: Bool
    /// Errors (linked to monitoring events) and app hangs.
    public var autocaptureErrors: Bool
    /// Visual session recording (masked frames): off unless true here, on in
    /// the project, and the user granted `recording` consent.
    public var recordingEnabled: Bool
    /// Upper bound of the recording sample rate (default 1: the project rate applies).
    public var recordingSampleRate: Double
    /// Upload recordings on Wi-Fi/ethernet only (the project can require it too).
    public var recordingWifiOnly: Bool
    /// Custom event / outcome property keys the app is willing to send (they
    /// must be on the project allowlist too). Nil: the project list.
    public var propertyAllowlist: Set<String>?
    /// Visible text of controls (≤ 40 chars, scrubbed) as `element.label`.
    /// Off by default (D27); needs the project setting `capture.elementText`
    /// too. Never for text fields, secure fields or masked views.
    public var captureElementText: Bool
    /// Maps an automatically derived screen name (view controller class,
    /// route) to the name to report; nil keeps it. Called on the SDK's
    /// background queue, never on the main thread, with the name cut to
    /// 1,025 UTF-16 units.
    public var screenNameMapper: (@Sendable (String) -> String?)?
    /// Layout version used in `layoutRev` (heatmaps never mix layout versions).
    public var layoutVersion: String
    /// Persisted event queue bounds (defaults 200 batches / 5 MiB / 3 days;
    /// the project's offline budget can lower the bytes).
    public var queueMaxBatches: Int
    public var queueMaxBytes: Int
    public var queueMaxAge: TimeInterval
    /// Persisted recording queue bounds (defaults 20 chunks / 10 MiB / 1 day).
    public var chunkQueueMaxCount: Int
    public var chunkQueueMaxBytes: Int
    public var chunkQueueMaxAge: TimeInterval

    public init(
        analyticsSampleRate: Double = 1, autocaptureScreens: Bool = true, autocaptureTaps: Bool = true,
        autocaptureGestures: Bool = true, autocaptureScroll: Bool = true, autocaptureErrors: Bool = true,
        recordingEnabled: Bool = false, recordingSampleRate: Double = 1, recordingWifiOnly: Bool = false,
        propertyAllowlist: Set<String>? = nil, captureElementText: Bool = false,
        screenNameMapper: (@Sendable (String) -> String?)? = nil, layoutVersion: String = "",
        queueMaxBatches: Int = 200, queueMaxBytes: Int = 5 * 1024 * 1024, queueMaxAge: TimeInterval = 3 * 24 * 3600,
        chunkQueueMaxCount: Int = 20, chunkQueueMaxBytes: Int = 10 * 1024 * 1024, chunkQueueMaxAge: TimeInterval = 24 * 3600
    ) {
        func unit(_ v: Double) -> Double { v.isNaN ? 0 : min(max(v, 0), 1) }
        self.analyticsSampleRate = unit(analyticsSampleRate)
        self.autocaptureScreens = autocaptureScreens
        self.autocaptureTaps = autocaptureTaps
        self.autocaptureGestures = autocaptureGestures
        self.autocaptureScroll = autocaptureScroll
        self.autocaptureErrors = autocaptureErrors
        self.recordingEnabled = recordingEnabled
        self.recordingSampleRate = unit(recordingSampleRate)
        self.recordingWifiOnly = recordingWifiOnly
        self.propertyAllowlist = propertyAllowlist
        self.captureElementText = captureElementText
        self.screenNameMapper = screenNameMapper
        self.layoutVersion = EaNormalize.layoutVersion(layoutVersion)
        self.queueMaxBatches = min(max(queueMaxBatches, 1), 10_000)
        self.queueMaxBytes = min(max(queueMaxBytes, 64 * 1024), 100 * 1024 * 1024)
        self.queueMaxAge = min(max(queueMaxAge, 60), 30 * 24 * 3600)
        self.chunkQueueMaxCount = min(max(chunkQueueMaxCount, 1), 1000)
        self.chunkQueueMaxBytes = min(max(chunkQueueMaxBytes, 256 * 1024), 200 * 1024 * 1024)
        self.chunkQueueMaxAge = min(max(chunkQueueMaxAge, 60), 7 * 24 * 3600)
    }

    var queueMaxAgeMs: Int { Int(queueMaxAge * 1000) }
    var chunkQueueMaxAgeMs: Int { Int(chunkQueueMaxAge * 1000) }
}

/// Snapshot of Experience Analytics on this device.
public struct BugCapsuleExperienceStatus: Sendable, CustomStringConvertible {
    public let state: BugCapsuleExperienceState
    /// The current session id (nil when not capturing).
    public let sessionId: String?
    /// Why this session has (no) recording: `recording`, `not_sampled`, `consent_denied`, `disabled`, …
    public let recording: String?
    public let analyticsConsent: Bool
    public let recordingConsent: Bool
    public let recorded: Int
    public let sealed: Int
    public let dropped: Int
    public let sent: Int
    public let rejected: Int
    public let queuedBatches: Int
    public let queuedChunks: Int

    public var description: String {
        "BugCapsuleExperienceStatus(state: \(state.rawValue), session: \(sessionId ?? "-"), recording: \(recording ?? "-"), "
            + "consent: (\(analyticsConsent), \(recordingConsent)), recorded: \(recorded), sealed: \(sealed), dropped: \(dropped), "
            + "sent: \(sent), rejected: \(rejected), queued: (\(queuedBatches), \(queuedChunks)))"
    }
}

/// Experience Analytics for iOS: session analytics (screens, taps,
/// gestures, scrolls, navigation, errors, hangs, custom events, outcomes)
/// and, separately sampled, masked visual session recording. Opt-in and off
/// by default; capsule capture, monitoring and their defaults are unchanged.
///
/// ```swift
/// BugCapsule.start(token: "bcsdk.v1.…")
/// BugCapsuleExperience.start()                                   // nothing is captured yet
/// BugCapsuleExperience.setConsent(analytics: true, recording: false)
/// BugCapsuleExperience.track("checkout_started", ["step": 1])
/// ```
///
/// Nothing is captured until all of these hold: `start` was called after
/// `BugCapsule.start`, the user granted the `analytics` purpose
/// (`setConsent`), BugCapsule collection is on (`setCollectionEnabled`),
/// and the project config enables Experience Analytics. Recording also
/// needs the `recording` purpose, `recordingEnabled`, the project's
/// recording setting, and the session to be sampled.
public enum BugCapsuleExperience {
    // Serialize the two state files across controller generations. Never take
    // this lock for event capture, status, uploads or network callbacks.
    fileprivate static let consentIO = NSLock()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _controller: ExperienceController?
    nonisolated(unsafe) private static var pendingAnalytics: Bool?
    nonisolated(unsafe) private static var pendingRecording: Bool?
    nonisolated(unsafe) static var testOverrides: ExperienceTestOverrides?

    static var controller: ExperienceController? { lock.locked { _controller } }

    /// Starts Experience Analytics (after `BugCapsule.start`). Safe to call
    /// before consent: nothing is captured until `setConsent(analytics: true)`.
    /// Calling it again while started returns the status.
    @MainActor
    @discardableResult
    public static func start(_ options: BugCapsuleExperienceOptions = BugCapsuleExperienceOptions()) -> BugCapsuleExperienceStatus {
        let made: ExperienceController? = lock.locked {
            if let c = _controller { return c }
            guard let s = BugCapsuleSession.current else {
                BugCapsuleLog.warn("BugCapsuleExperience.start() needs BugCapsule.start() first; Experience Analytics is off")
                return nil
            }
            if s.isReplaying { return nil }
            let c = ExperienceController(
                session: s, options: options, overrides: testOverrides, initialAnalytics: pendingAnalytics,
                initialRecording: pendingRecording)
            pendingAnalytics = nil
            pendingRecording = nil
            _controller = c
            s.experience = c
            return c
        }
        guard let made else { return offStatus() }
        made.start()
        return made.status()
    }

    /// Stops capture and deletes queued (unsent) Experience Analytics data on this device.
    public static func stop() {
        let c: ExperienceController? = lock.locked {
            defer { _controller = nil }
            return _controller
        }
        c?.stop()
    }

    /// The user's choice for each purpose, persisted on the device. Both are
    /// off until granted; `recording` needs `analytics`. Withdrawing a
    /// purpose stops it at once and deletes what it had queued. Nil leaves
    /// a purpose unchanged. Callable before `start`.
    public static func setConsent(analytics: Bool?, recording: Bool? = nil) {
        consentIO.lock()
        defer { consentIO.unlock() }
        let rec = analytics == false ? false : recording
        let c: ExperienceController? = lock.locked {
            if _controller == nil {
                if let analytics { pendingAnalytics = analytics }
                if let rec { pendingRecording = rec }
            }
            return _controller
        }
        guard let c else {
            // Not started (D38): the choice is persisted now, and a withdrawal deletes what an
            // earlier run queued, so a later start() never uploads it.
            persistBeforeStart(analytics: analytics, recording: rec)
            return
        }
        c.setConsent(analytics: analytics, recording: rec)
    }

    /// The Experience Analytics directory the controller would use.
    static func storageRoot(session: BugCapsuleSession?) -> URL? {
        if let d = testOverrides?.storageDirectory { return d.appendingPathComponent("experience", isDirectory: true) }
        let base = session?.store?.root ?? session?.overrides?.storageDirectory ?? (try? CapsuleStore.defaultRoot())
        return base?.appendingPathComponent("experience", isDirectory: true)
    }

    private static func persistBeforeStart(analytics: Bool?, recording: Bool?) {
        guard let root = storageRoot(session: BugCapsuleSession.current) else { return }
        persistConsent(root: root, analytics: analytics, recording: recording)
    }

    fileprivate static func persistConsent(root: URL, analytics: Bool?, recording: Bool?) {
        let store = ExperienceStore(root: root)
        // A process may have died after saving a denial but before queue cleanup.
        // Complete that cleanup before a new pre-start grant could expose old data.
        recoverWithdrawals(store)
        ExperienceStore.writeConsent(root: root, analytics: analytics, recording: recording)
        removeWithdrawnData(store, analytics: analytics == false, recording: recording == false)
    }

    fileprivate static func recoverWithdrawals(_ store: ExperienceStore) {
        let analytics = store.get(ExperienceStore.analyticsPurge) != nil || store.get(ExperienceEngine.consentAnalytics) == "0"
        let recording = store.get(ExperienceStore.recordingPurge) != nil || store.get(ExperienceEngine.consentRecording) == "0"
        removeWithdrawnData(store, analytics: analytics, recording: recording)
        if analytics { store.remove(ExperienceStore.analyticsPurge) }
        if recording { store.remove(ExperienceStore.recordingPurge) }
    }

    private static func removeWithdrawnData(_ store: ExperienceStore, analytics: Bool, recording: Bool) {
        if analytics {
            store.purge(nil)
            store.remove(ExperienceEngine.sessionKey)
            store.remove(ExperienceEngine.ackedKey)
            store.remove(ExperienceEngine.anonKey)
        } else if recording {
            store.purge(.chunk)
        }
    }

    /// Current consent: (analytics, recording).
    public static var consent: (analytics: Bool, recording: Bool) {
        if let c = controller { return (c.consentAnalytics, c.consentAnalytics && c.consentRecording) }
        return lock.locked { (pendingAnalytics == true, pendingAnalytics == true && pendingRecording == true) }
    }

    /// Links this session (from now on, D6) to a user id; a different id
    /// than the current one starts a new session. Hashed by the server; sent
    /// only when the project enables identity.
    public static func identify(_ userId: String) {
        guard let c = controller else { return }
        let (m, w) = c.now()
        c.post { $0.identify(userId, mono: m, wall: w) }
    }

    /// Logout / account switch: ends the session and rotates the device id; nothing carries over.
    public static func reset() {
        guard let c = controller else { return }
        let (m, w) = c.now()
        c.post { $0.reset(mono: m, wall: w) }
    }

    /// Names the current screen (a pattern like `checkout/payment`, never an id); starts a new screen visit.
    public static func setScreenName(_ name: String) {
        guard let c = controller else { return }
        c.screenOverride(name)
    }

    /// A custom event. [properties]: keys must be on the project's property
    /// allowlist (and the app's, if set); others are dropped.
    public static func track(_ name: String, _ properties: KeyValuePairs<String, BugCapsuleExperienceValue> = [:]) {
        guard let c = controller else { return }
        let (m, w) = c.now()
        // D68 c: the caller only copies and caps; every rule runs on the Experience queue.
        let props = EaNormalize.capture(properties.map { ($0.key, $0.value) })
        let n = EaNormalize.capture(name)
        c.post(droppable: true) { $0.track(n, props: props, mono: m, wall: w) }
    }

    /// A business outcome seen by the app. Always stored as untrusted: send
    /// trusted outcomes from your server (`POST /v1/experience/outcomes`).
    public static func outcome(
        _ name: String, status: BugCapsuleOutcomeStatus, _ properties: KeyValuePairs<String, BugCapsuleExperienceValue> = [:]
    ) {
        guard let c = controller else { return }
        let (m, w) = c.now()
        let props = EaNormalize.capture(properties.map { ($0.key, $0.value) })
        let n = EaNormalize.capture(name)
        c.post(droppable: true) { $0.outcome(n, status: status, props: props, mono: m, wall: w) }
    }

    /// Layout version for heatmap compatibility (`layoutRev`).
    public static func setLayoutVersion(_ version: String?) {
        controller?.post { $0.setLayoutVersion(version) }
    }

    /// Seals buffered events and uploads queued batches and recording chunks now.
    public static func flush() async {
        guard let c = controller else { return }
        await c.flush()
    }

    public static var status: BugCapsuleExperienceStatus { controller?.status() ?? offStatus() }

    static func offStatus() -> BugCapsuleExperienceStatus {
        let (a, r) = lock.locked { (pendingAnalytics == true, pendingAnalytics == true && pendingRecording == true) }
        return BugCapsuleExperienceStatus(
            state: .off, sessionId: nil, recording: nil, analyticsConsent: a, recordingConsent: r, recorded: 0, sealed: 0,
            dropped: 0, sent: 0, rejected: 0, queuedBatches: 0, queuedChunks: 0)
    }

    /// A screen named by the SDK's navigation hooks (`setRoute`, `screenWillAppear`).
    static func onRouteDeclared(_ name: String, action: String?) {
        controller?.routeDeclared(name, action: action)
    }

    /// Tests: forgets the controller, pending consent and overrides.
    static func resetForTesting() {
        let c: ExperienceController? = lock.locked {
            defer {
                _controller = nil
                pendingAnalytics = nil
                pendingRecording = nil
                testOverrides = nil
            }
            return _controller
        }
        c?.dispose()
        #if canImport(UIKit)
            MainActor.assumeIsolatedIfMain { EaMarks.reset() }
        #endif
    }

    static func detached(_ c: ExperienceController) {
        lock.locked { if _controller === c { _controller = nil } }
    }
}

extension MainActor {
    /// Runs [body] when on the main thread (tests); otherwise schedules it there.
    static func assumeIsolatedIfMain(_ body: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
        }
    }
}

/// Test hooks: transport, clock, randomness, storage, recorder, scheduler.
struct ExperienceTestOverrides: @unchecked Sendable {
    var transport: ExperienceTransport?
    var clock: EaClock?
    var random: (@Sendable () -> Double)?
    var storageDirectory: URL?
    var recorderFactory: EaRecorderFactory?
    var scheduler: EaScheduler?
    /// Disables the UIKit glue (touch observer, screen watcher) in host tests.
    var uikit = true
}

/// Binds the engine to the SDK session and to the platform (queue, screens, touches, frames).
final class ExperienceController: @unchecked Sendable {
    weak var session: BugCapsuleSession?
    let options: BugCapsuleExperienceOptions
    private let overrides: ExperienceTestOverrides?
    let scheduler: EaScheduler
    let clock: EaClock
    private let lock = NSLock()
    private var _engine: ExperienceEngine?
    private var queue: [(ExperienceEngine) -> Void] = []
    private var disposed = false
    // A choice made during startup takes precedence over the saved answer.
    private var analyticsChanged = false
    private var recordingChanged = false
    private var _consentAnalytics: Bool
    private var _consentRecording: Bool
    private var recordingAnswered: Bool
    // Engine uploads remain gated across an immediate re-grant, until every
    // preceding withdrawal has drained on the serial engine queue.
    private var pendingAnalyticsPurges = 0
    private var pendingRecordingPurges = 0
    private var pendingWrite: (Bool?, Bool?)?
    let host: SessionExperienceHost
    #if canImport(UIKit)
        @MainActor var ui: ExperienceUIKit?
    #endif

    init(
        session: BugCapsuleSession, options: BugCapsuleExperienceOptions, overrides: ExperienceTestOverrides?,
        initialAnalytics: Bool?, initialRecording: Bool?
    ) {
        self.session = session
        self.options = options
        self.overrides = overrides
        scheduler = overrides?.scheduler ?? EaQueueScheduler()
        clock = overrides?.clock ?? EaSystemClock()
        _consentAnalytics = initialAnalytics == true
        _consentRecording = initialRecording == true
        recordingAnswered = initialRecording != nil
        pendingWrite = (initialAnalytics, initialRecording)
        host = SessionExperienceHost(session: session)
    }

    var engine: ExperienceEngine? { lock.locked { _engine } }
    var consentAnalytics: Bool { lock.locked { _consentAnalytics } }
    var consentRecording: Bool { lock.locked { _consentRecording } }
    var capturing: Bool { engine?.capturing == true }

    func consentSnapshot() -> EaConsent {
        lock.locked {
            let active = !disposed && _consentAnalytics && pendingAnalyticsPurges == 0
            return EaConsent(
                analytics: active, recording: active && _consentRecording && pendingRecordingPurges == 0,
                recordingAnswered: recordingAnswered)
        }
    }

    func now() -> (Int, Int) { (clock.mono(), clock.wall()) }

    @MainActor
    func start() {
        host.refreshPlatform()
        #if canImport(UIKit)
            if overrides?.uikit ?? true {
                let ui = ExperienceUIKit(controller: self)
                self.ui = ui
                ui.install()
            }
        #endif
        scheduler.post { [self] in initEngine() }
    }

    private func restoreConsent(_ store: ExperienceStore, collecting: Bool) -> Bool {
        BugCapsuleExperience.consentIO.locked {
            guard BugCapsuleExperience.controller === self else { return false }
            BugCapsuleExperience.recoverWithdrawals(store)
            if !collecting {
                // Preserve choices explicitly made during startup.
                var keep = Set<String>()
                if analyticsChanged { keep.insert(ExperienceEngine.consentAnalytics) }
                if recordingChanged { keep.insert(ExperienceEngine.consentRecording) }
                store.clear(keep: keep)
            }
            // A pre-start choice can have been made before the SDK root was
            // available. Only replay fields that a newer choice did not replace.
            let (a, r) = pendingWrite ?? (nil, nil)
            pendingWrite = nil
            ExperienceStore.writeConsent(root: store.root, analytics: analyticsChanged ? nil : a,
                                         recording: recordingChanged ? nil : r)
            let ca = store.get(ExperienceEngine.consentAnalytics) == "1"
            let rv = store.get(ExperienceEngine.consentRecording)
            lock.locked {
                if !analyticsChanged { _consentAnalytics = a ?? ca }
                if !recordingChanged {
                    _consentRecording = _consentAnalytics && (r ?? (rv == "1"))
                    recordingAnswered = r != nil || rv != nil
                }
            }
            return true
        }
    }

    private func initEngine() {
        guard let s = session, !lock.locked({ disposed }) else { return }
        let root = overrides?.storageDirectory?.appendingPathComponent("experience", isDirectory: true)
            ?? (s.store?.root ?? s.overrides?.storageDirectory ?? (try? CapsuleStore.defaultRoot()) ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("experience", isDirectory: true)
        // With collection off at launch nothing is written (not even the directory).
        let collectingAtStart = host.collecting()
        let store = ExperienceStore(root: root, now: { [clock] in clock.wall() })
        guard restoreConsent(store, collecting: collectingAtStart) else { return }
        let transport = overrides?.transport ?? s.config.backend.map { HTTPExperienceTransport(backend: $0) }
        var factory = overrides?.recorderFactory
        #if canImport(UIKit)
            if factory == nil && (overrides?.uikit ?? true) {
                let sch = scheduler
                let clk = clock
                factory = { h in EaFrameRecorder(host: h, scheduler: sch, clock: clk) }
            }
        #endif
        let consentFn: @Sendable () -> EaConsent = { [weak self] in
            self?.consentSnapshot() ?? EaConsent(analytics: false, recording: false, recordingAnswered: false)
        }
        var randomFn: @Sendable () -> Double = { Double.random(in: 0..<1) }
        if let r = overrides?.random { randomFn = r }
        let eaHost: ExperienceHost = host
        let e = ExperienceEngine(
            host: eaHost, options: options, store: store, transport: transport, scheduler: scheduler, clock: clock,
            consent: consentFn, random: randomFn, recorderFactory: factory)
        e.restoreAcked()
        e.start()
        let queued: [(ExperienceEngine) -> Void] = lock.locked {
            _engine = e
            defer { queue = [] }
            return queue
        }
        resumeScreen(e)
        for op in queued { op(e) }
    }

    /// Runs [op] on the EA queue with the engine (queued until it exists).
    func post(droppable: Bool = false, _ op: @escaping (ExperienceEngine) -> Void) {
        let admitted: Bool = lock.locked {
            if disposed { return false }
            guard droppable else { return true }
            // D70 a: at most [Ea.maxInFlight] data events wait on the queue; more are dropped (fail closed) and counted.
            if inFlight >= Ea.maxInFlight {
                queueDropped += 1
                return false
            }
            inFlight += 1
            return true
        }
        if !admitted { return }
        let box = OpBox(op)
        scheduler.post { [self] in
            let (e, dropped): (ExperienceEngine?, Int) = lock.locked {
                if droppable { inFlight -= 1 }
                let d = queueDropped
                if _engine != nil { queueDropped = 0 }
                if let e = _engine { return (e, d) }
                if queue.count < Ea.maxPending { queue.append(box.op) }
                return (nil, 0)
            }
            if let e {
                if dropped > 0 { e.noteQueueDrops(dropped) }
                box.op(e)
            }
        }
    }

    /// Data events posted and not yet run (D70 a cap), and those dropped since the last report.
    private var inFlight = 0
    private var queueDropped = 0

    private final class OpBox: @unchecked Sendable {
        let op: (ExperienceEngine) -> Void
        init(_ op: @escaping (ExperienceEngine) -> Void) { self.op = op }
    }

    func flush() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            scheduler.post { [self] in
                engine?.flushNow()
                c.resume()
            }
        }
    }

    func setConsent(analytics: Bool?, recording: Bool?) {
        let (purgeAnalytics, purgeRecording) = lock.locked {
            if analytics == false { pendingAnalyticsPurges += 1 }
            if recording == false { pendingRecordingPurges += 1 }
            if let analytics {
                analyticsChanged = true
                _consentAnalytics = analytics
            }
            if recording != nil || analytics == false { recordingChanged = true }
            if let recording {
                _consentRecording = recording
                recordingAnswered = true
            }
            if analytics == false { _consentRecording = false }
            return (pendingAnalyticsPurges > 0, pendingRecordingPurges > 0)
        }
        // This runs under consentIO. Do not wait behind an in-flight HTTP
        // request, or leave a stale grant queued for a later controller.
        if let root = BugCapsuleExperience.storageRoot(session: session) {
            ExperienceStore.writeConsent(root: root, analytics: analytics, recording: recording,
                                         analyticsPurgePending: purgeAnalytics, recordingPurgePending: purgeRecording)
        }
        scheduler.post { [self] in
            guard let e = engine else { return }
            if analytics == false {
                e.onAnalyticsConsentWithdrawn()
            } else if recording == false {
                e.onRecordingConsentWithdrawn()
            }
            if analytics == false || recording == false {
                BugCapsuleExperience.consentIO.locked {
                    guard BugCapsuleExperience.controller === self else { return }
                    let (doneAnalytics, doneRecording) = lock.locked {
                        if analytics == false { pendingAnalyticsPurges -= 1 }
                        if recording == false { pendingRecordingPurges -= 1 }
                        return (pendingAnalyticsPurges == 0, pendingRecordingPurges == 0)
                    }
                    if doneAnalytics { e.store.remove(ExperienceStore.analyticsPurge) }
                    if doneRecording { e.store.remove(ExperienceStore.recordingPurge) }
                }
            }
            e.evaluate()
            resumeScreen(e)
        }
    }

    /// D70 a: from the engine's published snapshot; never waits for the engine lock (the app may call it on main).
    func status() -> BugCapsuleExperienceStatus {
        let e = engine
        let (b, c) = e?.queuedCounts() ?? (0, 0)
        let snap = e?.snapshot
        let st = snap?.state ?? .pending
        let stats = snap?.stats ?? EaStats()
        return BugCapsuleExperienceStatus(
            state: st, sessionId: st == .active || st == .sampledOut ? snap?.sessionId : nil,
            recording: st == .active ? snap?.recState?.rawValue : nil, analyticsConsent: consentAnalytics,
            recordingConsent: consentAnalytics && consentRecording, recorded: stats.recorded, sealed: stats.sealed,
            dropped: stats.dropped, sent: stats.sent, rejected: stats.rejected, queuedBatches: b, queuedChunks: c)
    }

    func stop() {
        lock.locked { disposed = true }
        session?.experience = nil
        uninstallUI()
        scheduler.post { [self] in engine?.stop() }
    }

    /// SDK shutdown (`BugCapsule.close`, tests): buffered events are sealed for the next launch.
    func dispose() {
        let e: ExperienceEngine? = lock.locked {
            disposed = true
            return _engine
        }
        BugCapsuleExperience.detached(self)
        if session?.experience === self { session?.experience = nil }
        uninstallUI()
        e?.dispose()
    }

    private func uninstallUI() {
        #if canImport(UIKit)
            MainActor.assumeIsolatedIfMain { [self] in
                ui?.uninstall()
                ui = nil
            }
        #endif
    }

    // MARK: screens

    /// The screen on display (normalized key) while nothing is captured yet; set on the Experience queue (D68 c).
    private var currentScreen: String?
    private var history: [String] = []

    /// A screen name from the app or the SDK's navigation hooks.
    func routeDeclared(_ raw: String, action: String?) {
        lock.locked { _declared += 1 }
        guard options.autocaptureScreens else { return }
        emitScreen(raw, source: "navigation", action: action)
    }

    /// How many screens the app or the SDK's navigation hooks named (the top view controller watcher defers to them).
    private var _declared = 0
    var declaredCount: Int { lock.locked { _declared } }

    /// D66 c, D68 c: the caller only captures the name (copy, cap); it is normalized on the Experience queue, where
    /// every screen change is applied in call order.
    func screenOverride(_ name: String) {
        lock.locked { _declared += 1 }
        let captured = EaNormalize.capture(name)
        let (m, w) = now()
        post(droppable: true) { [self] e in
            guard let key = e.setScreenName(captured, mono: m, wall: w) else { return }
            lock.locked { currentScreen = key }
        }
    }

    /// Screen key from a route or class name, through the app's mapper; runs on the Experience queue (D68 c, so the
    /// mapper is called there too). D66 b: a key whose normalization ran past the queue budget is nil; the screen
    /// event is dropped and counted.
    func screenKey(for raw: String, engine e: ExperienceEngine) -> String? {
        let mapped = options.screenNameMapper?(raw) ?? raw
        let budget = EaScrubBudget(ms: EaScrubBudget.queueMs)
        let key = mapped.contains("/") ? EaNormalize.screenKey(mapped) : EaNormalize.classScreen(mapped)
        if key != nil, budget.exhausted {
            e.noteBudgetDrops(1, where: "screen")
            return nil
        }
        return key
    }

    /// D68 c: the caller (the main thread for the SDK's hooks) only captures the raw name; the mapper, the
    /// normalization and the visit bookkeeping run on the Experience queue.
    func emitScreen(_ raw: String, source: String, action: String?) {
        let captured = EaNormalize.capture(raw)
        let (m, w) = now()
        post(droppable: true) { [self] e in
            guard let key = screenKey(for: captured, engine: e) else { return }
            let kind: String? = lock.locked {
                if key == currentScreen { return "same" }
                let prev = currentScreen
                var kind: String?
                if prev == nil {
                    kind = nil
                } else if action == "pop" || (history.count >= 2 && history[history.count - 2] == key) {
                    kind = "pop"
                } else if action == "replace" || action == "reset" {
                    kind = "replace"
                } else {
                    kind = "push"
                }
                if kind == "pop" {
                    if !history.isEmpty { history.removeLast() }
                    if history.last != key { history.append(key) }
                } else {
                    history.append(key)
                    if history.count > 20 { history.removeFirst() }
                }
                currentScreen = key
                return kind
            }
            if kind == "same" { return }
            let first = e.screen == nil
            e.newVisit(key, source: first ? "initial" : source, navKind: first ? nil : kind, mono: m, wall: w)
        }
    }

    /// Capture (re)started while a screen is on display (consent given on the first screen): its visit starts now.
    func resumeScreen(_ e: ExperienceEngine) {
        guard let key = lock.locked({ currentScreen }) else { return }
        let (m, w) = now()
        if e.capturing && e.screen == nil { e.newVisit(key, source: "initial", navKind: nil, mono: m, wall: w) }
    }

    // MARK: runtime hooks

    func onLifecycle(_ state: String) {
        let (m, w) = now()
        host.refreshPlatformAsync()
        switch state {
        case "resumed":
            post { [self] e in
                e.onForeground(mono: m, wall: w)
                resumeScreen(e)
            }
        case "paused":
            post { $0.onBackground(mono: m, wall: w) }
        default:
            break
        }
    }

    func onCollectionDisabled() { post { $0.onCollectionDisabled() } }

    func onRemoteConfig() {
        post { [self] e in
            e.evaluate()
            resumeScreen(e)
        }
    }

    func onFailure(eventId: String?, traceId: String?, capsuleId: String?, handled: Bool, kind: String, fatal: Bool) {
        let (m, w) = now()
        if fatal {
            // The process dies right after: sealed to disk on this thread, uploaded at the next launch.
            engine?.crash(eventId: eventId, traceId: traceId, capsuleId: capsuleId, mono: m, wall: w)
            return
        }
        post { $0.error(eventId: eventId, traceId: traceId, capsuleId: capsuleId, handled: handled, kind: kind, mono: m, wall: w) }
    }

    /// A hang that ended: [durationMs] is the measured time the main thread
    /// did not respond; the event is placed at the hang's start.
    func onHang(durationMs: Int) {
        let (m, w) = now()
        let d = max(durationMs, 0)
        post { $0.freeze(durationMs: d, kind: "hang", mono: m - d, wall: w - d) }
    }
}

/// [ExperienceHost] backed by the SDK session and the device. Platform
/// values that UIKit only gives on the main thread are cached there.
final class SessionExperienceHost: ExperienceHost, @unchecked Sendable {
    weak var session: BugCapsuleSession?
    let sdkName = eaSdkName
    let sdkVersion = eaSdkVersion
    let release: String?
    let environment: String
    private let lock = NSLock()
    private var deviceBlock = JSONObject()
    private var viewBlock: JSONObject = ["w": 390, "h": 844, "dpr": 3.0, "orientation": "portrait"]
    private var dir = "ltr"
    private let path = NWPathMonitor()
    private var lastPath: NWPath?
    private var warned = Set<String>()

    init(session: BugCapsuleSession) {
        self.session = session
        release = session.monitoring?.release ?? Monitoring.defaultRelease(session.config)
        environment = session.monitoring?.environment ?? Monitoring.defaultEnvironment(session.mode)
        path.pathUpdateHandler = { [weak self] p in self?.lock.locked { self?.lastPath = p } }
        path.start(queue: DispatchQueue(label: "com.bugcapsule.experience.path", qos: .utility))
    }

    deinit { path.cancel() }

    /// Reads device, window and layout direction (main thread).
    @MainActor
    func refreshPlatform() {
        guard let s = session else { return }
        var d = JSONObject()
        #if canImport(UIKit)
            let device = UIDevice.current
            d["os"] = "iOS"
            d["osVersion"] = .string(device.systemVersion.dartPrefix(50))
            switch device.userInterfaceIdiom {
            case .pad: d["deviceClass"] = "tablet"
            case .tv: d["deviceClass"] = "tv"
            case .mac: d["deviceClass"] = "desktop"
            case .phone: d["deviceClass"] = "mobile"
            default: d["deviceClass"] = "unknown"
            }
            if let model = Self.modelIdentifier() { d["model"] = .string(model) }
            let window = ExperienceUIKit.keyWindow()
            let direction = window.map { ExperienceUIKit.layoutDirection(of: $0) }
                ?? (UIApplication.shared.userInterfaceLayoutDirection == .rightToLeft ? "rtl" : "ltr")
            let size = window?.bounds.size ?? UIScreen.main.bounds.size
            let scale = window?.screen.scale ?? UIScreen.main.scale
            let view = Self.viewJSON(width: Double(size.width), height: Double(size.height), scale: Double(scale))
        #else
            let v = ProcessInfo.processInfo.operatingSystemVersion
            d["os"] = "macOS"
            d["osVersion"] = .string("\(v.majorVersion).\(v.minorVersion)")
            d["deviceClass"] = "desktop"
            let direction = "ltr"
            let view = Self.viewJSON(width: 1280, height: 800, scale: 2)
        #endif
        d["appVersion"] = .string(s.config.appVersion.dartPrefix(100))
        d["appBuild"] = .string(s.config.appBuild.dartPrefix(100))
        lock.locked {
            deviceBlock = d
            viewBlock = view
            dir = direction
        }
    }

    func refreshPlatformAsync() {
        DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.refreshPlatform() } }
    }

    /// The window in points (`{w, h, dpr, orientation}`).
    func setView(width: Double, height: Double, scale: Double) {
        let v = Self.viewJSON(width: width, height: height, scale: scale)
        lock.locked { viewBlock = v }
    }

    /// The window in points and its layout direction (`ltr`/`rtl`), read before an interaction is recorded
    /// (r2-contract v0.13: a rotation or direction change shows in the next event's `layoutRev`, not after a timer).
    func setLayout(width: Double, height: Double, scale: Double, direction: String) {
        let v = Self.viewJSON(width: width, height: height, scale: scale)
        let d = direction == "rtl" ? "rtl" : "ltr"
        lock.locked {
            viewBlock = v
            dir = d
        }
    }

    static func viewJSON(width: Double, height: Double, scale: Double) -> JSONObject {
        let w = min(max(Int(width.rounded()), 1), 20000)
        let h = min(max(Int(height.rounded()), 1), 20000)
        return [
            "w": .int(w), "h": .int(h), "dpr": .double(min(max((scale * 100).rounded() / 100, 0.5), 8)),
            "orientation": .string(h >= w ? "portrait" : "landscape"),
        ]
    }

    /// Hardware model identifier (`iPhone16,1`), never a serial or identifier for vendor.
    static func modelIdentifier() -> String? {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !sim.isEmpty { return String(sim.prefix(100)) }
        var info = utsname()
        uname(&info)
        let id = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return id.isEmpty ? nil : String(id.prefix(100))
    }

    private static let localePattern = EaPattern(#"^[A-Za-z]{2,3}(-[A-Za-z0-9]{1,8}){0,3}$"#)

    func collecting() -> Bool { session?.experienceCollecting ?? false }

    func remote() -> EaRemoteView? { session?.experienceRemoteView() }

    func refreshRemote() {
        guard let remote = session?.remote else { return }
        Task { await remote.refresh() }
    }

    func monitoringSid() -> String? { session?.monitoring?.health?.current?.sid }

    func traceId() -> String? { session?.monitoring?.tracer.activeSpan?.traceId }

    func captureDecision() -> String { session?.experienceCaptureDecision ?? "disabled" }

    func device() -> JSONObject {
        var d = lock.locked { deviceBlock }
        if d["os"] == nil {
            d["os"] = "iOS"
            d["osVersion"] = "unknown"
            d["deviceClass"] = "unknown"
        }
        let locale = Locale.current.identifier.replacingOccurrences(of: "_", with: "-").split(separator: "@").first.map(String.init) ?? ""
        if Self.localePattern.matches(locale) { d["locale"] = .string(String(locale.prefix(35))) }
        d["timezone"] = .string(String(TimeZone.current.identifier.prefix(64)))
        d["direction"] = .string(direction())
        return d
    }

    func view() -> JSONObject { lock.locked { viewBlock } }
    func direction() -> String { lock.locked { dir } }
    /// Experience labels and props only, after the shared rules (D54, D57 e): every device and app rule but the old
    /// auth-scheme rule; markers are left alone.
    func scrub(_ text: String) -> String { (session?.redactor ?? Redactor()).scrubTextAfterShared(text) }
    func isSensitiveKey(_ key: String) -> Bool { session?.redactor.isSensitiveKey(key) ?? Redactor().isSensitiveKey(key) }

    func unmetered() -> Bool? {
        guard let p = lock.locked({ lastPath }), p.status == .satisfied else { return nil }
        if p.isExpensive || p.isConstrained || p.usesInterfaceType(.cellular) { return false }
        return p.usesInterfaceType(.wifi) || p.usesInterfaceType(.wiredEthernet) ? true : nil
    }

    func log(_ message: String) {
        let first = lock.locked { warned.insert(message).inserted }
        if first { BugCapsuleLog.warn("experience: \(message)") }
    }
}
