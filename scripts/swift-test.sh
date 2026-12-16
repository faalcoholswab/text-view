#!/usr/bin/env bash
set -euo pipefail

for path in Packages/{ReaderCore,TextEngine,ArchiveKit,RemoteKit,TransferKit,DesignSystem,ReaderAIKit,MonetizationKit} Tests/RemoteStreamingIntegration; do
    swift test --package-path "$path"
done

tmp=$(mktemp -d)
trap 'rm -f "$tmp/speech" "$tmp/lock"; rmdir "$tmp"' EXIT
swiftc -swift-version 6 App/TTSSpeechBoundary.swift Tests/TTSSpeechBoundaryCheck.swift -o "$tmp/speech"
"$tmp/speech"
swiftc -swift-version 6 App/PrivacyLockAttempts.swift Tests/PrivacyLockAttemptsCheck.swift -o "$tmp/lock"
"$tmp/lock"
