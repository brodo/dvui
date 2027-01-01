#!/usr/bin/env python3
"""Prints the Zig tables of src/grapheme.zig that come from Unicode's emoji data.

Usage: python3 -I tools/grapheme_tables.py <path to emoji-data.txt>

The file is https://www.unicode.org/Public/17.0.0/ucd/emoji/emoji-data.txt.  The script prints
`emoji_presentation_ranges` (property Emoji_Presentation) and `pictographic_ranges` (property
Extended_Pictographic) as sorted ranges, with adjacent ranges merged, to replace the two tables
in src/grapheme.zig.
"""

import sys

PER_LINE = 4


def read_ranges(path, prop):
    ranges = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            code, name = (s.strip() for s in line.split(";", 1))
            if name != prop:
                continue
            lo, _, hi = code.partition("..")
            ranges.append((int(lo, 16), int(hi or lo, 16)))
    ranges.sort()
    merged = []
    for lo, hi in ranges:
        if merged and lo <= merged[-1][1] + 1:
            merged[-1] = (merged[-1][0], max(merged[-1][1], hi))
        else:
            merged.append((lo, hi))
    return merged


def emit(name, ranges):
    print(f"const {name} = [_][2]u21{{")
    for i in range(0, len(ranges), PER_LINE):
        row = ranges[i : i + PER_LINE]
        print("    " + " ".join(f".{{ 0x{lo:X}, 0x{hi:X} }}," for lo, hi in row))
    print("};")


def main():
    path = sys.argv[1]
    emit("emoji_presentation_ranges", read_ranges(path, "Emoji_Presentation"))
    print()
    emit("pictographic_ranges", read_ranges(path, "Extended_Pictographic"))


main()
