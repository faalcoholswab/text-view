#!/usr/bin/env python3
"""Check Swift target namespaces and optionally audit static localization keys."""

import argparse
import json
import re
from bisect import bisect_right
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path


TARGETS = {
    "TextView": "App",
    "TextViewWatchApp": "WatchApp",
    "TextViewShareExtension": "Extensions/ShareExtension",
    "TextViewWidgets": "Extensions/Widgets",
}
KINDS = {"struct", "class", "enum", "protocol", "actor", "typealias"}
NON_NAMES = {"func", "var", "let", "subscript", "init", "deinit", "operator",
             "prefix", "postfix", "infix", "precedencegroup"}
MODIFIERS = {"private", "fileprivate", "public", "open", "internal", "package",
             "final", "nonisolated", "distributed", "indirect", "dynamic"}
IDENTIFIER = r"`[^`\n]+`|[^\W\d]\w*"
LEXEME = re.compile(
    r'//[^\n]*|/\*|(?P<string>\#*(?:"""|"))|(?P<regex>\#+/)|'
    r'\#(?:if|elseif|else|endif)\b[^\n]*|' + IDENTIFIER + r"|[^\s]"
)
COMMENT_DELIMITER = re.compile(r"/\*|\*/")
ESCAPES = {"0": "\0", "n": "\n", "r": "\r", "t": "\t", '"': '"', "'": "'", "\\": "\\"}


@dataclass(frozen=True)
class Token:
    text: str
    offset: int
    literal: str | None = None


def block_comment_end(source, start):
    depth = 1
    for match in COMMENT_DELIMITER.finditer(source, start):
        depth += 1 if match[0] == "/*" else -1
        if depth == 0:
            return match.end()
    return len(source)


def interpolation_end(source, start):
    depth = 1
    for token, end in lex(source, start):
        if token.text == "(":
            depth += 1
        elif token.text == ")":
            depth -= 1
            if depth == 0:
                return end
    return len(source)


def read_string(source, start, opener):
    hashes = opener[:opener.index('"')]
    quotes = opener[len(hashes):]
    closer = quotes + hashes
    escape = "\\" + hashes
    events = re.compile(re.escape(closer) + "|" + re.escape(escape) + r"|\n")
    cursor = start
    dynamic = False
    pieces = []
    multiline = quotes == '"""'
    if multiline:
        start += 1
        cursor = start

    while match := events.search(source, cursor):
        pieces.append(source[cursor:match.start()])
        cursor = match.end()
        if match[0] == closer:
            if dynamic:
                return cursor, None
            if not multiline:
                return cursor, "".join(pieces)
            indentation = source[source.rfind("\n", start - 1, match.start()) + 1:match.start()]
            lines = "".join(pieces).split("\n")[:-1]
            return cursor, "\n".join(line.removeprefix(indentation) for line in lines)
        if match[0] == "\n":
            pieces.append("\n")
            continue
        following = source[cursor:cursor + 1]
        if following == "(":
            dynamic = True
            cursor = interpolation_end(source, cursor + 1)
        elif following in ESCAPES:
            pieces.append(ESCAPES[following])
            cursor += 1
        elif unicode_escape := re.match(r"u\{([0-9A-Fa-f]{1,8})\}", source[cursor:cursor + 11]):
            pieces.append(chr(int(unicode_escape[1], 16)))
            cursor += unicode_escape.end()
        elif multiline and (continuation := re.match(r"[ \t]*\n[ \t]*", source[cursor:])):
            cursor += continuation.end()
        else:
            pieces.append(escape)
    return len(source), None


def lex(source, cursor=0):
    while match := LEXEME.search(source, cursor):
        text = match[0]
        cursor = match.end()
        if text.startswith("//"):
            continue
        if text == "/*":
            cursor = block_comment_end(source, cursor)
            continue
        if match["string"]:
            cursor, value = read_string(source, cursor, text)
            yield Token('"', match.start(), value), cursor
        elif match["regex"]:
            closer = "/" + text[:-1]
            pattern = re.compile(r"\\[\s\S]|" + re.escape(closer))
            end = next((part.end() for part in pattern.finditer(source, cursor) if part[0] == closer), len(source))
            cursor = end
            yield Token("/", match.start()), cursor
        else:
            yield Token(text.split(maxsplit=1)[0], match.start()), cursor


def declarations(tokens):
    braces = parens = brackets = 0
    branches = {}
    conditions = []
    modifiers = set()
    attribute = False
    for index, token in enumerate(tokens[:-1]):
        text = token.text
        if text == "#if":
            conditions.append((index, braces, parens, brackets))
            branches[index] = 0
        elif text in {"#elseif", "#else", "#endif"}:
            group, start_braces, start_parens, start_brackets = conditions[-1]
            if text == "#endif":
                conditions.pop()
                del branches[group]
            else:
                braces, parens, brackets = start_braces, start_parens, start_brackets
                branches[group] += 1
        elif text == "{":
            braces += 1
        elif text == "}":
            braces -= 1
        elif text == "(":
            parens += 1
        elif text == ")":
            parens -= 1
        elif text == "[":
            brackets += 1
        elif text == "]":
            brackets -= 1
        elif braces or parens or brackets:
            continue
        elif text == "@":
            attribute = True
            continue
        elif attribute:
            attribute = tokens[index + 1].text == "."
            if text == ".":
                attribute = True
            continue
        elif text in MODIFIERS:
            modifiers.add(text)
            continue
        elif text in KINDS:
            name = tokens[index + 1].text
            previous = tokens[index - 1].text if index else ""
            if (not modifiers.intersection({"private", "fileprivate"})
                    and previous not in {".", "import", ":", "==", "&"}
                    and name not in NON_NAMES and re.fullmatch(IDENTIFIER, name)):
                yield name.strip("`"), token.offset, branches.copy()
        if not (parens or brackets) and text != ")":
            modifiers.clear()


def localization_keys(tokens):
    for index in range(len(tokens) - 5):
        if [token.text for token in tokens[index:index + 4]] != ["String", "(", "localized", ":"]:
            continue
        token = tokens[index + 4]
        if token.literal is not None and tokens[index + 5].text in {",", ")"}:
            yield token.literal, token.offset


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-xcstrings", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    if args.check_xcstrings:
        catalog = json.loads((root / "App/Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
    duplicates = missing = files = 0
    for target, directory in TARGETS.items():
        known = defaultdict(list)
        for path in sorted((root / directory).rglob("*.swift")):
            source = path.read_text(encoding="utf-8")
            tokens = [token for token, _ in lex(source)]
            newlines = [match.start() for match in re.finditer("\n", source)]
            relative = path.relative_to(root)
            files += 1
            for name, offset, branches in declarations(tokens):
                location = f"{relative}:{bisect_right(newlines, offset) + 1}"
                for other_path, other_location, other_branches in known[name]:
                    if path == other_path and any(
                        group in other_branches and branch != other_branches[group]
                        for group, branch in branches.items()
                    ):
                        continue
                    print(f"{location}: E_DUPLICATE_TYPE {target}: {name} also declared at {other_location}")
                    duplicates += 1
                known[name].append((path, location, branches))
            if args.check_xcstrings and directory == "App":
                for key, offset in localization_keys(tokens):
                    if key not in catalog:
                        print(f"{relative}:{bisect_right(newlines, offset) + 1}: E_MISSING_XCSTRING {key!r}")
                        missing += 1
    print(f"Duplicate top-level types: {duplicates} error(s) across {len(TARGETS)} targets and {files} Swift files.")
    if args.check_xcstrings:
        print(f"Missing xcstrings keys: {missing} occurrence(s).")
    return int(bool(duplicates or missing))


if __name__ == "__main__":
    raise SystemExit(main())
