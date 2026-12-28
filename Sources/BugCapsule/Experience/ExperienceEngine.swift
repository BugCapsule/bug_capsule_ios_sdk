import Foundation

/// The project config as the engine sees it (nil host remote = no backend).
struct EaRemoteView: Sendable {
    var fresh: Bool
    var fetchedThisSession: Bool
    /// The global capture switch (`enabled`); false = kill switch.
    var enabled: Bool
    /// The backend refused the credential.
    var rejected: Bool
    var block: JSONObject?
}

/// What the engine needs from the SDK runtime and the platform (tests pass a fake).
protocol ExperienceHost: AnyObject, Sendable {
    var sdkName: String { get }
    var sdkVersion: String { get }
    var release: String? { get }
    var environment: String { get }
    /// False when collection is off (`setCollectionEnabled(false)`, `enabled: false`) or replaying.
    func collecting() -> Bool
    func remote() -> EaRemoteView?
    func refreshRemote()
    func monitoringSid() -> String?
    func traceId() -> String?
    func captureDecision() -> String
    /// Safe device context (contract §2.1.2).
    func device() -> JSONObject
    /// Window size in points and orientation (`{w, h, dpr, orientation}`).
    func view() -> JSONObject
    func direction() -> String
    func scrub(_ text: String) -> String
    func isSensitiveKey(_ key: String) -> Bool
    /// True on Wi-Fi/ethernet, false on cellular or constrained, nil when unknown.
    func unmetered() -> Bool?
    func log(_ message: String)
}

protocol EaClock: Sendable {
    func wall() -> Int
    func mono() -> Int
}

struct EaSystemClock: EaClock {
    func wall() -> Int { epochMs() }
    func mono() -> Int { Int(uptime() * 1000) }
}

/// Runs engine work off the main thread (the SDK's EA queue; tests run it by hand).
protocol EaScheduler: Sendable {
    func post(_ task: @escaping @Sendable () -> Void)
    /// Returns a cancel function.
    func schedule(_ delayMs: Int, _ task: @escaping @Sendable () -> Void) -> @Sendable () -> Void
}

/// A serial background queue.
final class EaQueueScheduler: EaScheduler, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.bugcapsule.experience", qos: .utility)

    func post(_ task: @escaping @Sendable () -> Void) { queue.async(execute: task) }

    func schedule(_ delayMs: Int, _ task: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let cancelled = EaFlag()
        queue.asyncAfter(deadline: .now() + .milliseconds(max(delayMs, 0))) {
            if !cancelled.value { task() }
        }
        return { cancelled.set() }
    }
}

/// A thread-safe one-way flag.
final class EaFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool { lock.locked { _value } }
    func set() { lock.locked { _value = true } }
}

struct EaConsent: Sendable {
    var analytics: Bool
    var recording: Bool
    var recordingAnswered: Bool
}

/// The visual recorder (masked frames); built by the factory when a session is recorded.
protocol EaRecorder: AnyObject, Sendable {
    /// `live` stores chunks; otherwise the last `bufferMs` stay in memory until `promote`.
    func start(live: Bool)
    func promote()
    func newVisit()
    /// Closes the open chunk now (flush, background).
    func checkpoint()
    func stop()
}

protocol EaRecorderHost: AnyObject, Sendable {
    var maskAllText: Bool { get }
    var quality: Int { get }
    var fps: Double { get }
    var bufferMs: Int { get }
    var sessionId: String { get }
    func t(_ mono: Int) -> Int
    func screenVisitId() -> String?
    func nextChunkIndex() -> Int
    /// Queues an encoded chunk (gzip JSON); false when recording must stop.
    func store(_ gzipped: Data, chunkIndex: Int) -> Bool
    func active() -> Bool
    func log(_ message: String)
}

typealias EaRecorderFactory = @Sendable (EaRecorderHost) -> EaRecorder?

/// Persisted session state (`state/session`).
final class EaSession: @unchecked Sendable {
    let id: String
    let startedAt: Int
    let startMono: Int
    let anonymousId: String
    var who: String?
    let rate: Double
    let sampled: Bool
    let continuationOf: String?
    var recState: EaRecordingState?
    var recRate = 0.0
    var recReason: String?
    var lastScreen: String?
    var nextSeq = 0
    /// First seq not yet sealed into a persisted batch (restored after a relaunch).
    var sealedNext = 0
    var events = 0
    var dropped = 0
    var lastActivity: Int
    var backgroundAt: Int?
    var backgroundAtMono: Int?
    var ended = false
    var nextChunk = 0
    var chunksSent = 0

    init(
        id: String, startedAt: Int, startMono: Int, anonymousId: String, who: String?, rate: Double, sampled: Bool,
        continuationOf: String?
    ) {
        self.id = id
        self.startedAt = startedAt
        self.startMono = startMono
        self.anonymousId = anonymousId
        self.who = who
        self.rate = rate
        self.sampled = sampled
        self.continuationOf = continuationOf
        lastActivity = startedAt
    }

    var json: JSONValue {
        func opt(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
        func optI(_ i: Int?) -> JSONValue { i.map { .int($0) } ?? .null }
        let o: JSONObject = [
            "id": .string(id), "startedAt": .int(startedAt), "startMono": .int(startMono), "anonymousId": .string(anonymousId),
            "who": opt(who), "rate": .double(rate), "sampled": .bool(sampled), "continuationOf": opt(continuationOf),
            "recState": opt(recState?.rawValue), "recRate": .double(recRate), "recReason": opt(recReason),
            "lastScreen": opt(lastScreen), "sealedNext": .int(sealedNext), "events": .int(events), "dropped": .int(dropped),
            "lastActivity": .int(lastActivity), "backgroundAt": optI(backgroundAt), "backgroundAtMono": optI(backgroundAtMono),
            "ended": .bool(ended), "nextChunk": .int(nextChunk), "chunksSent": .int(chunksSent),
        ]
        return .object(o)
    }

    static func from(_ j: JSONObject) -> EaSession? {
        guard let id = j["id"]?.stringValue, let startedAt = j["startedAt"]?.intValue, let startMono = j["startMono"]?.intValue,
            let anon = j["anonymousId"]?.stringValue, let rate = j["rate"]?.doubleValue, let sampled = j["sampled"]?.boolValue
        else { return nil }
        let s = EaSession(
            id: id, startedAt: startedAt, startMono: startMono, anonymousId: anon, who: j["who"]?.stringValue, rate: rate,
            sampled: sampled, continuationOf: j["continuationOf"]?.stringValue)
        s.recState = j["recState"]?.stringValue.flatMap(EaRecordingState.init(rawValue:))
        s.recRate = j["recRate"]?.doubleValue ?? 0
        s.recReason = j["recReason"]?.stringValue
        s.lastScreen = j["lastScreen"]?.stringValue
        s.sealedNext = j["sealedNext"]?.intValue ?? 0
        s.nextSeq = s.sealedNext
        s.events = j["events"]?.intValue ?? 0
        s.dropped = j["dropped"]?.intValue ?? 0
        s.lastActivity = j["lastActivity"]?.intValue ?? startedAt
        s.backgroundAt = j["backgroundAt"]?.intValue
        s.backgroundAtMono = j["backgroundAtMono"]?.intValue
        s.ended = j["ended"]?.boolValue ?? false
        s.nextChunk = j["nextChunk"]?.intValue ?? 0
        s.chunksSent = j["chunksSent"]?.intValue ?? 0
        return s
    }
}

final class EaScreen: @unchecked Sendable {
    let key: String
    let visitId: String
    let source: String
    let enteredMono: Int
    var activeMs: Int
    var lastMark: Int
    var visible: Bool
    let override: Bool

    init(key: String, visitId: String, source: String, enteredMono: Int, lastMark: Int, override: Bool) {
        self.key = key
        self.visitId = visitId
        self.source = source
        self.enteredMono = enteredMono
        activeMs = 0
        self.lastMark = lastMark
        visible = true
        self.override = override
    }
}

/// Element of a ui.* event, resolved on the main thread (no text unless allowed).
struct EaTarget: Sendable {
    var element: JSONObject
    var x: Double
    var y: Double
    var relX: Double?
    var relY: Double?
    /// D68 c: the element is raw, as the main thread captured it (`EaNormalize.capturedElement` normalizes it here).
    var captured = false
    /// r2-contract v0.13: the window `view` with `scrollY`/`docH` of the vertical scroll container under the touch,
    /// and the touch's `pos.docY`. Nil on fixed chrome. Numbers only.
    var view: JSONObject? = nil
    var docY: Double? = nil
    /// The window (points) and direction read on the main thread when the gesture ended: the event's `layoutRev`
    /// follows a rotation or direction change at once, whatever the cached host view says (r2-contract v0.13).
    var layout: EaLayout? = nil
}

struct EaLayout: Sendable, Equatable {
    var w: Int
    var h: Int
    var direction: String
}

struct EaStats: Sendable {
    var recorded = 0
    var sealed = 0
    var dropped = 0
    var sent = 0
    var rejected = 0
    var purged = 0
    /// D66 b `ea_props_dropped_budget`: props, labels and events dropped because their scrub budget ran out. Local
    /// only (status and log); never uploaded.
    var propsDroppedBudget = 0
}

/// The Experience Analytics engine: session rules, event pipeline,
/// sampling, consent, kill switch, batching, uploads and recording
/// orchestration. Platform hooks (touches, screens, frames) live in the
/// UIKit glue; this class has no UIKit dependency so the rules are tested
/// on the macOS host. Every method takes the engine lock and does memory
/// work on the caller's thread, except `flushNow` / `sealSync` (disk,
/// network), which run on the EA queue (or, for a crash, on the crashing thread).
final class ExperienceEngine: @unchecked Sendable {
    static let sessionKey = "session"
    static let anonKey = "anonymous_id"
    static let ackedKey = "acked"
    static let recDayKey = "rec_day"
    static let upDayKey = "up_day"
    static let consentAnalytics = "consent_analytics"
    static let consentRecording = "consent_recording"
    static let backoffBaseMs = 2_000
    static let backoffMaxMs = 5 * 60_000
    /// A tap followed by a screen change within this window got a response.
    static let responseWindowMs = 1_500
    static let recordingMarker = #""recording":{"state":"recording""#
    private static let traced: Set<String> = ["error", "screen.view", "ui.tap", "custom", "outcome", "freeze"]
    static let uuidPattern = EaPattern(#"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#)
    private static let tracePattern = EaPattern(#"^[0-9a-f]{32}$"#)
    private static let capsulePattern = EaPattern(#"^[A-Za-z0-9_.:-]{1,100}$"#)

    private let host: ExperienceHost
    let options: BugCapsuleExperienceOptions
    let store: ExperienceStore
    private let transport: ExperienceTransport?
    private let scheduler: EaScheduler
    private let clock: EaClock
    private let consent: @Sendable () -> EaConsent
    private let random: @Sendable () -> Double
    private let recorderFactory: EaRecorderFactory?

    private let lock = NSRecursiveLock()
    private var _state: BugCapsuleExperienceState = .off
    private(set) var eff: EaEffective?
    private var _session: EaSession?
    private var _screen: EaScreen?
    private var _stats = EaStats()

    private var started = false
    private var pending: [EaEvent] = []
    /// `identify` calls made while the config was pending: the user id of each
    /// buffered `identity.identify` event, applied at its position (D39).
    private var pendingIdentify: [String: String] = [:]
    /// `identify` called while nothing was captured: applied (with its
    /// `identity.identify` event) when a session starts, never to earlier events.
    private var deferredUserId: String?
    /// Buffered events a `reset()` dropped before any session existed: reported as `dropped` by the next session.
    private var pendingDropped = 0
    private var buffer: [EaEvent] = []
    private var userId: String?
    private var layoutVersion: String
    private var configVersion = 0
    private var serverRefused = false
    private var haltedPurged = false
    private var flushTimer: (@Sendable () -> Void)?
    private var lastSessionWrite = 0

    // Uploads.
    private var failures = [0, 0]
    private var retryAt = [0, 0]
    private var epoch = 0
    private var acked: [String] = []

    // Recording.
    private var recorder: EaRecorder?
    private var recStartedAt = 0
    private var chunkBytes = 0
    private var finishing: (String, Int)?

    /// The last tap (seq, mono, visit) for `ui.response` navigation signals.
    private var lastTap: (seq: Int, mono: Int, visit: String?)?

    init(
        host: ExperienceHost, options: BugCapsuleExperienceOptions, store: ExperienceStore, transport: ExperienceTransport?,
        scheduler: EaScheduler, clock: EaClock, consent: @escaping @Sendable () -> EaConsent,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }, recorderFactory: EaRecorderFactory? = nil
    ) {
        self.host = host
        self.options = options
        self.store = store
        self.transport = transport
        self.scheduler = scheduler
        self.clock = clock
        self.consent = consent
        self.random = random
        self.recorderFactory = recorderFactory
        layoutVersion = options.layoutVersion
    }

    /// D70 a: what other threads read (the main thread on every touch, `status`), published when the outermost locked
    /// section ends, behind a leaf lock that is only held to copy it. No reader waits for the engine lock, and no
    /// scrub runs under the engine lock (they run on the Experience queue first; the lock only guards the append).
    struct Snapshot: Sendable {
        var state: BugCapsuleExperienceState = .off
        var eff: EaEffective?
        var screen: EaScreen?
        var sessionId: String?
        var recState: EaRecordingState?
        var stats = EaStats()
    }
    private let snapLock = NSLock()
    private var _snap = Snapshot()
    private var depth = 0

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        depth += 1
        defer {
            depth -= 1
            if depth == 0 { publish() }
            lock.unlock()
        }
        return try body()
    }

    private func publish() {
        let next = Snapshot(state: _state, eff: eff, screen: _screen, sessionId: _session?.id, recState: _session?.recState, stats: _stats)
        snapLock.lock()
        _snap = next
        snapLock.unlock()
    }

    /// The last published snapshot (lock-free for the engine lock; a copy under the leaf lock).
    var snapshot: Snapshot {
        snapLock.lock()
        defer { snapLock.unlock() }
        return _snap
    }

    var state: BugCapsuleExperienceState { snapshot.state }
    var session: EaSession? { locked { _session } }
    var screen: EaScreen? { snapshot.screen }
    var stats: EaStats { snapshot.stats }
    var effective: EaEffective? { snapshot.eff }
    var capturing: Bool { let st = snapshot.state; return st == .active || st == .pending }
    var recorderRunning: Bool { locked { recorder != nil } }

    private func log(_ m: String) { host.log(m) }

    // MARK: lifecycle

    func start() {
        locked {
            if started { return }
            started = true
            userId = nil  // never persisted: identify() applies to this process and forward only (D6)
            evaluate()
        }
    }

    /// Re-checks consent, collection, project config and kill switch.
    func evaluate() {
        locked {
            guard started else { return }
            let c = consent()
            if !c.analytics { return onAnalyticsConsentWithdrawn() }
            if !host.collecting() { return onCollectionDisabled() }
            guard let r = host.remote() else { return halt(.notConfigured, purge: false) }
            // A refusal by the Experience Analytics endpoints (403/404) holds for this process.
            if _state == .unsupported || serverRefused { return }
            if r.rejected || !r.enabled { return halt(.disabled, purge: true) }
            // Fail closed: a config fetched in this process, or a cached one within its TTL.
            if !r.fetchedThisSession && !r.fresh { return toPending() }
            guard let remote = EaRemoteExperience.parse(r.block), remote.enabled else { return halt(.disabled, purge: true) }
            eff = EaEffective(remote: remote, app: options)
            if remote.version > configVersion { configVersion = remote.version }
            switch _state {
            case .active: applyRecordingDecision()
            case .sampledOut: break
            default: activate()
            }
        }
    }

    private func toPending() {
        if _state == .active || _state == .pending { return }
        _state = .pending
        haltedPurged = false
    }

    private func readSession() -> EaSession? {
        guard let text = store.get(Self.sessionKey), let j = (try? JSON.parse(text))?.objectValue else { return nil }
        return EaSession.from(j)
    }

    private func writeSession(force: Bool = true) {
        guard let s = _session else { return }
        let now = clock.wall()
        if !force && now - lastSessionWrite < 5_000 { return }
        lastSessionWrite = now
        store.put(Self.sessionKey, JSON.encode(s.json))
    }

    func anonymousId() -> String {
        if let id = store.get(Self.anonKey)?.trimmingCharacters(in: .whitespacesAndNewlines), Self.uuidPattern.matches(id) {
            return id
        }
        let id = uuidV4()
        store.put(Self.anonKey, id)
        return id
    }

    @discardableResult
    private func rotateAnonymousId() -> String {
        let id = uuidV4()
        store.put(Self.anonKey, id)
        return id
    }

    private func newSession(_ e: EaEffective, startedAt: Int, startMono: Int, anon: String, continuationOf: String?) -> EaSession {
        EaSession(
            id: uuidV4(), startedAt: startedAt, startMono: startMono, anonymousId: anon, who: nil, rate: e.analyticsRate,
            sampled: e.analyticsRate > 0 && random() < e.analyticsRate, continuationOf: continuationOf)
    }

    private func activate() {
        guard let e = eff else { return }
        let timeout = e.backgroundTimeoutMs
        let now = clock.wall()
        let mono = clock.mono()
        let prior = readSession()
        let anon = anonymousId()
        var resumable = false
        if let p = prior, !p.ended, p.anonymousId == anon, let bg = p.backgroundAt, (0...timeout).contains(now - bg) {
            // A relaunch within the background timeout continues the session;
            // after a device restart the uptime clock went back, so it can't.
            resumable = mono >= p.startMono
        }
        var s: EaSession
        var fresh = false
        if resumable, let p = prior {
            s = p
            s.backgroundAt = nil
            s.backgroundAtMono = nil
            s.nextSeq = s.sealedNext
        } else {
            if let p = prior, !p.ended, p.sampled, p.anonymousId == anon { closeOrphan(p) }
            fresh = true
            let first = pending.map(\.mono).min() ?? mono
            let firstWall = pending.map(\.ts).min() ?? now
            let split = prior != nil && prior!.anonymousId == anon && prior!.backgroundAt != nil
            s = newSession(e, startedAt: min(now, firstWall), startMono: min(mono, first), anon: anon, continuationOf: split ? prior!.id : nil)
        }
        _session = s
        if pendingDropped > 0 {
            s.dropped += pendingDropped
            pendingDropped = 0
        }
        writeSession()
        if !s.sampled {
            _state = .sampledOut
            pending = []
            return
        }
        _state = .active
        haltedPurged = false
        let queued = pending
        pending = []
        if fresh {
            let start = base("session.start", s.startMono, s.startedAt)
            start.view = host.view()
            push(start)
        }
        for ev in queued {
            if let uid = pendingIdentify.removeValue(forKey: ev.eventId) {
                applyIdentify(uid, mono: ev.mono, wall: ev.ts, event: ev)
            } else {
                push(ev)
            }
        }
        pendingIdentify = [:]
        if let d = deferredUserId {
            deferredUserId = nil
            applyIdentify(d, mono: clock.mono(), wall: clock.wall(), event: nil)
        }
        applyRecordingDecision()
        scheduleFlushTimer()
        scheduler.post { [self] in flushNow() }
    }

    /// A session the previous process left open (killed in the background
    /// past the timeout, or killed in the foreground): it ends at its last
    /// known activity, so it is not left "in progress".
    private func closeOrphan(_ prior: EaSession) {
        let at = prior.backgroundAt ?? prior.lastActivity
        let atMono = prior.backgroundAtMono ?? (prior.startMono + (at - prior.startedAt))
        let end = base("session.end", atMono, at)
        end.props = ["reason": .string(prior.backgroundAt != nil ? "background" : "abnormal")]
        end.seq = prior.sealedNext
        end.t = max(atMono - prior.startMono, 0)
        prior.ended = true
        sealEvents(prior, [end], blockFor(prior))
        prior.sealedNext += 1
    }

    private func scheduleFlushTimer() {
        flushTimer?()
        let every = (eff?.remote.flushIntervalSeconds ?? 10) * 1000
        let ep = epoch
        flushTimer = scheduler.schedule(every) { [self] in
            flushNow()
            locked { if ep == epoch && _state == .active { scheduleFlushTimer() } }
        }
    }

    /// Stops capture. [purge] also deletes queued batches/chunks and the session.
    func halt(_ next: BugCapsuleExperienceState, purge: Bool) {
        locked {
            if _state == next && (!purge || haltedPurged) { return }
            haltedPurged = purge
            _state = next
            flushTimer?()
            flushTimer = nil
            stopRecorder()
            pending = []
            buffer = []
            _screen = nil
            lastTap = nil
            if purge {
                purgeLocal()
                _session = nil
                store.remove(Self.sessionKey)
                userId = nil
                deferredUserId = nil
            }
            pendingIdentify = [:]
        }
    }

    private func purgeLocal() {
        _stats.purged += 1
        epoch += 1
        failures = [0, 0]
        retryAt = [0, 0]
        acked = []
        finishing = nil
        store.remove(Self.ackedKey)
        store.purge(nil)
    }

    /// `stop()`: capture ends, queued data is deleted.
    func stop() {
        locked {
            halt(.off, purge: true)
            started = false
        }
    }

    /// SDK shutdown: buffered events are sealed (kept for the next launch).
    func dispose() {
        locked {
            flushTimer?()
            flushTimer = nil
            stopRecorder()
        }
        sealSync()
        locked {
            _state = .off
            started = false
            epoch += 1
        }
    }

    /// Consent withdrawn for analytics: stop and delete everything queued.
    /// The pseudonymous device id goes too, so activity after a later re-consent is not linked to earlier activity.
    func onAnalyticsConsentWithdrawn() {
        locked {
            halt(.consentRequired, purge: true)
            store.remove(Self.anonKey)
        }
    }

    /// Consent withdrawn for recording: queued chunks go, analytics continue.
    func onRecordingConsentWithdrawn() {
        locked {
            purgeChunks()
            applyRecordingDecision()
        }
    }

    func onCollectionDisabled() {
        locked {
            halt(.collectionDisabled, purge: true)
            store.remove(Self.anonKey)
        }
    }

    // MARK: events

    func base(_ type: String, _ mono: Int, _ wall: Int) -> EaEvent { EaEvent(type: type, mono: mono, ts: wall) }

    /// Adds an event from autocapture or the API (nil when not capturing).
    @discardableResult
    func add(_ e: EaEvent) -> EaEvent? {
        locked {
            guard _state == .active || _state == .pending else { return nil }
            if let sc = _screen, e.screenKey == nil, e.type != "session.start", e.type != "session.end" {
                e.screenKey = sc.key
                e.screenVisitId = sc.visitId
            }
            if e.type.hasPrefix("ui.") && e.screenKey == nil { return nil }  // a ui event needs a screen (validator)
            if e.type.hasPrefix("ui.") || e.type == "screen.view" { e.layoutRev = e.layoutRev ?? layoutRev() }
            if e.traceId == nil, Self.traced.contains(e.type), let t = host.traceId(), Self.isTrace(t) { e.traceId = t }
            if e.encoded().utf8.count > Ea.maxEventBytes - 200 {
                e.props = nil
                e.element?["label"] = nil
                if e.encoded().utf8.count > Ea.maxEventBytes - 200 {
                    _stats.dropped += 1
                    return nil
                }
            }
            if _state == .pending {
                if pending.count < Ea.maxPending { pending.append(e) } else { _stats.dropped += 1 }
                return e
            }
            push(e)
            return e
        }
    }

    private func push(_ e: EaEvent) {
        guard let s = _session, _state == .active else { return }
        let max = eff?.remote.maxEventsPerSession ?? 5000
        if s.events >= max && !Ea.isControl(e.type) {
            s.dropped += 1
            _stats.dropped += 1
            return
        }
        s.events += 1
        e.seq = s.nextSeq
        s.nextSeq += 1
        e.t = Swift.max(e.mono - s.startMono, 0)
        if !["app.lifecycle", "session.end", "freeze", "error"].contains(e.type) {
            s.lastActivity = Swift.max(s.lastActivity, e.ts)
            writeSession(force: false)
        }
        buffer.append(e)
        _stats.recorded += 1
        if buffer.count >= Ea.sealAt { scheduler.post { [self] in flushNow() } }
    }

    private func layoutRev() -> String {
        let v = host.view()
        return EaNormalize.layoutRev(layoutVersion, direction: host.direction(), w: v["w"]?.intValue ?? 0, h: v["h"]?.intValue ?? 0)
    }

    func setLayoutVersion(_ v: String?) { locked { layoutVersion = EaNormalize.layoutVersion(v) } }

    /// Session block of a batch (a snapshot: a later identify/reset never changes who earlier events belong to).
    private func blockFor(_ s: EaSession) -> JSONObject {
        let c = consent()
        var recording = JSONObject()
        recording["state"] = .string(wireRecording(s, s.recState ?? .disabled).rawValue)
        recording["rate"] = .double(min(max(s.recRate, 0), 1))
        if let r = s.recReason { recording["reason"] = .string(r) }
        var b = JSONObject()
        b["id"] = .string(s.id)
        b["startedAt"] = .int(s.startedAt)
        b["anonymousId"] = .string(s.anonymousId)
        // Linked to a person only when the project turned identity on (backend default off) and only forward (D6).
        if let userId, eff?.remote.identityEnabled == true, _session === s { b["userId"] = .string(userId) }
        if let sid = host.monitoringSid(), Self.uuidPattern.matches(sid) { b["monitoringSid"] = .string(sid) }
        b["sampling"] = [
            "analytics": ["rate": .double(min(max(s.rate, 0.000001), 1)), "reason": "sampled_in"],
            "recording": .object(recording),
            "capsule": ["decision": .string(host.captureDecision())],
        ]
        b["consent"] = [
            "analytics": "granted",
            "recording": .string(c.recording ? "granted" : c.recordingAnswered ? "denied" : "unknown"),
        ]
        b["device"] = .object(host.device())
        if configVersion > 0 { b["configVersion"] = .int(configVersion) }
        if let c = s.continuationOf { b["continuationOf"] = .string(c) }
        return b
    }

    /// The server alone sets `budget_exceeded`: a device budget or server stop is `not_sampled` before any chunk, `partial` after.
    private func wireRecording(_ s: EaSession, _ st: EaRecordingState) -> EaRecordingState {
        st != .budgetExceeded ? st : s.chunksSent > 0 ? .partial : .notSampled
    }

    private func batchJSON(_ block: JSONObject, _ events: [EaEvent], dropped: Int) -> Data {
        var head = JSONObject()
        head["schema"] = .int(Ea.schema)
        head["sentAt"] = .int(0)
        head["sdk"] = ["name": .string(host.sdkName.dartPrefix(50)), "version": .string(host.sdkVersion.dartPrefix(50))]
        head["platform"] = .string(Ea.platform)
        // D46: screen keys are native screen names (the backend never reads a `#` fragment as a route).
        head["routeMode"] = .string(EaPrivacy.routeModeNative)
        if let r = host.release { head["release"] = .string(r.dartPrefix(200)) }
        head["environment"] = .string(host.environment.dartPrefix(64))
        if dropped > 0 { head["dropped"] = .int(dropped) }
        head["session"] = .object(block)
        var json = JSON.encode(.object(head))
        json.removeLast()
        json += #","events":["#
        for (i, e) in events.enumerated() {
            if i > 0 { json += "," }
            json += e.encoded()
        }
        json += "]}"
        return Data(json.utf8)
    }

    private func batchLimits() -> EaQueueLimits {
        let remoteBytes = eff.map(\.remote.offlineQueueBytes).flatMap { $0 > 0 ? $0 : nil }
        return EaQueueLimits(
            maxCount: options.queueMaxBatches, maxBytes: remoteBytes.map { min(options.queueMaxBytes, $0) } ?? options.queueMaxBytes,
            maxAgeMs: options.queueMaxAgeMs)
    }

    private func chunkLimits() -> EaQueueLimits {
        EaQueueLimits(maxCount: options.chunkQueueMaxCount, maxBytes: options.chunkQueueMaxBytes, maxAgeMs: options.chunkQueueMaxAgeMs)
    }

    /// Writes [events] of [s] as persisted batches (≤ 500 events, ≤ 1 MiB each). Disk work.
    private func sealEvents(_ s: EaSession, _ events: [EaEvent], _ block: JSONObject) {
        var i = 0
        while i < events.count {
            var bytes = 0
            var n = 0
            while i + n < events.count && n < Ea.maxEventsPerBatch && bytes < Ea.maxBatchRawBytes - Ea.maxEventBytes {
                bytes += events[i + n].encoded().utf8.count + 1
                n += 1
            }
            let slice = Array(events[i..<(i + n)])
            i += n
            let dropped = s.dropped
            s.dropped = 0
            let body = batchJSON(block, slice, dropped: dropped)
            let r = store.enqueue(.batch, sessionId: s.id, bytes: body, limits: batchLimits(), events: slice.count, carried: dropped)
            if r.kept { _stats.sealed += slice.count }
            // Queue bounds hit (offline too long): the oldest went; their count travels in the next batch.
            let lost = r.events + (r.kept ? 0 : slice.count)
            let carried = r.carried + (r.kept ? 0 : dropped)
            if lost + carried > 0 {
                _stats.dropped += lost
                (_session ?? s).dropped += lost + carried
            }
            s.sealedNext = max(s.sealedNext, (slice.last?.seq ?? -1) + 1)
        }
    }

    /// Seals the buffered events now on the calling thread (crash, dispose, flush).
    func sealSync() {
        locked {
            guard let s = _session, !buffer.isEmpty else { return }
            let items = buffer
            buffer = []
            sealEvents(s, items, blockFor(s))
            if _session === s { writeSession() }
        }
    }

    // MARK: uploads

    /// Seals and uploads both queues (EA queue).
    func flushNow() {
        guard state == .active else { return }
        locked { recorder }?.checkpoint()
        sealSync()
        upload(.batch)
        if locked({ !acked.isEmpty }) { upload(.chunk) }
    }

    private func uploadAllowed(_ kind: EaQueueKind) -> Bool {
        guard _state == .active, consent().analytics, host.collecting(), let r = host.remote(), !r.rejected, r.enabled else {
            return false
        }
        if kind == .chunk {
            guard !acked.isEmpty, consent().recording, let e = eff else { return false }
            // Device budget (budgets.maxUploadBytesPerDevicePerDay) applies to recordings; analytics stay complete.
            if uploadedToday() >= e.remote.maxUploadBytesPerDevicePerDay { return false }
            if e.wifiOnly && host.unmetered() != true { return false }
        }
        return true
    }

    private func upload(_ kind: EaQueueKind) {
        guard let t = transport else { return }
        let idx = kind.rawValue
        let snapshot: (Int, [EaQueueRecord])? = locked {
            if retryAt[idx] > clock.wall() { return nil }
            let lost = store.expire(kind, kind == .batch ? batchLimits() : chunkLimits())
            if lost.events > 0 { _session?.dropped += lost.events + lost.carried }
            return (epoch, store.list(kind))
        }
        guard let (ep, records) = snapshot else { return }
        for rec in records {
            var stop = false
            let body: Data? = locked {
                if ep != epoch || !uploadAllowed(kind) {
                    stop = true
                    return nil
                }
                if kind == .chunk && !acked.contains(rec.sessionId) { return nil }
                do { return try rec.read() } catch {
                    store.delete(rec)
                    return nil
                }
            }
            if stop { return }
            guard let body else { continue }
            let result = kind == .batch ? t.sendBatch(Self.withSentAt(body, clock.wall())) : t.sendChunk(body)
            let cont: Bool = locked {
                if ep != epoch { return false }  // purged while in flight: forget the result
                switch result {
                case .retry(_, let retryAfterMs):
                    failures[idx] += 1
                    let exp = min(Self.backoffMaxMs, Self.backoffBaseMs * (1 << min(failures[idx] - 1, 16)))
                    var delay = Int((Double(exp) * (0.8 + random() * 0.4)).rounded())
                    if let ra = retryAfterMs, ra > delay { delay = ra }
                    retryAt[idx] = clock.wall() + delay
                    _ = scheduler.schedule(delay) { [self] in upload(kind) }
                    return false
                case .disabled, .unsupported:
                    onRefused(kind, result)
                    return false
                default:
                    failures[idx] = 0
                    retryAt[idx] = 0
                    store.delete(rec)
                    onResult(kind, rec, body, result)
                    return true
                }
            }
            if !cont { return }
        }
    }

    private func onRefused(_ kind: EaQueueKind, _ result: EaSendResult) {
        let unsupported: Bool
        if case .unsupported = result { unsupported = true } else { unsupported = false }
        if kind == .chunk {
            // Recording refused (project recording off, session not recording): analytics continue.
            endRecording(unsupported ? .unsupportedPlatform : (_session?.chunksSent ?? 0) > 0 ? .partial : .disabled)
            purgeChunks()
            return
        }
        if unsupported {
            log("this backend has no Experience Analytics (404); off for this process, queued data kept")
            halt(.unsupported, purge: false)
            return
        }
        log("the backend refused Experience Analytics (403 capture_disabled); capture stopped and the queue deleted")
        serverRefused = true
        halt(.disabled, purge: true)
        host.refreshRemote()
    }

    private func onResult(_ kind: EaQueueKind, _ rec: EaQueueRecord, _ body: Data, _ result: EaSendResult) {
        if case .rejected(let code) = result {
            _stats.rejected += 1
            if kind == .chunk && code == "quota_exceeded" {
                endRecording(.budgetExceeded)
                purgeChunks()
            }
            return
        }
        guard case .ok(let maybe) = result else { return }
        let json = maybe ?? JSONObject()
        let directive = json["session"]?["recording"]?.stringValue
        if kind == .chunk {
            if _session?.id == rec.sessionId { _session?.chunksSent += 1 }
            addUploaded(rec.size)
            if directive == "stop" && _session?.recState == .recording {
                endRecording(.budgetExceeded)
                purgeChunks()
            }
            return
        }
        _stats.sent += 1
        _stats.rejected += json["rejected"]?.arrayValue?.count ?? 0
        // The server accepts chunks once a batch told it this session is recording (contract §2.2).
        if directive != "stop", let text = String(data: body, encoding: .utf8), text.contains(Self.recordingMarker) {
            if !acked.contains(rec.sessionId) { acked.append(rec.sessionId) }
            while acked.count > 20 { acked.removeFirst() }
            store.put(Self.ackedKey, acked.joined(separator: ","))
        }
        if directive == "stop" && _session?.recState == .recording {
            // Server directive (e.g. project recording budget used up): stop and drop unsent chunks.
            endRecording((_session?.chunksSent ?? 0) > 0 ? .partial : .budgetExceeded)
            purgeChunks()
        }
        if let v = json["configVersion"]?.intValue, v > configVersion {
            configVersion = v
            host.refreshRemote()
        }
    }

    /// Milliseconds until the next retry of [kind] (0 when not backing off).
    func backoffMs(_ kind: EaQueueKind) -> Int { locked { max(0, retryAt[kind.rawValue] - clock.wall()) } }

    // MARK: screens

    private func accrue(_ at: Int) {
        guard let sc = _screen else { return }
        if sc.visible { sc.activeMs += min(max(at - sc.lastMark, 0), Ea.idleMs) }
        sc.lastMark = at
    }

    /// Marks user activity for active dwell.
    func activity(_ mono: Int) { locked { accrue(mono) } }

    /// Ends the current visit (screen.leave) and starts a new one (screen.view).
    func newVisit(_ rawKey: String, source: String, navKind: String?, mono: Int, wall: Int, override: Bool = false) {
        // D70 a: normalized before the lock is taken (callers on the Experience queue, outside a locked section).
        guard capturing, let key = EaNormalize.screenKey(rawKey) else { return }
        startVisit(key, source: source, navKind: navKind, mono: mono, wall: wall, override: override)
    }

    /// [key] is normalized.
    private func startVisit(_ key: String, source: String, navKind: String?, mono: Int, wall: Int, override: Bool = false) {
        locked {
            guard _state == .active || _state == .pending else { return }
            let prev = _screen
            if let prev, prev.key == key, !override { return }
            if let prev {
                if let tap = lastTap, tap.visit == prev.visitId, (0...Self.responseWindowMs).contains(mono - tap.mono) {
                    // The tap that led here got a response (input to dead-tap detection).
                    let r = base("ui.response", mono, wall)
                    r.props = ["forSeq": .int(tap.seq), "kind": "navigation", "afterMs": .int(mono - tap.mono)]
                    add(r)
                }
                lastTap = nil
                if let navKind {
                    let n = base("nav.change", mono, wall)
                    n.props = ["from": .string(prev.key), "to": .string(key), "kind": .string(navKind)]
                    add(n)
                }
                leave(prev, exit: false, mono: mono, wall: wall)
            } else if source == "initial", let navKind, let last = _session?.lastScreen {
                let n = base("nav.change", mono, wall)
                n.props = ["from": .string(last), "to": .string(key), "kind": .string(navKind)]
                add(n)
            }
            _screen = EaScreen(key: key, visitId: uuidV4(), source: source, enteredMono: mono, lastMark: mono, override: override)
            let v = base("screen.view", mono, wall)
            v.view = host.view()
            v.props = ["source": .string(source)]
            add(v)
            if let s = _session {
                s.lastScreen = key
                writeSession()
            }
            recorder?.newVisit()
            recordingTrigger(screenKey: key)
        }
    }

    private func leave(_ sc: EaScreen, exit: Bool, mono: Int, wall: Int) {
        accrue(mono)
        let l = base("screen.leave", mono, wall)
        l.screenKey = sc.key
        l.screenVisitId = sc.visitId
        l.props = ["activeMs": .int(sc.activeMs), "exit": .bool(exit)]
        add(l)
    }

    /// App override: a pattern like `checkout/payment` (never an id); starts a new visit. Returns the normalized key
    /// (nil when the name is empty or its normalization ran past the budget, D66 b: the event is dropped).
    @discardableResult
    func setScreenName(_ name: String, mono: Int, wall: Int) -> String? {
        // D70 a: normalized before the lock is taken (the queue is serial, so the order of screen changes holds).
        let budget = EaScrubBudget(ms: EaScrubBudget.queueMs)
        guard let key = EaNormalize.screenKey(name) else {
            log("setScreenName ignored: empty name")
            return nil
        }
        if budget.exhausted {
            budget.drop()
            noteBudgetDrops(budget, where: "setScreenName")
            return nil
        }
        let current = snapshot.screen
        if current?.key == key { return key }
        newVisit(key, source: "override", navKind: current != nil ? "push" : nil, mono: mono, wall: wall, override: true)
        return key
    }

    /// D66 b: counts what a spent scrub budget dropped (`ea_props_dropped_budget`, local only).
    func noteBudgetDrops(_ budget: EaScrubBudget, where w: String) {
        noteBudgetDrops(budget.dropped, where: w)
    }

    /// D70 a: data events the controller dropped because [Ea.maxInFlight] were already waiting (fail closed).
    func noteQueueDrops(_ n: Int) {
        guard n > 0 else { return }
        locked {
            _stats.dropped += n
            _session?.dropped += n
        }
        log("ea_events_dropped_queue_full +\(n) (\(Ea.maxInFlight) events already queued; dropped, not sent)")
    }

    func noteBudgetDrops(_ n: Int, where w: String) {
        guard n > 0 else { return }
        locked { _stats.propsDroppedBudget += n }
        log("\(w): ea_props_dropped_budget +\(n) (scrub budget spent; dropped, not sent)")
    }

    // MARK: interactions

    /// A logical tap / double tap / long press with its resolved element.
    func interaction(_ type: String, target: EaTarget, props: JSONObject?, mono: Int, wall: Int) {
        func wanted(_ e: EaEffective?, _ st: BugCapsuleExperienceState) -> Bool {
            if let e {
                if type == "ui.tap" && !e.autocapture.taps { return false }
                if (type == "ui.double_tap" || type == "ui.long_press") && !e.autocapture.gestures { return false }
                return true
            }
            return st == .pending
        }
        let snap = snapshot
        guard wanted(snap.eff, snap.state) else { return }
        // D70 a: the element is normalized before the lock is taken; the lock only guards the append.
        let element: JSONObject
        do {
            let budget = EaScrubBudget(ms: EaScrubBudget.queueMs)
            var el0 = target.element
            if target.captured {
                guard let el = EaNormalize.capturedElement(el0, scrub: host.scrub, budget: budget) else {
                    return noteBudgetDrops(budget, where: type)
                }
                el0 = el
            } else if let k = el0["key"]?.stringValue {
                // Every element key is canonical, whoever resolved it (the backend would otherwise have to scrub it).
                el0["key"] = .string(EaNormalize.elementKey(k) ?? "view")
                // D66 b: a key whose normalization ran past the budget drops the event.
                if budget.exhausted {
                    budget.drop()
                    return noteBudgetDrops(budget, where: type)
                }
            }
            if !target.captured, let label = el0["label"]?.stringValue {
                if budget.exhausted {
                    // D66 b: no budget left for the label; it is not sent (fail closed).
                    budget.drop()
                    el0["label"] = nil
                } else {
                    // A label carrying a secret (also from a custom resolver) is not sent, as the backend drops it (D56 d, D57).
                    el0["label"] = EaNormalize.label(label, scrub: host.scrub).map { .string($0) }
                }
            }
            noteBudgetDrops(budget, where: type)
            element = el0
        }
        locked {
            guard wanted(eff, _state) else { return }
            accrue(mono)
            let ev = base(type, mono, wall)
            ev.element = element
            if let l = target.layout { ev.layoutRev = EaNormalize.layoutRev(layoutVersion, direction: l.direction, w: l.w, h: l.h) }
            var pos: JSONObject = ["x": .double(EaNormalize.unit(target.x)), "y": .double(EaNormalize.unit(target.y))]
            if let r = target.relX { pos["relX"] = .double(EaNormalize.unit(r)) }
            if let r = target.relY { pos["relY"] = .double(EaNormalize.unit(r)) }
            if let v = target.view, let d = target.docY {
                pos["docY"] = .double(EaNormalize.unit(d))
                ev.view = v
            }
            ev.pos = pos
            if let props, !props.isEmpty { ev.props = props }
            if let added = add(ev), type == "ui.tap", added.seq >= 0 { lastTap = (added.seq, mono, _screen?.visitId) }
        }
    }

    func swipe(x: Double, y: Double, direction: String, distance: Double, mono: Int, wall: Int) {
        locked {
            if eff?.autocapture.gestures == false { return }
            accrue(mono)
            let e = base("ui.swipe", mono, wall)
            e.pos = ["x": .double(EaNormalize.unit(x)), "y": .double(EaNormalize.unit(y))]
            e.props = ["direction": .string(direction), "distance": .double(EaNormalize.unit(distance))]
            add(e)
        }
    }

    func scroll(maxDepth: Double, view: JSONObject, mono: Int, wall: Int) {
        locked {
            if eff?.autocapture.scroll == false { return }
            accrue(mono)
            let e = base("ui.scroll", mono, wall)
            e.view = view
            e.props = ["maxDepth": .double(EaNormalize.unit(maxDepth))]
            add(e)
        }
    }

    func error(eventId: String?, traceId: String?, capsuleId: String?, handled: Bool, kind: String, mono: Int, wall: Int) {
        locked {
            if eff?.autocapture.errors == false { return }
            let ev = base("error", mono, wall)
            ev.props = ["handled": .bool(handled), "kind": .string(kind.dartPrefix(40))]
            if let id = eventId.flatMap(Self.eventUuid) { ev.errorEventId = id }
            if let t = traceId, Self.isTrace(t) { ev.traceId = t }
            if let c = capsuleId, Self.capsulePattern.matches(c) { ev.capsuleId = c }
            add(ev)
            recordingTrigger(error: true)
        }
    }

    func freeze(durationMs: Int, kind: String, mono: Int, wall: Int) {
        locked {
            if eff?.autocapture.freezes == false { return }
            let e = base("freeze", mono, wall)
            e.props = ["durationMs": .int(min(max(durationMs, 0), 3_600_000)), "kind": .string(kind)]
            add(e)
            recordingTrigger(freeze: true)
        }
    }

    /// The app is crashing: the error and the session end are sealed to disk
    /// on this thread (uploaded at the next launch). The session ends `crashed`.
    func crash(eventId: String?, traceId: String?, capsuleId: String?, mono: Int, wall: Int) {
        let go: Bool = locked {
            guard _state == .active else { return false }
            error(eventId: eventId, traceId: traceId, capsuleId: capsuleId, handled: false, kind: "crash", mono: mono, wall: wall)
            if let sc = _screen { leave(sc, exit: true, mono: mono, wall: wall) }
            _screen = nil
            let end = base("session.end", mono, wall)
            end.props = ["reason": "crashed"]
            add(end)
            _session?.ended = true
            stopRecorder()
            return true
        }
        if go { sealSync() }
    }

    // MARK: app lifecycle

    func onBackground(mono: Int, wall: Int) {
        locked {
            if _state == .sampledOut {
                _session?.backgroundAt = wall
                writeSession()
                return
            }
            guard _state == .active else { return }
            let e = base("app.lifecycle", mono, wall)
            e.props = ["state": "background"]
            add(e)
            accrue(mono)
            _screen?.visible = false
            _session?.backgroundAt = wall
            _session?.backgroundAtMono = mono
            writeSession()
            recorder?.checkpoint()
            scheduler.post { [self] in flushNow() }
        }
    }

    /// Back in the foreground: the same session within the background
    /// timeout (an external payment app returns here), else a new one.
    func onForeground(mono: Int, wall: Int) {
        locked {
            let timeout = eff?.backgroundTimeoutMs ?? 30_000
            switch _state {
            case .active:
                if let s = _session, let bg = s.backgroundAt, wall - bg > timeout {
                    rollover("background", newIdentity: false, mono: mono, wall: wall)
                    return
                }
                _session?.backgroundAt = nil
                _session?.backgroundAtMono = nil
                if let sc = _screen {
                    sc.visible = true
                    sc.lastMark = mono
                }
                let e = base("app.lifecycle", mono, wall)
                e.props = ["state": "foreground"]
                add(e)
                writeSession()
            case .sampledOut:
                if let s = _session, let bg = s.backgroundAt, wall - bg > timeout {
                    // A new session gets a new sampling decision.
                    _session = nil
                    store.remove(Self.sessionKey)
                    _state = .pending
                    evaluate()
                } else {
                    _session?.backgroundAt = nil
                }
            default:
                evaluate()
            }
        }
    }

    /// Ends the current session (screen.leave + session.end), seals it and starts a new one.
    private func rollover(_ reason: String, newIdentity: Bool, mono: Int, wall: Int) {
        guard let old = _session, let e = eff else { return }
        let sc = _screen
        let endMono = reason == "background" ? old.backgroundAtMono ?? mono : mono
        let endWall = reason == "background" ? old.backgroundAt ?? wall : wall
        if let sc {
            let leave = base("screen.leave", endMono, endWall)
            leave.screenKey = sc.key
            leave.screenVisitId = sc.visitId
            leave.props = ["activeMs": .int(sc.activeMs), "exit": true]
            bufferDirect(old, leave)
        }
        let end = base("session.end", endMono, endWall)
        end.props = ["reason": .string(reason)]
        bufferDirect(old, end)
        old.ended = true
        let items = buffer
        buffer = []
        sealEvents(old, items, blockFor(old))
        store.put(Self.sessionKey, JSON.encode(old.json))
        if newIdentity {
            userId = nil
            rotateAnonymousId()
        }
        finishRecording()
        chunkBytes = 0
        lastTap = nil
        let s = newSession(e, startedAt: wall, startMono: mono, anon: anonymousId(), continuationOf: reason == "background" ? old.id : nil)
        _session = s
        _screen = nil
        writeSession()
        if !s.sampled {
            _state = .sampledOut
            return
        }
        let start = base("session.start", mono, wall)
        start.view = host.view()
        push(start)
        // Inside the rollover's locked section: the previous key is already normalized (at most 200 units).
        if let sc, let key = EaNormalize.screenKey(sc.key) { startVisit(key, source: "initial", navKind: nil, mono: mono, wall: wall) }
        applyRecordingDecision()
    }

    private func bufferDirect(_ s: EaSession, _ e: EaEvent) {
        e.seq = s.nextSeq
        s.nextSeq += 1
        e.t = max(e.mono - s.startMono, 0)
        buffer.append(e)
        _stats.recorded += 1
    }

    // MARK: identity

    /// Links this session (from now on) to [id]; a different user than the current one starts a new session.
    func identify(_ id: String, mono: Int, wall: Int) {
        locked {
            if id.isEmpty || id.dartLength > 200 { return log("identify ignored: userId must be 1-200 characters") }
            if _state == .pending {
                // Config not known yet: buffered at its position; earlier buffered events never get the id (D39).
                let e = base("identity.identify", mono, wall)
                if pending.count < Ea.maxPending {
                    pending.append(e)
                    pendingIdentify[e.eventId] = id
                } else {
                    _stats.dropped += 1
                }
                return
            }
            guard _session != nil, _state == .active else {
                deferredUserId = id
                return
            }
            applyIdentify(id, mono: mono, wall: wall, event: nil)
        }
    }

    /// Links the current session from this point on to [id] (forward only, D6):
    /// events before it are sealed without the user id; another user ends the session.
    private func applyIdentify(_ id: String, mono: Int, wall: Int, event: EaEvent?) {
        guard let s = _session, _state == .active else {
            deferredUserId = id
            return
        }
        let who = EaNormalize.identityHash(id, salt: s.anonymousId)
        if s.who == who {
            userId = id
            if let event { push(event) }
            return
        }
        if s.who != nil {
            // Account switch: the previous user's session ends; nothing carries over.
            rollover("reset", newIdentity: true, mono: mono, wall: wall)
        } else {
            // Linked forward only (D6): events before this call are sealed now, without the user id.
            let items = buffer
            buffer = []
            if !items.isEmpty { sealEvents(s, items, blockFor(s)) }
        }
        userId = id
        guard let cur = _session else { return }
        cur.who = EaNormalize.identityHash(id, salt: cur.anonymousId)
        writeSession()
        if let event, _session === s { push(event) } else { add(base("identity.identify", mono, wall)) }
    }

    /// Logout / account switch: ends the session and rotates the device id; nothing carries over.
    func reset(mono: Int, wall: Int) {
        locked {
            guard _state == .active, _session != nil else {
                userId = nil
                deferredUserId = nil
                pendingIdentify = [:]
                // Nothing the previous user did carries over (D35): every event buffered while the
                // config was pending is dropped and counted, never sealed into the next session.
                if !pending.isEmpty {
                    _stats.dropped += pending.count
                    pendingDropped += pending.count
                    pending = []
                }
                _screen = nil  // as a rollover does: the next user's events don't inherit this visit
                lastTap = nil
                store.remove(Self.sessionKey)
                _session = nil
                rotateAnonymousId()
                return
            }
            add(base("identity.reset", mono, wall))
            rollover("reset", newIdentity: true, mono: mono, wall: wall)
        }
    }

    // MARK: custom API

    func track(_ name: String, props: [(String, BugCapsuleExperienceValue)]?, mono: Int, wall: Int) {
        guard EaNormalize.isEventName(name) else { return log("track ignored: invalid event name \"\(name.prefix(40))\"") }
        let snap = snapshot
        guard snap.state == .active || snap.state == .pending else { return }
        // D70 a: scrubbed before the lock is taken; the lock only guards the append.
        let budget = EaScrubBudget(ms: EaScrubBudget.queueMs)
        var clean = cleaned(props, allowlist: snap.eff?.propertyAllowlist ?? [], where: "track(\(name))", budget: budget)
        clean["name"] = .string(name)
        locked {
            guard _state == .active || _state == .pending else { return }
            let e = base("custom", mono, wall)
            e.props = clean
            add(e)
            recordingTrigger(event: name)
        }
    }

    /// A business outcome seen by the app: always stored untrusted (trusted ones come from the server API).
    func outcome(_ name: String, status: BugCapsuleOutcomeStatus, props: [(String, BugCapsuleExperienceValue)]?, mono: Int, wall: Int) {
        guard EaNormalize.isOutcomeName(name) else { return log("outcome ignored: invalid name \"\(name.prefix(40))\"") }
        let snap = snapshot
        guard snap.state == .active || snap.state == .pending else { return }
        let budget = EaScrubBudget(ms: EaScrubBudget.queueMs)
        var clean = cleaned(props, allowlist: snap.eff?.propertyAllowlist ?? [], where: "outcome(\(name))", budget: budget)
        clean["name"] = .string(name)
        clean["status"] = .string(status.rawValue)
        locked {
            guard _state == .active || _state == .pending else { return }
            let e = base("outcome", mono, wall)
            e.props = clean
            add(e)
            recordingTrigger(outcome: (name, status.rawValue))
        }
    }

    private func cleaned(
        _ props: [(String, BugCapsuleExperienceValue)]?, allowlist: Set<String>, where w: String, budget: EaScrubBudget
    ) -> JSONObject {
        let (out0, dropped) = EaNormalize.cleanProps(
            props, allowlist: allowlist, scrub: host.scrub, isSensitiveKey: host.isSensitiveKey, budget: budget)
        noteBudgetDrops(budget, where: w)
        if !dropped.isEmpty {
            log("\(w): dropped properties not on the allowlist or invalid: \(dropped.prefix(10).joined(separator: ", "))")
        }
        var out = out0
        for k in ["name", "status", "outcomeKey", "interactive"] { out[k] = nil }
        return out
    }

    // MARK: recording

    /// Decides (once per session) whether it is recorded, then starts/stops the recorder.
    func applyRecordingDecision() {
        locked {
            guard let s = _session, let e = eff, _state == .active else { return }
            func set(_ st: EaRecordingState, _ rate: Double, _ reason: String? = nil) {
                s.recState = st
                s.recRate = rate
                s.recReason = reason
                writeSession()
            }
            if !e.recordingAllowed {
                stopRecorder()
                return set(.disabled, e.recordingRate)
            }
            if !consent().recording {
                if s.recState == .recording { purgeChunks() }
                stopRecorder()
                return set(.consentDenied, e.recordingRate)
            }
            if recorderFactory == nil { return set(.unsupportedPlatform, e.recordingRate) }
            if let prev = s.recState, prev != .disabled, prev != .consentDenied, prev != .unsupportedPlatform {
                if prev == .recording {
                    startRecorder(live: true)
                } else if prev == .notSampled && !triggerRules().isEmpty {
                    startRecorder(live: false)
                }
                return
            }
            let rule = matchStaticRule()
            if let rule, rule.action == "skip" { return set(.ruleSkipped, 0, "rule:\(rule.id)") }
            let rate = rule?.sampleRate ?? e.recordingRate
            let sampled = rate > 0 && random() < rate
            let reason = rule.map { "rule:\($0.id)" } ?? "random"
            if sampled && !takeDailySlot(e.remote.recording.maxSessionsPerDevicePerDay) {
                return set(.budgetExceeded, rate, reason)
            }
            set(sampled ? .recording : .notSampled, rate, reason)
            if sampled {
                startRecorder(live: true)
            } else if !triggerRules().isEmpty {
                startRecorder(live: false)
            }
        }
    }

    private func rules() -> [EaRecordingRule] { eff?.remote.recording.rules ?? [] }
    private func triggerRules() -> [EaRecordingRule] { rules().filter { $0.action == "record" && $0.isTrigger } }

    private func matchStaticRule() -> EaRecordingRule? {
        for r in rules() where !r.isTrigger {
            if let p = r.platform, p != Ea.platform { continue }
            if let rel = r.release, rel != host.release { continue }
            if let sk = r.screenKey, sk != _screen?.key { continue }
            return r
        }
        return nil
    }

    /// A later event may promote a buffered (not sampled) session to recorded.
    private func recordingTrigger(
        event: String? = nil, outcome: (String, String)? = nil, error: Bool = false, freeze: Bool = false, screenKey: String? = nil
    ) {
        guard let s = _session, s.recState == .notSampled, let rec = recorder, let e = eff else { return }
        for r in triggerRules() {
            var hit = r.event != nil && r.event == event
            if let on = r.outcomeName, let outcome, on == outcome.0, r.outcomeStatus == nil || r.outcomeStatus == outcome.1 { hit = true }
            if (r.error == true && error) || (r.freeze == true && freeze) { hit = true }
            if !hit { continue }
            if random() >= r.sampleRate { continue }
            if !takeDailySlot(e.remote.recording.maxSessionsPerDevicePerDay) { return }
            s.recState = .recording
            s.recRate = r.sampleRate
            s.recReason = r.error == true ? "error_trigger" : "rule:\(r.id)"
            writeSession()
            rec.promote()
            scheduler.post { [self] in flushNow() }
            return
        }
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    private func dayOf(_ ms: Int) -> String {
        lock.locked { Self.dayFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000)) }
    }

    private func counter(_ key: String) -> (String, Int)? {
        guard let p = store.get(key)?.split(separator: "|"), p.count == 2 else { return nil }
        return (String(p[0]), Int(p[1]) ?? 0)
    }

    /// One recorded session per slot, `max` per device and day.
    private func takeDailySlot(_ max: Int) -> Bool {
        let day = dayOf(clock.wall())
        let n = counter(Self.recDayKey).flatMap { $0.0 == day ? $0.1 : nil } ?? 0
        if n >= max { return false }
        store.put(Self.recDayKey, "\(day)|\(n + 1)")
        return true
    }

    private func uploadedToday() -> Int {
        let day = dayOf(clock.wall())
        return counter(Self.upDayKey).flatMap { $0.0 == day ? $0.1 : nil } ?? 0
    }

    private func addUploaded(_ bytes: Int) {
        store.put(Self.upDayKey, "\(dayOf(clock.wall()))|\(uploadedToday() + bytes)")
    }

    private func startRecorder(live: Bool) {
        guard recorder == nil, let factory = recorderFactory, let s = _session, let e = eff else { return }
        recStartedAt = clock.wall()
        guard let rec = factory(RecorderHostImpl(engine: self, session: s, eff: e)) else {
            if s.recState == .recording { s.recState = .unsupportedPlatform }
            return
        }
        recorder = rec
        rec.start(live: live)
    }

    private final class RecorderHostImpl: EaRecorderHost, @unchecked Sendable {
        // Frame encoding and a final checkpoint can finish after stop().
        weak var engine: ExperienceEngine?
        let s: EaSession
        let maskAllText: Bool
        let quality: Int
        let fps: Double
        let bufferMs: Int
        var sessionId: String { s.id }

        init(engine: ExperienceEngine, session: EaSession, eff: EaEffective) {
            self.engine = engine
            s = session
            maskAllText = eff.maskAllText
            quality = eff.remote.recording.quality == "low" ? 40 : 60
            fps = eff.remote.recording.fps
            bufferMs = eff.remote.recording.bufferSeconds * 1000
        }

        func t(_ mono: Int) -> Int { max(mono - s.startMono, 0) }
        func screenVisitId() -> String? {
            guard let engine else { return nil }
            return engine.locked { engine._session === s ? engine._screen?.visitId : nil }
        }
        func nextChunkIndex() -> Int {
            guard let engine else { return 0 }
            return engine.locked {
                defer {
                    s.nextChunk += 1
                    engine.writeSession()
                }
                return s.nextChunk
            }
        }
        func store(_ gzipped: Data, chunkIndex: Int) -> Bool { engine?.storeChunk(s, gzipped) ?? false }
        func active() -> Bool {
            guard let engine else { return false }
            return engine.locked { engine.recordingOpen(s.id) }
        }
        func log(_ message: String) { engine?.log(message) }
    }

    private func recordingOpen(_ sessionId: String) -> Bool {
        let live = _session?.id == sessionId && _session?.recState == .recording
        let ending = finishing.map { $0.0 == sessionId && clock.wall() < $0.1 } ?? false
        return _state == .active && (live || ending) && consent().recording
    }

    fileprivate func storeChunk(_ s: EaSession, _ body: Data) -> Bool {
        let ok: Bool = locked {
            guard recordingOpen(s.id) else { return false }
            if body.count > Ea.maxChunkWireBytes {
                log("a recording chunk was over 1 MiB compressed and was dropped")
                return true
            }
            chunkBytes += body.count
            guard let e = eff else { return false }
            if chunkBytes > e.remote.recording.maxBytesPerSession
                || clock.wall() - recStartedAt > e.remote.recording.maxDurationMinutes * 60_000
            {
                endRecording(.budgetExceeded)
                return false
            }
            store.enqueue(.chunk, sessionId: s.id, bytes: body, limits: chunkLimits())
            return true
        }
        if ok && locked({ acked.contains(s.id) }) { scheduler.post { [self] in upload(.chunk) } }
        return ok
    }

    /// Stops the recorder and records why the session has no (more) media.
    func endRecording(_ st: EaRecordingState) {
        locked {
            stopRecorder()
            if let s = _session, s.recState != nil {
                s.recState = st
                writeSession()
            }
        }
    }

    private func finishRecording() {
        if recorder != nil, let s = _session, s.recState == .recording { finishing = (s.id, clock.wall() + 10_000) }
        stopRecorder()
    }

    private func stopRecorder() {
        let r = recorder
        recorder = nil
        r?.stop()
    }

    /// Recording consent withdrawn / refused: queued chunks deleted, in-flight results ignored.
    func purgeChunks() {
        locked {
            stopRecorder()
            epoch += 1
            store.purge(.chunk)
            if _state == .active { scheduleFlushTimer() }
        }
    }

    /// Restores the sessions the server acknowledged as recording (their chunks may upload).
    func restoreAcked() {
        locked {
            for id in (store.get(Self.ackedKey) ?? "").split(separator: ",").map(String.init) where Self.uuidPattern.matches(id) {
                if !acked.contains(id) { acked.append(id) }
            }
        }
    }

    func queued() -> (Int, Int) { locked { (store.list(.batch).count, store.list(.chunk).count) } }
    /// D70 a: the queued counts for `status` without the engine lock (the store has its own).
    /// D70 a: the store's cached record counts (no engine lock, no directory listing).
    func queuedCounts() -> (Int, Int) { (store.count(.batch), store.count(.chunk)) }
    func buffered() -> Int { locked { buffer.count + pending.count } }

    static func isTrace(_ t: String) -> Bool { tracePattern.matches(t) && t.contains(where: { $0 != "0" }) }

    /// A monitoring event id as a UUID (32-hex ids get their dashes).
    static func eventUuid(_ id: String) -> String? {
        let v = id.lowercased()
        if uuidPattern.matches(v) { return v }
        guard EaPattern(#"^[0-9a-f]{32}$"#).matches(v) else { return nil }
        let c = Array(v)
        return "\(String(c[0..<8]))-\(String(c[8..<12]))-\(String(c[12..<16]))-\(String(c[16..<20]))-\(String(c[20...]))"
    }

    /// Batch bodies are stored with `"sentAt":0`; the send time is written in at upload (contract §3.3).
    static func withSentAt(_ body: Data, _ sentAt: Int) -> Data {
        guard let s = String(data: body, encoding: .utf8), let r = s.range(of: #""sentAt":0,"#) else { return body }
        return Data(s.replacingCharacters(in: r, with: #""sentAt":\#(sentAt),"#).utf8)
    }
}
