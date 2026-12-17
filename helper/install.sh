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
CONF="$CONF_DIR/settings.conf"

mkdir -p /usr/local/libexec "$CONF_DIR"
install -o root -g wheel -m 755 battery-shutdown.sh /usr/local/libexec/battery-shutdown.sh
install -o root -g wheel -m 644 $LABEL.plist "$PLIST"

# The user owns CONF_DIR, so anything inside it may be a symlink or a hard
# link to a system file. Never write, chmod or chown through it as root:
# build the new settings file in a root-only folder, then rename it into
# place. A rename replaces the directory entry instead of following it.
TMP=$(mktemp -d "/Library/Application Support/.battery-guard.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
for pair in enabled=1 threshold=20 grace=60 snooze_until=0 hook=0 hook_timeout=30 \
  landing=1 landing_timeout=60 unsaved_sleeps=1 weak_charger=1 lid_guard=0; do
  key=${pair%%=*}
  value=
  # Keep the user's value. Only whole numbers are read, as in the helper.
  if [ -f "$CONF" ] && [ ! -L "$CONF" ]; then
    value=$(sed -n "s/^$key=\([0-9]\{1,10\}\)\$/\1/p" "$CONF" | head -1)
  fi
  echo "$key=${value:-${pair#*=}}"
done > "$TMP/settings.conf"
chmod 644 "$TMP/settings.conf"
if [ -n "$OWNER" ]; then
  chown "$OWNER" "$TMP/settings.conf"
  chown "$OWNER" "$CONF_DIR"
fi
chmod 755 "$CONF_DIR"
if [ -d "$CONF" ] && [ ! -L "$CONF" ]; then rm -rf "$CONF"; fi
# -h: if CONF is a link to a directory, replace the link, not move into it.
mv -fh "$TMP/settings.conf" "$CONF"

launchctl bootout system/$LABEL 2>/dev/null || true
launchctl enable system/$LABEL
for _ in 1 2 3 4 5; do
  launchctl bootstrap system "$PLIST" 2>/dev/null && break
  sleep 1
done
launchctl print system/$LABEL >/dev/null
echo "Installed."
