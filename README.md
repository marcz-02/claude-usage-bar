# Claude Token Ring

<img align="right" src="screenshots/ring-dark.gif" width="88" alt="ring animation">

macOS menu bar app that shows your [Claude.ai](https://claude.ai) token usage as a brushstroke ring icon — updated live from Claude Desktop, no separate API key needed.

The ring fills from empty (0 %) to full (100 %) as you consume your 5-hour quota. A usage chart in the menu lets you see how fast you're burning through it.

The ring appears automatically when Claude Desktop is open and disappears when you quit it.

[▶ Live ring demo](https://marcz-02.github.io/claude-usage-bar/)

![claude-usage-bar menu](screenshots/menu.png)

## Requirements

- macOS 12+
- [Claude Desktop](https://claude.ai/download) installed and logged in
- Swift toolchain from Xcode Command Line Tools — if not installed yet, run:
  ```bash
  xcode-select --install
  ```
- `zstd` (used to decode Claude Desktop's cache), via [Homebrew](https://brew.sh):
  ```bash
  brew install zstd
  ```

> **Note:** As of v2 this is a **native Swift app** (no Python, no runtime
> dependencies). It builds to `Claude Token Ring.app` and runs as a sandbox-free
> LSUIElement menu bar app — ~45 MB RAM and effectively zero idle CPU. The
> previous Python implementation is preserved under `python_legacy/`.

## Install

Paste this into Terminal — no GitHub account or Git needed:

```bash
curl -fsSL https://raw.githubusercontent.com/marcz-02/claude-usage-bar/main/setup.sh | bash
```

The script builds the native app and registers a LaunchAgent so the ring starts automatically whenever Claude Desktop is open.

**First run:** macOS will show a Keychain prompt for **"Claude Safe Storage"** — click **Always Allow**. This is needed to read Claude Desktop's session cookie for direct usage lookups.

<details>
<summary>Alternative install options</summary>

Download manually (if you prefer not to pipe to bash):
```bash
curl -fsSL https://github.com/marcz-02/claude-usage-bar/archive/refs/heads/main.zip -o /tmp/ctr.zip \
  && unzip -q -o /tmp/ctr.zip -d /tmp/ \
  && rsync -a /tmp/claude-usage-bar-main/ ~/ClaudeTokenRing/ \
  && bash ~/ClaudeTokenRing/install.sh
```

Install via Git:
```bash
git clone https://github.com/marcz-02/claude-usage-bar.git ~/ClaudeTokenRing
bash ~/ClaudeTokenRing/install.sh
```
</details>

## What it shows

| Element | Meaning |
|---|---|
| Ring icon | Fills 0 → 100 % as you consume your 5-hour Claude quota |
| `%` label | Optional percentage next to the icon (`Show percentage` toggle) |
| Rate | Current consumption rate, e.g. `+18 %/h` |
| Full in | Projected time until 100 %, e.g. `~2h 15m` |
| Advanced ▸ | Chart of actual usage over the current 5-hour session |
| Export usage data… | Saves a CSV of all recorded samples to `~/Downloads` |

## Plan compatibility

Works with any Claude plan — the ring always reflects Claude's own utilisation percentage regardless of your quota size. The live API (tiers 1 and 2) is fully plan-agnostic. The fallback heuristic (tier 3) defaults to a 197 k-token limit, which may be inaccurate on plans with a different quota, but tier 3 is only active when Claude Desktop is not running.

## Live data access

The app continuously writes every sample to `~/.claude_token_ring_usage_log.jsonl` (one JSON object per line, updated every 30 s, up to ~6 months of history). You can read it directly at any time — no export step needed:

```python
import pandas as pd
import json
from pathlib import Path

lines = Path("~/.claude_token_ring_usage_log.jsonl").expanduser().read_text().splitlines()
df = pd.DataFrame([json.loads(l) for l in lines if l])
df["datetime"] = pd.to_datetime(df["ts"], unit="s", utc=True)
df = df.set_index("datetime").rename(columns={"util": "utilization_pct"})

df.plot(title="Claude token utilisation over time")
```

Each row: `ts` (Unix timestamp) · `util` (0–100 %).

## Export format

`Export usage data…` saves `~/Downloads/claude-usage-YYYYMMDD-HHMMSS.csv`:

```csv
timestamp,datetime_utc,utilization_pct
1716000000,2024-05-18T10:00:00Z,13.50
1716000030,2024-05-18T10:00:30Z,14.20
…
```

Up to 240 samples (one every 30 s) — roughly the last 2 hours of active usage.

## How data is read

Three tiers, freshest first — the **Source** line in the menu tells you which one is active:

1. **Claude Desktop's HTTP cache** — parses zstd-compressed JSON from disk; no network call needed
2. **Direct `/usage` API** — uses your Desktop session cookie; kicks in when the cache is stale (>60 s old)
3. **Fallback heuristic** — local token counter + session-anchor model; used only when both live paths fail (less accurate on cold start)

## Uninstall

```bash
bash ~/ClaudeTokenRing/uninstall.sh
```

This removes the LaunchAgent, app files, and all config/state data.

If you already deleted the `~/ClaudeTokenRing` folder, run this instead:

```bash
curl -fsSL https://raw.githubusercontent.com/marcz-02/claude-usage-bar/main/uninstall.sh | bash
```

## Manage the app

```bash
# Restart
launchctl unload ~/Library/LaunchAgents/com.marcz.claude-token-ring.plist \
  && launchctl load ~/Library/LaunchAgents/com.marcz.claude-token-ring.plist

# Logs
tail -f /tmp/claude-token-ring.log
```

## Known limitations

- Requires Claude Desktop to be open for live data (tiers 1 and 2)
- macOS only
- Closing the Claude window (red ✕) does not quit the app — the ring stays active until you fully quit Claude Desktop (Cmd+Q or Dock → Quit)

## License

[MIT](LICENSE)
