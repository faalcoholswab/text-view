#!/usr/bin/env python3
"""Static sanity lever for Apple-only targets (App/, WatchApp/, Extensions/).

Checks on Linux what Xcode catches at build time:
  1. iOS 18+ / SwiftUI 6+ APIs used without an `#available(iOS 18` guard
     (project.yml sets iOS deploymentTarget 17.0).
  2. Swift files using UIKit/WebKit/CoreGraphics types without importing them.
  3. Optional `--parse` mode running `swiftc -parse` inside swift:6.0-bookworm
     (or local swiftc if present) on all or given Swift files.
"""

from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
from pathlib import Path

IOS18_APIS: list[tuple[str, re.Pattern[str]]] = [
    ("MeshGradient", re.compile(r"\bMeshGradient\s*\(")),
    ("presentationSizing", re.compile(r"\.presentationSizing\s*\(")),
    ("navigationTransition(.zoom)", re.compile(r"\.navigationTransition\s*\(\s*\.zoom\b")),
    ("matchedTransitionSource", re.compile(r"\.matchedTransitionSource\s*\(")),
    ("onScrollGeometryChange", re.compile(r"\.onScrollGeometryChange\s*\(")),
    ("onScrollVisibilityChange", re.compile(r"\.onScrollVisibilityChange\s*\(")),
    ("onScrollPhaseChange", re.compile(r"\.onScrollPhaseChange\s*\(")),
    ("TabViewStyle.sidebarAdaptable", re.compile(r"\.tabViewStyle\s*\(\s*\.sidebarAdaptable\b")),
    ("Entry macro", re.compile(r"@Entry\b")),
    ("Previewable macro", re.compile(r"@Previewable\b")),
    ("TextSelectionAffinity", re.compile(r"\bTextSelectionAffinity\b")),
    ("WritingToolsBehavior", re.compile(r"\.writingToolsBehavior\s*\(")),
    ("BGContinuedProcessingTask", re.compile(r"\bBGContinuedProcessingTask\b")),
    ("glassEffect (iOS 26)", re.compile(r"\.glassEffect\s*\(")),
    ("LiquidGlass / buttonStyle(.glass)", re.compile(r"\.buttonStyle\s*\(\s*\.glass")),
]

IMPORT_GUARDS: list[tuple[str, re.Pattern[str], re.Pattern[str]]] = [
    (
        "UIKit",
        re.compile(r"\bimport\s+UIKit\b"),
        re.compile(
            r"\b(?:UIImpactFeedbackGenerator|UISelectionFeedbackGenerator|"
            r"UINotificationFeedbackGenerator|UIScreen|UIColor|UIFont|UIView|"
            r"UIViewController|UIApplication|UIPasteboard|UIImage)\b"
        ),
    ),
    (
        "WebKit",
        re.compile(r"\bimport\s+WebKit\b"),
        re.compile(r"\b(?:WKWebView|WKUserScript|WKScriptMessage|WKNavigation)\b"),
    ),
    (
        "SwiftUI",
        re.compile(r"\bimport\s+SwiftUI\b"),
        re.compile(r":\s*(?:some\s+View|ViewModifier|ButtonStyle)\b"),
    ),
]

IOS17_AVAIL_GUARD = re.compile(r"#available\s*\([^)]*iOS\s+(?:1[89]|2\d)")


def strip_comments_and_strings(text: str) -> list[str]:
    lines = text.splitlines()
    out: list[str] = []
    in_block = False
    for line in lines:
        s = line
        if in_block:
            end = s.find("*/")
            if end == -1:
                out.append("")
                continue
            s = s[end + 2 :]
            in_block = False
        while "/*" in s:
            start = s.find("/*")
            end = s.find("*/", start + 2)
            if end == -1:
                s = s[:start]
                in_block = True
                break
            s = s[:start] + " " + s[end + 2 :]
        idx = s.find("//")
        if idx != -1 and "://" not in s[: idx + 3]:
            s = s[:idx]
        s = re.sub(r'"(?:\\.|[^"\\])*"', '""', s)
        out.append(s)
    return out


def check_file(path: Path, root: Path) -> list[str]:
    rel = path.relative_to(root).as_posix()
    text = path.read_text(encoding="utf-8")
    cleaned = strip_comments_and_strings(text)
    issues: list[str] = []

    has_avail_guard = False
    guard_depth = 0
    for lineno, line in enumerate(cleaned, 1):
        if IOS17_AVAIL_GUARD.search(line):
            has_avail_guard = True
            guard_depth = max(guard_depth, 1)
        for label, pat in IOS18_APIS:
            if pat.search(line) and not has_avail_guard:
                issues.append(f"{rel}:{lineno}: E_IOS18_API unguarded {label} (deploymentTarget is iOS 17.0)")
        if has_avail_guard:
            guard_depth += line.count("{") - line.count("}")
            if guard_depth <= 0 and "}" in line:
                has_avail_guard = False
                guard_depth = 0

    joined = "\n".join(cleaned)
    for mod, imp_pat, use_pat in IMPORT_GUARDS:
        if imp_pat.search(joined):
            continue
        if mod == "UIKit" and re.search(r"\bcanImport\s*\(\s*UIKit\s*\)", joined):
            continue
        m = use_pat.search(joined)
        if m:
            lineno = joined[: m.start()].count("\n") + 1
            issues.append(f"{rel}:{lineno}: E_MISSING_IMPORT uses {m.group(0)} without `import {mod}`")

    return issues


def run_swift_parse(root: Path, files: list[Path], use_docker: bool) -> list[str]:
    if not files:
        return []
    rels = [f.relative_to(root).as_posix() for f in files]
    if not use_docker and shutil.which("swiftc"):
        cmd = ["swiftc", "-parse", "-swift-version", "5", *rels]
        proc = subprocess.run(cmd, cwd=root, capture_output=True, text=True)
    else:
        cmd = [
            "docker", "run", "--rm", "--network", "none",
            "-v", f"{root}:/repo:ro", "-w", "/repo",
            "swift:6.0-bookworm",
            "swiftc", "-parse", "-swift-version", "5", *rels,
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode == 0:
        return []
    out = (proc.stderr or proc.stdout).strip().splitlines()
    return [f"E_SWIFT_PARSE: {line}" for line in out[:80]]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("paths", nargs="*", help="Optional files/dirs relative to repo root")
    parser.add_argument("--parse", action="store_true", help="Also run swiftc -parse (Swift 5 mode)")
    parser.add_argument("--docker", action="store_true", help="Force Docker swift:6.0-bookworm for --parse")
    args = parser.parse_args()

    root = Path(__file__).resolve().parent.parent
    targets = [root / p for p in args.paths] if args.paths else [
        root / "App", root / "WatchApp", root / "Extensions"
    ]
    files: list[Path] = []
    for t in targets:
        if t.is_file() and t.suffix == ".swift":
            files.append(t)
        elif t.is_dir():
            files.extend(sorted(t.rglob("*.swift")))

    issues: list[str] = []
    for f in files:
        issues.extend(check_file(f, root))
    if args.parse:
        issues.extend(run_swift_parse(root, files, args.docker))

    if issues:
        for item in issues:
            print(item)
        print(f"FAILED: {len(issues)} issue(s) across {len(files)} Swift file(s).")
        return 1
    print(f"PASS: check_app_sanity checked {len(files)} Swift file(s) (parse={args.parse}).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
