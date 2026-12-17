#!/bin/sh
# Checks version comparison, release parsing and the install script without
# touching the network or any installed copy of the app.
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos14 \
  Sources/Updater.swift Tests/UpdaterTests.swift \
  -o build/UpdaterTests
build/UpdaterTests
