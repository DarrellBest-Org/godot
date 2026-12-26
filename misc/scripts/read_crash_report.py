#!/usr/bin/env python3
"""Puts function names to the addresses in a crash report of an exported game.

    read_crash_report.py REPORT SYMBOLS

REPORT is a file from the crash_reports folder in the game's user data folder.
SYMBOLS is the .debugsymbols file of the same build of the export template, made with
`scons target=template_release separate_debug_symbols=yes`. With debug_symbols=yes as well,
it also gives files and lines.

Needs nm, addr2line and readelf (binutils) or their llvm- versions.
"""

from __future__ import annotations

import argparse
import bisect
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path

ENGINE_FRAME = re.compile(r"^(\[\d+\] )engine\+0x([0-9a-f]+)$")
RAW_ADDRESSES = "Addresses:"
LOADED_AT = "Engine loaded at: 0x"


def find_tool(name: str) -> str:
    for candidate in (name, f"llvm-{name}"):
        if shutil.which(candidate):
            return candidate
    sys.exit(f"{name} is missing: install binutils or LLVM.")


def read_image_base(symbols: Path) -> int:
    """The address the symbols count from: 0 on Linux, the preferred base of the .exe on Windows."""
    with symbols.open("rb") as file:
        head = file.read(4096)
    if head[:2] != b"MZ":
        return 0
    pe = struct.unpack_from("<I", head, 0x3C)[0]
    is_64_bit = struct.unpack_from("<H", head, pe + 24)[0] == 0x20B
    return (
        struct.unpack_from("<Q", head, pe + 24 + 24)[0]
        if is_64_bit
        else struct.unpack_from("<I", head, pe + 24 + 28)[0]
    )


def read_build_id(symbols: Path) -> str:
    """The same as the report's "Build:" line."""
    with symbols.open("rb") as file:
        head = file.read(4096)
    if head[:2] != b"MZ":
        output = subprocess.run([find_tool("readelf"), "-n", str(symbols)], capture_output=True, text=True).stdout
        match = re.search(r"Build ID: ([0-9a-f]+)", output)
        return match[1] if match else ""
    pe = struct.unpack_from("<I", head, 0x3C)[0]
    section_count, optional_size = struct.unpack_from("<H12xH", head, pe + 6)
    sizes = []
    for i in range(section_count):
        name, size = struct.unpack_from("<8sI", head, pe + 24 + optional_size + 40 * i)
        if name.rstrip(b"\0") in (b".text", b".rdata", b".pdata"):
            sizes.append(f"{size:x}")
    return "-".join(sizes)


class Symbols:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.base = read_image_base(path)
        self.addresses: list[int] = []
        self.names: list[str] = []
        output = subprocess.run(
            [find_tool("nm"), "-n", "-C", "--defined-only", str(path)], capture_output=True, text=True, check=True
        ).stdout
        for line in output.splitlines():
            address, kind, name = line.split(" ", 2)
            if kind in "tTwW":
                self.addresses.append(int(address, 16))
                self.names.append(name)
        if not self.addresses:
            sys.exit(f"{path} holds no function names.")

    def find_function(self, offset: int) -> str:
        address = self.base + offset
        if address > self.addresses[-1] + 0x10000:
            return "not in the engine"
        i = bisect.bisect_right(self.addresses, address) - 1
        return f"{self.names[i]} +0x{address - self.addresses[i]:x}" if i >= 0 else "?"

    def find_lines(self, offsets: list[int]) -> dict[int, str]:
        if not offsets:
            return {}
        output = subprocess.run(
            [find_tool("addr2line"), "-e", str(self.path), *(hex(self.base + offset) for offset in offsets)],
            capture_output=True,
            text=True,
        ).stdout.splitlines()
        return {offset: line for offset, line in zip(offsets, output) if not line.endswith((":?", ":0"))}


def read_frames(lines: list[str]) -> list[tuple[int, str, int]]:
    """The engine's frames: line number, text in front, offset to look up."""
    frames = []
    for number, line in enumerate(lines):
        match = ENGINE_FRAME.match(line)
        if match:
            # All but the first are return addresses, which can already belong to the next function.
            offset = int(match[2], 16) - (0 if match[1] == "[0] " else 1)
            frames.append((number, match[1], offset))
    return frames


def add_raw_frames(lines: list[str]) -> list[str]:
    """A Linux report that ended before its backtrace still has the plain addresses. Make frames of them."""
    if "Backtrace:" in lines:
        return lines
    loaded_at = next((int(line[len(LOADED_AT) :], 16) for line in lines if line.startswith(LOADED_AT)), None)
    raw = next((line[len(RAW_ADDRESSES) :].split() for line in lines if line.startswith(RAW_ADDRESSES)), None)
    if loaded_at is None or raw is None:
        return lines
    frames = [f"[{i}] engine+0x{int(a, 16) - loaded_at:x}" for i, a in enumerate(raw) if int(a, 16) >= loaded_at]
    return [*lines, "Backtrace, from the plain addresses:", *frames]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("report", type=Path)
    parser.add_argument("symbols", type=Path)
    args = parser.parse_args()

    lines = add_raw_frames(args.report.read_text(encoding="utf-8", errors="replace").splitlines())
    build = next((line.removeprefix("Build: ") for line in lines if line.startswith("Build: ")), "")
    if not build:
        sys.exit(
            "There is no build ID in this file, so nothing to look up. If .NET ended the game, it says why in plain text."
        )
    if build != read_build_id(args.symbols):
        sys.exit(f"{args.symbols} is of another build than the report. Every name would be wrong.")
    symbols = Symbols(args.symbols)
    frames = read_frames(lines)
    source_lines = symbols.find_lines([offset for _, _, offset in frames])
    for number, start, offset in frames:
        source = f" ({source_lines[offset]})" if offset in source_lines else ""
        lines[number] = f"{start}{symbols.find_function(offset)}{source}"
    print("\n".join(lines))


if __name__ == "__main__":
    main()
