#!/bin/sh
# Runs real jobs with the built app's `bguard` command, a made-up battery and a
# temporary folder. Build the app first. It closes no apps.
set -eu
cd "$(dirname "$0")/.."
APP="$PWD/build/Battery Guard.app/Contents/MacOS/BatteryGuard"
[ -x "$APP" ] || { echo "Run ./build.sh first." >&2; exit 1; }
T=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$T"' EXIT
export BGUARD_HOME="$T/home" BGUARD_FAKE_BATTERY="$T/battery"
bguard() { "$APP" --cli "$@"; }
count=0
check() { count=$((count + 1)); if ! eval "$2"; then echo "FAILED: $1"; cat "$T"/out* 2>/dev/null; bguard jobs; exit 1; fi; }
wait_for() { n=0; while ! eval "$1"; do n=$((n + 1)); [ $n -gt 150 ] && { echo "FAILED: waited for $1"; cat "$T"/out*; exit 1; }; sleep 0.2; done; }

# Stands in for a training run: counts up, and saves the count when told to stop.
cat > "$T/job.sh" <<'S'
#!/bin/sh
n=$(cat "$1" 2>/dev/null || echo 0)
trap 'echo "$n" > "$1"; echo "saved $n"; exit 0' INT
echo "started at $n"
while :; do n=$((n + 1)); sleep 0.1; done
S

echo "battery 80" > "$T/battery"
code=0; bguard run -- sh -c 'exit 7' || code=$?
check "passes the exit code on" "[ $code = 7 ]"
code=0; bguard run -- /no/such/program 2>/dev/null || code=$?
check "says when a command is missing" "[ $code = 127 ]"
check "finished jobs leave the list" "bguard jobs | grep -q 'No jobs'"

"$APP" --cli run --name count --at 25 -- sh "$T/job.sh" "$T/saved" > "$T/out1" 2>&1 & keeper=$!
wait_for "grep -q started '$T/out1'"
check "is on the list" "bguard jobs | grep -q 'running  count'"
sleep 2
echo "battery 25" > "$T/battery"
code=0; wait $keeper || code=$?
check "stops with code 75" "[ $code = 75 ]"
check "the job saved first" "[ \"\$(cat '$T/saved')\" -gt 0 ]"
check "can be started again" "bguard jobs | grep -q 'stopped  count'"

echo "ac 60" > "$T/battery"
"$APP" --cli resume count > "$T/out2" 2>&1 & keeper=$!
wait_for "grep -q started '$T/out2'"
check "carries on from what it saved" "grep -q \"started at \$(cat '$T/saved')\" '$T/out2'"
kill -USR1 $keeper
code=0; wait $keeper || code=$?
check "saves when a shutdown is near" "[ $code = 75 ]"
rm -f "$T"/home/State/job-*

echo "battery 24" > "$T/battery"
"$APP" --cli run --name auto --at 25 --auto-resume -- sh "$T/job.sh" "$T/saved2" > "$T/out3" 2>&1 & keeper=$!
wait_for "grep -q 'starts again when the Mac charges' '$T/out3'"
echo "ac 31" > "$T/battery"
wait_for "[ \$(grep -c 'started at' '$T/out3') = 2 ]"
check "starts again by itself" "bguard jobs | grep -q 'running  auto'"
echo "battery 25" > "$T/battery"
wait_for "[ \$(grep -c '^saved' '$T/out3') = 2 ]"
check "and saves a second time" "bguard jobs | grep -q 'paused  auto'"
echo "ac 31" > "$T/battery"
wait_for "[ \$(grep -c 'started at' '$T/out3') = 3 ]"
kill -TERM $keeper
code=0; wait $keeper 2>/dev/null || code=$?
check "passes TERM on to the job" "[ $code = 143 ]"

echo "battery 20" > "$T/battery"
"$APP" --cli run --name stubborn --grace 2 -- sh -c 'trap "" INT; echo started; sleep 8' > "$T/out4" 2>&1 & keeper=$!
wait_for "grep -q 'keeps running' '$T/out4'"
code=0; wait $keeper || code=$?
check "a job that ignores the signal is never killed" "[ $code = 0 ]"

check "only the user can read saved jobs" "[ \"\$(stat -f %Lp '$T/home/State')\" = 700 ]"
echo "Job tests passed ($count checks)"
