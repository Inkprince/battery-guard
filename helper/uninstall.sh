#!/bin/sh
# Removes the Battery Guard helper and its settings.
# The app runs this with administrator rights. By hand: sudo sh uninstall.sh
LABEL=com.fluxydev.battery-shutdown
launchctl bootout system/$LABEL 2>/dev/null || true
rm -f /Library/LaunchDaemons/$LABEL.plist /usr/local/libexec/battery-shutdown.sh /var/run/battery-guard.state
rm -rf "/Library/Application Support/BatteryGuard"
echo "Removed."
