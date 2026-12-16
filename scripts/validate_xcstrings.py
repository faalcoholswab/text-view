#!/usr/bin/env python3
"""Check every Text View string catalog with only the Python standard library."""

import json
import re
import sys
from pathlib import Path

LANGUAGES = ("ko", "en", "ja", "zh-Hans")
# Category names Xcode writes for each String Catalog variation kind.
CATEGORIES = {
    "plural": {"zero", "one", "two", "few", "many", "other"},
    "device": {"iphone", "ipad", "ipod", "mac", "applewatch", "appletv", "applevision", "other"},
}
DIRECTIVE = (
    r"%%|%(?:(?P<pos>[1-9]\d*)\$)?(?:"
    r"#@(?P<name>[^@]+)@|"
    r"[-+#0 ']*(?:(?P<wstar>\*)(?:(?P<wpos>[1-9]\d*)\$)?|\d+)?"
    r"(?:\.(?:(?P<pstar>\*)(?:(?P<ppos>[1-9]\d*)\$)?|\d*))?"
    r"(?P<length>hh|ll|[hljztLq])?(?P<conversion>[@diouxXDOUeEfFgGaAcCsSpn]))"
)
FORMAT = re.compile(DIRECTIVE)
# Match bare percents as errors in substitution variants, which are format strings.
VARIANT_FORMAT = re.compile(r"(?P<arg>%arg)|" + DIRECTIVE + r"|(?P<stray>%)")
INVALID = object()


def specifier_type(match):
    return "%" + (match["length"] or "") + match["conversion"]


def arguments(text, substitutions=None):
    """Return ({position: type}, literal %% count, substitution names used).

    Sequential specifiers are numbered in the order printf consumes them; a
    string may not mix them with %n$ specifiers, and positions must be 1...N.
    """
    types, modes, used = {}, set(), set()
    percents = slot = 0

    def mode(name):
        modes.add(name)
        if len(modes) > 1:
            raise ValueError("mixes %n$ positional and sequential specifiers")

    def assign(position, kind):
        if types.setdefault(position, kind) != kind:
            raise ValueError(f"argument {position} is used as both {types[position]} and {kind}")

    def take(explicit, kind):
        nonlocal slot
        slot += 1
        mode("positional" if explicit else "sequential")
        assign(int(explicit) if explicit else slot, kind)

    for match in FORMAT.finditer(text):
        if match[0] == "%%":
            percents += 1
        elif match["name"]:
            name = match["name"]
            if not substitutions or name not in substitutions:
                raise ValueError(f"undefined substitution {name!r}")
            number, kind, variant_percents = substitutions[name]
            if match["pos"] and int(match["pos"]) != number:
                raise ValueError(f"{match[0]} conflicts with argNum {number}")
            # The expanded variant takes a printf slot like any other specifier.
            slot += 1
            if match["pos"]:
                mode("positional")
            assign(number, kind)
            percents += variant_percents
            used.add(name)
        else:
            if match["wstar"]:
                take(match["wpos"], "%d")
            if match["pstar"]:
                take(match["ppos"], "%d")
            take(match["pos"], specifier_type(match))
    skipped = sorted(set(range(1, max(types, default=0) + 1)) - types.keys())
    if skipped:
        raise ValueError(f"skips argument position(s) {skipped}")
    return types, percents, used


def variant_reference(text, number, kind):
    """Check the variant's sole argument and return its escaped-percent count."""
    references = percents = 0
    for match in VARIANT_FORMAT.finditer(text):
        if match[0] == "%%":
            percents += 1
            continue
        if match["stray"]:
            raise ValueError("stray single % in substitution variant; use %% for a literal percent")
        if match["name"]:
            raise ValueError(f"nested substitution {match['name']!r}")
        if not match["arg"]:
            if match["pos"] and int(match["pos"]) != number:
                raise ValueError(f"{match[0]} refers to argument {match['pos']}, but argNum is {number}")
            if match["wstar"] or match["pstar"] or specifier_type(match) != kind:
                raise ValueError(f"{match[0]} does not match formatSpecifier {kind}")
        references += 1
    if references != 1:
        raise ValueError(f"expected one reference to argument {number}, found {references}")
    return percents


def mismatches(types, percents, expected):
    want_types, want_percents = expected
    problems = []
    for position in sorted(types.keys() | want_types.keys()):
        got, want = types.get(position), want_types.get(position)
        if want is None:
            problems.append(f"argument {position} ({got}) is beyond the source's {len(want_types)} argument(s)")
        elif got is None:
            problems.append(f"argument {position} ({want}) is missing")
        elif got != want:
            problems.append(f"argument {position} is {got}, expected {want}")
    if percents != want_percents:
        problems.append(f"{percents} literal %% (expected {want_percents})")
    return problems


def unique_object(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError(f"duplicate JSON member {key!r}")
        obj[key] = value
    return obj


def reject_constant(value):
    raise ValueError(f"invalid JSON constant {value!r}")


def forms(node, where, language, errors, kinds=tuple(CATEGORIES)):
    """Yield (location, value) for every direct, plural, or device string unit."""
    if not isinstance(node, dict):
        errors.append(f"{where}: expected an object")
        return
    if "stringUnit" in node:
        unit = node["stringUnit"]
        if not isinstance(unit, dict):
            errors.append(f"{where}.stringUnit: expected an object")
        else:
            if unit.get("state") != "translated":
                errors.append(f"{where}: state is {unit.get('state')!r}, expected 'translated'")
            value = unit.get("value")
            if not isinstance(value, str) or not value.strip():
                errors.append(f"{where}: expected a non-empty string value")
            else:
                yield where, value
    if "variations" in node:
        variations = node["variations"]
        if not isinstance(variations, dict) or not variations:
            errors.append(f"{where}.variations: expected a non-empty object")
        else:
            for kind, variants in variations.items():
                location = f"{where}.variations.{kind}"
                if kind not in kinds:
                    errors.append(f"{location}: unknown variation kind {kind!r}; expected {' or '.join(kinds)}")
                    continue
                if not isinstance(variants, dict) or not variants:
                    errors.append(f"{location}: expected a non-empty object")
                    continue
                for unknown in sorted(variants.keys() - CATEGORIES[kind]):
                    errors.append(f"{location}: unknown {kind} category {unknown!r}")
                required = {"other"}
                if kind == "plural" and language == "en":
                    required.add("one")
                for missing in sorted(required - variants.keys()):
                    errors.append(f"{location}: missing {missing!r} variant")
                for variant, child in variants.items():
                    if variant in CATEGORIES[kind]:
                        yield from forms(child, f"{location}.{variant}", language, errors)
    if "stringUnit" not in node and "variations" not in node:
        errors.append(f"{where}: no stringUnit or variations")


def check_localization(node, where, language, errors):
    """Return ([(location, types, percents)], [(location, argNum, type)])."""
    if not isinstance(node, dict):
        errors.append(f"{where}: missing or invalid localization")
        return [], []
    substitutions = node.get("substitutions", {})
    if not isinstance(substitutions, dict):
        errors.append(f"{where}.substitutions: expected an object")
        substitutions = {}
    defined, declared = {}, []
    for name, entry in substitutions.items():
        location = f"{where}.substitutions.{name}"
        if not isinstance(entry, dict):
            errors.append(f"{location}: expected an object")
            continue
        variations = entry.get("variations")
        if not isinstance(variations, dict) or "plural" not in variations:
            errors.append(f"{location}: substitution requires variations.plural")
        spec, number = entry.get("formatSpecifier"), entry.get("argNum")
        if type(number) is not int or number < 1 or not isinstance(spec, str):
            errors.append(f"{location}: expected a formatSpecifier and a positive integer argNum")
            continue
        kind = "%" + spec.removeprefix("%")
        match = FORMAT.fullmatch(kind)
        if not match or not match["conversion"] or kind != specifier_type(match):
            errors.append(f"{location}: invalid substitution formatSpecifier {spec!r}")
            continue
        declared.append((location, number, kind))
        variant_percents = None
        for leaf, text in forms(entry, location, language, errors, kinds=("plural",)):
            try:
                count = variant_reference(text, number, kind)
            except ValueError as error:
                errors.append(f"{leaf}: {error}")
                continue
            if variant_percents is None:
                variant_percents = count
            elif count != variant_percents:
                errors.append(f"{leaf}: {count} literal %% (expected {variant_percents} to match the other variants)")
        defined[name] = (number, kind, variant_percents or 0)

    leaves, used = [], set()
    for leaf, text in forms(node, where, language, errors):
        try:
            types, percents, names = arguments(text, defined)
        except ValueError as error:
            errors.append(f"{leaf}: {error}")
            continue
        used |= names
        leaves.append((leaf, types, percents))
    for unused in sorted(defined.keys() - used):
        errors.append(f"{where}: unused substitution {unused!r}")
    return leaves, declared


def translations(node):
    if not isinstance(node, dict):
        return
    unit = node.get("stringUnit")
    if isinstance(unit, dict) and isinstance(unit.get("value"), str):
        yield unit["value"]
    phrases = node.get("stringSet")
    if isinstance(phrases, dict) and isinstance(phrases.get("values"), list):
        yield from (s for s in phrases["values"] if isinstance(s, str))
    for name, child in node.items():
        if name not in ("stringUnit", "stringSet"):
            yield from translations(child)


def check_catalog(path, errors):
    try:
        data = json.loads(path.read_text(encoding="utf-8"),
                          object_pairs_hook=unique_object, parse_constant=reject_constant)
    except (OSError, ValueError) as error:
        errors.append(f"{path}: {error}")
        return 0
    if not isinstance(data, dict):
        errors.append(f"{path}: expected a JSON object")
        return 0
    if data.get("sourceLanguage") != "ko":
        errors.append(f"{path}: sourceLanguage is {data.get('sourceLanguage')!r}, expected 'ko'")
    entries = data.get("strings")
    if not isinstance(entries, dict) or not entries:
        errors.append(f"{path}: expected a non-empty strings object")
        return 0

    for key, entry in entries.items():
        where = f"{path}: {key!r}"
        localizations = entry.get("localizations") if isinstance(entry, dict) else None
        if not isinstance(localizations, dict):
            errors.append(f"{where}: missing or invalid localizations")
            continue
        korean = {s for s in translations(localizations.get("ko")) if re.search("[가-힣]", s)}
        for language, node in localizations.items():
            if language != "ko" and not korean.isdisjoint(translations(node)):
                errors.append(f"{where} [{language}]: E_UNTRANSLATED_KOREAN copied Korean text")
        if path.name == "AppShortcuts.xcstrings":
            check_shortcut(key, localizations, where, errors)
            continue
        # Literal format keys define the expected arguments. For keys without
        # format specifiers, compare with the first Korean string unit instead.
        expected = None
        try:
            types, percents, _ = arguments(key)
            if types or percents:
                expected = (types, percents)
        except ValueError as error:
            errors.append(f"{where}: invalid key format: {error}")
            expected = INVALID
        declared = []
        for language in (*LANGUAGES, *sorted(localizations.keys() - set(LANGUAGES))):
            leaves, substitutions = check_localization(
                localizations.get(language), f"{where} [{language}]", language, errors
            )
            declared += substitutions
            for location, types, percents in leaves:
                if expected is None:
                    expected = (types, percents)
                elif expected is not INVALID:
                    for problem in mismatches(types, percents, expected):
                        errors.append(f"{location}: {problem}")
        if expected is None or expected is INVALID:
            continue
        want_types = expected[0]
        for location, number, kind in declared:
            if number > len(want_types):
                errors.append(f"{location}: argNum {number} is outside 1...{len(want_types)}")
            elif want_types[number] != kind:
                errors.append(f"{location}: argNum {number} is {kind}, but argument {number} is {want_types[number]}")
    return len(entries)


def check_shortcut(key, localizations, where, errors):
    placeholder = "${applicationName}"
    if key.count(placeholder) != 1:
        errors.append(f"{where}: source phrase needs exactly one {placeholder}")
    for language in (*LANGUAGES, *sorted(localizations.keys() - set(LANGUAGES))):
        location = f"{where} [{language}]"
        node = localizations.get(language)
        phrases = node.get("stringSet") if isinstance(node, dict) else None
        if not isinstance(phrases, dict) or phrases.get("state") != "translated":
            errors.append(f"{location}: expected a translated stringSet")
            continue
        values = phrases.get("values")
        if not isinstance(values, list) or not values:
            errors.append(f"{location}: expected a non-empty phrase list")
            continue
        if language == "ko" and key not in values:
            errors.append(f"{location}: Korean phrase set does not contain the source phrase")
        for index, phrase in enumerate(values, 1):
            if (not isinstance(phrase, str) or phrase.count(placeholder) != 1
                    or "${" in phrase.replace(placeholder, "") or not phrase.replace(placeholder, "").strip()):
                errors.append(f"{location}: phrase {index} must contain text and exactly one {placeholder}")


def main():
    root = Path(__file__).resolve().parents[1]
    paths = sorted(root.rglob("*.xcstrings"))
    if not paths:
        print(f"{root}: no .xcstrings files found", file=sys.stderr)
        return 1
    errors = []
    total = 0
    for path in paths:
        before = len(errors)
        count = check_catalog(path, errors)
        total += count
        status = "FAIL" if len(errors) != before else "PASS"
        print(f"{status}: {path.relative_to(root)} ({count} keys)")
    for error in errors:
        print(error, file=sys.stderr)
    if errors:
        print(f"Catalog validation failed: {len(errors)} error(s).", file=sys.stderr)
        return 1
    print(f"Validated {total} keys across {len(paths)} catalogs.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
