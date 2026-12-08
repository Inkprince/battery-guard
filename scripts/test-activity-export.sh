#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos14 \
  Sources/GuardController.swift Sources/ActivityLogCSV.swift Tests/ActivityLogCSVTests.swift \
  -o build/ActivityLogCSVTests
build/ActivityLogCSVTests
