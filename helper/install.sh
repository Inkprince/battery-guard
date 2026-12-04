#!/bin/sh
# Installs or updates the Battery Guard helper and switches it on.
# The app runs this with administrator rights. By hand: sudo sh install.sh
# The first argument is the user who may change settings (default: whoever ran sudo).
set -e
cd "$(dirname "$0")"
OWNER=${1:-$SUDO_USER}
LABEL=com.fluxydev.battery-shutdown
PLIST=/Library/LaunchDaemons/$LABEL.plist
CONF_DIR="/Library/Application Support/BatteryGuard"

mkdir -p /usr/local/libexec "$CONF_DIR"
install -o root -g wheel -m 755 battery-shutdown.sh /usr/local/libexec/battery-shutdown.sh
install -o root -g wheel -m 644 $LABEL.plist "$PLIST"
[ -f "$CONF_DIR/settings.conf" ] || printf 'enabled=1\nthreshold=20\ngrace=60\nsnooze_until=0\n' > "$CONF_DIR/settings.conf"
[ -n "$OWNER" ] && chown -R "$OWNER" "$CONF_DIR"
chmod 755 "$CONF_DIR"
chmod 644 "$CONF_DIR/settings.conf"

launchctl bootout system/$LABEL 2>/dev/null || true
launchctl enable system/$LABEL
for _ in 1 2 3 4 5; do
  launchctl bootstrap system "$PLIST" 2>/dev/null && break
  sleep 1
done
launchctl print system/$LABEL >/dev/null
echo "Installed."
