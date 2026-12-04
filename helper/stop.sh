#!/bin/sh
# Stops the helper and keeps it off after restarts. install.sh switches it back on.
LABEL=com.fluxydev.battery-shutdown
launchctl disable system/$LABEL
launchctl bootout system/$LABEL 2>/dev/null || true
rm -f /var/run/battery-guard.state
echo "Stopped."
