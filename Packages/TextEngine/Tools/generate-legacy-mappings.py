#!/usr/bin/env python3
"""Regenerate the bundled legacy decode tables using CPython 3.12 codecs.

Run from any directory with Python 3.12. The binary uses little-endian BMP
scalars (zero for unmapped) in LegacyTextMappings.Grid order, then little-
endian GB18030 range triples (first pointer, last pointer, first scalar).
GB18030 uses the mapping shipped with CPython 3.12, not a host iconv revision.
"""

import struct
import sys
from pathlib import Path


def scalar(code, codec):
    try:
        result = code.decode(codec)
    except UnicodeDecodeError:
        return 0
    return ord(result) if len(result) == 1 else 0


def grid(codec, first_lead, last_lead, first_trail, last_trail, prefix=b""):
    for lead in range(first_lead, last_lead + 1):
        for trail in range(first_trail, last_trail + 1):
            yield scalar(prefix + bytes((lead, trail)), codec)


def gb_ranges():
    start = previous = first_value = 0
    for pointer in range(126 * 10 * 126 * 10 + 1):
        value = 0
        if pointer < 126 * 10 * 126 * 10:
            lead, rest = divmod(pointer, 10 * 126 * 10)
            digit, rest = divmod(rest, 126 * 10)
            third, fourth = divmod(rest, 10)
            value = scalar(bytes((lead + 0x81, digit + 0x30, third + 0x81, fourth + 0x30)), "gb18030")
        if first_value and (not value or value != previous + 1):
            yield (start, pointer - 1, first_value)
            first_value = 0
        if value and not first_value:
            start, first_value = pointer, value
        previous = value


def main():
    if sys.version_info[:2] != (3, 12) or sys.implementation.name != "cpython":
        raise SystemExit("Use CPython 3.12 to keep the mapping revision pinned.")
    data = bytearray()
    for table in (
        grid("cp949", 0x81, 0xFE, 0x41, 0xFE),
        grid("cp932", 0x81, 0xFC, 0x40, 0xFC),
        grid("euc_jp", 0xA1, 0xFE, 0xA1, 0xFE),
        grid("euc_jp", 0xA1, 0xFE, 0xA1, 0xFE, b"\x8f"),
        grid("gb18030", 0x81, 0xFE, 0x40, 0xFE),
        grid("big5", 0x81, 0xFE, 0x40, 0xFE),
    ):
        for value in table:
            data.extend(struct.pack("<H", value))
    for first, last, value in gb_ranges():
        data.extend(struct.pack("<III", first, last, value))
    path = Path(__file__).resolve().parents[1] / "Sources/TextEngine/Resources/LegacyMappings.bin"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


if __name__ == "__main__":
    main()
