"""The import writes the same textures with and without a renderer (#532)."""

from __future__ import annotations

import hashlib
import re
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform import process
from aaa_platform.config import Settings

GAME = Path(__file__).resolve().parents[1] / "game"
SCANS = GAME / "assets" / "polyhaven" / "brown_mud_dry"
GPU_ENCODER = "textures/vram_compression/compress_with_gpu"


def _project(folder: Path, gpu_encoder: str) -> Path:
    """A project with a colour, a normal and an HDR map, imported as aaa/game imports its own."""
    folder.mkdir()
    (folder / "project.godot").write_text(f"config_version=5\n\n[rendering]\n\n{gpu_encoder}\n", encoding="utf-8")
    noise = np.random.default_rng(532).integers(64, 192, (64, 64, 4), dtype=np.uint8)
    for kind in ("diff", "nor_gl"):
        Image.fromarray(noise[..., :3]).save(folder / f"{kind}.png")
        settings = (SCANS / f"brown_mud_dry_{kind}_2k.jpg.import").read_text(encoding="utf-8")
        params = settings[settings.index("[params]") :]
        (folder / f"{kind}.png.import").write_text(f'[remap]\n\nimporter="texture"\n\n{params}', encoding="utf-8")
    header = b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 64 +X 64\n"
    (folder / "light.hdr").write_bytes(header + noise.tobytes())
    (folder / "light.hdr.import").write_text(
        '[remap]\n\nimporter="texture"\n\n[params]\n\ncompress/mode=2\nmipmaps/generate=true\n', encoding="utf-8"
    )
    return folder


def _import(settings: Settings, project: Path, *, drawn: bool) -> dict[str, str]:
    """The imported textures of a fresh import, as hashes by full name: a source can have one per format."""
    command = [*process.display_prefix(settings.display)] if drawn else []
    command += [str(settings.require_godot()), *(["--audio-driver", "Dummy"] if drawn else ["--headless"])]
    result = process.run(
        [*command, "--path", str(project), "--import"],
        timeout=120,
        log=project / "import.log",
        offscreen=settings.offscreen and drawn,
    )
    assert result.returncode == 0, result.output
    files = {
        path.name: hashlib.sha256(path.read_bytes()).hexdigest()
        for path in (project / ".godot" / "imported").glob("*.ctex")
    }
    assert {name.split(".")[0] for name in files} == {"diff", "nor_gl", "light"}, files
    return files


@pytest.mark.godot
@pytest.mark.render
def test_an_import_writes_the_same_files_with_and_without_a_renderer(settings: Settings, tmp_path: Path) -> None:
    line = re.search(rf"^{GPU_ENCODER}=.*$", (GAME / "project.godot").read_text(encoding="utf-8"), re.MULTILINE)
    assert line, "the project must say which encoder it uses"
    headless = _import(settings, _project(tmp_path / "headless", line[0]), drawn=False)
    assert _import(settings, _project(tmp_path / "drawn", line[0]), drawn=True) == headless
    # With Godot's default the encoder depends on the renderer: without this, the check above could not fail.
    other = _import(settings, _project(tmp_path / "default", f"{GPU_ENCODER}=true"), drawn=True)
    assert set(other) == set(headless)
    same = {name.split(".")[0] for name in headless if other[name] == headless[name]}
    assert same.isdisjoint({"nor_gl", "light"})
