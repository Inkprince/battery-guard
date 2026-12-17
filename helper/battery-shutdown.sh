#!/bin/sh
# Battery Guard helper. launchd runs this as root every 30 seconds.
# Shuts the Mac down when it runs on battery at or below the threshold set
# in the Battery Guard app. Before shutting down it writes a countdown to
# STATE (the app shows it) and waits the warning time. Plugging in the
# charger, snoozing or turning protection off in the app cancels it.
VERSION=3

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
  HOOK=$(setting hook 0 0 1)
  HOOK_TIMEOUT=$(setting hook_timeout 30 5 120)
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

# Runs the user's before-shutdown.sh, for example to stop containers. It always
# runs as the user, never as root: root does not open the script or its log,
# because the user's folder could hold links to system files. The user is the
# owner of the settings folder, which install.sh sets. A slow script cannot
# hold up the shutdown for longer than HOOK_TIMEOUT.
run_hook() {
  [ "$HOOK" = 1 ] || return 0
  # shellcheck disable=SC2016 # expands in the user's shell
  run='f="$HOME/Library/Application Support/BatteryGuard/before-shutdown.sh"
    [ -f "$f" ] && [ -x "$f" ] || exit 127
    PATH=/opt/homebrew/bin:/usr/local/bin:$PATH; export PATH
    cd "$HOME" && mkdir -p Library/Logs && exec "$f" > Library/Logs/BatteryGuard-before-shutdown.log 2>&1 < /dev/null'
  if [ "$(id -u)" -eq 0 ]; then
    dir=$(/usr/bin/dirname "$CONF")
    [ -L "$dir" ] && return 0
    uid=$(/usr/bin/stat -f%u "$dir" 2>/dev/null)
    case $uid in ''|0|*[!0-9]*) return 0 ;; esac
    /bin/launchctl asuser "$uid" /usr/bin/sudo -H -u "#$uid" /bin/sh -c "$run" >/dev/null 2>&1 &
  else
    /bin/sh -c "$run" >/dev/null 2>&1 &
  fi
  hook_pid=$!
  log "Running the before-shutdown script."
  hook_end=$(( $(/bin/date +%s) + HOOK_TIMEOUT ))
  while kill -0 "$hook_pid" 2>/dev/null; do
    if [ "$(/bin/date +%s)" -ge "$hook_end" ]; then
      disown "$hook_pid" 2>/dev/null # keeps "Terminated" out of the log
      kill "$hook_pid" 2>/dev/null
      log "The before-shutdown script did not finish in ${HOOK_TIMEOUT}s."
      return 0
    fi
    /bin/sleep 1
  done
  wait "$hook_pid"
  code=$?
  case $code in
    0) log "The before-shutdown script finished." ;;
    127) log "The before-shutdown script is missing or not executable." ;;
    *) log "The before-shutdown script failed with code $code." ;;
  esac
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

run_hook
# The script takes time, so the charger may be connected by now.
check
if [ -n "$REASON" ]; then
  log "Shutdown cancelled. $REASON."
  exit 0
fi

log "Battery at ${pct}%. Shutting down now."
[ "$DRY_RUN" = 1 ] && { log "DRY_RUN set, skipping shutdown."; exit 0; }
/sbin/shutdown -h now >/dev/null
