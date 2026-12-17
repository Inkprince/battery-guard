#!/bin/sh
# Builds "Battery Guard.app" into build/. With --install, copies it to /Applications.
# APP_VERSION=1.2.0 ./build.sh stamps that version into the app; releases set it
# from the tag, and the updater compares it with the latest release.
set -e
cd "$(dirname "$0")"
APP="build/Battery Guard.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/helper"

swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14 \
  Sources/*.swift -o "$APP/Contents/MacOS/BatteryGuard"

cp Info.plist "$APP/Contents/Info.plist"
if [ -n "$APP_VERSION" ]; then
  case "$APP_VERSION" in
    *[!0-9.]* | .* | *. | *..*) echo "APP_VERSION must look like 1.2.0, got: $APP_VERSION" >&2; exit 1 ;;
  esac
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" \
    -c "Set :CFBundleVersion $APP_VERSION" "$APP/Contents/Info.plist"
fi
cp helper/battery-shutdown.sh helper/com.fluxydev.battery-shutdown.plist \
   helper/install.sh helper/stop.sh helper/uninstall.sh "$APP/Contents/Resources/helper/"

# App icon
ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
swift scripts/make-icon.swift build/icon-1024.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) build/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

codesign --force --deep --sign - "$APP"
echo "Built $APP"

if [ "$1" = "--install" ]; then
  pkill -x BatteryGuard 2>/dev/null || true
  rm -rf "/Applications/Battery Guard.app"
  cp -R "$APP" /Applications/
  echo "Installed to /Applications/Battery Guard.app"
fi
