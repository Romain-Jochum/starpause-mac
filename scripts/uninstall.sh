#!/usr/bin/env bash
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
    echo "Error: uninstall.sh must be run as root (use sudo)." >&2
    exit 1
fi

DAEMON_PLIST="/Library/LaunchDaemons/com.starpause.daemon.plist"
AGENT_PLIST="/Library/LaunchAgents/com.starpause.agent.plist"

CONSOLE_USER="$(stat -f%Su /dev/console)"
if [[ -n "$CONSOLE_USER" && "$CONSOLE_USER" != "root" ]]; then
    CONSOLE_UID="$(id -u "$CONSOLE_USER")"
    launchctl bootout "gui/$CONSOLE_UID" "$AGENT_PLIST" 2>/dev/null || true
fi

launchctl bootout system "$DAEMON_PLIST" 2>/dev/null || true

rm -f "$DAEMON_PLIST" "$AGENT_PLIST" /usr/local/bin/starpause-daemon /var/run/starpause.sock
rm -rf /Applications/StarPause.app

if grep -q "# BEGIN STARPAUSE" /etc/hosts 2>/dev/null; then
    TMP_HOSTS="/etc/.hosts.starpause.uninstall.tmp"
    awk '
        /^# BEGIN STARPAUSE$/ { skip=1; next }
        /^# END STARPAUSE$/ { skip=0; next }
        !skip { print }
    ' /etc/hosts > "$TMP_HOSTS"
    chmod 644 "$TMP_HOSTS"
    mv "$TMP_HOSTS" /etc/hosts
    dscacheutil -flushcache || true
    killall -HUP mDNSResponder || true
fi

echo "StarPause uninstalled."
