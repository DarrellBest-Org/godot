"""Third-party source assets fetched by manifest, never committed.

A project lists what it uses in ``aaa_assets.json`` at its root. Today the one source is Poly Haven (CC0
scanned textures and models, https://polyhaven.com/license). Each entry names an asset, the maps it needs
and a resolution; ``fetch`` downloads them, checks each file's MD5 against Poly Haven's file list, and writes
them under ``res://assets/polyhaven/<id>/`` together with ``info.json`` (authors, real-world size in mm) and a
generated ``CREDITS.md``. Files are cached in ``~/.cache/aaa/polyhaven`` so a second clone does not download
again. The folder is gitignored: binaries stay out of Git, the manifest is the reviewable record.

    {"polyhaven": [{"id": "concrete_wall_003", "maps": ["Diffuse", "nor_gl", "arm"], "resolution": "2k"}]}
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError

MANIFEST = "aaa_assets.json"
TARGET = Path("assets") / "polyhaven"
API = "https://api.polyhaven.com"
USER_AGENT = "aaa-platform-asset-fetch/1"
RESOLUTIONS = frozenset({"1k", "2k", "4k", "8k"})
FORMATS = frozenset({"jpg", "png", "exr", "hdr"})


@dataclass(frozen=True)
class Entry:
    id: str
    maps: tuple[str, ...]
    resolution: str
    format: str


def cache_dir() -> Path:
    base = os.environ.get("AAA_ASSET_CACHE")
    return Path(base) if base else Path.home() / ".cache" / "aaa" / "polyhaven"


def read_manifest(project: Path) -> list[Entry]:
    path = project / MANIFEST
    if not path.is_file():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        entries = [
            Entry(
                id=str(item["id"]),
                maps=tuple(str(m) for m in item["maps"]),
                resolution=str(item.get("resolution", "2k")),
                format=str(item.get("format", "jpg")),
            )
            for item in data.get("polyhaven", [])
        ]
    except (ValueError, KeyError, TypeError) as error:
        raise AaaError("bad_manifest", f"{MANIFEST} is not valid: {error}") from error
    for entry in entries:
        if not entry.id.replace("_", "").isalnum() or not entry.maps:
            raise AaaError("bad_manifest", f"{MANIFEST}: bad id or empty maps in {entry}")
        if entry.resolution not in RESOLUTIONS or entry.format not in FORMATS:
            raise AaaError("bad_manifest", f"{MANIFEST}: {entry.id} wants {entry.resolution} {entry.format}")
    return entries


def missing(project: Path) -> list[str]:
    """Ids whose files are not all in the project yet, or were fetched for other maps, resolution or format than the
    manifest asks for now (cheap: no network)."""
    out = []
    for entry in read_manifest(project):
        folder = project / TARGET / entry.id
        if not (folder / "info.json").is_file():
            out.append(entry.id)
            continue
        info = json.loads((folder / "info.json").read_text(encoding="utf-8"))
        files = info.get("files", {})
        # Folders fetched before resolution and format were recorded are taken as they are.
        changed = (
            set(files.values()) != set(entry.maps)
            or info.get("resolution", entry.resolution) != entry.resolution
            or info.get("format", entry.format) != entry.format
        )
        if changed or any(not (folder / name).is_file() for name in files):
            out.append(entry.id)
    return out


class AssetLibrary:
    def __init__(self, settings: Settings) -> None:
        self.settings = settings

    def fetch(self) -> dict[str, Any]:
        project = self.settings.require_project()
        entries = read_manifest(project)
        fetched: list[dict[str, Any]] = []
        for entry in entries:
            fetched.append(self._fetch_one(project, entry))
        if entries:
            self._write_credits(project, fetched)
        return {
            "ok": True,
            "assets": fetched,
            "downloaded": sum(item["downloaded"] for item in fetched),
            "folder": str(project / TARGET),
        }

    def _fetch_one(self, project: Path, entry: Entry) -> dict[str, Any]:
        info = _get_json(f"{API}/info/{entry.id}")
        files = _get_json(f"{API}/files/{entry.id}")
        folder = project / TARGET / entry.id
        folder.mkdir(parents=True, exist_ok=True)
        written: dict[str, str] = {}
        downloaded = 0
        for kind in entry.maps:
            # A model ("gltf") is a .gltf plus the files it includes (buffers, textures) at relative paths.
            fmt = "gltf" if kind == "gltf" else entry.format
            try:
                spec = files[kind][entry.resolution][fmt]
            except KeyError as error:
                raise AaaError(
                    "not_found", f"Poly Haven has no {kind} {entry.resolution} {fmt} for {entry.id}."
                ) from error
            parts = [(str(spec["url"]).rsplit("/", 1)[-1], spec)]
            parts += [(str(relative), include) for relative, include in spec.get("include", {}).items()]
            for name, part in parts:
                # anchor, not is_absolute(): on Windows "/etc/passwd" is not absolute but lands on the drive root.
                if (
                    Path(name).anchor
                    or ".." in Path(name).parts
                    or ":" in name  # an NTFS stream ("x.png:hidden") on Windows; never in a Poly Haven file name
                    or not (folder / name).resolve().is_relative_to(folder.resolve())
                ):
                    raise AaaError("bad_source", f"Unsafe path {name!r} in {entry.id}.")
                downloaded += self._place(entry.id, folder, name, str(part["url"]), str(part["md5"]))
                written[name] = kind
        record = {
            "id": entry.id,
            "name": info.get("name", entry.id),
            "authors": info.get("authors", {}),
            "dimensions_mm": info.get("dimensions"),
            "license": "CC0 1.0",
            "source": f"https://polyhaven.com/a/{entry.id}",
            "resolution": entry.resolution,
            "format": entry.format,
            "files": written,
        }
        (folder / "info.json").write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
        return {"id": entry.id, "files": sorted(written), "downloaded": downloaded}

    @staticmethod
    def _place(asset: str, folder: Path, name: str, url: str, md5: str) -> int:
        """Puts one file at folder/name from the cache, downloading it first if needed. Returns 1 if it
        downloaded."""
        if not url.startswith("https://dl.polyhaven.org/"):
            raise AaaError("bad_source", f"Unexpected download host for {asset}: {url}")
        cached = cache_dir() / asset / name
        fetched = 0
        if not (cached.is_file() and _md5(cached) == md5):
            cached.parent.mkdir(parents=True, exist_ok=True)
            _download(url, cached)
            fetched = 1
            if _md5(cached) != md5:
                cached.unlink()
                raise AaaError("checksum_mismatch", f"{name} does not match Poly Haven's MD5.")
        destination = folder / name
        if not (destination.is_file() and _md5(destination) == md5):
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(cached, destination)
        return fetched

    @staticmethod
    def _write_credits(project: Path, fetched: list[dict[str, Any]]) -> None:
        lines = ["# Poly Haven assets (CC0 1.0)", "", "Written by `aaa assets fetch` from aaa_assets.json.", ""]
        for item in fetched:
            info = json.loads((project / TARGET / item["id"] / "info.json").read_text(encoding="utf-8"))
            people = ", ".join(f"{name} ({role})" for name, role in info["authors"].items())
            lines.append(f"- {info['name']}: {people}. {info['source']}")
        (project / TARGET / "CREDITS.md").write_text("\n".join(lines) + "\n", encoding="utf-8")


def _get_json(url: str) -> Any:
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return json.loads(response.read())
    except (urllib.error.URLError, TimeoutError, ValueError) as error:
        raise AaaError("network", f"Cannot read {url}: {error}") from error


def _download(url: str, out: Path) -> None:
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    partial = out.with_suffix(out.suffix + ".part")
    try:
        with urllib.request.urlopen(request, timeout=300) as response, partial.open("wb") as sink:
            shutil.copyfileobj(response, sink)
        partial.replace(out)
    except (urllib.error.URLError, OSError) as error:  # TimeoutError is an OSError
        raise AaaError("network", f"Cannot download {url}: {error}") from error
    finally:
        partial.unlink(missing_ok=True)


def _md5(path: Path) -> str:
    digest = hashlib.md5(usedforsecurity=False)
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()
