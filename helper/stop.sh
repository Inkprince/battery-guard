#!/bin/sh
# Stops the helper and keeps it off after restarts. install.sh switches it back on.
LABEL=com.fluxydev.battery-shutdown
launchctl disable system/$LABEL
launchctl bootout system/$LABEL 2>/dev/null || true
# Forget a wakeup the helper planned for the closed lid.
MARK=/var/run/battery-guard.wake
PLANNED=$(sed -n 's/^[0-9]* \([0-9/]* [0-9:]*\)$/\1/p' "$MARK" 2>/dev/null)
[ -n "$PLANNED" ] && pmset schedule cancel wake "$PLANNED" BatteryGuard >/dev/null 2>&1
rm -f "$MARK" /var/run/battery-guard.charge
rm -f /var/run/battery-guard.state
echo "Stopped."
