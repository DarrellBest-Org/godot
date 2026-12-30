"""How many people made by build_body.py fit into a frame, and how visible it is when one changes its level."""

from __future__ import annotations

import dataclasses
import json
import shutil
from collections.abc import Callable
from pathlib import Path
from typing import Any

from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError

SCRIPT = "res://addons/aaa_character/body_crowd.gd"
FILES = (".glb", ".jpg", ".png", ".json", ".import")


def project(settings: Settings, bodies: list[Path], folder: Path) -> tuple[Settings, list[str]]:
    """A small project of its own, with the add-on and the bodies in it, as a game would have them."""
    here = folder / "project"
    if here.exists():
        shutil.rmtree(here)
    shutil.copytree(settings.root / "game" / "addons" / "aaa_character", here / "addons" / "aaa_character")
    (here / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="body bench"\n')
    names = []
    for number, body in enumerate(bodies):
        if not (body / "body.json").is_file():
            raise AaaError("not_found", f"no body.json in {body}; build_body.py makes one.")
        name = f"{number}_{body.name}"
        (here / "people" / name).mkdir(parents=True)
        for file in sorted(body.iterdir()):
            if file.suffix in FILES:
                shutil.copy2(file, here / "people" / name / file.name)
        names.append(f"res://people/{name}")
    return dataclasses.replace(settings, project=here), names


def jump(found: dict[str, Any], ssim: Callable[[list[Path]], tuple[list[float], Any]]) -> dict[str, Any]:
    """What a change of level adds: the SSIM of two pictures a centimetre apart, less when the level changes in between
    (``switch_drop``, as in ``aaa lod-pop``). ``person`` is the same for the part of the picture that the person fills.
    ``steady`` is the SSIM without a change."""
    shots = [Path(shot) for shot in found["pictures"]]
    crops = []
    for shot in shots:
        crop = shot.with_name(f"person_{shot.name}")
        Image.open(shot).convert("RGB").crop(tuple(found["box"])).save(crop)
        crops.append(crop)
    out = {key: found[key] for key in ("body", "from", "to", "metres")}
    for name, files in (("", shots), ("person_", crops)):
        moved = float(ssim([files[0], files[1]])[0][0])
        changed = float(ssim([files[0], files[2]])[0][0])
        out |= {f"{name}steady": round(moved, 5), f"{name}switch_drop": round(max(0.0, moved - changed), 5)}
    return out


def bench(
    settings: Settings,
    run: Callable[[Settings, str, list[str]], list[str]],
    ssim: Callable[[list[Path]], tuple[list[float], Any]],
    bodies: list[Path],
    folder: Path,
    counts: list[int],
    seconds: float,
    size: tuple[int, int],
    jumps: bool,
) -> dict[str, Any]:
    if not bodies or min(counts, default=0) < 1 or seconds <= 0 or min(size) < 64:
        raise AaaError("bad_request", "needs a body, counts of 1 or more, seconds above 0 and a size of 64 or more.")
    folder.mkdir(parents=True, exist_ok=True)
    here, names = project(settings, bodies, folder)
    how = json.dumps({"counts": counts, "seconds": seconds, "size": size, "jumps": jumps})
    lines = run(here, SCRIPT, [str(folder), how, *names])

    def told(mark: str) -> list[dict[str, Any]]:
        return [json.loads(line[len(mark) :]) for line in lines if line.startswith(mark)]

    crowds = told("BUILD CROWD ")
    if not crowds:
        raise AaaError("body_bench_failed", "body_crowd.gd measured nothing.", tail=lines[-20:])
    gpu = crowds[0]["gpu"]
    changes = [jump(found, ssim) for found in told("BUILD JUMP ")]
    report = {
        "ok": True,
        "gpu": gpu,
        "software": "llvmpipe" in gpu.lower(),  # then its times say nothing about any graphics card
        "crowds": crowds,
        "jumps": changes,
        "worst_switch_drop": max((change["person_switch_drop"] for change in changes), default=None),
        "folder": str(folder),
    }
    (folder / "body_bench.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report
