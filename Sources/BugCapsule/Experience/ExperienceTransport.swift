import Foundation

/// How an upload ended (contract §2, same classes as the web and Android
/// SDKs): `ok` stored (response JSON passed on); `rejected` final 4xx (400,
/// 409 `chunk_conflict`, 413, 422, 507): never retried; `disabled` 403
/// `capture_disabled`: stop and purge; `unsupported` 404: this backend has
/// no Experience Analytics; `retry` network error, 401/408/429/5xx, 409
/// `session_unknown`: keep and back off.
enum EaSendResult: Sendable, Equatable {
    case ok(JSONObject?)
    case rejected(String)
    case disabled(String)
    case unsupported(String)
    case retry(String, retryAfterMs: Int?)

    /// `Retry-After` as delay-seconds or an HTTP-date (RFC 9110: IMF-fixdate, RFC 850, asctime), in
    /// milliseconds from [now], clamped to 0...1 day. Nil when absent or unreadable.
    static func retryAfterMs(_ raw: String?, now: Date = Date()) -> Int? {
        guard let v = raw?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
        if let s = Int(v) { return min(max(s, 0), 86_400) * 1000 }
        for f in httpDateFormatters {
            if let d = f.date(from: v) {
                let ms = Int((d.timeIntervalSince(now) * 1000).rounded())
                return min(max(ms, 0), 86_400_000)
            }
        }
        return nil
    }

    private static let httpDateFormatters: [DateFormatter] = [
        "EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy",
    ].map { format in
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = format
        return f
    }

    static func classify(status: Int, json: JSONObject?, retryAfterMs: Int?) -> EaSendResult {
        if (200...299).contains(status) { return .ok(json) }
        let code = json?["code"]?.stringValue ?? json?["reason"]?.stringValue ?? "HTTP \(status)"
        if status == 403 { return .disabled(code) }
        if status == 404 { return .unsupported(code) }
        // 507: the project's recording storage is used up; retrying cannot help.
        if status == 507 { return .rejected("quota_exceeded") }
        let sessionUnknown = status == 409 && json?["reason"]?.stringValue == "session_unknown"
        if sessionUnknown || status >= 500 || status == 401 || status == 408 || status == 429 {
            return .retry(sessionUnknown ? "session_unknown" : code, retryAfterMs: retryAfterMs ?? (sessionUnknown ? 30_000 : nil))
        }
        return .rejected(code)
    }
}

/// `POST /v1/experience/batch` and `/v1/experience/recording`; tests
/// substitute a fake. Called on the Experience Analytics queue (blocking).
protocol ExperienceTransport: Sendable {
    /// [json]: the batch document (gzip-compressed on the wire when over 1 KiB).
    func sendBatch(_ json: Data) -> EaSendResult
    /// [gzipped]: a gzip JSON chunk (contract §8).
    func sendChunk(_ gzipped: Data) -> EaSendResult
}

/// URLSession with the project's ingest credential, like the SDK's other
/// traffic. Requests are marked internal so the SDK's own URLProtocol never
/// records them; no cookies, no device identifiers in headers.
final class HTTPExperienceTransport: ExperienceTransport, @unchecked Sendable {
    let backend: BugCapsuleBackendConfig
    private let session: URLSession

    init(backend: BugCapsuleBackendConfig, protocolClasses: [AnyClass] = []) {
        self.backend = backend
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.waitsForConnectivity = false
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        c.protocolClasses = protocolClasses
        session = URLSession(configuration: c)
    }

    func sendBatch(_ json: Data) -> EaSendResult {
        if json.count > 1024, let gz = try? Gzip.compress(json) {
            return post("/v1/experience/batch", gz, gzip: true)
        }
        return post("/v1/experience/batch", json, gzip: false)
    }

    func sendChunk(_ gzipped: Data) -> EaSendResult { post("/v1/experience/recording", gzipped, gzip: true) }

    private final class Box: @unchecked Sendable {
        var result: EaSendResult = .retry("no response", retryAfterMs: nil)
    }

    private func post(_ path: String, _ body: Data, gzip: Bool) -> EaSendResult {
        var base = backend.url
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + path) else { return .rejected("bad backend URL") }
        var req = URLRequest(url: url, timeoutInterval: 20 + TimeInterval(body.count / (16 * 1024)))
        req.httpMethod = "POST"
        req.setValue("Bearer \(backend.ingestKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if gzip { req.setValue("gzip", forHTTPHeaderField: "Content-Encoding") }
        BugCapsuleURLProtocol.markInternal(&req)
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let task = session.uploadTask(with: req, from: body) { data, response, error in
            defer { done.signal() }
            guard error == nil, let http = response as? HTTPURLResponse else {
                box.result = .retry(error.map { "\(type(of: $0))" } ?? "not HTTP", retryAfterMs: nil)
                return
            }
            let json = data.flatMap { $0.count <= 256 * 1024 ? (try? JSON.parse($0))?.objectValue : nil }
            let retryAfter = EaSendResult.retryAfterMs(http.value(forHTTPHeaderField: "Retry-After"))
            box.result = EaSendResult.classify(status: http.statusCode, json: json, retryAfterMs: retryAfter)
        }
        task.resume()
        if done.wait(timeout: .now() + 60) == .timedOut {
            task.cancel()
            return .retry("timeout", retryAfterMs: nil)
        }
        return box.result
    }
}
