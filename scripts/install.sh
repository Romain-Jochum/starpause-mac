#!/usr/bin/env bash
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
    echo "Error: install.sh must be run as root (use sudo)." >&2
    exit 1
fi

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DIR="$(swift build -c release --show-bin-path --package-path "$ROOT_DIR")"
DAEMON_SRC="$BIN_DIR/starpause-daemon"
APP_SRC="$ROOT_DIR/build/StarPause.app"

if [[ ! -x "$DAEMON_SRC" || ! -d "$APP_SRC" ]]; then
    echo "Error: build artifacts missing. Run ./scripts/build-app.sh first." >&2
    exit 1
fi

DAEMON_DST="/usr/local/bin/starpause-daemon"
APP_DST="/Applications/StarPause.app"
DATA_DIR="/Library/Application Support/StarPause"
DAEMON_PLIST="/Library/LaunchDaemons/com.starpause.daemon.plist"
AGENT_PLIST="/Library/LaunchAgents/com.starpause.agent.plist"

mkdir -p /usr/local/bin "$DATA_DIR"
chown root:wheel "$DATA_DIR"
chmod 755 "$DATA_DIR"

install -o root -g wheel -m 755 "$DAEMON_SRC" "$DAEMON_DST"

rm -rf "$APP_DST"
cp -R "$APP_SRC" "$APP_DST"
chown -R root:wheel "$APP_DST"

install -o root -g wheel -m 644 "$ROOT_DIR/Resources/com.starpause.daemon.plist" "$DAEMON_PLIST"
install -o root -g wheel -m 644 "$ROOT_DIR/Resources/com.starpause.agent.plist" "$AGENT_PLIST"

launchctl bootout system "$DAEMON_PLIST" 2>/dev/null || true
launchctl bootstrap system "$DAEMON_PLIST"

CONSOLE_USER="$(stat -f%Su /dev/console)"
if [[ -n "$CONSOLE_USER" && "$CONSOLE_USER" != "root" ]]; then
    CONSOLE_UID="$(id -u "$CONSOLE_USER")"
    launchctl bootout "gui/$CONSOLE_UID" "$AGENT_PLIST" 2>/dev/null || true
    launchctl bootstrap "gui/$CONSOLE_UID" "$AGENT_PLIST"
fi

echo "StarPause installed and started."
