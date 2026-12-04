#!/bin/sh
# Battery Guard helper. launchd runs this as root every 30 seconds.
# Shuts the Mac down when it runs on battery at or below the threshold set
# in the Battery Guard app. Before shutting down it writes a countdown to
# STATE (the app shows it) and waits the warning time. Plugging in the
# charger, snoozing or turning protection off in the app cancels it.
VERSION=2

CONF=${BG_CONF:-"/Library/Application Support/BatteryGuard/settings.conf"}
STATE=${BG_STATE:-/var/run/battery-guard.state}
DRY_RUN=${DRY_RUN:-0}

log() { /usr/bin/logger -t battery-shutdown "$*"; echo "$(/bin/date '+%Y-%m-%d %H:%M:%S') $*"; }

# Prints one whole-number setting, or the default when it is missing or out of range.
setting() { # name default min max
  v=$(/usr/bin/sed -n "s/^$1=\([0-9]\{1,10\}\)\$/\1/p" "$CONF" 2>/dev/null | /usr/bin/head -1)
  if [ -z "$v" ] || [ "$v" -lt "$3" ] || [ "$v" -gt "$4" ]; then v=$2; fi
  echo "$v"
}

load_settings() {
  ENABLED=$(setting enabled 1 0 1)
  THRESHOLD=$(setting threshold 20 5 50)
  GRACE=$(setting grace 60 10 600)
  SNOOZE_UNTIL=$(setting snooze_until 0 0 9999999999)
}

# Prints the battery percentage when on battery power, prints nothing otherwise.
battery_pct() {
  out=$(/usr/bin/pmset -g batt)
  echo "$out" | /usr/bin/grep -q "'Battery Power'" || return
  echo "$out" | /usr/bin/grep -Eo '[0-9]+%' | /usr/bin/head -1 | /usr/bin/tr -d %
}

at_or_below_threshold() {
  pct=$(battery_pct)
  [ -n "$pct" ] && [ "$pct" -le "$THRESHOLD" ]
}

# Sets REASON to why the shutdown should not happen, or empty when it should.
check() {
  load_settings
  REASON=
  if [ "$ENABLED" != 1 ]; then REASON="Protection turned off"
  elif [ "$(/bin/date +%s)" -lt "$SNOOZE_UNTIL" ]; then REASON="Snoozed"
  elif ! at_or_below_threshold; then REASON="Charger connected or battery above ${THRESHOLD}%"
  fi
}

# Backup warning for when the Battery Guard app is not running.
notify() {
  /usr/bin/pgrep -xq BatteryGuard && return
  script="display notification \"$1\" with title \"Battery at ${pct}%\" sound name \"Sosumi\""
  user=$(/usr/bin/stat -f%Su /dev/console)
  if [ "$(id -u)" -eq 0 ]; then
    [ "$user" = root ] && return
    /bin/launchctl asuser "$(id -u "$user")" /usr/bin/sudo -u "$user" /usr/bin/osascript -e "$script" >/dev/null 2>&1 &
  else
    /usr/bin/osascript -e "$script" >/dev/null 2>&1 &
  fi
}

check
[ -n "$REASON" ] && exit 0

trap '/bin/rm -f "$STATE"' EXIT
deadline=$(( $(/bin/date +%s) + GRACE ))
echo "countdown $deadline $pct $THRESHOLD" > "$STATE"
log "Battery at ${pct}%. Shutting down in ${GRACE}s unless the charger is connected."
notify "Plug in the charger now. The Mac shuts down in ${GRACE} seconds."

while [ "$(/bin/date +%s)" -lt "$deadline" ]; do
  /bin/sleep 2
  check
  if [ -n "$REASON" ]; then
    log "Shutdown cancelled. $REASON."
    exit 0
  fi
done

log "Battery at ${pct}%. Shutting down now."
[ "$DRY_RUN" = 1 ] && { log "DRY_RUN set, skipping shutdown."; exit 0; }
/sbin/shutdown -h now >/dev/null
