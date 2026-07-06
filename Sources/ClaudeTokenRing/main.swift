import AppKit

private var lockFD: Int32 = -1

/// Exclusive flock held for the process lifetime. Returns false if another
/// instance already holds it. Port of `_acquire_single_instance`.
func acquireSingleInstance() -> Bool {
    lockFD = open(Paths.lockFile, O_CREAT | O_WRONLY, 0o644)
    if lockFD < 0 { return true }  // can't lock → don't block startup
    return flock(lockFD, LOCK_EX | LOCK_NB) == 0
}

/// True if Claude Desktop is running, via NSWorkspace (no pgrep subprocess).
func isClaudeRunning() -> Bool {
    NSWorkspace.shared.runningApplications.contains {
        $0.bundleIdentifier == Constants.claudeBundleID
    }
}

// Entry point. The full app wires up data tiers and lifecycle in
// AppController; for the initial bring-up we just show the status item with a
// rendered ring so visual parity with the Python icon can be confirmed.

// Debug: `ClaudeTokenRing --dump-icons <dir> <size>` renders the full 0..100
// icon set to PNGs for visual parity checks, then exits. Not used at runtime.
if CommandLine.arguments.contains("--dump-icons") {
    let args = CommandLine.arguments
    let dir = args.count > 2 ? args[2] : "/tmp/swift_ring_icons"
    let size = args.count > 3 ? Int(args[3]) ?? 44 : 44
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for p in 0...100 {
        let cg = RingRenderer.cgImage(pct: Double(p) / 100.0, pixelSize: size)
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { continue }
        let path = (dir as NSString).appendingPathComponent(String(format: "r%03d.png", p))
        try? png.write(to: URL(fileURLWithPath: path))
    }
    print("dumped icons to \(dir) at \(size)px")
    exit(0)
}

// Debug: `ClaudeTokenRing --probe-cache` reads the Tier 1 cache and prints the
// snapshot, then exits.
if CommandLine.arguments.contains("--probe-cache") {
    let src = CacheUsageSource()
    if let s = src.read() {
        print("five_hour util: \(s.utilization)%")
        print("resets_at_ts:   \(String(describing: s.resetsAtTs))")
        print("seven_day util: \(String(describing: s.sdUtilization))%")
        print("cache_mtime:    \(s.cacheMtime) (age \(Int(Date().timeIntervalSince1970 - s.cacheMtime))s)")
        print("source:         \(s.source)")
    } else {
        print("no usage snapshot from cache")
    }
    print("org uuid: \(String(describing: src.orgUUID()))")
    exit(0)
}

// Debug: `ClaudeTokenRing --probe-api` exercises the Tier 2 cookie-decrypt +
// API path and prints the result, then exits.
if CommandLine.arguments.contains("--probe-api") {
    let cache = CacheUsageSource()
    let api = ApiUsageSource(cacheSource: cache)
    if let s = api.fetch() {
        print("API five_hour util: \(s.utilization)%  seven_day: \(String(describing: s.sdUtilization))%")
        print("source: \(s.source)")
    } else {
        print("API fetch returned nil (see [api]/[keychain] log lines above)")
    }
    exit(0)
}

// Debug: `ClaudeTokenRing --probe-session` prints the Tier 3 session/usage state.
if CommandLine.arguments.contains("--probe-session") {
    let now = Date().timeIntervalSince1970
    let tokens = SessionModel.readTokensNow()
    var state = SessionState.load()
    state = SessionModel.update(now: now, tokensNow: tokens, state: state)
    print("tokens_now: \(tokens)")
    print("anchor_ts: \(String(describing: state.session_start_ts)) confidence: \(String(describing: state.confidence))")
    print("usage: \(SessionModel.usage(state: state, tokensNow: tokens))")
    exit(0)
}

// Startup guards (port of the Python entry point):
//  1. Single instance — exclusive flock; duplicate starts (WatchPaths) exit.
//  2. Claude Desktop must be running.
if !acquireSingleInstance() {
    exit(0)
}
if !isClaudeRunning() {
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)  // LSUIElement-equivalent: no Dock icon

let controller = AppController()
app.delegate = controller

app.run()
