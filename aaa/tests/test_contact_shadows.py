"""AaaContactShadows (addons/aaa_render/contact_shadows.gd) and AaaShadowTuning on the contact test scene
(slices/contact): a box, a stair of thin slats, a pile of stones and a capsule on two feet, under a low sun with the
pool's shadow settings, seen from 11.8 m (the sun's third cascade) unless a case is named near. The truth is the same
view with a 16384 shadow map fitted to it."""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

LUMINANCE = (0.2126, 0.7152, 0.0722)


def _linear(frame: np.ndarray) -> np.ndarray:
    srgb = frame / 255.0
    linear = np.where(srgb <= 0.04045, srgb / 12.92, ((srgb + 0.055) / 1.055) ** 2.4)
    return np.asarray(linear @ np.array(LUMINANCE))


def _grown(mask: np.ndarray, pixels: int) -> np.ndarray:
    """The mask and everything within `pixels` rows and columns of it."""
    padded = np.pad(mask, pixels)
    windows = np.lib.stride_tricks.sliding_window_view(padded, (2 * pixels + 1, 2 * pixels + 1))
    return np.asarray(windows.any(axis=(2, 3)))


def _work_per_pixel(counts: dict[str, int], size: list[int]) -> dict[str, float]:
    pixels = size[0] * size[1]
    reads = sum(count for name, count in counts.items() if name.endswith("_reads"))
    return {
        "rays": round(counts["marched"] / pixels, 4),
        "steps": round(counts["steps"] / pixels, 3),
        "reads": round(reads / pixels, 3),
    }


@pytest.mark.godot
@pytest.mark.render
def test_contact_shadows(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://slices/contact/contact_check.gd", [str(tmp_path)], rendered=True)["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD CONTACT "))[len("BUILD CONTACT ") :])
    frames = {
        Path(name).stem: np.asarray(Image.open(tmp_path / name).convert("RGB"), np.float64) for name in report["files"]
    }
    patches = {
        distance: {name: (slice(y, y + h), slice(x, x + w)) for name, (x, y, w, h) in found.items()}
        for distance, found in report["patches"].items()
    }

    # Strength 0: the frame is untouched, bit for bit.
    assert np.array_equal(frames["zero"], frames["off"])
    # Nothing to cast a shadow: an empty floor, seen at a low angle, never shades itself, with or without MSAA.
    assert np.array_equal(frames["bare_on"], frames["bare_off"])
    assert np.array_equal(frames["bare_msaa_on"], frames["bare_msaa_off"])

    # What the effect leaves out (`cull`) changes nothing: the frame is that of a march from every pixel,
    # but for a level of rounding.
    for case, every in (
        ("on", "every_pixel"),
        ("near_on", "near_every_pixel"),
        ("msaa_on", "msaa_every_pixel"),
        ("omni_on", "omni_every_pixel"),
        ("wide_blur", "wide_blur_every_pixel"),
    ):
        assert np.abs(frames[case] - frames[every]).max() <= 1, case
    # A viewport that grows gets buffers that fit it.
    assert np.array_equal(frames["grown"], frames["on"])

    # And saves nearly all of the work: rays sent, points along them, and reads of textures and tiles for each pixel.
    work = {name: _work_per_pixel(counts, size=report["size"]) for name, counts in report["work"].items()}
    print(json.dumps({"work_per_pixel": work}))
    for case, every in (("on", "every_pixel"), ("near_on", "near_every_pixel")):
        assert work[case]["rays"] < 0.15 * work[every]["rays"], case
        assert work[case]["steps"] < 0.15 * work[every]["steps"], case
        assert work[case]["reads"] < 0.2 * work[every]["reads"], case
    assert work["on"]["reads"] < 4.5
    assert work["msaa_on"]["reads"] < 5.5
    # An empty floor costs a look at each tile and nothing else.
    assert work["bare_on"]["rays"] == 0.0 and work["bare_on"]["reads"] < 1.0
    # The cheaper settings are cheaper in what they are meant to be.
    assert work["medium"]["steps"] < 0.7 * work["on"]["steps"]
    assert work["half"]["rays"] < 0.3 * work["on"]["rays"]
    assert work["half"]["reads"] < 0.75 * work["on"]["reads"]
    assert work["low_quality"]["steps"] < 0.2 * work["on"]["steps"]

    # The presets set three properties and are read back; any other value reads CUSTOM; a scene saves only the three.
    quality = report["quality"]
    assert quality["presets"] == {"1": [1, 12, 0.5, 1], "2": [2, 16, 1, 1], "3": [3, 24, 1, 1]}
    assert quality["default"] == 3 and quality["custom"] == 0 and quality["stored"] == 0

    light = {name: _linear(frame) for name, frame in frames.items()}
    for case in ("", "near_", "msaa_", "low_", "omni_", "spot_"):
        # It only takes light away, and open floor in full light keeps all of it.
        assert (frames[case + "on"] <= frames[case + "off"]).all(), case
        near = "near" if case == "near_" else "far"
        assert np.array_equal(frames[case + "on"][patches[near]["open"]], frames[case + "off"][patches[near]["open"]])
        # Under the slats' lips it does take light.
        slats = patches[near]["slats"]
        assert light[case + "on"][slats].mean() < light[case + "off"][slats].mean() - 0.005, case

    # Against the truth: what the coarse shadow map leaves lit under a 2 cm lip is mostly gone, and what the effect
    # adds is where the truth has shadow (or within 2 pixels of it), not a halo round the props.
    errors = {}
    for case, truth, near in (
        ("", "reference", "far"),
        ("low_", "reference", "far"),
        ("near_", "near_reference", "near"),
    ):
        for name, patch in patches[near].items():
            before = float(np.abs(light[case + "off"][patch] - light[truth][patch]).mean())
            after = float(np.abs(light[case + "on"][patch] - light[truth][patch]).mean())
            errors[f"{case}{name}"] = [round(before, 4), round(after, 4)]
    print(json.dumps({"mean_error_before_after": errors}))
    assert errors["slats"][1] < 0.5 * errors["slats"][0]
    assert errors["stones"][1] < errors["stones"][0]
    assert errors["low_slats"][1] < 0.7 * errors["low_slats"][0]
    # The other patches must not get worse by more than the 8-bit steps of a few edge pixels.
    assert all(after <= before + 0.002 for before, after in errors.values()), errors

    # What the cheaper settings lose. Half resolution misses more than 5% (it is not the default for that): held here to
    # what it is, and to being better than no effect under the lips.
    def slats(case: str) -> float:
        patch = patches["far"]["slats"]
        return float(np.abs(light[case][patch] - light["reference"][patch]).mean())

    cheaper = {case: round(slats(case), 4) for case in ("off", "on", "medium", "half", "low_quality")}
    print(json.dumps({"slats_error": cheaper}))
    assert cheaper["medium"] < 1.25 * cheaper["on"]
    assert cheaper["half"] < 1.65 * cheaper["on"] and cheaper["half"] < 0.75 * cheaper["off"]
    assert cheaper["low_quality"] < 0.85 * cheaper["off"]
    for case in ("medium", "half", "low_quality"):
        assert (frames[case] <= frames["off"]).all(), case
        assert np.array_equal(frames[case][patches["far"]["open"]], frames["off"][patches["far"]["open"]]), case

    taken = light["off"] - light["on"] > 0.02
    shaded = light["shade"] + 0.02 >= light["reference"]
    stray = taken & ~_grown(shaded, 2)
    print(json.dumps({"pixels_shaded": int(taken.sum()), "stray": int(stray.sum())}))
    assert taken.sum() > 500
    assert stray.sum() <= 0.01 * taken.sum()

    # What it takes away is the sun alone, and once: where it acts the frame stays as bright as one with no sun at all.
    # (Taking the light from pixels the shadow map had already half shaded left 465 pixels darker than that.)
    darker = int((taken & (light["on"] < light["shade"] - 0.01)).sum())
    print(json.dumps({"darker_than_no_sun": darker}))
    assert darker <= 0.02 * taken.sum()

    # AaaShadowTuning, without the effect: closer to the truth at every prop, and no acne on the open floor.
    def error(case: str, name: str) -> float:
        patch = patches["far"][name]
        return float(np.abs(light[case][patch] - light["reference"][patch]).mean())

    tuned = {
        name: [round(error(case, name), 4) for case in ("off", "tight_off", "tight_on")] for name in patches["far"]
    }
    print(json.dumps({"mean_error_authored_tight_tight_and_effect": tuned}))
    assert tuned["slats"][1] < 0.6 * tuned["slats"][0]
    assert tuned["stones"][1] < tuned["stones"][0] and tuned["feet"][1] < tuned["feet"][0]
    assert tuned["open"][1] <= 0.001
