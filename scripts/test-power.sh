#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos14 \
  Sources/PowerModel.swift Sources/JobModel.swift Sources/ResourceModel.swift Tests/PowerModelTests.swift \
  -o build/PowerModelTests
build/PowerModelTests
