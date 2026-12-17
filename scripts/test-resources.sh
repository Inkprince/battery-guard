#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos14 \
  Sources/ResourceModel.swift Tests/ResourceModelTests.swift \
  -o build/ResourceModelTests
build/ResourceModelTests
