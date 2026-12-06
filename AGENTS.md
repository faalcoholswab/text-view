# TextView

## Minimal comments: no dual maintenance

Do not use `// MARK:` dividers or routine `///` documentation. Use names and types for intent, stable error cases for distinct failures, and behavioral tests for edge cases. Before removing a real constraint, identify the test or code that enforces it. If it cannot be enforced there, keep one line explaining the trap; reserve `///` for non-obvious caller obligations involving concurrency, security, persistence or ABI. For a platform workaround, name the condition and the relevant API or upstream issue. Preserve required directives such as `swift-tools-version`. Do not edit code embedded in Swift strings as part of a comment cleanup.

## Language (Option B)

Write final user-facing answers in Korean. Preserve Korean UI copy and localization values; do not translate other locales into Korean. Use English by default for agent briefs, internal reports, repository documentation, code, test names and error codes.

## Platform and API boundaries

Linux SwiftPM tests do not build `App/`, `WatchApp/` or `Extensions/`, or exercise Apple-only package branches. In a Linux-only cleanup, change only comments in those three directories. Check package API consumers in all three before modifying a public declaration. Functional changes there need a macOS/Xcode build and the relevant simulator or device tests.

## Checks

From the repository root, run the nine SwiftPM targets in the same image and order as `.github/workflows/test-linux.yml`. The read-only mount and disposable build copy keep build products out of the checkout.

```sh
docker run --rm --network none -v "$PWD:/src:ro" swift:6.0-bookworm bash -ec '
  cp -R /src /tmp/repo
  cd /tmp/repo
  for path in Packages/{ReaderCore,TextEngine,ArchiveKit,RemoteKit,TransferKit,DesignSystem,ReaderAIKit,MonetizationKit} Tests/RemoteStreamingIntegration; do
    swift test --package-path "$path"
  done'
python3 scripts/lint_comments.py
python3 -m unittest scripts/test_lint_comments.py scripts/test_verify_swift_token_invariance.py
python3 scripts/verify_swift_token_invariance.py
python3 scripts/validate_xcstrings.py
```

The standalone speech boundary check is outside SwiftPM. Run it from the root:

```sh
docker run --rm --network none -v "$PWD:/repo:ro" -w /repo swift:6.0-bookworm bash -ec \
  'swiftc -swift-version 6 App/TTSSpeechBoundary.swift Tests/TTSSpeechBoundaryCheck.swift -o /tmp/tts-boundary && /tmp/tts-boundary'
```
