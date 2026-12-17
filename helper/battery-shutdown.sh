#!/bin/sh
# Battery Guard helper. launchd runs this as root every 30 seconds.
# Shuts the Mac down when it runs on battery at or below the threshold set
# in the Battery Guard app. Before shutting down it writes a countdown to
# STATE (the app shows it) and waits the warning time. Plugging in the
# charger, snoozing or turning protection off in the app cancels it.
#
# shutdown(8) ends every program without asking about unsaved work. So the
# apps are asked to quit first, and if one stays open the Mac sleeps instead.
VERSION=4

CONF=${BG_CONF:-"/Library/Application Support/BatteryGuard/settings.conf"}
STATE=${BG_STATE:-/var/run/battery-guard.state}
DRY_RUN=${DRY_RUN:-0}
# Tests replace these (scripts/test-helper.sh). launchd never sets them.
RUN=${BG_RUN:-/var/run}
PMSET=${BG_PMSET:-/usr/bin/pmset}
IOREG=${BG_IOREG:-/usr/sbin/ioreg}
SHUTDOWN=${BG_SHUTDOWN:-/sbin/shutdown}
CHARGE_MARK=$RUN/battery-guard.charge
WAKE_MARK=$RUN/battery-guard.wake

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
  LANDING=$(setting landing 1 0 1)
  LANDING_TIMEOUT=$(setting landing_timeout 60 10 300)
  UNSAVED_SLEEPS=$(setting unsaved_sleeps 1 0 1)
  WEAK_CHARGER=$(setting weak_charger 1 0 1)
  LID_GUARD=$(setting lid_guard 0 0 1)
}

# Sets pct, and SOURCE to battery or ac. pct is empty without a battery.
read_power() {
  out=$($PMSET -g batt)
  SOURCE=ac
  echo "$out" | /usr/bin/grep -q "'Battery Power'" && SOURCE=battery
  pct=$(echo "$out" | /usr/bin/grep -Eo '[0-9]+%' | /usr/bin/head -1 | /usr/bin/tr -d %)
}

# True when the charger is connected but too weak, so the battery still runs
# down. A good charger also lets the battery help for a moment, so the level
# must have dropped since the battery last charged. Sets CHARGE_MARK.
losing_on_charger() {
  if [ "$SOURCE" != ac ] || [ -z "$pct" ]; then /bin/rm -f "$CHARGE_MARK"; return 1; fi
  amps=$($IOREG -rn AppleSmartBattery -d1 -w0 | /usr/bin/sed -n 's/.*"Amperage" = \([0-9]\{1,20\}\)$/\1/p' | /usr/bin/head -1)
  amps=$((${amps:-0})) # ioreg prints a negative current as a huge number, and this wraps it back
  mark=$(/usr/bin/sed -n 's/^\([0-9]\{1,3\}\)$/\1/p' "$CHARGE_MARK" 2>/dev/null)
  if [ -z "$mark" ] || [ "$amps" -gt 0 ] || [ "$pct" -gt "$mark" ]; then
    mark=$pct
    echo "$mark" > "$CHARGE_MARK"
  fi
  [ "$WEAK_CHARGER" = 1 ] && [ "$amps" -le -100 ] && [ "$pct" -lt "$mark" ]
}

# Sets REASON to why the shutdown should not happen, or empty when it should.
check() {
  load_settings
  read_power
  losing=0
  losing_on_charger && losing=1
  REASON=
  if [ "$ENABLED" != 1 ]; then REASON="Protection turned off"
  elif [ "$(/bin/date +%s)" -lt "$SNOOZE_UNTIL" ]; then REASON="Snoozed"
  elif [ -z "$pct" ] || [ "$pct" -gt "$THRESHOLD" ] || { [ "$SOURCE" = ac ] && [ "$losing" = 0 ]; }; then REASON="Charger connected or battery above ${THRESHOLD}%"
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

# Starts a command as the user, never as root: root does not open the user's
# files, because the user's folder could hold links to system files. The user
# is the owner of the settings folder, which install.sh sets. Sets job_pid.
start_as_user() { # command, argument
  job_pid=
  if [ "$(id -u)" -eq 0 ]; then
    dir=$(/usr/bin/dirname "$CONF")
    [ -L "$dir" ] && return 1
    uid=$(/usr/bin/stat -f%u "$dir" 2>/dev/null)
    case $uid in ''|0|*[!0-9]*) return 1 ;; esac
    /bin/launchctl asuser "$uid" /usr/bin/sudo -H -u "#$uid" /bin/sh -c "$1" sh "$2" >/dev/null 2>&1 &
  else
    /bin/sh -c "$1" sh "$2" >/dev/null 2>&1 &
  fi
  job_pid=$!
}

# Waits for job_pid and sets code to its exit code, or to "timeout". With
# "watch" it also stops when the shutdown is cancelled, and code is "cancelled".
finish_job() { # seconds [watch]
  job_end=$(( $(/bin/date +%s) + $1 ))
  while kill -0 "$job_pid" 2>/dev/null; do
    code=
    [ "$(/bin/date +%s)" -ge "$job_end" ] && code=timeout
    if [ "$2" = watch ]; then
      check
      [ -n "$REASON" ] && code=cancelled
    fi
    if [ -n "$code" ]; then
      disown "$job_pid" 2>/dev/null # keeps "Terminated" out of the log
      kill "$job_pid" 2>/dev/null
      return
    fi
    /bin/sleep 1
  done
  wait "$job_pid"
  code=$?
}

# Asks the open apps to quit, so they can save or ask about unsaved work.
# Returns 1 when an app stayed open.
land() {
  [ "$LANDING" = 1 ] || return 0
  # shellcheck disable=SC2016 # expands in the user's shell
  start_as_user 'f="$HOME/Library/Application Support/BatteryGuard/bin/bguard"
    [ -x "$f" ] || exit 127
    exec "$f" land --timeout "$1"' "$LANDING_TIMEOUT" || return 0
  echo "landing $(( $(/bin/date +%s) + LANDING_TIMEOUT )) $pct $THRESHOLD" > "$STATE"
  log "Asking the open apps to quit."
  finish_job $((LANDING_TIMEOUT + 10)) watch
  case $code in
    0) log "All apps closed." ;;
    10|timeout) log "Some apps are still open and may have unsaved work."; return 1 ;;
    127) log "Open Battery Guard once so it can close apps before a shutdown." ;;
    cancelled) ;; # the caller checks again and logs the reason
    *) log "Closing apps failed with code $code." ;;
  esac
  return 0
}

# Runs the user's before-shutdown.sh, for example to stop containers. A slow
# script cannot hold up the shutdown for longer than HOOK_TIMEOUT.
run_hook() {
  [ "$HOOK" = 1 ] || return 0
  # shellcheck disable=SC2016 # expands in the user's shell
  start_as_user 'f="$HOME/Library/Application Support/BatteryGuard/before-shutdown.sh"
    [ -f "$f" ] && [ -x "$f" ] || exit 127
    PATH=/opt/homebrew/bin:/usr/local/bin:$PATH; export PATH
    cd "$HOME" && mkdir -p Library/Logs && exec "$f" > Library/Logs/BatteryGuard-before-shutdown.log 2>&1 < /dev/null' || return 0
  log "Running the before-shutdown script."
  finish_job "$HOOK_TIMEOUT"
  case $code in
    0) log "The before-shutdown script finished." ;;
    timeout) log "The before-shutdown script did not finish in ${HOOK_TIMEOUT}s." ;;
    127) log "The before-shutdown script is missing or not executable." ;;
    *) log "The before-shutdown script failed with code $code." ;;
  esac
}

stop_if_cancelled() {
  check
  [ -z "$REASON" ] && return
  log "Shutdown cancelled. $REASON."
  exit 0
}

lid_closed() { $IOREG -rk AppleClamshellState -d1 | /usr/bin/grep -q '"AppleClamshellState" = Yes'; }

cancel_wake() {
  planned=$(/usr/bin/sed -n 's/^[0-9]* \([0-9/]* [0-9:]*\)$/\1/p' "$WAKE_MARK" 2>/dev/null)
  [ -n "$planned" ] && $PMSET schedule cancel wake "$planned" BatteryGuard >/dev/null 2>&1
  /bin/rm -f "$WAKE_MARK"
}

# A sleeping Mac cannot check its battery. Plan a wakeup for when the battery
# could have reached the level, so the helper gets to run. It assumes 4% per
# hour, which is more than a healthy Mac loses, and looks at least every 4 hours.
plan_wake() {
  if [ "$LID_GUARD" != 1 ] || [ "$ENABLED" != 1 ] || [ "$SOURCE" != battery ] || [ -z "$pct" ] || [ "$pct" -le "$THRESHOLD" ]; then
    [ -e "$WAKE_MARK" ] && cancel_wake
    return
  fi
  minutes=$(( (pct - THRESHOLD) * 15 ))
  [ "$minutes" -lt 30 ] && minutes=30
  [ "$minutes" -gt 240 ] && minutes=240
  now=$(/bin/date +%s)
  wake=$((now + minutes * 60))
  old=$(/usr/bin/sed -n 's/^\([0-9]\{1,10\}\) .*/\1/p' "$WAKE_MARK" 2>/dev/null)
  # Every run would move the plan by 30 seconds. Move it after ten minutes.
  if [ -n "$old" ] && [ "$old" -gt "$now" ] && [ $((wake - old)) -lt 600 ] && [ $((old - wake)) -lt 600 ]; then return; fi
  cancel_wake
  when=$(/bin/date -r "$wake" '+%m/%d/%y %H:%M:%S')
  $PMSET schedule wake "$when" BatteryGuard >/dev/null 2>&1 && echo "$wake $when" > "$WAKE_MARK"
}

check
plan_wake
[ -n "$REASON" ] && exit 0

# Nobody can see the warning with the lid closed, and the Mac is awake only briefly.
if [ "$SOURCE" = battery ] && lid_closed; then
  GRACE=10
  /usr/bin/caffeinate -i -w $$ &
fi

trap '/bin/rm -f "$STATE"' EXIT
deadline=$(( $(/bin/date +%s) + GRACE ))
echo "countdown $deadline $pct $THRESHOLD" > "$STATE"
if [ "$SOURCE" = ac ]; then
  log "Battery at ${pct}% and the charger is too weak. Shutting down in ${GRACE}s unless the battery charges."
  notify "The charger is too weak. The Mac shuts down in ${GRACE} seconds."
else
  log "Battery at ${pct}%. Shutting down in ${GRACE}s unless the charger is connected."
  notify "Plug in the charger now. The Mac shuts down in ${GRACE} seconds."
fi

while [ "$(/bin/date +%s)" -lt "$deadline" ]; do
  /bin/sleep 2
  stop_if_cancelled
done

if ! land && [ "$UNSAVED_SLEEPS" = 1 ]; then
  stop_if_cancelled
  # Sleep keeps unsaved work in memory, and macOS also writes it to the disk.
  log "Battery at ${pct}%. Sleeping instead of shutting down, to keep unsaved work."
  [ "$DRY_RUN" = 1 ] && { log "DRY_RUN set, skipping sleep."; exit 0; }
  $PMSET sleepnow >/dev/null
  exit 0
fi
stop_if_cancelled

run_hook
# The script takes time, so the charger may be connected by now.
stop_if_cancelled

log "Battery at ${pct}%. Shutting down now."
[ "$DRY_RUN" = 1 ] && { log "DRY_RUN set, skipping shutdown."; exit 0; }
$SHUTDOWN -h now >/dev/null
