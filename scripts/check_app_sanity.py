#!/usr/bin/env python3
"""Check Apple-only Swift sources and the XcodeGen project contract on Linux."""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
from bisect import bisect_right
from collections import defaultdict, deque
from pathlib import Path

IOS18_APIS = {
    "MeshGradient": r"\bMeshGradient\b",
    "presentationSizing": r"\.\s*presentationSizing\s*\(",
    "navigationTransition(.zoom)": r"\.\s*navigationTransition\s*\(\s*\.zoom\b",
    "matchedTransitionSource": r"\.\s*matchedTransitionSource\s*\(",
    "onScrollGeometryChange": r"\.\s*onScrollGeometryChange\s*\(",
    "onScrollVisibilityChange": r"\.\s*onScrollVisibilityChange\s*\(",
    "onScrollPhaseChange": r"\.\s*onScrollPhaseChange\s*\(",
    "tabViewStyle(.sidebarAdaptable)": r"\.\s*tabViewStyle\s*\(\s*\.sidebarAdaptable\b",
    "@Entry": r"@Entry\b",
    "@Previewable": r"@Previewable\b",
    "TextSelectionAffinity": r"\bTextSelectionAffinity\b",
    "writingToolsBehavior": r"\.\s*writingToolsBehavior\s*\(",
    "SearchPresentationToolbarBehavior": r"\bSearchPresentationToolbarBehavior\b",
    "DocumentLaunchView": r"\bDocumentLaunchView\b",
    "ZoomNavigationTransition": r"\bZoomNavigationTransition\b",
    "ControlWidget": r"\bControlWidget\b",
}
IOS26_APIS = {
    "BGContinuedProcessingTask": r"\bBGContinuedProcessingTask\b",
    "glassEffect": r"\.\s*glassEffect\s*\(",
    "buttonStyle(.glass)": r"\.\s*buttonStyle\s*\(\s*\.glass\b",
    "buttonStyle(.glassProminent)": r"\.\s*buttonStyle\s*\(\s*\.glassProminent\b",
}
API_RULES = [
    (major, name, re.compile(pattern))
    for major, apis in ((18, IOS18_APIS), (26, IOS26_APIS))
    for name, pattern in apis.items()
]

IMPORT_GUARDS = {
    "UIKit": (
        "UIImpactFeedbackGenerator UISelectionFeedbackGenerator UINotificationFeedbackGenerator "
        "UIScreen UIColor UIFont UIView UIViewController UIApplication UIPasteboard UIImage"
    ),
    "WebKit": "WKWebView WKUserScript WKScriptMessage WKNavigation",
    "SwiftUI": "View ViewModifier ButtonStyle",
    "CoreGraphics": "CGPoint CGSize CGRect CGFloat CGContext CGImage CGAffineTransform",
    "PDFKit": "PDFDocument PDFView PDFPage PDFSelection PDFOutline",
    "AVFoundation": "AVSpeechSynthesizer AVSpeechUtterance AVAudioSession",
    "MediaPlayer": "MPNowPlayingInfoCenter MPRemoteCommandCenter",
    "CloudKit": "CKContainer CKDatabase CKRecord CKRecordZone",
    "WidgetKit": "WidgetBundle TimelineProvider WidgetCenter",
    "WatchConnectivity": "WCSession WCSessionDelegate",
    "UniformTypeIdentifiers": "UTType",
    "LocalAuthentication": "LAContext",
    "CryptoKit": "SHA256 SymmetricKey AES HMAC",
}
SYMBOL_FRAMEWORKS = {
    symbol: framework for framework, symbols in IMPORT_GUARDS.items() for symbol in symbols.split()
}
REEXPORTS = {
    "CoreGraphics": {"UIKit", "SwiftUI", "PDFKit", "CoreImage", "ImageIO", "WebKit"},
}
IMPORT = re.compile(
    r"\bimport[ \t]+(?:(?P<kind>typealias|struct|class|enum|protocol|let|var|func)[ \t]+)?"
    r"(?P<module>[A-Za-z_]\w*)(?P<path>(?:[ \t]*\.[ \t]*[A-Za-z_]\w*)*)"
)
TYPE_DECLARATIONS = {"actor", "associatedtype", "class", "enum", "protocol", "struct", "typealias"}
DECLARATIONS = TYPE_DECLARATIONS | {"case", "extension", "func", "init", "let", "subscript", "var"}
DECLARATION_MODIFIERS = {
    "convenience", "distributed", "dynamic", "fileprivate", "final", "indirect", "internal",
    "lazy", "mutating", "nonisolated", "nonmutating", "open", "optional", "override", "package",
    "private", "public", "required", "static", "weak", "unowned",
}

SWIFT_LEXEME = re.compile(r'//[^\r\n]*|/\*|#+/|#*(?:"""|")|[()]')
BLOCK_DELIMITER = re.compile(r"/\*|\*/")
NON_NEWLINE = re.compile(r"[^\r\n]")
KOREAN_NAME = re.compile(r"\.\s*koreanName\b")
SWIFT_TOKEN = re.compile(r'#\w+|\x60[^\x60\r\n]+\x60|[^\W\d]\w*|\d+(?:\.\d+)*|->|&&|\|\||[^\s]')
PAIRS = {"(": ")", "[": "]", "{": "}"}
AVAILABILITY = re.compile(r"(?:^|,)\s*iOS\s+(\d+(?:\.\d+){0,2})\s*(?=,|$)")
INTRODUCED = re.compile(r"^\s*iOS\s*,.*?\bintroduced\s*:\s*(\d+(?:\.\d+){0,2})\s*(?=,|$)", re.S)


def scan_swift(source: str) -> tuple[str, dict[int, list[int]]]:
    cleaned = list(source)
    interpolated_names = {}

    def mask(start, end):
        cleaned[start:end] = NON_NEWLINE.sub(" ", source[start:end])

    def code(cursor, in_interpolation=False):
        depth = int(in_interpolation)
        nested_names = []
        while token := SWIFT_LEXEME.search(source, cursor):
            cursor = token.end()
            start, value = token.start(), token[0]
            if value.startswith("//"):
                mask(start, cursor)
            elif value == "/*":
                nesting = 1
                for delimiter in BLOCK_DELIMITER.finditer(source, cursor):
                    nesting += 1 if delimiter[0] == "/*" else -1
                    if nesting == 0:
                        cursor = delimiter.end()
                        break
                else:
                    cursor = len(source)
                mask(start, cursor)
            elif value in "()":
                if in_interpolation:
                    depth += 1 if value == "(" else -1
                    if depth == 0:
                        return start, nested_names
            else:
                cursor, names = literal(value, cursor)
                if in_interpolation:
                    nested_names.extend(names)
                elif names:
                    interpolated_names[start] = names
                mask(start, cursor)
                cleaned[start] = '"'
        return len(source), nested_names

    def literal(opener, cursor):
        quote = opener.lstrip("#")
        hashes = opener.removesuffix(quote)
        escape = "\\" + (hashes if quote != "/" else "")
        closing = quote + hashes
        tokens = re.compile(re.escape(closing) + "|" + re.escape(escape))
        names = []
        while token := tokens.search(source, cursor):
            cursor = token.end()
            if token[0] == closing:
                return cursor, names
            if quote != "/" and source.startswith("(", cursor):
                expression = cursor + 1
                end, nested_names = code(expression, in_interpolation=True)
                names.extend(nested_names)
                names.extend(
                    expression + match.start()
                    for match in KOREAN_NAME.finditer("".join(cleaned[expression:end]))
                )
                cursor = end + 1
            else:
                cursor += 1
        return len(source), names

    code(0)
    return "".join(cleaned), interpolated_names


def strip_comments_and_strings(text: str) -> list[str]:
    return scan_swift(text)[0].splitlines()


def version(text):
    parts = tuple(map(int, text.split(".")))
    return parts + (0,) * (3 - len(parts))


# A compilation condition is a disjunction of conjunctions of signed tests.
ALWAYS = (frozenset(),)
NEVER = ()
COMPILER_TEST = re.compile(r"compiler\((>=|<)(\d+(?:\.\d+){0,2})\)")
COMPILER_62 = (frozenset({((6, 2, 0), True)}),)
DIRECTIVE = re.compile(r"^\s*#(if|elseif|else|endif)\b(.*)")


def possible(clause):
    if len({test for test, _ in clause}) != len(clause):
        return False
    platforms = {test for test, yes in clause if yes and isinstance(test, str) and test.startswith("os(")}
    lower = max((test for test, yes in clause if yes and isinstance(test, tuple)), default=(0, 0, 0))
    upper = min((test for test, yes in clause if not yes and isinstance(test, tuple)), default=None)
    return len(platforms) <= 1 and (upper is None or lower < upper)


def both(left, right):
    if left == ALWAYS:
        return right
    if right == ALWAYS:
        return left
    return tuple(clause for a in left for b in right if possible(clause := a | b))


def either(left, right):
    return ALWAYS if ALWAYS in (left, right) else tuple(dict.fromkeys((*left, *right)))


def negate(condition):
    result = ALWAYS
    for clause in condition:
        result = both(result, tuple(frozenset({(test, not yes)}) for test, yes in clause))
    return result


def implies(condition, requirement):
    return not both(condition, negate(requirement))


def compile_condition(expression):
    expression = re.sub(r"\s+", "", expression)
    depth = 0
    and_at = None
    for token in re.finditer(r"\(|\)|&&|\|\|", expression):
        if token[0] == "(":
            depth += 1
        elif token[0] == ")":
            depth -= 1
        elif depth == 0 and token[0] == "||":
            return either(compile_condition(expression[:token.start()]), compile_condition(expression[token.end():]))
        elif depth == 0 and token[0] == "&&":
            and_at = token.start()
    if and_at is not None:
        return both(compile_condition(expression[:and_at]), compile_condition(expression[and_at + 2:]))
    if expression.startswith("!"):
        return negate(compile_condition(expression[1:]))
    if expression.startswith("(") and expression.endswith(")"):
        return compile_condition(expression[1:-1])
    if expression == "true":
        return ALWAYS
    if expression == "false":
        return NEVER
    if match := COMPILER_TEST.fullmatch(expression):
        return (frozenset({(version(match[2]), match[1] == ">=")}),)
    return (frozenset({(expression, True)}),)


def compilation_contexts(source):
    stack = []
    condition = ALWAYS
    lines, starts, contexts = [], [], []
    offset = 0
    for line in source.splitlines(keepends=True):
        starts.append(offset)
        offset += len(line)
        if directive := DIRECTIVE.match(line):
            keyword, expression = directive.groups()
            if keyword == "if":
                test = compile_condition(expression)
                stack.append((condition, both(condition, negate(test))))
                condition = both(condition, test)
            elif stack:
                original, remaining = stack[-1]
                if keyword == "elseif":
                    test = compile_condition(expression)
                    condition = both(remaining, test)
                    stack[-1] = original, both(remaining, negate(test))
                elif keyword == "else":
                    condition = remaining
                else:
                    condition, _ = stack.pop()
            line = NON_NEWLINE.sub(" ", line)
        lines.append(line)
        contexts.append(condition)
    return "".join(lines), starts, contexts


class SwiftSyntax:
    def __init__(self, source):
        self.source, self.line_starts, self.contexts = compilation_contexts(source)
        self.tokens = list(SWIFT_TOKEN.finditer(self.source))
        self.words = [token[0].strip("\x60") for token in self.tokens]
        self.indices = {token.start(): index for index, token in enumerate(self.tokens)}
        self.pairs, self.scopes = {}, []
        stack = []
        scope = None
        for index, word in enumerate(self.words):
            self.scopes.append(scope)
            if word in PAIRS:
                stack.append(index)
                if word == "{":
                    scope = index
            elif stack and word == PAIRS[self.words[stack[-1]]]:
                opening = stack.pop()
                self.pairs[opening], self.pairs[index] = index, opening
                if word == "}":
                    scope = self.scopes[opening]

    def line(self, offset):
        return bisect_right(self.line_starts, offset)

    def context(self, offset):
        return self.contexts[self.line(offset) - 1]

    def offset(self, index):
        return self.tokens[index].start() if index < len(self.tokens) else len(self.source)

    def after(self, index):
        return self.pairs.get(index, index) + 1 if self.words[index] in PAIRS else index + 1

    def top_level(self, start, stop=None):
        stop = len(self.words) if stop is None else stop
        while start < stop:
            yield start
            start = self.after(start)

    def scope_range(self, index):
        scope = self.scopes[index]
        if scope is None:
            return 0, len(self.words)
        return scope, self.pairs.get(scope, len(self.words))


def ios_version(syntax, opening, attribute=False):
    closing = syntax.pairs.get(opening)
    if closing is None or syntax.words[opening] != "(":
        return None
    arguments = syntax.source[syntax.offset(opening) + 1:syntax.offset(closing)]
    match = AVAILABILITY.search(arguments)
    if not match and attribute:
        match = INTRODUCED.search(arguments)
    return version(match[1]) if match else None


def declaration_end(syntax, start):
    words = syntax.words
    previous = start
    for index in syntax.top_level(start + 1):
        word = words[index]
        if word in {"}", ";"}:
            return index
        if word == "{":
            return syntax.after(index)
        if (
            previous != start
            and syntax.line(syntax.offset(previous)) < syntax.line(syntax.offset(index))
            and word not in {".", "(", "[", ":", "=", "->", "where", "async", "throws", "rethrows", "&", ","}
            and words[previous] not in {".", ":", "=", "->", ",", "some", "any", "&", "where"}
        ):
            return index
        previous = syntax.after(index) - 1
    return len(words)


def declaration_availability(syntax):
    words = syntax.words
    attributes, preceding = {}, {}
    for index, word in enumerate(words):
        if word != "@" or index + 1 >= len(words) or not words[index + 1].isidentifier():
            continue
        end = index + 2
        while end + 1 < len(words) and words[end] == "." and words[end + 1].isidentifier():
            end += 2
        if end < len(words) and words[end] == "(":
            end = syntax.after(end)
        attributes[index], preceding[end] = end, index
    for index, end in attributes.items():
        if words[index + 1] != "available" or index + 2 >= len(words):
            continue
        minimum = ios_version(syntax, index + 2, attribute=True)
        if minimum is None:
            continue
        start = index
        while start in preceding:
            start = preceding[start]
        while end < len(words):
            if end in attributes:
                end = attributes[end]
            elif words[end] in DECLARATION_MODIFIERS:
                end += 1
                if end < len(words) and words[end] == "(":
                    end = syntax.after(end)
            else:
                break
        if end < len(words) and words[end] in DECLARATIONS:
            yield start, declaration_end(syntax, end), minimum, index


def exits_guard(syntax, opening, closing):
    words = syntax.words
    for index in syntax.top_level(opening + 1, closing):
        if words[index] in {"return", "throw", "continue", "break"} and words[index - 1] != ".":
            return True
        if words[index:index + 2] == ["fatalError", "("]:
            start = index - 2 if words[index - 2:index] == ["Swift", "."] else index
            previous = start - 1
            if words[previous] in {"{", "}", ";"} or (
                syntax.line(syntax.offset(previous)) < syntax.line(syntax.offset(start))
                and words[previous] not in {"=", ".", "?", ":", ","}
            ):
                return True
    return False


def flow_availability(syntax):
    words = syntax.words
    switch_bodies = set()
    for index, word in enumerate(words):
        if word not in {"if", "guard", "switch"}:
            continue
        condition = []
        for part in syntax.top_level(index + 1):
            if words[part] in {"{", "}", ";", "else"}:
                break
            if words[part:part + 2] == ["#available", "("] and words[part - 1] in {word, ","}:
                if minimum := ios_version(syntax, part + 1):
                    condition.append((part, minimum))
        else:
            continue
        if word == "switch" and words[part] == "{":
            switch_bodies.add(part)
        if not condition:
            continue
        for check, minimum in condition:
            yield syntax.after(check + 1), part, minimum, check
        opening = part + 1 if word == "guard" and words[part] == "else" else part
        closing = syntax.pairs.get(opening)
        if closing is None or words[opening] != "{":
            continue
        if word == "if":
            for check, minimum in condition:
                yield opening + 1, closing, minimum, check
        elif word == "guard" and exits_guard(syntax, opening, closing):
            scope, end = syntax.scope_range(index)
            if scope in switch_bodies:
                end = next(
                    (part for part in syntax.top_level(closing + 1, end)
                     if words[part] in {"case", "default"} and words[part - 1] not in {"if", "guard", "for", "while", ","}),
                    end,
                )
            for check, minimum in condition:
                yield closing + 1, end, minimum, check


def runtime_ranges(syntax):
    return [
        (syntax.offset(start), syntax.offset(end), minimum, syntax.context(syntax.offset(check)))
        for start, end, minimum, check in (*declaration_availability(syntax), *flow_availability(syntax))
    ]


def local_types(syntax):
    entries = defaultdict(list)
    for index, word in enumerate(syntax.words[:-1]):
        if word not in TYPE_DECLARATIONS:
            continue
        name = syntax.words[index + 1]
        if name in SYMBOL_FRAMEWORKS or name in IOS18_APIS or name in IOS26_APIS:
            start, end = syntax.scope_range(index)
            entries[name].append((start, end, syntax.context(syntax.offset(index))))
    return entries


def qualifier(syntax, index):
    if index > 0 and syntax.words[index - 1] == ".":
        return syntax.words[index - 2] if index > 1 else ""
    return None


def shadowed(types, name, index, context):
    return any(start <= index < end and implies(context, present) for start, end, present in types.get(name, ()))


def availability_issues(syntax, types):
    uses = [(major, name, match.start()) for major, name, pattern in API_RULES for match in pattern.finditer(syntax.source)]
    if not uses:
        return
    ranges = runtime_ranges(syntax)
    for major, name, offset in uses:
        context = syntax.context(offset)
        if not context:
            continue
        index = syntax.indices.get(offset)
        if index is not None and name[0].isupper():
            module = qualifier(syntax, index)
            if module is not None and module not in {"BackgroundTasks", "SwiftUI", "WidgetKit", "UIKit"}:
                continue
            if module is None and shadowed(types, name, index, context):
                continue
        if major == 26 and not implies(context, COMPILER_62):
            yield offset, "E_XCODE164_SDK_API", f"{name} requires #if compiler(>=6.2)"
            continue
        guaranteed = NEVER
        for start, end, minimum, present in ranges:
            if start <= offset < end and minimum >= (major, 0, 0):
                guaranteed = either(guaranteed, present)
        if not implies(context, guaranteed):
            yield offset, f"E_IOS{major}_API", f"unguarded {name} (deploymentTarget is iOS 17.0)"


def import_issues(syntax, types):
    imports = defaultdict(list)
    import_tokens = set()
    for match in IMPORT.finditer(syntax.source):
        path = match["path"].split(".")
        if match["kind"] and len(path) < 2:
            continue
        symbol = path[1].strip() if match["kind"] else None
        imports[match["module"], symbol].append(syntax.context(match.start()))
        index = syntax.indices.get(match.start())
        while index is not None and syntax.offset(index) < match.end():
            import_tokens.add(index)
            index += 1
    reported = set()
    for index, name in enumerate(syntax.words):
        framework = SYMBOL_FRAMEWORKS.get(name)
        if framework is None or framework in reported or index in import_tokens:
            continue
        module = qualifier(syntax, index)
        providers = {framework} | REEXPORTS.get(framework, set())
        if module is not None and module not in providers:
            continue
        if name == "View" and (index == 0 or syntax.words[index - 1] != "some"):
            continue
        offset = syntax.offset(index)
        context = syntax.context(offset)
        if not context or (module is None and shadowed(types, name, index, context)):
            continue
        present = NEVER
        for provider in providers:
            for condition in (*imports[provider, None], *imports[provider, name]):
                present = either(present, condition)
        if not implies(context, present):
            reported.add(framework)
            yield offset, "E_MISSING_IMPORT", f"uses {name} without import {framework}"


UI_CALLS = {"Label", "LocalizedStringKey", "LocalizedStringResource", "NSLocalizedString", "String", "Text"}
UI_MODIFIERS = {"accessibilityLabel", "accessibilityValue", "navigationTitle"}
LOCALIZED_ASSIGNMENT = re.compile(
    r":\s*(?:(?:SwiftUI|Foundation)\s*\.\s*)?LocalizedString(?:Key|Resource)\s*=\s*(?=\")"
)


def korean_name_issues(syntax, interpolated_names):
    words = syntax.words
    hits = set()
    for opening, word in enumerate(words):
        if word != "(" or opening == 0 or opening not in syntax.pairs:
            continue
        closing = syntax.pairs[opening]
        name = words[opening - 1]
        if name == "init" and opening >= 3 and words[opening - 2] == ".":
            name = words[opening - 3]
        if name not in UI_CALLS and (name not in UI_MODIFIERS or words[opening - 2] != "."):
            continue
        start = opening + 1
        if name == "String":
            if words[start:start + 2] != ["localized", ":"]:
                continue
            start += 2
            closing = next(
                (index for index in syntax.top_level(start, closing) if words[index] == ","),
                closing,
            )
        for index in range(start, closing):
            if words[index] == '"':
                hits.update(interpolated_names.get(syntax.offset(index), ()))
            elif words[index:index + 2] == [".", "koreanName"]:
                hits.add(syntax.offset(index))
    for match in LOCALIZED_ASSIGNMENT.finditer(syntax.source):
        hits.update(interpolated_names.get(match.end(), ()))
    first_on_line = {}
    for offset in sorted(hits):
        if syntax.context(offset):
            first_on_line.setdefault(syntax.line(offset), offset)
    for offset in first_on_line.values():
        yield offset, "E_KOREAN_NAME_UI", "localize .koreanName before displaying it"


def check_file(path: Path, root: Path, check_korean_name: bool = True) -> list[str]:
    relative = path.relative_to(root).as_posix()
    cleaned, interpolated_names = scan_swift(path.read_text(encoding="utf-8"))
    syntax = SwiftSyntax(cleaned)
    types = local_types(syntax)
    issues = [*availability_issues(syntax, types), *import_issues(syntax, types)]
    if check_korean_name:
        issues.extend(korean_name_issues(syntax, interpolated_names))
    return [
        f"{relative}:{syntax.line(offset)}: {code} {message}"
        for offset, code, message in sorted(issues)
    ]


CATALOGS = (
    "App/Localizable.xcstrings",
    "App/InfoPlist.xcstrings",
    "App/AppShortcuts.xcstrings",
    "Extensions/ShareExtension/Localizable.xcstrings",
    "Extensions/Widgets/Localizable.xcstrings",
)
EXTENSIONS = ("TextViewShareExtension", "TextViewWidgets")
YAML_QUOTED = r'''"(?:\\.|[^"\\])*"|'(?:''|[^'])*' '''.rstrip()
YAML_COMMENT = re.compile(rf"{YAML_QUOTED}|(?P<comment>(?<!\S)#.*)")
YAML_ENTRY = re.compile(
    rf"(?:(?P<quoted>{YAML_QUOTED})\s*:\s*|(?P<plain>[^:\[\]{{}},]+?)\s*:(?:\s+|$))(?P<value>.*)"
)
YAML_FLOW_TOKEN = re.compile(rf"{YAML_QUOTED}|[\[\]{{}},]")
YAML_BLOCK_SCALAR = re.compile(r"[|>](?:[+-]?[1-9]?|[1-9][+-])")


def yaml_rows(source):
    for number, line in enumerate(source.splitlines(), 1):
        comment = next((match for match in YAML_COMMENT.finditer(line) if match["comment"]), None)
        if comment:
            line = line[:comment.start()]
        content = line.strip()
        if not content or content in {"---", "..."}:
            continue
        indent = len(line) - len(line.lstrip())
        if item := re.match(r"-\s+", content):
            yield indent, "-", number
            indent += item.end()
            content = content[item.end():]
        yield indent, content, number


def yaml_scalar(value):
    if value.startswith('"'):
        return json.loads(value)
    if value.startswith("'"):
        return value[1:-1].replace("''", "'")
    if value.lower() in {"true", "false"}:
        return value.lower() == "true"
    return value


def yaml_flow_items(source):
    start = depth = 0
    for token in YAML_FLOW_TOKEN.finditer(source):
        if token[0] in {"[", "{"}:
            depth += 1
        elif token[0] in {"]", "}"}:
            depth -= 1
        elif token[0] == "," and depth == 0:
            yield source[start:token.start()].strip()
            start = token.end()
    if source[start:].strip():
        yield source[start:].strip()


class ProjectYAML:
    # XcodeGen uses indentation blocks and inline collections in project.yml.
    def __init__(self, source):
        self.rows = deque(yaml_rows(source))
        self.issues = []

    def parse(self):
        project = self.block() if self.rows else {}
        if self.rows or not isinstance(project, dict):
            raise ValueError("expected a top-level mapping")
        return project

    def put(self, mapping, entry, value, number):
        key = yaml_scalar((entry["quoted"] or entry["plain"]).strip())
        if key in mapping:
            self.issues.append(f"project.yml:{number}: E_PROJECT_DUPLICATE_KEY duplicate key {key!r}")
        else:
            mapping[key] = value

    def value(self, content, number):
        if content.startswith("{") and content.endswith("}"):
            mapping = {}
            for item in yaml_flow_items(content[1:-1]):
                entry = YAML_ENTRY.fullmatch(item)
                if not entry:
                    raise ValueError(f"line {number}: expected an inline mapping entry")
                self.put(mapping, entry, self.value(entry["value"], number), number)
            return mapping
        if content.startswith("[") and content.endswith("]"):
            return [self.value(item, number) for item in yaml_flow_items(content[1:-1])]
        return yaml_scalar(content)

    def block(self):
        indent, first, number = self.rows[0]
        if first == "-":
            items = []
            while self.rows and self.rows[0][:2] == (indent, "-"):
                self.rows.popleft()
                items.append(self.block() if self.rows and self.rows[0][0] > indent else None)
            return items
        if not YAML_ENTRY.fullmatch(first):
            self.rows.popleft()
            return self.value(first, number)
        mapping = {}
        while self.rows and self.rows[0][0] == indent:
            _, content, number = self.rows.popleft()
            entry = YAML_ENTRY.fullmatch(content)
            if not entry:
                raise ValueError(f"line {number}: expected a mapping entry")
            content = entry["value"]
            if not content and self.rows and (self.rows[0][0] > indent or self.rows[0][:2] == (indent, "-")):
                value = self.block()
            elif YAML_BLOCK_SCALAR.fullmatch(content):
                while self.rows and self.rows[0][0] > indent:
                    self.rows.popleft()
                value = content
            else:
                value = self.value(content, number) if content else None
            self.put(mapping, entry, value, number)
        return mapping


def mapping(value):
    return value if isinstance(value, dict) else {}


def check_project_contract(root: Path) -> list[str]:
    issues = []
    try:
        parser = ProjectYAML((root / "project.yml").read_text(encoding="utf-8"))
        try:
            project = parser.parse()
        finally:
            issues.extend(parser.issues)
    except (OSError, ValueError) as error:
        issues.append(f"project.yml: E_PROJECT_YAML {error}")
    else:
        targets = mapping(project.get("targets"))
        ios_default = mapping(mapping(project.get("options")).get("deploymentTarget")).get("iOS")
        for name in ("TextView", *EXTENSIONS):
            target = targets.get(name)
            if not isinstance(target, dict):
                issues.append(f"project.yml: E_PROJECT_TARGET missing {name} target")
            elif target.get("platform", "iOS") != "iOS" or target.get("deploymentTarget", ios_default) != "17.0":
                issues.append(f"project.yml: E_PROJECT_DEPLOYMENT_TARGET {name} must deploy to iOS 17.0")
        dependencies = mapping(targets.get("TextView")).get("dependencies")
        embedded = {
            dependency["target"]
            for dependency in dependencies
            if isinstance(dependency, dict) and dependency.get("embed") is True
            and isinstance(dependency.get("target"), str)
        } if isinstance(dependencies, list) else set()
        for name in EXTENSIONS:
            if name not in embedded:
                issues.append(f"project.yml: E_PROJECT_EXTENSION_EMBED TextView must embed {name}")
        if not isinstance(mapping(project.get("schemes")).get("TextView"), dict):
            issues.append("project.yml: E_PROJECT_SCHEME missing TextView scheme")

    for relative in CATALOGS:
        try:
            catalog = json.loads((root / relative).read_text(encoding="utf-8"))
        except FileNotFoundError:
            issues.append(f"{relative}: E_XCSTRINGS_MISSING required string catalog")
        except (OSError, ValueError) as error:
            issues.append(f"{relative}: E_XCSTRINGS_JSON {error}")
        else:
            if mapping(catalog).get("sourceLanguage") != "ko":
                issues.append(f"{relative}: E_XCSTRINGS_SOURCE_LANGUAGE sourceLanguage must be ko")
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


def main(argv: list[str] | None = None, root: Path | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("paths", nargs="*", help="Optional files/dirs relative to repo root")
    parser.add_argument("--parse", action="store_true", help="Also run swiftc -parse (Swift 5 mode)")
    parser.add_argument("--docker", action="store_true", help="Force Docker swift:6.0-bookworm for --parse")
    parser.add_argument(
        "--check-korean-name", action=argparse.BooleanOptionalAction, default=True,
        help="Check .koreanName in UI and localized strings (enabled by default)",
    )
    args = parser.parse_args(argv)

    root = root if root is not None else Path(__file__).resolve().parent.parent
    targets = [root / p for p in (args.paths or ("App", "WatchApp", "Extensions"))]
    files: list[Path] = []
    for target in targets:
        if target.is_file() and target.suffix == ".swift":
            files.append(target)
        elif target.is_dir():
            files.extend(sorted(target.rglob("*.swift")))

    issues = check_project_contract(root) if not args.paths else []
    for path in files:
        issues.extend(check_file(path, root, args.check_korean_name))
    if args.parse:
        issues.extend(run_swift_parse(root, files, args.docker))

    for issue in issues:
        print(issue)
    if args.check_korean_name:
        count = sum(": E_KOREAN_NAME_UI " in issue for issue in issues)
        print(f"Korean name UI: {count} issue(s).")
    if issues:
        print(f"FAILED: {len(issues)} issue(s) ({len(files)} Swift file(s) checked).")
        return 1
    print(f"PASS: check_app_sanity checked {len(files)} Swift file(s) (parse={args.parse}).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
