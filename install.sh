#!/bin/bash
# Claude Token Ring — one-shot installer (native Swift build).
# Builds the .app bundle and sets up the macOS LaunchAgent.

set -e

DIR="$(cd "$(dirname "$0")" && pwd)"

LABEL="com.marcz.claude-token-ring"
PLIST=~/Library/LaunchAgents/${LABEL}.plist
APP_BIN="$DIR/Claude Token Ring.app/Contents/MacOS/ClaudeTokenRing"

# ── Check toolchain ──────────────────────────────────────────────────────────
if ! command -v swift >/dev/null 2>&1; then
  echo "Error: Swift toolchain not found."
  echo "Install Xcode Command Line Tools:  xcode-select --install"
  exit 1
fi
if [ ! -f /opt/homebrew/lib/libzstd.a ]; then
  echo "Error: libzstd not found. Install with:  brew install zstd"
  exit 1
fi

# ── Build the app bundle ───────────────────────────────────────────────────────
echo "Building Claude Token Ring.app..."
bash "$DIR/build_app.sh"

[ -d ~/Library/LaunchAgents ] || mkdir -p ~/Library/LaunchAgents

# ── Install LaunchAgent ────────────────────────────────────────────────────────
echo "Setting up LaunchAgent..."
sed -e "s|__APP_BIN__|$APP_BIN|g" -e "s|__HOME__|$HOME|g" -e "s|__LABEL__|$LABEL|g" \
  "$DIR/launchagent.plist.template" > "$PLIST"

# Unload any existing instance (Python or Swift) before loading the new one.
launchctl unload "$PLIST" 2>/dev/null || true

launchctl load "$PLIST"

echo ""
echo "Done! The ring icon should appear in your menu bar within a few seconds."
echo ""
echo "Note: on first run that needs a live API lookup, macOS may show a Keychain"
echo "prompt for 'Claude Safe Storage'. Click 'Always Allow'. If you previously"
echo "ran the Python version, the cached key (~/.claude_token_ring_ssk) is reused"
echo "and no prompt appears."
echo ""
echo "Logs: tail -f /tmp/claude-token-ring.log"
echo "Stop: launchctl unload $PLIST"
