"""Fails early when a Windows engine build would hit MSVC's path limit.

MSVC's cl.exe cannot write an object file whose full path is longer than 259 characters (MAX_PATH less the
terminating NUL), even with Windows long paths enabled. It then stops with the unhelpful
"fatal error C1083: Cannot open compiler generated file: '': Invalid argument". SCons writes each object to
<engine>/bin/obj/<source path with the extension swapped>, so the deepest source file and the checkout's own
path decide whether a build can work. Measured 2026-12-21: a checkout 186 characters deep failed on the first
file, whose object path was exactly 260 characters; the same compile with a 255-character path succeeded.

    python aaa/engine/check_windows_paths.py <engine checkout> [--editor-only] [--limit N]

Exits 0 when every object path fits, 1 with the deepest path and a shorter place to build from otherwise.
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

LIMIT = 259
SOURCE_SUFFIXES = (".c", ".cc", ".cpp", ".cxx", ".m", ".mm")
# SConstruct adds the .mono module tag to programs only. Release templates have the longest object suffix.
OBJECT_SUFFIX = ".windows.template_release.x86_64.obj"
EDITOR_SUFFIX = ".windows.editor.x86_64.obj"
SKIP_DIRS = {".git", "bin", "__pycache__"}


def deepest_object(engine: Path, *, editor_only: bool = False) -> tuple[int, str]:
    """The longest object path a build of this checkout writes, and that path. The checkout is resolved first,
    as the build resolves it (a subst drive measures as the long path it stands for)."""
    root = engine.resolve()
    suffix = EDITOR_SUFFIX if editor_only else OBJECT_SUFFIX
    obj_dir = root / "bin" / "obj"
    longest = (0, "")
    for folder, dirs, files in os.walk(root):
        # A nested checkout has its own build. Linked worktrees have a .git file, clones a directory.
        if folder != str(root) and (".git" in files or ".git" in dirs):
            dirs.clear()
            continue
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for name in files:
            source = Path(folder, name)
            if source.suffix not in SOURCE_SUFFIXES:
                continue
            path = str(obj_dir / source.relative_to(root).with_suffix("")) + suffix
            if len(path) > longest[0]:
                longest = (len(path), path)
    return longest


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("engine", type=Path, help="the engine checkout")
    parser.add_argument("--editor-only", action="store_true", help="check editor objects only, excluding templates")
    parser.add_argument("--limit", type=int, default=LIMIT, help=f"longest path MSVC accepts (default {LIMIT})")
    args = parser.parse_args(argv)
    length, path = deepest_object(args.engine, editor_only=args.editor_only)
    if length <= args.limit:
        print(f"AAA ENGINE paths fit: deepest object path is {length} of {args.limit} characters")
        return 0
    over = length - args.limit
    root = args.engine.resolve()
    print(
        f"AAA ENGINE: object paths are too long for MSVC ({length} characters, the limit is {args.limit}):\n"
        f"  {path}\n"
        f"cl.exe would stop with \"fatal error C1083: Cannot open compiler generated file: ''\".\n"
        f"Move the checkout at least {over} characters shallower than {root} ({len(str(root))} characters),\n"
        f"for example to C:\\src\\godot. A subst drive does not help: the build resolves it back to the real path.",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    sys.exit(main())
