import Foundation

/// A normalized /usage snapshot, shared across all data tiers.
/// Mirrors the dict returned by the Python `_shape_usage`.
struct UsageSnapshot {
    var utilization: Double        // five_hour utilization, 0..100
    var resetsAtTs: Double?        // five_hour resets_at, unix seconds
    var sdUtilization: Double?     // seven_day utilization, 0..100
    var sdResetsAtTs: Double?      // seven_day resets_at, unix seconds
    var cacheMtime: Double         // freshness anchor
    var source: String             // "cache" or "api"
}

enum Paths {
    static let home = FileManager.default.homeDirectoryForUserPath

    static let appSupport = home + "/Library/Application Support/Claude"
    static let buddyTokens = appSupport + "/buddy-tokens.json"
    static let chromeCacheDir = appSupport + "/Cache/Cache_Data"
    static let cookiesDB = appSupport + "/Cookies"

    static let config = home + "/.claude_token_ring_config.json"
    static let sessionState = home + "/.claude_token_ring_session.json"
    static let usageLog = home + "/.claude_token_ring_usage_log.jsonl"
    static let sskCache = home + "/.claude_token_ring_ssk"

    static let codeProjects = home + "/.claude/projects"
    static let lockFile = "/tmp/claude-token-ring.lock"
}

extension FileManager {
    var homeDirectoryForUserPath: String {
        homeDirectoryForCurrentUser.path
    }
}

enum Constants {
    static let defaultLimit = 197_000
    static let updateInterval: TimeInterval = 30
    static let windowSec: Double = 5 * 3600
    static let cacheFreshSec: Double = 60        // skip API if cache < 1 min old
    static let apiWindowSec: Double = 5 * 60     // standby if cache > 5 min old
    static let midnightDrop = 1000
    static let codeScanLimit = 40

    static let rateWindowSec: Double = 30 * 60
    static let rateLogMax = 17_280
    static let rateResetDrop = 15.0
    static let rateMinSpan: Double = 180

    static let keychainService = "Claude Safe Storage"
    static let keychainAccount = "Claude Key"
    static let claudeBundleID = "com.anthropic.claudefordesktop"
}

/// Parse an ISO 8601 timestamp (optionally with trailing 'Z') to unix seconds.
func isoToTimestamp(_ iso: String?) -> Double? {
    guard let iso = iso else { return nil }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = formatter.date(from: iso) { return d.timeIntervalSince1970 }
    formatter.formatOptions = [.withInternetDateTime]
    if let d = formatter.date(from: iso) { return d.timeIntervalSince1970 }
    return nil
}

/// Normalize a parsed /usage JSON object into a UsageSnapshot.
/// Returns nil when there is no `five_hour.utilization` (matches Python).
func shapeUsage(_ obj: [String: Any], cacheMtime: Double, source: String) -> UsageSnapshot? {
    guard let fh = obj["five_hour"] as? [String: Any],
          let util = (fh["utilization"] as? NSNumber)?.doubleValue else {
        return nil
    }
    let sd = obj["seven_day"] as? [String: Any]
    return UsageSnapshot(
        utilization: util,
        resetsAtTs: isoToTimestamp(fh["resets_at"] as? String),
        sdUtilization: (sd?["utilization"] as? NSNumber)?.doubleValue,
        sdResetsAtTs: isoToTimestamp(sd?["resets_at"] as? String),
        cacheMtime: cacheMtime,
        source: source
    )
}

func log(_ msg: String) {
    let ts = DateFormatter.logTime.string(from: Date())
    print("[\(ts)] \(msg)")
    fflush(stdout)
}

private extension DateFormatter {
    static let logTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
