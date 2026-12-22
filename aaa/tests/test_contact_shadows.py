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
