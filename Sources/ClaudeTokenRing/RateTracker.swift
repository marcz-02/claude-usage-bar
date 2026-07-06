import Foundation

struct UsageSample {
    var ts: Int
    var util: Double
}

/// Tracks utilization-over-time to derive a consumption rate (%/h) and a
/// projection to 100%. Port of the Python rate functions.
///
/// Optimization: samples are loaded once at startup and kept in memory.
/// New samples are appended to the JSONL file (append-only); the file is only
/// rewritten when pruning past rateLogMax — not read+rewritten every tick.
final class RateTracker {
    private(set) var samples: [UsageSample] = []

    init() { load() }

    private func load() {
        guard let content = try? String(contentsOfFile: Paths.usageLog, encoding: .utf8) else {
            samples = []
            return
        }
        var out: [UsageSample] = []
        for line in content.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ts = (obj["ts"] as? NSNumber)?.intValue,
                  let util = (obj["util"] as? NSNumber)?.doubleValue else { continue }
            out.append(UsageSample(ts: ts, util: util))
        }
        out.sort { $0.ts < $1.ts }
        samples = out
    }

    /// Append one sample (in memory + on disk). Prunes only when over the cap.
    func append(util: Double) {
        let sample = UsageSample(ts: Int(Date().timeIntervalSince1970),
                                 util: (util * 100).rounded() / 100)
        samples.append(sample)

        let line = "{\"ts\": \(sample.ts), \"util\": \(sample.util)}\n"
        if samples.count > Constants.rateLogMax {
            // Rare: rewrite the trimmed file in one shot.
            samples = Array(samples.suffix(Constants.rateLogMax))
            let body = samples.map { "{\"ts\": \($0.ts), \"util\": \($0.util)}" }
                .joined(separator: "\n") + "\n"
            try? body.write(toFile: Paths.usageLog, atomically: true, encoding: .utf8)
        } else if let data = line.data(using: .utf8) {
            if let fh = FileHandle(forWritingAtPath: Paths.usageLog) {
                defer { try? fh.close() }
                fh.seekToEndOfFile()
                fh.write(data)
            } else {
                try? data.write(to: URL(fileURLWithPath: Paths.usageLog))
            }
        }
    }

    /// Consumption rate in %/h over the last rateWindowSec, restarting the
    /// window after the most recent 5h reset (sharp downward drop).
    /// Returns (ratePerHour, anchorTs) or (nil, nil). Port of `_usage_rate`.
    func rate(now: Double) -> (rate: Double?, anchorTs: Int?) {
        guard samples.count >= 2 else { return (nil, nil) }
        let cutoff = Int(now - Constants.rateWindowSec)
        var window = samples.filter { $0.ts >= cutoff }
        guard window.count >= 2 else { return (nil, nil) }

        var start = 0
        for i in 1..<window.count where window[i].util < window[i - 1].util - Constants.rateResetDrop {
            start = i
        }
        window = Array(window[start...])
        guard window.count >= 2 else { return (nil, nil) }

        let first = window.first!
        let last = window.last!
        let dt = Double(last.ts - first.ts)
        guard dt >= Constants.rateMinSpan else { return (nil, nil) }
        let r = (last.util - first.util) / dt * 3600.0
        return (r, first.ts)
    }
}
