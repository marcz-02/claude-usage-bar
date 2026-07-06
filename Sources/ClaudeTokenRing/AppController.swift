import AppKit

/// Computed display values handed from the background fetch to the main thread.
private struct DisplayState {
    var pct: Double            // 0..1 for the ring
    var fiveHourPct: Int
    var resetLabel: String
    var rateLabel: String
    var fullInLabel: String
    var sevenDayLabel: String
    var sevenDayResetLabel: String
    var sourceLabel: String
    var chartSamples: [UsageSample]
    var chartSessionStart: Double?
    var chartRate: Double?
}

final class AppController: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let iconCache = IconCache()
    // Data sources.
    private let cacheSource = CacheUsageSource()
    private lazy var apiSource = ApiUsageSource(cacheSource: cacheSource)
    private let rateTracker = RateTracker()

    // Config (persisted, same file as Python).
    private var limit = Constants.defaultLimit
    private var showPct = true

    // Menu items we mutate.
    private var mi5h: NSMenuItem!
    private var miReset: NSMenuItem!
    private var miRate: NSMenuItem!
    private var miFull: NSMenuItem!
    private var mi7d: NSMenuItem!
    private var mi7dReset: NSMenuItem!
    private var miSource: NSMenuItem!
    private var toggleItem: NSMenuItem!
    private var chartView: ChartView!

    private let fetchQueue = DispatchQueue(label: "claude-token-ring.fetch")
    private var timer: DispatchSourceTimer?

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadConfig()
        buildMenu()
        observeClaudeTermination()

        // First sync immediately so the icon is correct at launch.
        fetchQueue.async { [weak self] in self?.fetchAndRender() }

        let t = DispatchSource.makeTimerSource(queue: fetchQueue)
        t.schedule(deadline: .now() + Constants.updateInterval,
                   repeating: Constants.updateInterval,
                   leeway: .seconds(5))
        t.setEventHandler { [weak self] in self?.fetchAndRender() }
        t.resume()
        timer = t
    }

    private func observeClaudeTermination() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
    }

    @objc private func appTerminated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        else { return }
        if app.bundleIdentifier == Constants.claudeBundleID {
            log("[lifecycle] Claude Desktop quit — terminating ring")
            NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - Menu

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        mi5h = addInfoItem(menu, "5h usage: —")
        miReset = addInfoItem(menu, "  Reset: —")
        miRate = addInfoItem(menu, "  Rate: —")
        miFull = addInfoItem(menu, "  Full in: —")
        mi7d = addInfoItem(menu, "7-day usage: —")
        mi7dReset = addInfoItem(menu, "  Reset: —")
        miSource = addInfoItem(menu, "  Source: —")
        menu.addItem(.separator())

        toggleItem = NSMenuItem(title: "Show percentage", action: #selector(togglePct), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.state = showPct ? .on : .off
        menu.addItem(toggleItem)

        let advanced = NSMenuItem(title: "Advanced", action: nil, keyEquivalent: "")
        let advancedMenu = NSMenu()
        chartView = ChartView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        let chartItem = NSMenuItem()
        chartItem.view = chartView
        advancedMenu.addItem(chartItem)
        advanced.submenu = advancedMenu
        menu.addItem(advanced)

        let export = NSMenuItem(title: "Export usage data…", action: #selector(exportData), keyEquivalent: "")
        export.target = self
        menu.addItem(export)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    private func addInfoItem(_ menu: NSMenu, _ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
        return item
    }

    // MARK: - Fetch (background queue)

    private func fetchAndRender() {
        // Safety net: quit cleanly if Claude Desktop is no longer running, even
        // if the didTerminateApplication notification was missed. Runs on the
        // first (immediate) fetch too, so a WatchPaths relaunch during Claude's
        // shutdown self-corrects at once instead of waiting a tick. The check is
        // a cheap NSWorkspace array scan — no subprocess. A clean exit (code 0)
        // means launchd's KeepAlive won't restart us; WatchPaths relaunches when
        // Claude reopens and writes its cache.
        if !isClaudeRunning() {
            log("[lifecycle] Claude Desktop not running — terminating ring")
            DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
            return
        }

        let now = Date().timeIntervalSince1970

        let tokensNow = SessionModel.readTokensNow()
        var state = SessionState.load()
        state = SessionModel.update(now: now, tokensNow: tokensNow, state: state)
        state.save()

        // Tier 1: disk cache.
        var live = cacheSource.read()
        let cacheAge = live.map { now - $0.cacheMtime }

        // Tier 2: API call when the cache is in the 1–5 min staleness window.
        if live == nil || cacheAge! > Constants.cacheFreshSec {
            if let apiLive = apiSource.fetch() { live = apiLive }
        }

        // Log only genuine live values for rate tracking.
        if let live = live { rateTracker.append(util: live.utilization) }

        let display = computeDisplay(now: now, tokensNow: tokensNow, state: state,
                                     live: live, chromiumCacheAge: cacheAge)
        DispatchQueue.main.async { [weak self] in self?.applyDisplay(display) }
    }

    private func computeDisplay(now: Double, tokensNow: Int, state: SessionState,
                                live: UsageSnapshot?, chromiumCacheAge: Double?) -> DisplayState {
        let pct: Double
        let resetsTs: Double?
        var sdUtil: Double?
        var sdResets: Double?
        let sourceLabel: String

        if let live = live {
            pct = max(0.0, min(1.0, live.utilization / 100.0))
            resetsTs = live.resetsAtTs
            sdUtil = live.sdUtilization
            sdResets = live.sdResetsAtTs
            let apiAge = Int(now - live.cacheMtime)
            let tag = live.source == "api" ? "API" : "Cache"
            let isStandby = (chromiumCacheAge ?? .infinity) > Constants.apiWindowSec
            sourceLabel = isStandby ? "⏸ Standby" : "live (\(tag), \(apiAge)s ago)"
        } else {
            let usage = SessionModel.usage(state: state, tokensNow: tokensNow)
            pct = limit > 0 ? min(1.0, Double(usage) / Double(limit)) : 0.0
            resetsTs = state.session_start_ts.map { $0 + Constants.windowSec }
            sourceLabel = "estimate (buddy.json)"
        }

        let utilNow = pct * 100.0
        let (rate, _) = rateTracker.rate(now: now)

        let rateLabel: String
        let fullLabel: String
        if rate == nil {
            rateLabel = "— (collecting data)"; fullLabel = "—"
        } else if rate! <= 0.5 {
            rateLabel = "stable"; fullLabel = "—"
        } else {
            rateLabel = String(format: "+%.0f%%/h", rate!)
            if utilNow >= 100 {
                fullLabel = "reached"
            } else {
                let secsFull = Int((100.0 - utilNow) / rate! * 3600)
                let etaFull = "~" + String(formatEta(secsFull).dropFirst(3))  // strip "in "
                if let rTs = resetsTs {
                    let secsReset = Int(rTs - now)
                    fullLabel = secsFull > secsReset ? "\(etaFull) (after reset)" : etaFull
                } else {
                    fullLabel = etaFull
                }
            }
        }

        return DisplayState(
            pct: pct,
            fiveHourPct: Int((pct * 100).rounded()),
            resetLabel: resetLabel(resetsTs, now: now),
            rateLabel: rateLabel,
            fullInLabel: fullLabel,
            sevenDayLabel: sdUtil.map { "7-day usage: \(Int($0.rounded()))%" } ?? "7-day usage: —",
            sevenDayResetLabel: sdUtil != nil ? "  Reset: \(resetLabel(sdResets, now: now))" : "  Reset: —",
            sourceLabel: "  Source: \(sourceLabel)",
            chartSamples: rateTracker.samples,
            chartSessionStart: state.session_start_ts,
            chartRate: rate
        )
    }

    // MARK: - Render (main thread)

    private func applyDisplay(_ d: DisplayState) {
        guard let button = statusItem.button else { return }
        button.image = iconCache.icon(forPercent: Int((d.pct * 100).rounded()))
        button.imagePosition = .imageLeft
        button.title = showPct ? String(format: " %3d%%", d.fiveHourPct) : ""

        mi5h.title = "5h usage: \(d.fiveHourPct)%"
        miReset.title = "  Reset: \(d.resetLabel)"
        miRate.title = "  Rate: \(d.rateLabel)"
        miFull.title = "  Full in: \(d.fullInLabel)"
        mi7d.title = d.sevenDayLabel
        mi7dReset.title = d.sevenDayResetLabel
        miSource.title = d.sourceLabel

        chartView.samples = d.chartSamples
        chartView.sessionStartTs = d.chartSessionStart
        chartView.ratePerHour = d.chartRate
        chartView.needsDisplay = true
    }

    private func resetLabel(_ ts: Double?, now: Double) -> String {
        guard let ts = ts else { return "—" }
        return formatEta(Int(ts - now))
    }

    // MARK: - Callbacks

    @objc private func togglePct() {
        showPct.toggle()
        toggleItem.state = showPct ? .on : .off
        saveConfig()
        fetchQueue.async { [weak self] in self?.fetchAndRender() }
    }

    @objc private func exportData() {
        let samples = rateTracker.samples
        if samples.isEmpty {
            notify(title: "claude-usage-bar", text: "No data recorded yet.")
            return
        }
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let path = Paths.home + "/Downloads/claude-usage-\(f.string(from: Date())).csv"
        var rows = ["timestamp,datetime_utc,utilization_pct"]
        let iso = DateFormatter()
        iso.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        iso.timeZone = TimeZone(identifier: "UTC")
        for s in samples {
            let dt = iso.string(from: Date(timeIntervalSince1970: Double(s.ts)))
            rows.append("\(s.ts),\(dt),\(String(format: "%.2f", s.util))")
        }
        do {
            try (rows.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            notify(title: "claude-usage-bar", text: "Export saved: \(path)")
        } catch {
            notify(title: "claude-usage-bar", text: "Export failed: \(error.localizedDescription)")
        }
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }

    private func notify(title: String, text: String) {
        let n = NSUserNotification()
        n.title = title
        n.informativeText = text
        NSUserNotificationCenter.default.deliver(n)
    }

    // MARK: - Config

    private func loadConfig() {
        guard let data = FileManager.default.contents(atPath: Paths.config),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let l = (obj["limit"] as? NSNumber)?.intValue { limit = l }
        if let p = obj["show_pct"] as? Bool { showPct = p }
    }

    private func saveConfig() {
        let obj: [String: Any] = ["limit": limit, "show_pct": showPct]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? data.write(to: URL(fileURLWithPath: Paths.config))
    }
}

/// Human-readable countdown. Port of `_format_eta`.
func formatEta(_ secs: Int) -> String {
    if secs <= 0 { return "gleich" }
    let d = secs / 86400
    let h = (secs % 86400) / 3600
    let m = (secs % 3600) / 60
    if d > 0 { return "in \(d)d \(h)h" }
    if h > 0 { return String(format: "in %dh %02dm", h, m) }
    return "in \(m)m"
}
