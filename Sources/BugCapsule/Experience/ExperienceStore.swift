import Foundation

/// Bounds of one persisted queue; whichever is hit first evicts the oldest records.
struct EaQueueLimits: Sendable, Equatable {
    var maxCount: Int
    var maxBytes: Int
    var maxAgeMs: Int
}

enum EaQueueKind: Int, Sendable, CaseIterable {
    case batch = 0
    case chunk = 1

    var ext: String { self == .batch ? "batch" : "chunk" }
}

/// One queued upload. Batches carry the number of [events] they hold and the
/// device-dropped count they report ([carried]), so an evicted batch's loss
/// is counted again in the next batch (`dropped`).
struct EaQueueRecord: Sendable {
    let file: URL
    let kind: EaQueueKind
    let createdAt: Int
    let sessionId: String
    let events: Int
    let carried: Int
    let size: Int

    func read() throws -> Data { try Data(contentsOf: file) }
}

/// What a write evicted; [kept] is false when the new record itself was dropped.
struct EaEvictResult: Sendable {
    var events = 0
    var carried = 0
    var records = 0
    var kept = true
}

/// Experience Analytics storage under `<sdk root>/experience/`, separate
/// from capsules and monitoring envelopes: two bounded queues (`batches/`,
/// `chunks/`) of files named `<createdAt>_<counter>_<session>_<events>_<carried>.<kind>`,
/// oldest first, and small state files (`state/`: session, device id,
/// consent, daily recording slots). Every write is atomic; temporary files
/// left by a crash are removed on open. Thread-safe.
final class ExperienceStore: @unchecked Sendable {
    let root: URL
    private let now: @Sendable () -> Int
    private let lock = NSLock()
    private var counter = 0
    private let stateDir: URL
    private let dirs: [EaQueueKind: URL]
    /// D70 a: the record count of each queue as of the last change through this store, behind a leaf lock, so
    /// `status` on the main thread never lists a directory or waits for a write.
    private let countLock = NSLock()
    private var counts: [EaQueueKind: Int] = [:]
    private static let name = EaPattern(#"^(\d{13})_(\d{6,})_([0-9a-f-]{36})_(\d+)_(\d+)\.(batch|chunk)$"#)

    init(root: URL, now: @escaping @Sendable () -> Int = { epochMs() }) {
        self.root = root
        self.now = now
        stateDir = root.appendingPathComponent("state", isDirectory: true)
        dirs = [
            .batch: root.appendingPathComponent("batches", isDirectory: true),
            .chunk: root.appendingPathComponent("chunks", isDirectory: true),
        ]
        for d in Array(dirs.values) + [stateDir] {
            try? FileIO.ensureDirectory(d)
            FileIO.removeTemporaryFiles(in: d)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var r = root
        try? r.setResourceValues(values)
        lock.lock()
        for k in [EaQueueKind.batch, .chunk] { _ = listLocked(k) }
        lock.unlock()
    }

    /// The record count of [kind] (see [counts]); no file system access.
    func count(_ kind: EaQueueKind) -> Int {
        countLock.lock()
        defer { countLock.unlock() }
        return counts[kind] ?? 0
    }

    private func setCount(_ kind: EaQueueKind, _ n: Int) {
        countLock.lock()
        counts[kind] = n
        countLock.unlock()
    }

    // MARK: state

    static let analyticsPurge = "purge_analytics"
    static let recordingPurge = "purge_recording"

    /// Called under BugCapsuleExperience.consentIO. Replace the flag directly,
    /// without opening or enumerating either queue. If an atomic replacement
    /// fails (e.g. no free space), try to remove any previous grant.
    static func writeConsent(
        root: URL, analytics: Bool?, recording: Bool?,
        analyticsPurgePending: Bool = false, recordingPurgePending: Bool = false
    ) {
        guard analytics != nil || recording != nil else { return }
        let state = root.appendingPathComponent("state", isDirectory: true)
        try? FileIO.ensureDirectory(state)
        func write(_ key: String, _ granted: Bool?, _ marker: String, _ pending: Bool) {
            guard let granted else { return }
            let file = state.appendingPathComponent(key)
            do {
                // A rapid re-grant must survive a crash without authorizing
                // replay of the previous consent period. Never replace a denial
                // with a grant until the cleanup obligation is durable.
                if pending && granted {
                    try Data("1".utf8).write(to: state.appendingPathComponent(marker), options: .atomic)
                }
                try Data((granted ? "1" : "0").utf8).write(to: file, options: .atomic)
                if pending && !granted {
                    try? Data("1".utf8).write(to: state.appendingPathComponent(marker), options: .atomic)
                }
            } catch {
                if !granted || pending { FileIO.deleteQuietly(file) }
            }
        }
        write(ExperienceEngine.consentAnalytics, analytics, analyticsPurge, analyticsPurgePending)
        write(ExperienceEngine.consentRecording, analytics == false ? false : recording, recordingPurge, recordingPurgePending)
    }

    func get(_ key: String) -> String? {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent(key)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func put(_ key: String, _ value: String) {
        do {
            try FileIO.ensureDirectory(stateDir)
            try FileIO.writeAtomically(Data(value.utf8), to: stateDir.appendingPathComponent(key))
        } catch {
            // Disk full: the value lasts for this process.
        }
    }

    func remove(_ key: String) { FileIO.deleteQuietly(stateDir.appendingPathComponent(key)) }

    // MARK: queues

    /// Queues [bytes]; returns what had to be evicted to stay within [limits].
    @discardableResult
    func enqueue(
        _ kind: EaQueueKind, sessionId: String, bytes: Data, limits: EaQueueLimits, events: Int = 0, carried: Int = 0
    ) -> EaEvictResult {
        lock.lock()
        defer { lock.unlock() }
        if bytes.count > limits.maxBytes { return EaEvictResult(kept: false) }
        let dir = dirs[kind]!
        try? FileIO.ensureDirectory(dir)
        let ts = min(max(now(), 0), 9_999_999_999_999)
        counter = (counter + 1) % 1_000_000
        let file = dir.appendingPathComponent(
            String(format: "%013lld_%06d_%@_%d_%d.%@", Int64(ts), counter, sessionId, events, carried, kind.ext))
        do {
            try FileIO.writeAtomically(bytes, to: file)
        } catch {
            return EaEvictResult(kept: false)
        }
        let r = enforceLocked(kind, limits)
        if FileManager.default.fileExists(atPath: file.path) { return r }
        return EaEvictResult(events: r.events - events, carried: r.carried - carried, records: r.records - 1, kept: false)
    }

    func list(_ kind: EaQueueKind) -> [EaQueueRecord] {
        lock.lock()
        defer { lock.unlock() }
        return listLocked(kind)
    }

    private func listLocked(_ kind: EaQueueKind) -> [EaQueueRecord] {
        let dir = dirs[kind]!
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var out: [EaQueueRecord] = []
        for f in items {
            let n = f.lastPathComponent
            guard Self.name.matches(n) else { continue }
            let base = String(n.dropLast(kind.ext.count + 1))
            guard n.hasSuffix(".\(kind.ext)") else { continue }
            let p = base.split(separator: "_", maxSplits: 4).map(String.init)
            guard p.count == 5, let created = Int(p[0]) else { continue }
            out.append(
                EaQueueRecord(
                    file: f, kind: kind, createdAt: created, sessionId: p[2], events: Int(p[3]) ?? 0, carried: Int(p[4]) ?? 0,
                    size: FileIO.size(f)))
        }
        out.sort { ($0.createdAt, $0.file.lastPathComponent) < ($1.createdAt, $1.file.lastPathComponent) }
        setCount(kind, out.count)
        return out
    }

    private func enforceLocked(_ kind: EaQueueKind, _ limits: EaQueueLimits) -> EaEvictResult {
        let all = listLocked(kind)
        var r = EaEvictResult()
        let cutoff = now() - limits.maxAgeMs
        var total = all.reduce(0) { $0 + $1.size }
        var count = all.count
        for rec in all {
            let tooOld = rec.createdAt < cutoff
            if !tooOld && count <= limits.maxCount && total <= limits.maxBytes { break }
            FileIO.deleteQuietly(rec.file)
            r.events += rec.events
            r.carried += rec.carried
            r.records += 1
            total -= rec.size
            count -= 1
        }
        setCount(kind, count)
        return r
    }

    /// Drops records past their bounds (before uploads).
    func expire(_ kind: EaQueueKind, _ limits: EaQueueLimits) -> EaEvictResult {
        lock.lock()
        defer { lock.unlock() }
        return enforceLocked(kind, limits)
    }

    func delete(_ record: EaQueueRecord) {
        lock.lock()
        defer { lock.unlock() }
        let existed = FileManager.default.fileExists(atPath: record.file.path)
        FileIO.deleteQuietly(record.file)
        if existed { setCount(record.kind, max(count(record.kind) - 1, 0)) }
    }

    /// Deletes one queue, or both.
    func purge(_ kind: EaQueueKind? = nil) {
        lock.lock()
        defer { lock.unlock() }
        for (k, d) in dirs where kind == nil || k == kind {
            for f in (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? [] {
                FileIO.deleteQuietly(f)
            }
            _ = listLocked(k)
        }
    }

    /// Everything: queues and state (consent and the device id go too unless kept).
    func clear(keep: Set<String> = []) {
        purge(nil)
        lock.lock()
        defer { lock.unlock() }
        for f in (try? FileManager.default.contentsOfDirectory(at: stateDir, includingPropertiesForKeys: nil)) ?? []
        where !keep.contains(f.lastPathComponent) {
            FileIO.deleteQuietly(f)
        }
    }

    func queuedBytes(_ kind: EaQueueKind) -> Int { list(kind).reduce(0) { $0 + $1.size } }
}
