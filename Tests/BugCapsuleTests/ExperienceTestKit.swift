import CoreGraphics
import Foundation
import XCTest

@testable import BugCapsule

/// Synthetic data only. Strings that must never reach a payload.
enum Canaries {
    static let secret = "CANARY-SECRET-7f3a"
    static let password = "hunter2-Pa55word!"
    static let otp = "482913"
    static let card = "4111 1111 1111 1111"
    static let all = [secret, password, otp, card, card.replacingOccurrences(of: " ", with: "")]

    static func assertAbsent(_ text: String, _ where_: String, file: StaticString = #filePath, line: UInt = #line) {
        for c in all { XCTAssertFalse(text.contains(c), "canary \"\(c)\" leaked into \(where_)", file: file, line: line) }
    }
}

final class FakeClock: EaClock, @unchecked Sendable {
    private let lock = NSLock()
    private var _wall: Int
    private var _mono: Int

    init(wall: Int = 1_766_100_000_000, mono: Int = 5_000_000) {
        _wall = wall
        _mono = mono
    }

    func wall() -> Int { lock.locked { _wall } }
    func mono() -> Int { lock.locked { _mono } }
    func advance(_ ms: Int) { lock.locked { _wall += ms; _mono += ms } }
    /// A device restart: the uptime clock starts again.
    func reboot(mono: Int) { lock.locked { _mono = mono } }
}

/// EA queue stand-in: posted tasks run on `drain`; scheduled ones when the clock reaches them.
final class TaskScheduler: EaScheduler, @unchecked Sendable {
    private let clock: FakeClock
    private let lock = NSLock()
    private var posted: [@Sendable () -> Void] = []
    private final class Timed: @unchecked Sendable {
        let at: Int
        let task: @Sendable () -> Void
        var cancelled = false
        init(at: Int, task: @escaping @Sendable () -> Void) {
            self.at = at
            self.task = task
        }
    }
    private var timed: [Timed] = []

    init(clock: FakeClock) { self.clock = clock }

    func post(_ task: @escaping @Sendable () -> Void) { lock.locked { posted.append(task) } }

    func schedule(_ delayMs: Int, _ task: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let t = Timed(at: clock.mono() + delayMs, task: task)
        lock.locked { timed.append(t) }
        let l = lock
        return { l.locked { t.cancelled = true } }
    }

    func releaseCancelledTimers() {
        lock.locked { timed.removeAll { $0.cancelled } }
    }

    func drain() {
        var n = 0
        while let t = lock.locked({ posted.isEmpty ? nil : posted.removeFirst() }) {
            t()
            n += 1
            precondition(n < 10_000, "runaway tasks")
        }
    }

    /// Advances the clock, running timers that come due (and what they post).
    func advance(_ ms: Int) {
        let end = clock.mono() + ms
        while true {
            drain()
            let next: Timed? = lock.locked {
                guard let t = timed.filter({ !$0.cancelled && $0.at <= end }).min(by: { $0.at < $1.at }) else { return nil }
                timed.removeAll { $0 === t }
                return t
            }
            guard let next else { break }
            clock.advance(max(next.at - clock.mono(), 0))
            next.task()
        }
        clock.advance(max(end - clock.mono(), 0))
        drain()
    }
}

final class FakeEaHost: ExperienceHost, @unchecked Sendable {
    let sdkName = "bugcapsule-ios"
    let sdkVersion = "0.0.0-test"
    let release: String? = "dev.bugcapsule.sample@2.4.0+240"
    let environment = "production"
    private let lock = NSLock()
    var collectingValue = true
    var remoteView: EaRemoteView?
    var refreshes = 0
    var sid: String? = "0f8fad5b-d9cb-469f-a165-70867728950e"
    var trace: String?
    var decision = "not_recording"
    var unmeteredValue: Bool? = true
    var viewW = 393
    var viewH = 852
    var logs: [String] = []
    private let redactor = Redactor()

    func setRemote(_ block: JSONObject?, enabled: Bool = true, fresh: Bool = true, rejected: Bool = false) {
        lock.locked { remoteView = EaRemoteView(fresh: fresh, fetchedThisSession: fresh, enabled: enabled, rejected: rejected, block: block) }
    }

    func collecting() -> Bool { lock.locked { collectingValue } }
    func remote() -> EaRemoteView? { lock.locked { remoteView } }
    func refreshRemote() { lock.locked { refreshes += 1 } }
    func monitoringSid() -> String? { lock.locked { sid } }
    func traceId() -> String? { lock.locked { trace } }
    func captureDecision() -> String { lock.locked { decision } }
    func device() -> JSONObject {
        [
            "os": "iOS", "osVersion": "27.0", "deviceClass": "mobile", "model": "iPhone18,2", "locale": "ar-EG",
            "timezone": "Africa/Cairo", "appVersion": "2.4.0", "appBuild": "240", "direction": "ltr",
        ]
    }
    func view() -> JSONObject {
        let (w, h) = lock.locked { (viewW, viewH) }
        return ["w": .int(w), "h": .int(h), "dpr": 3.0, "orientation": .string(h >= w ? "portrait" : "landscape")]
    }
    func direction() -> String { "ltr" }
    func scrub(_ text: String) -> String { redactor.scrubTextAfterShared(text) }
    func isSensitiveKey(_ key: String) -> Bool { redactor.isSensitiveKey(key) }
    func unmetered() -> Bool? { lock.locked { unmeteredValue } }
    func log(_ message: String) { lock.locked { logs.append(message) } }
}

final class FakeEaTransport: ExperienceTransport, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var batches: [String] = []
    private(set) var chunks: [String] = []
    var batchAnswers: [EaSendResult] = []
    var chunkAnswers: [EaSendResult] = []
    var defaultChunk: EaSendResult = .ok(["stored": true, "duplicate": false, "recording": "continue"])

    func sendBatch(_ json: Data) -> EaSendResult {
        let s = String(decoding: json, as: UTF8.self)
        return lock.locked {
            batches.append(s)
            if !batchAnswers.isEmpty { return batchAnswers.removeFirst() }
            let rec = (try? JSON.parse(s))?["session"]?["sampling"]?["recording"]?["state"]?.stringValue
            return .ok([
                "accepted": 1, "duplicates": 0, "rejected": [],
                "session": ["recording": .string(rec == "recording" ? "continue" : "stop")], "configVersion": 7,
            ])
        }
    }

    func sendChunk(_ gzipped: Data) -> EaSendResult {
        let raw = (try? Gzip.decompress(gzipped, maxBytes: 8 << 20)) ?? Data()
        return lock.locked {
            chunks.append(String(decoding: raw, as: UTF8.self))
            if !chunkAnswers.isEmpty { return chunkAnswers.removeFirst() }
            return defaultChunk
        }
    }

    var batchList: [String] { lock.locked { batches } }
    var chunkList: [String] { lock.locked { chunks } }
    func docs() -> [JSONObject] { batchList.compactMap { (try? JSON.parse($0))?.objectValue } }
    func events() -> [JSONObject] { docs().flatMap { ($0["events"]?.arrayValue ?? []).compactMap(\.objectValue) } }
    func types() -> [String] { events().compactMap { $0["type"]?.stringValue } }
}

/// A recorder that stores one synthetic masked frame chunk per checkpoint (engine tests).
final class FakeRecorder: EaRecorder, @unchecked Sendable {
    let h: EaRecorderHost
    private let lock = NSLock()
    var started: Bool?
    var stopped = false
    var promoted = false
    var visits = 0

    init(_ h: EaRecorderHost) { self.h = h }

    func start(live: Bool) { lock.locked { started = live } }
    func promote() { lock.locked { promoted = true } }
    func newVisit() { lock.locked { visits += 1 } }
    private(set) var checkpoints = 0
    /// Tests emit chunks explicitly (`emit`); a checkpoint is only counted.
    func checkpoint() { lock.locked { checkpoints += 1 } }
    func stop() { lock.locked { stopped = true } }

    @discardableResult
    func emit() -> Bool {
        let idx = h.nextChunkIndex()
        let frames = [EaEncodedFrame(t: max(h.t(0), 0), w: 360, h: 780, quality: 60, base64: Self.tinyJPEG)]
        let json = EaFrameChunks.chunkJSON(sessionId: h.sessionId, chunkIndex: idx, tStart: 0, tEnd: 0, screenVisitId: h.screenVisitId(), frames: frames)
        return h.store(try! Gzip.compress(Data(json.utf8)), chunkIndex: idx)
    }

    /// A real masked JPEG (8×8, one flat grey) produced by the SDK's own encoder.
    static let tinyJPEG: String = {
        let img = TestImages.flat(width: 8, height: 8, gray: EaFrameImage.maskGray)
        return EaFrameImage.jpeg(img, quality: 60)!.base64EncodedString()
    }()
}

enum TestImages {
    static func context(width: Int, height: Int) -> CGContext {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    static func flat(width: Int, height: Int, gray: CGFloat) -> CGImage {
        let ctx = context(width: width, height: height)
        ctx.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    /// RGBA of [image] at (x, y) (top-left origin).
    static func pixels(_ image: CGImage) -> (Int, Int, [UInt8]) {
        let w = image.width
        let h = image.height
        let ctx = context(width: w, height: h)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = ctx.data!.bindMemory(to: UInt8.self, capacity: w * h * 4)
        return (w, h, Array(UnsafeBufferPointer(start: p, count: w * h * 4)))
    }

    static func decodeJPEG(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}

/// Payloads for the backend contract check (qa/ea21-contract/validate.mts).
enum ContractFixtures {
    static var dir: URL {
        if let d = ProcessInfo.processInfo.environment["EA_CONTRACT_DIR"], !d.isEmpty { return URL(fileURLWithPath: d) }
        return TestPaths.repo.appendingPathComponent(".build/ea-contract")
    }

    static func writeData(_ name: String, _ data: Data) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent(name))
    }

    static func write(_ name: String, _ body: String) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? Data(body.utf8).write(to: dir.appendingPathComponent(name))
    }
}

/// The backend's own `sdkExperienceConfig` output (generated with
/// `validate.mts config`, EA-21 run dir `qa/ea21-contract/sdk-config.json`).
enum BackendConfig {
    static let experience: JSONObject = try! JSON.parse(
        #"{"enabled":true,"version":7,"consent":{"mode":"required"},"analytics":{"sampleRate":1,"sessionTimeoutSeconds":1800,"backgroundTimeoutSeconds":30,"autocapture":{"screens":true,"taps":true,"gestures":true,"scroll":true,"navigation":true,"errors":true,"freezes":true,"inputs":false},"maxEventsPerSession":5000,"flushIntervalSeconds":10},"capture":{"elementText":false},"identity":{"enabled":true},"propertyAllowlist":["plan","step","amount","coupon_applied"],"attributionAllowlist":["utm_source","utm_medium","utm_campaign","utm_content","utm_term","referrer_host"],"urlQueryAllowlist":[],"network":{"mode":"path_status","headerAllowlist":[]},"budgets":{"maxUploadBytesPerDevicePerDay":20971520,"offlineQueueMb":5},"recording":{"enabled":true,"sampleRate":1,"maskAllText":true,"maskAllInputs":true,"maskSelectors":[],"blockSelectors":[],"unmaskSelectors":[],"rules":[],"bufferSeconds":30,"maxSessionsPerDevicePerDay":5,"maxBytesPerSession":10485760,"maxDurationMinutes":60,"uploadOn":"any","fps":2,"quality":"standard"}}"#
    ).objectValue!
    static let killed: JSONObject = ["enabled": false, "version": 7, "reason": "kill_switch"]

    static func with(_ edit: (inout JSONObject) -> Void) -> JSONObject {
        var o = experience
        edit(&o)
        return o
    }

    static func set(_ o: inout JSONObject, _ path: [String], _ value: JSONValue) {
        guard let first = path.first else { return }
        if path.count == 1 {
            o[first] = value
            return
        }
        var inner = o[first]?.objectValue ?? JSONObject()
        set(&inner, Array(path.dropFirst()), value)
        o[first] = .object(inner)
    }
}

/// An engine with fakes; `scheduler.drain()` runs the EA queue.
func recordingOptions() -> BugCapsuleExperienceOptions {
    var o = BugCapsuleExperienceOptions()
    o.recordingEnabled = true
    return o
}

final class EngineRig {
    let clock = FakeClock()
    lazy var scheduler = TaskScheduler(clock: clock)
    let host = FakeEaHost()
    let transport = FakeEaTransport()
    let dir: URL
    let store: ExperienceStore
    var analytics = true
    var recording = false
    var answered = false
    var randoms: [Double] = []
    private(set) var recorders: [FakeRecorder] = []
    var engine: ExperienceEngine!

    init(options: BugCapsuleExperienceOptions = BugCapsuleExperienceOptions(), recorder: Bool = false, dir: URL? = nil) {
        self.dir = dir ?? tempDirectory()
        let clk = clock
        store = ExperienceStore(root: self.dir.appendingPathComponent("experience"), now: { clk.wall() })
        make(options: options, recorder: recorder)
    }

    func make(options: BugCapsuleExperienceOptions = BugCapsuleExperienceOptions(), recorder: Bool = false) {
        let box = RigBox(self)
        let consentFn: @Sendable () -> EaConsent = { box.consent() }
        let randomFn: @Sendable () -> Double = { box.nextRandom() }
        var factory: EaRecorderFactory?
        if recorder { factory = { h in box.makeRecorder(h) } }
        let h: ExperienceHost = host
        let t: ExperienceTransport = transport
        let sch: EaScheduler = scheduler
        let clk: EaClock = clock
        engine = ExperienceEngine(
            host: h, options: options, store: store, transport: t, scheduler: sch, clock: clk,
            consent: consentFn, random: randomFn, recorderFactory: factory)
    }

    final class RigBox: @unchecked Sendable {
        weak var rig: EngineRig?
        init(_ r: EngineRig) { rig = r }
        func consent() -> EaConsent {
            guard let r = rig else { return EaConsent(analytics: false, recording: false, recordingAnswered: false) }
            return EaConsent(analytics: r.analytics, recording: r.analytics && r.recording, recordingAnswered: r.answered)
        }
        func nextRandom() -> Double {
            guard let r = rig, !r.randoms.isEmpty else { return 0.5 }
            return r.randoms.removeFirst()
        }
        func makeRecorder(_ h: EaRecorderHost) -> EaRecorder {
            let f = FakeRecorder(h)
            rig?.recorders.append(f)
            return f
        }
    }

    var m: Int { clock.mono() }
    var w: Int { clock.wall() }

    /// Starts with the backend's real config and lets the first flush run.
    func startActive(_ block: JSONObject = BackendConfig.experience) {
        host.setRemote(block)
        engine.start()
        scheduler.drain()
    }

    func screen(_ name: String, kind: String? = "push") {
        let first = engine.screen == nil
        engine.newVisit(name, source: first ? "initial" : "navigation", navKind: first ? nil : kind, mono: m, wall: w)
    }

    func tap(_ key: String = "id/checkout.pay", x: Double = 0.5, y: Double = 0.8) {
        engine.interaction(
            "ui.tap", target: EaTarget(element: ["key": .string(key), "tag": "UIButton", "role": "button"], x: x, y: y),
            props: nil, mono: m, wall: w)
    }

    func flush() {
        scheduler.drain()
        engine.flushNow()
        scheduler.drain()
    }

    /// Every byte that left the device (batches and chunks).
    var wire: String { (transport.batchList + transport.chunkList).joined(separator: "\n") }
    /// [wire] with random ids (UUIDs, with or without dashes) replaced by `<id>`: a random id holds a given 4-digit
    /// string in about 0.8% of runs (measured, EA-21n), so short digit canaries are checked on this.
    var wireWithoutIds: String {
        let w = wire
        let ids = try! NSRegularExpression(pattern: "[0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}")
        return ids.stringByReplacingMatches(in: w, range: NSRange(location: 0, length: (w as NSString).length), withTemplate: "<id>")
    }
}
