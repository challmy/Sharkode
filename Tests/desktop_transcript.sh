#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
    cat Mac/AgentHost.swift
    printf '\n'
    cat Tests/DesktopTranscriptTests.swift
} > "$tmp/Fixture.swift"
swiftc Shared/Protocol.swift Mac/Agmente/*.swift "$tmp/Fixture.swift" -o "$tmp/check"
CODEX_HOME="$tmp" "$tmp/check"
