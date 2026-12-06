#!/usr/bin/env python3
"""Lint high-confidence Swift comment issues using only the standard library.

E002: Stale TODO, FIXME, HACK, or XXX task tag.
E003: Commented-out Swift with declaration or statement syntax.
ECOMMENT_MARK: Swift MARK section divider.
"""

import os
import re
import sys
from bisect import bisect_right
from pathlib import Path
from typing import NamedTuple


class CommentSpan(NamedTuple):
    start: int
    end: int
    kind: str


class Diagnostic(NamedTuple):
    line: int
    column: int
    code: str
    message: str


_NEWLINE = re.compile(r"\r\n?|\n")
_CODE = re.compile(r'//|/\*|#*(?:"""|")|#+/|[()]')
_BLOCK = re.compile(r"/\*|\*/")
_DOC_PREFIXES = ("///", "/**")
_TASK_TAG = r"(?:(?:TODO|FIXME|HACK|XXX)(?=$|[\s(:]|\*/)|(?i:todo|fixme|hack|xxx)(?=[ \t]*:))"
_TASK_TOKENS = re.compile(
    rf"\A(?:(?:[-+*]|\d+[.)])[ \t]+)?(?P<leading>{_TASK_TAG})"
    rf"|/\*\*?[ \t]*(?P<nested>{_TASK_TAG})"
    rf"|(?P<inline>\b{_TASK_TAG})(?=(?:\([^()]*\))?[ \t]*:)"
    r"""|(?P<ticks>`+)(?!`).*?(?<!`)(?P=ticks)(?!`)|"(?:\\.|[^"\\])*"|(?<!\w)'(?:\\.|[^'\\])*'"""
)
_SWIFT_NAME = r"[A-Za-z_]\w*"
_SWIFT_PATH = rf"{_SWIFT_NAME}(?:\.{_SWIFT_NAME})*"
_SWIFT_CALL = rf'{_SWIFT_PATH}\((?:[^()"\\]|"(?:\\.|[^"\\])*")*\)'
_SWIFT_PREFIX = (
    rf"(?:(?:@{_SWIFT_PATH}(?:\([^()]*\))?|private|fileprivate|internal|public|open|"
    r"package|static|lazy|override|final)[ \t]+)*"
)
_SWIFT_CODE = re.compile(
    rf"{_SWIFT_PREFIX}(?:"
    rf"(?:let|var)[ \t]+{_SWIFT_NAME}(?:[ \t]*:[^=]+)?[ \t]*=(?!=)[ \t]*\S.*(?<![.,])"
    rf"|(?:func|class|struct|enum|extension|protocol)[ \t]+{_SWIFT_NAME}\b[^{{}}]*\{{(?:.*\}})?"
    rf")|import[ \t]+{_SWIFT_PATH}"
    r"|(?:if|else if|while|guard|for|switch)[ \t]+[^{}]+\{"
    rf"|return[ \t]+nil|(?:try[!?]?[ \t]+)?(?:await[ \t]+)?{_SWIFT_CALL}"
)
_FENCE = re.compile(r"(`{3,}|~{3,})(.*)")
_ARTIFACT_DIRS = {
    ".git", ".build", ".swiftpm", "build", "DerivedData", "SourcePackages",
    "xcuserdata", "Payload", "__MACOSX",
}
_ARTIFACT_SUFFIXES = (".xcarchive", ".dSYM", ".xcodeproj")
_GENERATED_HEADER = re.compile(
    r"(?im)^[ \t/*]*(?:@generated(?:[ \t*/]|$)"
    r"|this file (?:is|was) (?:automatically |auto-)?generated\b"
    r"|(?:(?:code |automatically |auto-)?generated\b[^\r\n]*\bdo not edit\b"
    r"|do not edit\b[^\r\n]*\bgenerated\b))"
)


class _Literal(NamedTuple):
    tokens: re.Pattern
    escape: str
    interpolates: bool


def _block_end(source, start):
    depth = 1
    for token in _BLOCK.finditer(source, start):
        depth += 1 if token[0] == "/*" else -1
        if not depth:
            return token.end()
    return len(source)


def iter_comment_spans(source: str):
    """Yield outermost comments as (start, end, kind) in source order.

    Offsets are zero-based Python string indices, end-exclusive, including the
    delimiters but excluding a line comment's newline. Kind is "line" or
    "block"; doc comments are included. Nested block comments belong to their
    outer span. Comments in interpolation expressions have their own spans.
    """
    stack = [0]
    cursor = 0
    while True:
        context = stack[-1]
        token = (context.tokens if isinstance(context, _Literal) else _CODE).search(source, cursor)
        if token is None:
            return
        cursor = token.end()
        value = token[0]
        if isinstance(context, _Literal):
            if value != context.escape:
                stack.pop()
            elif context.interpolates and source.startswith("(", cursor):
                stack.append(1)
                cursor += 1
            else:
                cursor += 1
        elif value == "//":
            newline = _NEWLINE.search(source, cursor)
            cursor = newline.start() if newline else len(source)
            yield CommentSpan(token.start(), cursor, "line")
        elif value == "/*":
            cursor = _block_end(source, cursor)
            yield CommentSpan(token.start(), cursor, "block")
        elif value in ("(", ")"):
            if context:
                stack[-1] += 1 if value == "(" else -1
                if not stack[-1]:
                    stack.pop()
        else:
            delimiter = value.lstrip("#")
            hashes = value[:len(value) - len(delimiter)]
            interpolates = delimiter != "/"
            escape = "\\" + hashes if interpolates else "\\"
            stack.append(_Literal(
                re.compile(re.escape(delimiter + hashes) + "|" + re.escape(escape)),
                escape,
                interpolates,
            ))


def _body_lines(source, span, documented):
    body = source[span.start + 2:span.end]
    if span.kind == "block" and body.endswith("*/"):
        body = body[:-2]
    for index, text in enumerate(_NEWLINE.split(body)):
        if not index and documented and text:
            text = " " + text[1:]
        elif index:
            text = re.sub(r"^([ \t]*)\*", r"\1 ", text)
        yield len(text) - len(text.lstrip()) + 1, text.strip()


def lint_source(source: str):
    """Yield diagnostics with one-based source line and column numbers."""
    line_starts = [0, *(match.end() for match in _NEWLINE.finditer(source))]
    fence = ""
    previous_line = 0
    previous_style = None
    for span in iter_comment_spans(source):
        documented = source.startswith(_DOC_PREFIXES, span.start)
        first_line = bisect_right(line_starts, span.start)
        column = span.start - line_starts[first_line - 1] + 1
        if span.kind == "line" and source[span.start + 2:span.end].lstrip(" \t").startswith("MARK:"):
            yield Diagnostic(first_line, column, "ECOMMENT_MARK", "remove the MARK section divider")
        standalone = not source[line_starts[first_line - 1]:span.start].strip(" \t\ufeff")
        style = (documented, standalone)
        if span.kind == "block" or first_line != previous_line + 1 or style != previous_style:
            fence = ""
        for index, (body_column, body) in enumerate(_body_lines(source, span, documented)):
            line = first_line + index
            marker = _FENCE.fullmatch(body)
            if marker:
                if not fence:
                    fence = marker[1]
                elif marker[1].startswith(fence) and not marker[2].strip():
                    fence = ""
                continue
            if fence:
                continue
            location = body_column if index else column
            if not documented and (standalone or span.kind == "block") and _SWIFT_CODE.fullmatch(
                body.removesuffix(";").rstrip()
            ):
                yield Diagnostic(line, location, "E003", "commented-out Swift code")
            for task in _TASK_TOKENS.finditer(body):
                if task["leading"]:
                    task_column = location
                elif task["nested"] or (task["inline"] and not body.startswith("MARK:")):
                    task_column = body_column + task.start() + (0 if index else column + 1)
                else:
                    continue
                tag = task["leading"] or task["inline"] or task["nested"]
                yield Diagnostic(line, task_column, "E002", f"stale {tag.upper()} task tag")
        previous_line = first_line if span.kind == "line" else 0
        previous_style = style


def iter_swift_files(root: Path):
    """Yield Swift source paths under root, without following symlinks."""
    for directory, dirs, files in os.walk(root, onerror=_raise):
        dirs[:] = sorted(
            name for name in dirs
            if name not in _ARTIFACT_DIRS and name.casefold() != "generated"
            and not name.endswith(_ARTIFACT_SUFFIXES)
        )
        for name in sorted(files):
            if name.endswith(".swift") and not name.casefold().endswith(".generated.swift"):
                path = Path(directory) / name
                if not path.is_symlink():
                    yield path


def _raise(error):
    raise error


def _is_generated(source):
    cursor = 0
    for span in iter_comment_spans(source):
        if source[cursor:span.start].strip(" \t\r\n\ufeff") or source.startswith(_DOC_PREFIXES, span.start):
            return False
        if _GENERATED_HEADER.search(source[span.start:span.end]):
            return True
        cursor = span.end
    return False


def main(root=Path(__file__).resolve().parents[1]):
    checked = errors = 0
    try:
        for path in iter_swift_files(root):
            relative = path.relative_to(root)
            try:
                source = path.read_text(encoding="utf-8")
            except (OSError, UnicodeError) as error:
                print(f"{relative}: cannot read Swift source: {error}", file=sys.stderr)
                errors += 1
                continue
            if _is_generated(source):
                continue
            checked += 1
            for line, column, code, message in lint_source(source):
                print(f"{relative}:{line}:{column}: {code} {message}", file=sys.stderr)
                errors += 1
    except OSError as error:
        print(f"Cannot enumerate Swift sources: {error}", file=sys.stderr)
        errors += 1
    if not checked and not errors:
        print(f"{root}: no Swift source files found", file=sys.stderr)
        return 1
    if errors:
        print(f"Swift comment lint: {errors} error(s) in {checked} file(s) checked.", file=sys.stderr)
        return 1
    print(f"Swift comment lint: checked {checked} file(s).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
