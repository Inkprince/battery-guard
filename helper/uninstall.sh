#!/bin/sh
# Removes the Battery Guard helper and its settings.
# The app runs this with administrator rights. By hand: sudo sh uninstall.sh
LABEL=com.fluxydev.battery-shutdown
launchctl bootout system/$LABEL 2>/dev/null || true
# Forget a wakeup the helper planned for the closed lid.
MARK=/var/run/battery-guard.wake
PLANNED=$(sed -n 's/^[0-9]* \([0-9/]* [0-9:]*\)$/\1/p' "$MARK" 2>/dev/null)
[ -n "$PLANNED" ] && pmset schedule cancel wake "$PLANNED" BatteryGuard >/dev/null 2>&1
rm -f "$MARK" /var/run/battery-guard.charge
rm -f /Library/LaunchDaemons/$LABEL.plist /usr/local/libexec/battery-shutdown.sh /var/run/battery-guard.state
rm -rf "/Library/Application Support/BatteryGuard"
echo "Removed."
