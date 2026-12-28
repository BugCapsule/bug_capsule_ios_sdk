import CoreGraphics
import Foundation
import ImageIO

/// One masked, encoded frame of a `mobile.frames` chunk (contract §8.2).
struct EaEncodedFrame: Sendable {
    let t: Int
    let w: Int
    let h: Int
    let quality: Int
    let base64: String
}

/// `mobile.frames` chunk encoding. `sha256` is the SHA-256 of the exact
/// `data` JSON text; the backend recomputes it as
/// `JSON.stringify(JSON.parse(data))`, which yields the same text because
/// the data holds only integers, base64 strings (no characters that JSON
/// escapes) and booleans, in this key order, with no whitespace.
enum EaFrameChunks {
    static func dataJSON(_ frames: [EaEncodedFrame]) -> String {
        let list: [JSONValue] = frames.map {
            [
                "t": .int($0.t), "w": .int($0.w), "h": .int($0.h), "format": "jpeg", "quality": .int($0.quality),
                "base64": .string($0.base64), "masked": true,
            ]
        }
        return JSON.encode(["frames": .array(list)])
    }

    static func chunkJSON(
        sessionId: String, chunkIndex: Int, tStart: Int, tEnd: Int, screenVisitId: String?, frames: [EaEncodedFrame]
    ) -> String {
        let data = dataJSON(frames)
        var head = JSONObject()
        head["schema"] = 1
        head["sessionId"] = .string(sessionId)
        head["chunkIndex"] = .int(chunkIndex)
        head["kind"] = "mobile.frames"
        head["tStart"] = .int(tStart)
        head["tEnd"] = .int(max(tStart, tEnd))
        if let screenVisitId { head["screenVisitId"] = .string(screenVisitId) }
        head["sha256"] = .string(EaNormalize.sha256Hex(data))
        var h = JSON.encode(.object(head))
        h.removeLast()
        return h + #","data":"# + data + "}"
    }
}

/// Masking and JPEG encoding on CoreGraphics (no UIKit), so the same code
/// paints the masks of device frames and of the host tests.
enum EaFrameImage {
    /// The flat color of masked regions (opaque mid grey).
    static let maskGray: CGFloat = 0x9e / 255.0

    /// Paints [rects] (in the context's user space) as opaque boxes.
    static func paintMasks(_ rects: [CGRect], in ctx: CGContext) {
        guard !rects.isEmpty else { return }
        ctx.saveGState()
        ctx.setBlendMode(.copy)
        ctx.setFillColor(CGColor(srgbRed: maskGray, green: maskGray, blue: maskGray, alpha: 1))
        // Expand in output pixels, including when a tablet frame is reduced
        // below one pixel per point. Never blend an edge with its source.
        ctx.setShouldAntialias(false)
        for r in rects where !r.isNull && !r.isEmpty {
            let cover = ctx.convertToDeviceSpace(r).integral.insetBy(dx: -2, dy: -2)
            ctx.fill(ctx.convertToUserSpace(cover))
        }
        ctx.restoreGState()
    }

    /// Baseline JPEG of [image] at [quality] (30...80); nil if ImageIO fails.
    static func jpeg(_ image: CGImage, quality: Int) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        let q = Double(min(max(quality, 30), 80)) / 100
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// JPEG within the per-frame limit, lowering quality down to 30; nil when it can't fit.
    static func encodeWithinLimit(_ image: CGImage, quality: Int) -> (Data, Int)? {
        var q = min(max(quality, 30), 80)
        var bytes = jpeg(image, quality: q)
        while let b = bytes, b.count > Ea.maxFrameBytes, q > 30 {
            q = max(q - 15, 30)
            bytes = jpeg(image, quality: q)
        }
        guard let b = bytes, b.count <= Ea.maxFrameBytes, b.count >= 4, b[b.startIndex] == 0xFF, b[b.startIndex + 1] == 0xD8 else {
            return nil
        }
        return (b, q)
    }

    /// A cheap fingerprint of a masked frame (24×24 samples) to skip identical frames.
    static func fingerprint(_ image: CGImage) -> Int {
        let side = 24
        guard let ctx = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return 0 }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = ctx.data else { return 0 }
        let p = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var h: UInt64 = 1_125_899_906_842_597
        for i in 0..<(side * side * 4) { h = h &* 31 &+ UInt64(p[i]) }
        return Int(truncatingIfNeeded: h)
    }
}

/// The frame pipeline after masking: JPEG encoding, the pre-trigger ring
/// buffer, chunking (10 s, 20 frames or ~700 KB of base64) and handing
/// gzip chunks to the engine. Runs on the EA queue; frames arrive already
/// masked (the UIKit recorder paints masks before anything is encoded).
final class EaFrameSink: @unchecked Sendable {
    static let chunkMs = 10_000
    static let maxChunkChars = 700_000

    private let host: EaRecorderHost
    private let lock = NSLock()
    private var live: Bool
    private var chunk: [EaEncodedFrame] = []
    private var chunkChars = 0
    private var tStart = 0
    private var visitId: String?
    private var ring: [EaEncodedFrame] = []
    private(set) var stopped = false
    private(set) var encoded = 0
    private(set) var droppedUnsafe = 0

    init(host: EaRecorderHost, live: Bool) {
        self.host = host
        self.live = live
    }

    /// Encodes one masked frame. Returns false when recording must stop.
    @discardableResult
    func add(_ image: CGImage, t: Int) -> Bool {
        guard let (bytes, q) = EaFrameImage.encodeWithinLimit(image, quality: host.quality) else {
            lock.locked { droppedUnsafe += 1 }
            return true
        }
        let frame = EaEncodedFrame(t: t, w: image.width, h: image.height, quality: q, base64: bytes.base64EncodedString())
        return lock.locked {
            encoded += 1
            if live { return addLocked(frame) }
            ring.append(frame)
            while let first = ring.first, t - first.t > host.bufferMs || ring.count > 4 * Ea.maxFramesPerChunk {
                ring.removeFirst()
            }
            return true
        }
    }

    /// A trigger rule fired: the buffered frames become the start of the recording.
    func promote() {
        lock.locked {
            live = true
            let buffered = ring
            ring = []
            for f in buffered { _ = addLocked(f) }
            _ = closeLocked()
        }
    }

    @discardableResult
    func close() -> Bool { lock.locked { closeLocked() } }

    func discard() {
        lock.locked {
            chunk = []
            ring = []
            chunkChars = 0
        }
    }

    private func addLocked(_ frame: EaEncodedFrame) -> Bool {
        if chunk.isEmpty {
            tStart = frame.t
            visitId = host.screenVisitId()
        }
        chunk.append(frame)
        chunkChars += frame.base64.utf8.count
        if chunk.count >= Ea.maxFramesPerChunk || chunkChars >= Self.maxChunkChars || frame.t - tStart >= Self.chunkMs {
            return closeLocked()
        }
        return true
    }

    private func closeLocked() -> Bool {
        guard !chunk.isEmpty, live else { return !stopped }
        let frames = chunk
        chunk = []
        chunkChars = 0
        guard host.active() else { return false }
        let index = host.nextChunkIndex()
        let json = EaFrameChunks.chunkJSON(
            sessionId: host.sessionId, chunkIndex: index, tStart: tStart, tEnd: frames.last!.t, screenVisitId: visitId, frames: frames)
        guard let gz = try? Gzip.compress(Data(json.utf8)) else { return true }
        if !host.store(gz, chunkIndex: index) {
            stopped = true
            return false
        }
        return true
    }
}
