#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/Tests/ProcessRunnerTests"
cat > "$tmp/Package.swift" <<'PACKAGE'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "ProcessRunnerCheck",
    platforms: [.macOS(.v13)],
    targets: [.testTarget(name: "ProcessRunnerTests")]
)
PACKAGE
cp Mac/ProcessRunner.swift "$tmp/Tests/ProcessRunnerTests/"
cp Tests/ProcessRunnerTests.swift "$tmp/Tests/ProcessRunnerTests/"
swift test --package-path "$tmp"
