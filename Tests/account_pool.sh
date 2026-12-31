#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/Tests/AccountPoolTests"
cat > "$tmp/Package.swift" <<'PACKAGE'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "AccountPoolCheck",
    platforms: [.macOS(.v13)],
    targets: [.testTarget(name: "AccountPoolTests")]
)
PACKAGE
{
    echo 'import Foundation'
    sed -n '/^private final class NoRedirect:/,/^}/p' Shared/Account.swift
    sed -n '/^final class SignalGate {/,/^}/p' Shared/Account.swift
    echo 'enum CloudAccount {'
    sed -n '/static let client:/,/}()$/p' Shared/Account.swift
    echo '}'
} > "$tmp/Tests/AccountPoolTests/AccountSlice.swift"
cp Tests/AccountPoolAndGateTests.swift "$tmp/Tests/AccountPoolTests/"
swift test --package-path "$tmp"
