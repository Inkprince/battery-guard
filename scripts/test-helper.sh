#!/bin/sh
# Runs the helper against a made-up battery in a temporary folder. pmset, ioreg
# and shutdown are stand-ins that only write down what they were asked to do,
# so the real Mac never sleeps, shuts down or gets a planned wakeup.
set -eu
cd "$(dirname "$0")/.."
if [ "$(id -u)" -eq 0 ]; then echo "Do not run this as root." >&2; exit 1; fi
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/run" "$T/conf" "$T/home/Library/Application Support/BatteryGuard/bin"
BGUARD="$T/home/Library/Application Support/BatteryGuard/bin/bguard"

cat > "$T/bin/pmset" <<'S'
#!/bin/sh
if [ "$1" = -g ]; then
  read -r source pct amps lid < "$T/battery"
  [ "$source" = battery ] && echo "Now drawing from 'Battery Power'" || echo "Now drawing from 'AC Power'"
  echo " -InternalBattery-0 (id=1)	$pct%; discharging; 1:00 remaining present: true"
else
  echo "pmset $*" >> "$T/calls"
fi
S
cat > "$T/bin/ioreg" <<'S'
#!/bin/sh
read -r source pct amps lid < "$T/battery"
case "$*" in
  *Clamshell*) echo "      \"AppleClamshellState\" = $lid" ;;
  *) [ "$amps" -lt 0 ] && amps=$(echo "18446744073709551616 + $amps" | bc)
     echo "      \"Amperage\" = $amps" ;;
esac
S
printf '#!/bin/sh\necho "shutdown $*" >> "$T/calls"\n' > "$T/bin/shutdown"
chmod +x "$T"/bin/*
export T

battery() { echo "$1 $2 $3 ${4:-No}" > "$T/battery"; }
settings() { printf '%s\n' enabled=1 threshold=20 grace=10 landing_timeout=10 "$@" > "$T/conf/settings.conf"; }
closes_apps() { printf '#!/bin/sh\n%s\n' "$1" > "$BGUARD"; chmod +x "$BGUARD"; }
fresh() { rm -f "$T/calls" "$T/log" "$T"/run/*; : > "$T/calls"; }
helper() {
  HOME="$T/home" BG_CONF="$T/conf/settings.conf" BG_STATE="$T/run/state" BG_RUN="$T/run" \
  BG_PMSET="$T/bin/pmset" BG_IOREG="$T/bin/ioreg" BG_SHUTDOWN="$T/bin/shutdown" \
  PATH="$T/bin:$PATH" sh "$T/helper.sh" > "$T/log" 2>&1
}
# The same script, without real notifications and system log lines.
sed -e 's|/usr/bin/logger -t battery-shutdown "$\*"; ||' -e 's|^notify() {|notify() { return 0|' \
    -e 's|/usr/bin/caffeinate|/usr/bin/true|' helper/battery-shutdown.sh > "$T/helper.sh"
if grep -q '/usr/bin/logger' "$T/helper.sh"; then echo "logger is still there"; exit 1; fi

count=0
pass() { count=$((count + 1)); }
fail() { echo "FAILED: $1"; cat "$T/log" "$T/calls"; exit 1; }
called() { grep -q "$1" "$T/calls" || fail "$2"; pass; }
not_called() { if grep -q "$1" "$T/calls"; then fail "$2"; fi; pass; }
logged() { grep -q "$1" "$T/log" || fail "$2"; pass; }

closes_apps 'echo "land $*" >> "$T/calls"; exit 0'

fresh; settings; battery battery 50 -900; helper
not_called . "does nothing above the level"

fresh; settings; battery battery 20 -900; helper
called 'land land --timeout 10' "asks the apps to quit"
called 'shutdown -h now' "shuts down once every app closed"
[ ! -e "$T/run/state" ] || fail "leaves no countdown behind"; pass

fresh; closes_apps 'exit 10'; helper
called 'pmset sleepnow' "sleeps when an app stayed open"
not_called shutdown "never shuts down over unsaved work"

fresh; settings unsaved_sleeps=0; helper
called 'shutdown -h now' "shuts down anyway when asked to"
not_called sleepnow "does not sleep then"

fresh; settings; closes_apps 'sleep 60'; helper
called 'pmset sleepnow' "an app that hangs counts as open"

fresh; rm "$BGUARD"; helper
called 'shutdown -h now' "still protects the battery without the app"
logged 'Open Battery Guard once' "says why apps were not closed"

fresh; settings landing=0; closes_apps 'echo land >> "$T/calls"'; helper
not_called land "landing can be turned off"
called 'shutdown -h now' "and it shuts down"

fresh; settings; closes_apps 'echo "ac 20 900 No" > "$T/battery"; sleep 30'; battery battery 20 -900; helper
not_called . "charging while apps close cancels everything"
logged 'Shutdown cancelled. Charger connected' "and says so"

fresh; closes_apps 'exit 0'; battery ac 20 900; helper; battery ac 19 -50; helper
not_called . "a small draw on the charger is fine"
fresh; battery ac 30 900; helper; battery ac 20 -900; helper
called 'shutdown -h now' "a weak charger does not stop the shutdown"
logged 'charger is too weak' "and names the reason"
fresh; battery battery 19 -900; helper; fresh; battery ac 19 -900; helper
not_called . "a charger that was just connected gets a chance"
fresh; settings weak_charger=0; battery ac 30 900; helper; battery ac 20 -900; helper
not_called . "the weak charger rule can be turned off"

fresh; settings lid_guard=1; battery battery 80 -900; helper
called 'pmset schedule wake .* BatteryGuard' "plans a wakeup on battery"
helper; [ "$(grep -c 'schedule wake' "$T/calls")" = 1 ] || fail "plans it once"; pass
battery ac 80 900; helper
called 'pmset schedule cancel wake ../../.. ..:..:.. BatteryGuard' "cancels it on the charger"
[ ! -e "$T/run/battery-guard.wake" ] || fail "forgets the plan"; pass
fresh; settings; battery battery 80 -900; helper
not_called schedule "plans nothing unless turned on"

fresh; settings grace=600; battery battery 15 -900 Yes; helper
called 'shutdown -h now' "does not wait the full time with the lid closed"

echo "Helper tests passed ($count checks)"
