import Foundation
import CZstd

/// Tier 1: read Claude Desktop's own /usage response from its Chromium HTTP
/// disk cache. Port of the Python `_find_latest_usage_cache` / `_read_live_usage`.
///
/// Cache entry layout: ~1 KB of ASCII metadata (request URL + response headers)
/// followed by the zstd-compressed JSON body. We locate the entry by URL
/// pattern, find the zstd magic bytes, decompress, and parse JSON.
///
/// Optimization over the Python version: instead of opening all ~3,400 cache
/// files every tick, we remember the last matching file and only re-scan files
/// modified since our last full scan.
final class CacheUsageSource {
    private let zstdMagic: [UInt8] = [0x28, 0xb5, 0x2f, 0xfd]
    private let usageURLRegex = try! NSRegularExpression(
        pattern: "/api/organizations/[a-f0-9-]+/usage[^/_]")
    private let orgUUIDRegex = try! NSRegularExpression(
        pattern: "/api/organizations/([a-f0-9-]{36})/")

    private var knownUsageFile: String?      // last file that matched the usage URL
    private var lastScanMtime: Double = 0     // newest mtime seen at last full scan
    private var orgUUIDCached: String?

    // MARK: - Public

    /// Most recent /usage snapshot from disk cache, or nil.
    func read() -> UsageSnapshot? {
        guard let fp = findLatestUsageCache() else { return nil }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: fp)) else { return nil }
        guard let idx = firstIndex(of: zstdMagic, in: data) else { return nil }
        guard let body = zstdDecompress(data.subdata(in: idx..<data.count)) else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return nil
        }
        let mtime = fileMtime(fp) ?? Date().timeIntervalSince1970
        return shapeUsage(obj, cacheMtime: mtime, source: "cache")
    }

    /// Org UUID extracted from any /api/organizations/<uuid>/ cache file. Cached.
    func orgUUID() -> String? {
        if let cached = orgUUIDCached { return cached }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: Paths.chromeCacheDir) else {
            return nil
        }
        for name in entries where name.hasSuffix("_0") {
            let fp = Paths.chromeCacheDir + "/" + name
            guard let head = readHead(fp, 1024) else { continue }
            if let uuid = firstMatch(orgUUIDRegex, in: head, group: 1) {
                orgUUIDCached = uuid
                return uuid
            }
        }
        return nil
    }

    // MARK: - Incremental scan

    /// Find the most recent cache file whose head contains the /usage URL.
    /// First checks the remembered file; otherwise scans only files newer than
    /// the last scan (full scan on first call when lastScanMtime == 0).
    private func findLatestUsageCache() -> String? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: Paths.chromeCacheDir) else {
            return nil
        }

        // Fast path: the file we matched last time, if it's still the freshest
        // usage file. We still need to make sure no newer usage file appeared,
        // so we scan files modified after our last scan below.
        var best: String? = knownUsageFile
        var bestMtime: Double = best.flatMap(fileMtime) ?? 0

        var newestSeen = lastScanMtime
        let firstScan = (lastScanMtime == 0)

        for name in entries where name.hasSuffix("_0") {
            let fp = Paths.chromeCacheDir + "/" + name
            guard let m = fileMtime(fp) else { continue }
            if m > newestSeen { newestSeen = m }
            // Only inspect files we haven't inspected before (newer than last
            // scan), except on the very first scan where we inspect everything.
            if !firstScan && m <= lastScanMtime { continue }
            guard let head = readHead(fp, 1024) else { continue }
            if usageURLRegex.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)) != nil {
                if m >= bestMtime { bestMtime = m; best = fp }
            }
        }

        lastScanMtime = newestSeen
        knownUsageFile = best
        return best
    }

    // MARK: - zstd

    private func zstdDecompress(_ input: Data) -> Data? {
        return input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Data? in
            guard let base = raw.baseAddress else { return nil }
            let srcSize = raw.count
            // Exact compressed size of the first frame (ignores trailing bytes).
            let frameSize = ZSTD_findFrameCompressedSize(base, srcSize)
            if ZSTD_isError(frameSize) != 0 { return nil }
            let contentSize = ZSTD_getFrameContentSize(base, frameSize)
            // ZSTD_CONTENTSIZE_UNKNOWN / _ERROR are very large sentinels; cap at 4 MB.
            let cap = (contentSize > 0 && contentSize < 4 * 1024 * 1024)
                ? Int(contentSize) : 4 * 1024 * 1024
            var dst = Data(count: cap)
            let written = dst.withUnsafeMutableBytes { (dstRaw: UnsafeMutableRawBufferPointer) -> Int in
                guard let dstBase = dstRaw.baseAddress else { return -1 }
                let n = ZSTD_decompress(dstBase, cap, base, frameSize)
                return ZSTD_isError(n) != 0 ? -1 : n
            }
            guard written >= 0 else { return nil }
            dst.removeSubrange(written..<dst.count)
            return dst
        }
    }

    // MARK: - Helpers

    private func readHead(_ path: String, _ n: Int) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: n) else { return nil }
        // The URL/header region is ASCII; decode lossily for regex matching.
        return String(decoding: data, as: UTF8.self)
    }

    private func fileMtime(_ path: String) -> Double? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let date = attrs[.modificationDate] as? Date else { return nil }
        return date.timeIntervalSince1970
    }

    private func firstIndex(of pattern: [UInt8], in data: Data) -> Int? {
        guard !pattern.isEmpty, data.count >= pattern.count else { return nil }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int? in
            let bytes = raw.bindMemory(to: UInt8.self)
            let last = data.count - pattern.count
            var i = 0
            while i <= last {
                if bytes[i] == pattern[0] {
                    var match = true
                    for j in 1..<pattern.count where bytes[i + j] != pattern[j] {
                        match = false; break
                    }
                    if match { return i }
                }
                i += 1
            }
            return nil
        }
    }

    private func firstMatch(_ re: NSRegularExpression, in s: String, group: Int) -> String? {
        let range = NSRange(s.startIndex..., in: s)
        guard let m = re.firstMatch(in: s, range: range),
              let r = Range(m.range(at: group), in: s) else { return nil }
        return String(s[r])
    }
}
