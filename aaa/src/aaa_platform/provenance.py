"""Where an asset came from: licences, and the record a generated texture carries.

A generated texture is as traceable as a downloaded one when it has a record beside it, ``<name>.provenance.json``::

    {
      "id": "worn",
      "generator": {"name": "aaa tile-wear", "revision": "0.1.0+3f2a9c1d04be"},
      "seed": 7,
      "parameters": {"tile_pixels": 256},
      "licence": "CC0 1.0",
      "files": {"worn_grime.png": {"map": "grime", "tiles": "both", "sha256": "..."}}
    }

``generator`` is a program or an image model; its ``revision`` is a version, commit or model snapshot, whichever
pins it. ``tiles`` says how the texture is meant to repeat (``texture_seams.TILING``) and so where its seams are
checked. The hash ties the record to the bytes: a texture edited afterwards no longer matches.

A project lists the folders that hold generated textures in ``aaa_generated.json``, ``{"folders": ["res://..."]}``.
Every image in them needs a record, which is how ``aaa validate`` notices one that has none.
"""

from __future__ import annotations

import hashlib
import json
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from aaa_platform import __version__
from aaa_platform.errors import AaaError
from aaa_platform.texture_seams import TILING

RECORD_SUFFIX = ".provenance.json"
GENERATED_FOLDERS = "aaa_generated.json"  # in the project's root
_LICENCE_RE = re.compile(
    r"^(?:cc0(?:[\s-]+1\.0(?:\s+universal)?)?|cc[\s-]+by(?:[\s-]+(1\.0|2\.0|2\.5|3\.0|4\.0))?)$",
    re.IGNORECASE,
)


# --- licences and sources ---------------------------------------------------------------------------------------


def validate_licence(licence: str) -> str:
    """Validates and normalises ``licence``. Accepts CC0 and unrestricted CC BY only."""
    cleaned = " ".join(licence.strip().split())
    match = _LICENCE_RE.match(cleaned)
    if match is None:
        raise AaaError(
            "bad_licence",
            f"Refused licence {licence!r}: only CC0 and CC BY (without SA, NC or ND restrictions) are accepted.",
        )
    if cleaned.lower().startswith("cc0"):
        return "CC0 1.0"
    version = match.group(1)
    return f"CC BY {version}" if version else "CC BY"


def validate_provenance(source: str, author: str, licence: str) -> tuple[str, str, str]:
    clean_source, clean_author = source.strip(), author.strip()
    if not clean_source:
        raise AaaError("bad_request", "--source is required and must not be empty.")
    if not clean_author:
        raise AaaError("bad_request", "--author is required and must not be empty.")
    return clean_source, clean_author, validate_licence(licence)


# --- records of generated textures ------------------------------------------------------------------------------


@dataclass(frozen=True)
class GeneratedFile:
    path: Path
    tiles: str
    sha256: str


def file_sha256(path: Path) -> str:
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def source_revision(module_file: str) -> str:
    """The revision of a generator that is one of our modules: the platform's version and a hash of its source. The
    version alone would not change with the generator, and an installed package has no commit to name."""
    source = Path(module_file).read_bytes().replace(b"\r\n", b"\n")  # the same on a Windows checkout
    return f"{__version__}+{hashlib.sha256(source).hexdigest()[:12]}"


def write_record(
    prefix: Path,
    *,
    generator: str,
    revision: str,
    seed: int,
    licence: str,
    parameters: dict[str, Any],
    files: dict[str, tuple[Path, str]],
) -> Path:
    """Writes ``<prefix>.provenance.json`` for ``files`` (map name -> path beside it, tiling)."""
    record = {
        "id": prefix.name,
        "generator": {"name": generator, "revision": revision},
        "seed": seed,
        "parameters": parameters,
        "licence": validate_licence(licence),
        "files": {
            path.name: {"map": name, "tiles": tiles, "sha256": file_sha256(path)}
            for name, (path, tiles) in files.items()
        },
    }
    target = prefix.with_name(prefix.name + RECORD_SUFFIX)
    target.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    return target


def read_record(path: Path) -> tuple[list[GeneratedFile], list[str]]:
    """The files a record covers, and everything that is wrong with the record."""
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        return [], [f"cannot be read: {error}"]
    if not isinstance(record, dict):
        return [], ["is not a JSON object"]
    problems = []
    generator = record.get("generator")
    for key in ("name", "revision"):
        value = generator.get(key) if isinstance(generator, dict) else None
        if not isinstance(value, str) or not value.strip():
            problems.append(f"generator.{key} is missing")
    seed = record.get("seed")
    if not isinstance(seed, int) or isinstance(seed, bool):
        problems.append("seed is missing or not an integer")
    licence = record.get("licence")
    if not isinstance(licence, str) or not licence.strip():
        problems.append("licence is missing")
    else:
        try:
            validate_licence(licence)
        except AaaError as error:
            problems.append(str(error))
    entries = record.get("files")
    if not isinstance(entries, dict) or not entries:
        return [], [*problems, "files is missing or empty"]
    files = []
    for name, entry in entries.items():
        tiles = entry.get("tiles") if isinstance(entry, dict) else None
        digest = entry.get("sha256") if isinstance(entry, dict) else None
        if name in ("", ".", "..") or "/" in name or "\\" in name:
            problems.append(f"{name!r} is not a file name: a record covers files beside it")
        elif not isinstance(tiles, str) or tiles not in TILING:
            problems.append(f"{name}: tiles must be one of {', '.join(TILING)}")
        elif not isinstance(digest, str) or not digest:
            problems.append(f"{name}: sha256 is missing")
        elif not (path.parent / name).is_file():
            problems.append(f"{name} does not exist")
        else:
            files.append(GeneratedFile(path.parent / name, tiles, digest.lower()))
    return files, problems


def generated_folders(project: Path) -> tuple[list[Path], list[str]]:
    """The folders ``aaa_generated.json`` declares, and what is wrong with that file. None without the file."""
    declaration = project / GENERATED_FOLDERS
    if not declaration.is_file():
        return [], []
    try:
        declared = json.loads(declaration.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        return [], [f"cannot be read: {error}"]
    names = declared.get("folders") if isinstance(declared, dict) else None
    if not isinstance(names, list):
        return [], ['needs a list of res:// folders under "folders"']
    folders, problems = [], []
    for name in names:
        folder = (project / name.removeprefix("res://")).resolve() if isinstance(name, str) else project
        if not isinstance(name, str) or not name.startswith("res://"):
            problems.append(f"{name!r} is not a res:// folder")
        elif not folder.is_relative_to(project.resolve()) or not folder.is_dir():
            problems.append(f"{name} is not a folder in the project")
        else:
            folders.append(folder)
    return folders, problems
