import Foundation

/// Persisted session anchor — single source of truth for Tier 3.
/// Same JSON shape and file as the Python version, so existing state migrates
/// transparently.
struct SessionState: Codable {
    var session_start_ts: Double?
    var session_start_tokens: Int?
    var last_seen_ts: Double?
    var last_seen_tokens: Int?
    var midnight_carryover: Int?
    var confidence: String?

    static func load() -> SessionState {
        guard let data = FileManager.default.contents(atPath: Paths.sessionState),
              let state = try? JSONDecoder().decode(SessionState.self, from: data) else {
            return SessionState()
        }
        return state
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        guard let data = try? enc.encode(self) else { return }
        try? data.write(to: URL(fileURLWithPath: Paths.sessionState))
    }
}

/// Tier 3: session-anchor heuristic. Port of `_read_tokens_now`,
/// `_find_code_session_hint`, `_update_session`, `_session_usage`.
enum SessionModel {
    /// Current tokens-today from buddy-tokens.json (server-synced, all devices).
    static func readTokensNow() -> Int {
        guard let data = FileManager.default.contents(atPath: Paths.buddyTokens),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = obj["tokens-today"] as? [String: Any] else {
            return 0
        }
        let today = isoDateUTC(Date())
        if (entry["date"] as? String) == today {
            return (entry["tokens"] as? NSNumber)?.intValue ?? 0
        }
        return 0  // yesterday's snapshot still present → treat as 0
    }

    /// Earliest Claude Code message timestamp within the last window, or nil.
    /// Scans the most recently modified JSONL files (capped at codeScanLimit).
    static func findCodeSessionHint(now: Double) -> Double? {
        let cutoff = now - Constants.windowSec
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: Paths.codeProjects) else { return nil }

        var files: [(path: String, mtime: Double)] = []
        for case let rel as String in enumerator where rel.hasSuffix(".jsonl") {
            let full = Paths.codeProjects + "/" + rel
            guard let attrs = try? fm.attributesOfItem(atPath: full),
                  let date = attrs[.modificationDate] as? Date else { continue }
            files.append((full, date.timeIntervalSince1970))
        }
        files.sort { $0.mtime > $1.mtime }
        files = Array(files.prefix(Constants.codeScanLimit))

        var earliest: Double?
        for f in files where f.mtime >= cutoff {
            guard let content = try? String(contentsOfFile: f.path, encoding: .utf8) else { continue }
            for line in content.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty,
                      let lineData = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let tsStr = obj["timestamp"] as? String,
                      let ts = isoToTimestamp(tsStr), ts >= cutoff else { continue }
                if earliest == nil || ts < earliest! { earliest = ts }
            }
        }
        return earliest
    }

    /// Four-phase update: midnight reset → session expiry → bootstrap → refresh.
    /// Direct port of `_update_session`.
    static func update(now: Double, tokensNow: Int, state: SessionState) -> SessionState {
        var s = state
        var anchorTs = s.session_start_ts
        var anchorTokens = s.session_start_tokens
        let lastTokens = s.last_seen_tokens
        var carryover = s.midnight_carryover ?? 0
        var confidence = s.confidence ?? "low"

        // Phase 1: midnight reset (tokens-today dropped sharply).
        if let lt = lastTokens, anchorTs != nil, let at = anchorTokens,
           tokensNow < lt - Constants.midnightDrop {
            carryover += max(0, lt - at)
            anchorTokens = 0
        }

        // Phase 2: session expiry.
        if let ts = anchorTs, (now - ts) >= Constants.windowSec {
            if let lt = lastTokens, tokensNow > lt {
                anchorTs = now
                anchorTokens = tokensNow
                carryover = 0
                confidence = "high"
            } else {
                anchorTs = nil
                anchorTokens = nil
                carryover = 0
            }
        }

        // Phase 3: bootstrap.
        if anchorTs == nil {
            if lastTokens == nil {
                if let hint = findCodeSessionHint(now: now) {
                    anchorTs = hint
                    anchorTokens = 0
                    confidence = "medium"
                } else {
                    anchorTs = now
                    anchorTokens = tokensNow
                    confidence = "low"
                }
                carryover = 0
            } else if let lt = lastTokens, tokensNow > lt {
                anchorTs = now
                anchorTokens = lt           // baseline = pre-jump value
                carryover = 0
                confidence = "high"
            }
        }

        // Phase 4: refresh observation.
        s.session_start_ts = anchorTs
        s.session_start_tokens = anchorTokens
        s.last_seen_ts = now
        s.last_seen_tokens = tokensNow
        s.midnight_carryover = carryover
        s.confidence = confidence
        return s
    }

    /// Current session token usage from state.
    static func usage(state: SessionState, tokensNow: Int) -> Int {
        guard state.session_start_ts != nil,
              let startTokens = state.session_start_tokens else { return 0 }
        return (state.midnight_carryover ?? 0) + max(0, tokensNow - startTokens)
    }
}

private func isoDateUTC(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    f.timeZone = TimeZone(identifier: "UTC")
    return f.string(from: date)
}
