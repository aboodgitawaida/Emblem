import AppKit
import ImageIO

/// Splits mediaremote-adapter's stream into JSON lines, merges diffs and decodes artwork, all off the
/// main thread. Every byte is scanned once (memchr over each new chunk only).
///
/// Why: Safari can publish ~24 MB artwork for a web video, which the adapter sends as one ~37 MB line.
/// The old main-thread parser rescanned the whole buffer from byte 0 for every pipe chunk, tens of GB
/// per update, which pinned a core for minutes and froze the UI.
///
/// Thread safety: `feed` and `reset` run on the private serial queue.
final class AdapterStreamParser: @unchecked Sendable {
    /// The merged payload (without "artworkData") and the decoded artwork after the latest line.
    struct Snapshot: @unchecked Sendable {
        var payload: [String: Any]
        var artwork: NSImage?
    }

    /// A line longer than this is dropped rather than buffered without bound.
    let maxLineBytes: Int
    /// Artwork is downscaled to this many pixels on its long side; the cover draws at 112pt.
    static let maxArtworkPixels = 1024

    private let queue = DispatchQueue(label: "Emblem.adapter-stream", qos: .utility)
    private var pending = Data()
    private var dropping = false
    private var payload: [String: Any] = [:]
    private var artworkKey: String?
    private var artwork: NSImage?

    init(maxLineBytes: Int = 96 << 20) { self.maxLineBytes = maxLineBytes }

    /// Feeds one pipe chunk. Returns a snapshot if at least one complete line updated the payload.
    func feed(_ chunk: Data) -> Snapshot? {
        queue.sync {
            var updated = false
            var start = chunk.startIndex
            for nl in Self.newlines(in: chunk) {
                _ = take(chunk[start..<nl])
                if let line = finishLine(), process(line) { updated = true }
                start = nl + 1
            }
            if start < chunk.endIndex { _ = take(chunk[start...]) }
            return updated ? Snapshot(payload: payload, artwork: artwork) : nil
        }
    }

    /// Indices of every "\n" in `data`, found with memchr.
    static func newlines(in data: Data) -> [Data.Index] {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Data.Index] in
            guard let base = raw.baseAddress else { return [] }
            var found: [Data.Index] = []
            var offset = 0
            while offset < raw.count, let hit = memchr(base + offset, 0x0A, raw.count - offset) {
                let i = UnsafeRawPointer(hit) - base
                found.append(data.startIndex + i)
                offset = i + 1
            }
            return found
        }
    }

    /// Adds part of a line to the pending buffer. Returns false while an oversized line is being skipped.
    private func take(_ piece: Data) -> Bool {
        if dropping { return false }
        if pending.count + piece.count > maxLineBytes {
            Log.write("adapter line over \(maxLineBytes) bytes; skipping it")
            pending = Data(); dropping = true
            return false
        }
        pending.append(piece)
        return true
    }

    /// Ends the current line: returns it (nil if it was skipped) and clears the buffer.
    private func finishLine() -> Data? {
        defer { pending = Data(); dropping = false }
        return dropping ? nil : pending
    }

    private func process(_ line: Data) -> Bool {
        guard !line.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              var p = obj["payload"] as? [String: Any] else { return false }

        let art = p.removeValue(forKey: "artworkData")
        if obj["diff"] as? Bool == true {
            for (k, v) in p { if v is NSNull { payload.removeValue(forKey: k) } else { payload[k] = v } }
            if art is NSNull { artworkKey = nil; artwork = nil }
        } else {
            payload = p.filter { !($0.value is NSNull) }
            if !(art is String) { artworkKey = nil; artwork = nil }
        }
        if let b64 = art as? String {
            let key = String(b64.prefix(64)) + "\(b64.count)"
            if key != artworkKey {
                artworkKey = key
                artwork = Data(base64Encoded: b64).flatMap(Self.image(from:))
            }
        }
        return true
    }

    /// Decodes image data, downscaled to `maxArtworkPixels` (never upscaled).
    static func image(from data: Data) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxArtworkPixels,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// `Emblem --selftest` cases: chunk splitting, diffs, oversized lines and a 40 MB line's speed.
    static func selfTest() -> Bool {
        var ok = true
        func check(_ cond: Bool, _ name: String) { if !cond { print("FAIL adapter parser: \(name)"); ok = false } }
        func bytes(_ s: String) -> Data { Data(s.utf8) }

        let a = AdapterStreamParser()
        check(a.feed(bytes(#"{"diff":false,"payload":{"title":"A","ar"#)) == nil, "partial line yields nothing")
        let s1 = a.feed(bytes(#"tist":"X","album":null}}"# + "\n"))
        check(s1?.payload["title"] as? String == "A" && s1?.payload["artist"] as? String == "X", "line split across chunks")
        check(s1?.payload["album"] == nil, "nulls dropped from a full payload")
        let s2 = a.feed(bytes(#"{"diff":true,"payload":{"title":"B"}}"# + "\n" + #"{"diff":true,"payload":{"artist":null}}"# + "\n"))
        check(s2?.payload["title"] as? String == "B" && s2?.payload["artist"] == nil, "two diffs in one chunk")
        check(a.feed(bytes("not json\n")) == nil, "bad line ignored")

        let small = AdapterStreamParser(maxLineBytes: 64)
        _ = small.feed(Data(repeating: 0x41, count: 100))
        let s3 = small.feed(bytes("AAAA\n" + #"{"diff":false,"payload":{"title":"C"}}"# + "\n"))
        check(s3?.payload["title"] as? String == "C", "oversized line skipped, next line kept")

        // ~40 MB line of fake artwork in 16 KB pipe-sized chunks; the old parser took minutes.
        let big = AdapterStreamParser()
        let line = bytes(#"{"diff":false,"payload":{"title":"Big","artworkData":""#)
            + Data(repeating: 0x41, count: 40 << 20) + bytes("\"}}\n")
        let start = Date()
        var last: Snapshot?
        var i = line.startIndex
        while i < line.endIndex {
            let j = min(i + (16 << 10), line.endIndex)
            if let s = big.feed(line.subdata(in: i..<j)) { last = s }
            i = j
        }
        let secs = Date().timeIntervalSince(start)
        check(last?.payload["title"] as? String == "Big" && last?.payload["artworkData"] == nil, "40 MB line parsed")
        check(secs < 5, "40 MB line took \(String(format: "%.2f", secs))s")
        print("adapter parser: 40 MB line in \(String(format: "%.2f", secs))s")
        return ok
    }
}
