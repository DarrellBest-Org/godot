"""glass_surface.gdshader (addons/aaa_render): what a pane does to the picture behind it, measured in linear light on
glass_check.gd's frames and compared with Snell, Beer-Lambert and Fresnel, and with Cycles.

Most shots are orthographic, 256 pixels a metre, over a square with a sine across it: every pixel then meets a turned
pane at the same angle and the picture's shift is the sine's phase, good to a few hundredths of a pixel."""

from __future__ import annotations

import json
import math
import os
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import process
from aaa_platform.blender import Blender
from aaa_platform.config import Settings
from aaa_platform.service import Platform

SIZE = 256
METRES = 1.0
WAVE = 0.25  # metres
CHECK = "res://addons/aaa_render/glass_check.gd"
DOLLY_CHECK = "res://addons/aaa_render/glass_dolly_check.gd"
REFERENCE = Path(__file__).resolve().parents[1] / "blender" / "glass_reference.py"
CLEAR: dict[str, Any] = {"ior": 1.5, "thickness": 0.0, "absorption_color": [1.0, 1.0, 1.0], "absorption_distance": 0.1}


def _srgb(linear: np.ndarray) -> np.ndarray:
    curve = np.where(linear <= 0.0031308, linear * 12.92, 1.055 * np.clip(linear, 0, 1) ** (1 / 2.4) - 0.055)
    return np.round(curve * 255).astype(np.uint8)


def _picture(path: Path, linear: np.ndarray) -> str:
    Image.fromarray(_srgb(np.broadcast_to(linear, (*linear.shape[:2], 3)))).save(path)
    return str(path)


def _render(settings: Settings, folder: Path, shots: list[dict[str, Any]], size: int = SIZE) -> dict[str, np.ndarray]:
    config = folder / "shots.json"
    config.write_text(json.dumps({"size": [size, size], "shots": shots}))
    lines = Platform(settings).build(CHECK, [str(folder), str(config)], rendered=True)["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD GLASS "))[len("BUILD GLASS ") :])
    assert report["files"] == [shot["name"] for shot in shots]
    return _read(folder, report["files"], size)


def _read(folder: Path, names: list[str], size: int) -> dict[str, np.ndarray]:
    return {n: np.fromfile(folder / f"{n}.f32", np.float32).reshape(size, size, 3).astype(np.float64) for n in names}


def _shot(name: str, backdrop: str | None, *panes: dict[str, Any], **more: Any) -> dict[str, Any]:
    shot = {"name": name, "ortho": METRES, "panes": list(panes), **more}
    return shot if backdrop is None else {**shot, "backdrop": backdrop, "backdrop_size": 4.0}


def _pane(yaw: float = 0.0, z: float = 0.5, kind: str = "glass", **params: Any) -> dict[str, Any]:
    return {"kind": kind, "z": z, "yaw": yaw, "size": 6.0, "params": {**CLEAR, **params}}


def _sine(folder: Path) -> str:
    x = (np.arange(4096) + 0.5) / 4096 * 4.0 - 2.0
    return _picture(folder / "sine.png", np.tile((0.5 + 0.4 * np.sin(2 * np.pi * x / WAVE))[None, :, None], (8, 1, 1)))


def _phase(channel: np.ndarray) -> tuple[float, float]:
    """The sine's shift to the right in pixels, and its amplitude, by projection on whole waves."""
    middle = slice(SIZE // 4, 3 * SIZE // 4)  # two waves, clear of the frame's edge, past which there is no picture
    row = channel[middle, middle].mean(axis=0)
    x = ((np.arange(SIZE) + 0.5) / SIZE * METRES - METRES / 2)[middle]
    wave = (row * np.exp(-2j * np.pi * x / WAVE)).mean() * 2
    return -(np.angle(wave) + np.pi / 2) / (2 * np.pi) * WAVE * SIZE / METRES, abs(wave)


def _slab_shift(yaw: float, thickness: float, ior: float) -> float:
    """Pixels a parallel slab moves the picture sideways (Snell)."""
    a = math.radians(yaw)
    inside = math.asin(math.sin(a) / ior)
    return thickness * math.sin(a - inside) / math.cos(inside) * SIZE / METRES


def _fresnel(yaw: float, ior: float) -> float:
    a = math.radians(yaw)
    b = math.asin(math.sin(a) / ior)
    s = (math.cos(a) - ior * math.cos(b)) / (math.cos(a) + ior * math.cos(b))
    p = (ior * math.cos(a) - math.cos(b)) / (ior * math.cos(a) + math.cos(b))
    return (s * s + p * p) / 2


@pytest.mark.godot
@pytest.mark.render
def test_refraction_shift_follows_snell(settings: Settings, tmp_path: Path) -> None:
    sine = _sine(tmp_path)
    cases = [(45.0, t, 1.5) for t in (0.02, 0.05, 0.1, 0.2)] + [(45.0, 0.1, n) for n in (1.2, 1.33, 1.8)]
    cases += [(yaw, 0.1, 1.5) for yaw in (0.0, 20.0, 65.0, -45.0)]
    shots = [_shot("bare", sine)]
    # 1 m in front, so the pane turned by 65 degrees stays between the camera and the picture.
    shots += [_shot(f"c{i}", sine, _pane(y, 1.0, thickness=t, ior=n)) for i, (y, t, n) in enumerate(cases)]
    frames = _render(settings, tmp_path, shots)
    start = _phase(frames["bare"][..., 1])[0]
    rows = []
    for i, (yaw, thickness, ior) in enumerate(cases):
        wave = WAVE * SIZE / METRES
        measured = (_phase(frames[f"c{i}"][..., 1])[0] - start + wave / 2) % wave - wave / 2
        rows.append([yaw, thickness, ior, round(measured, 3), round(_slab_shift(yaw, thickness, ior), 3)])
    print(json.dumps({"yaw_thickness_ior_measured_px_snell_px": rows}))
    for *_, measured, expected in rows:
        # The pane is turned about the vertical; which way the picture moves follows the turn's sign.
        assert abs(abs(measured) - abs(expected)) <= 0.05 + 0.01 * abs(expected), rows
    assert rows[2][3] * rows[-1][3] < 0, "turning the pane the other way moves the picture the other way"
    by_thickness = [abs(r[3]) for r in rows[:4]]
    assert by_thickness == sorted(by_thickness) and by_thickness[-1] > 9 * by_thickness[0]


@pytest.mark.godot
@pytest.mark.render
def test_dispersion_splits_the_channels(settings: Settings, tmp_path: Path) -> None:
    sine = _sine(tmp_path)
    shots = [_shot("bare", sine)]
    shots += [_shot(f"d{d}", sine, _pane(60.0, thickness=0.2, dispersion=d)) for d in (0.0, 0.5, 2.0)]
    frames = _render(settings, tmp_path, shots)
    split = {}
    for d in (0.0, 0.5, 2.0):
        red, _, blue = (_phase(frames[f"d{d}"][..., c])[0] for c in range(3))
        half = 0.5 * 0.025 * d
        expected = abs(_slab_shift(60.0, 0.2, 1.5 + half) - _slab_shift(60.0, 0.2, 1.5 - half))
        split[d] = (abs(blue - red), expected)
    print(json.dumps({"dispersion_split_px_expected_px": split}))
    for measured, expected in split.values():
        assert abs(measured - expected) <= 0.05 + 0.03 * expected, split
    assert split[2.0][0] > 0.5


@pytest.mark.godot
@pytest.mark.render
def test_absorption_follows_beer_lambert(settings: Settings, tmp_path: Path) -> None:
    white = _picture(tmp_path / "white.png", np.ones((8, 8, 1)))
    colour = np.array([0.3, 0.8, 0.5])
    cases = [(0.0, 0.025), (0.0, 0.05), (0.0, 0.1), (0.0, 0.2), (55.0, 0.1)]
    shots = [
        _shot(f"t{i}", white, _pane(yaw, thickness=t, absorption_color=colour.tolist()))
        for i, (yaw, t) in enumerate(cases)
    ]
    frames = _render(settings, tmp_path, shots)
    rows = []
    for i, (yaw, thickness) in enumerate(cases):
        seen = frames[f"t{i}"][SIZE // 2, SIZE // 2]
        path = thickness / math.cos(math.asin(math.sin(math.radians(yaw)) / 1.5))
        inner = colour ** (path / 0.1)
        f = _fresnel(yaw, 1.5)
        expected = (1 - f) ** 2 * inner / (1 - (f * inner) ** 2)
        rows.append([yaw, thickness, seen.round(4).tolist(), expected.round(4).tolist()])
        assert np.allclose(seen, expected, atol=0.004), rows
        assert abs(math.log(seen[0] / seen[1]) / math.log(inner[0] / inner[1]) - 1) < 0.02, rows
    print(json.dumps({"yaw_thickness_seen_expected": rows}))


@pytest.mark.godot
@pytest.mark.render
def test_roughness_blurs(settings: Settings, tmp_path: Path) -> None:
    """The blur by its standard deviation s on the sine: a Gaussian turns an amplitude A into
    A exp(-(2 pi s / wave)^2 / 2),
    here 0.5 m behind the pane. It grows with roughness squared and with the distance to the picture."""
    sine = _sine(tmp_path)
    cases = [(0.0, 0.5), (0.2, 0.5), (0.3, 0.5), (0.4, 0.5), (0.3, 0.25), (0.3, 1.0)]
    shots = [_shot(f"r{i}", sine, _pane(z=z, roughness=r)) for i, (r, z) in enumerate(cases)]
    # Again with multisampling, where the depth and the screen copy are resolved first (4x: llvmpipe has no 2x).
    shots.append(_shot("msaa", sine, _pane(roughness=0.3), msaa=2))
    frames = _render(settings, tmp_path, shots)
    assert np.abs(frames["msaa"] - frames["r2"]).max() < 0.002
    sharp = _phase(frames["r0"][..., 1])[1]
    rows = []
    for i, (rough, z) in enumerate(cases):
        amplitude = _phase(frames[f"r{i}"][..., 1])[1]
        wave = WAVE * SIZE / METRES
        sigma = wave / (2 * np.pi) * math.sqrt(max(-2 * math.log(amplitude / sharp), 0.0))
        rows.append([rough, z, round(sigma, 2), round(0.5 * rough**2 / 1.177 * z * SIZE / METRES, 2)])
    print(json.dumps({"roughness_distance_sigma_px_model_px": rows}))
    assert [r[2] for r in rows[:4]] == sorted(r[2] for r in rows[:4])
    for _, _, measured, expected in rows[1:]:
        assert abs(measured - expected) <= 0.12 * expected + 0.1, rows


@pytest.mark.godot
@pytest.mark.render
def test_reflection_rises_to_grazing(settings: Settings, tmp_path: Path) -> None:
    """A pane before black under an even sky of 1: the frame is the pane's reflectance, two faces and their bounces."""
    black = _picture(tmp_path / "black.png", np.zeros((8, 8, 1)))
    yaws = (0.0, 30.0, 45.0, 60.0, 70.0, 80.0)
    shots = [_shot(f"y{y:.0f}", black, _pane(y), sky=[1.0, 1.0, 1.0]) for y in yaws]
    frames = _render(settings, tmp_path, shots)
    rows = []
    for yaw in yaws:
        f = _fresnel(yaw, 1.5)
        rows.append(
            [yaw, round(float(frames[f"y{yaw:.0f}"][SIZE // 2, SIZE // 2].mean()), 4), round(2 * f / (1 + f), 4)]
        )
    print(json.dumps({"yaw_reflectance_expected": rows}))
    seen = [r[1] for r in rows]
    assert seen == sorted(seen) and seen[-1] > 5 * seen[0]
    for _, measured, expected in rows:
        assert abs(measured - expected) <= 0.02 + 0.05 * expected, rows


@pytest.mark.godot
@pytest.mark.render
def test_zeroed_is_plain_alpha_and_plain_variant_agrees(settings: Settings, tmp_path: Path) -> None:
    """With ior 1 and nothing else on, the pane is Godot's own alpha blending; and with screen reads off
    (glass_surface_plain) a thin grey pane looks as it does with them on, dirt and reflection included."""
    sine = _sine(tmp_path)
    grey = {"absorption_color": [0.6, 0.6, 0.6], "thickness": 0.1}
    dirty = {**grey, "thickness": 0.001, "dust": 0.6, "streaks": 0.8, "cracks": 1.0}
    sky = {"sky": [0.3, 0.4, 0.6]}
    frames = _render(settings, tmp_path, [
        _shot("bare", sine),
        _shot("nothing", sine, _pane(30.0, ior=1.0)),
        _shot("glass", sine, _pane(ior=1.0, **grey)),
        _shot("alpha", sine, _pane(kind="alpha", alpha=0.4)),
        _shot("full", sine, _pane(**dirty), **sky),
        _shot("plain", sine, _pane(kind="plain", **dirty), **sky),
        _shot("switched", sine, _pane(**dirty), screen_reads=False, **sky),
    ])  # fmt: skip
    worst = {
        "nothing_vs_bare": float(np.abs(frames["nothing"] - frames["bare"]).max()),
        "glass_vs_alpha": float(np.abs(frames["glass"] - frames["alpha"]).max()),
        "full_vs_plain": float(np.abs(frames["full"] - frames["plain"]).max()),
    }
    print(json.dumps(worst))
    assert worst["nothing_vs_bare"] < 0.002 and worst["glass_vs_alpha"] < 0.004, worst
    assert worst["full_vs_plain"] < 0.01, worst
    assert np.array_equal(frames["switched"], frames["plain"]), "AaaGlass.set_screen_reads swaps the shader"
    assert np.abs(frames["full"] - frames["bare"]).mean() > 0.03, "the dirt shows"


@pytest.mark.godot
@pytest.mark.render
def test_overlapping_panes(settings: Settings, tmp_path: Path) -> None:
    """Two turned panes: the picture moves by both shifts, once each, and both tints stay, whichever way they are
    listed. The pane behind is not lost, as it is when a refracting pane just draws the screen copy."""
    sine = _sine(tmp_path)
    white = _picture(tmp_path / "white.png", np.ones((8, 8, 1)))
    back = _pane(45.0, z=0.4, thickness=0.03, absorption_color=[0.7, 0.8, 0.9])
    front = _pane(45.0, z=1.0, thickness=0.05, absorption_color=[0.9, 0.8, 0.7])
    deep_green = _pane(z=0.4, thickness=0.1, absorption_color=[0.27, 0.61, 0.27])
    deep_amber = _pane(z=1.0, thickness=0.1, absorption_color=[0.89, 0.34, 0.03])
    frames = _render(settings, tmp_path, [
        _shot("bare", sine),
        _shot("back", sine, back),
        _shot("front", sine, front),
        _shot("both", sine, back, front),
        _shot("swapped", sine, front, back),
        _shot("white_back", white, back),
        _shot("white_front", white, front),
        _shot("white_both", white, back, front),
        _shot("deep_back", white, deep_green),
        _shot("deep_front", white, deep_amber),
        _shot("deep_both", white, deep_green, deep_amber),
    ])  # fmt: skip
    start = _phase(frames["bare"][..., 1])[0]
    shift = {n: _phase(frames[n][..., 1])[0] - start for n in ("back", "front", "both")}
    tint = {n: frames[f"white_{n}"][SIZE // 2, SIZE // 2] for n in ("back", "front", "both")}
    product = tint["back"] * tint["front"]
    print(json.dumps({"shift_px": shift, "both_tint": tint["both"].tolist(), "product": product.tolist()}))
    # One opacity cannot carry two deep colours: printed, not held to a number.
    deep = {n: frames[f"deep_{n}"][SIZE // 2, SIZE // 2] for n in ("back", "front", "both")}
    print(json.dumps({"deep_both": deep["both"].tolist(), "deep_product": (deep["back"] * deep["front"]).tolist()}))
    assert np.array_equal(frames["both"], frames["swapped"]), "sorted by depth, not by order in the scene"
    assert abs(shift["both"] - shift["back"] - shift["front"]) <= 0.1 * abs(shift["both"])
    assert np.abs(tint["both"] - product).max() < 0.03


DOLLY_SIZE = (320, 180)
DOLLY_FRAMES = 30
#: A pop is a change of more than this many 8-bit sRGB levels in any pixel, from a new drawing order alone.
POP_LEVELS = 2


def _layers(gap: float, yaw: float = 0.0) -> list[dict[str, Any]]:
    """50 clear tinted panes, 0.9 m square: five layers `gap` metres apart, each two rows of five, every other layer
    set half a pane sideways so that each pane overlaps its neighbours in front and behind. Neighbours in a row turn by
    `yaw` degrees in opposite directions."""
    tints = [[0.55, 0.9, 0.7], [0.9, 0.7, 0.5], [0.6, 0.75, 0.95], [0.85, 0.85, 0.85], [0.9, 0.6, 0.65]]
    pitch = 0.95
    panes = []
    for layer in range(5):
        for row in range(2):
            for column in range(5):
                colour = tints[(column + 2 * layer + row) % 5]
                params = {**CLEAR, "thickness": 0.006, "absorption_distance": 0.006, "absorption_color": colour}
                x = (column - 2 + (0.25 if layer % 2 else -0.25)) * pitch
                y = (row - 0.5) * pitch
                turn = yaw if (row + column) % 2 else -yaw
                place = {"x": x, "y": y, "z": -gap * layer, "yaw": turn, "size": 0.9}
                panes.append({"kind": "glass", **place, "params": params})
    return panes


def _wrong_pairs(panes: list[dict[str, Any]], order: list[int], eye: np.ndarray, toward: np.ndarray) -> int:
    """Rays, of 64 x 36 through the frame, on which a pane is drawn after one that is nearer: the truth by geometry."""
    ahead = toward / np.linalg.norm(toward)
    right = np.cross(ahead, [0.0, 1.0, 0.0])
    right /= np.linalg.norm(right)
    up = np.cross(right, ahead)
    v, u = np.meshgrid(np.linspace(-1, 1, 36), np.linspace(-1, 1, 64), indexing="ij")
    half = math.tan(math.radians(30.0))
    rays = ahead + u[..., None] * half * DOLLY_SIZE[0] / DOLLY_SIZE[1] * right + v[..., None] * half * up
    nearest = np.full(u.shape, np.inf)
    wrong = np.zeros(u.shape, bool)
    for i in order:
        pane = panes[i]
        a = math.radians(pane["yaw"])
        along, normal = np.array([math.cos(a), 0.0, -math.sin(a)]), np.array([math.sin(a), 0.0, math.cos(a)])
        centre = np.array([pane["x"], pane["y"], pane["z"]])
        distance = ((centre - eye) @ normal) / (rays @ normal)
        offset = eye + rays * distance[..., None] - centre
        hit = (np.abs(offset @ along) < 0.45) & (np.abs(offset[..., 1]) < 0.45) & (distance > 0)
        wrong |= hit & (distance > nearest)
        nearest = np.where(hit, np.minimum(nearest, distance), nearest)
    return int(wrong.sum())


def _dolly(settings: Settings, folder: Path, gap: float, yaw: float = 0.0, **extra: Any) -> dict[str, Any]:
    """The camera slides 1.2 m past the panes and 0.3 m nearer in 30 frames (about 1.2 m/s at 30 fps). Returns the
    pops by frame (the largest change in 8-bit levels, and the pixels over POP_LEVELS), and the rays that met panes
    drawn in the wrong order, over all frames."""
    width, height = DOLLY_SIZE
    start, end = [-0.6, 0.15, 3.0], [0.6, 0.15, 2.7]
    panes = _layers(gap, yaw)
    for eye in (start, end):
        for pane in panes:
            reach = (eye[2] - pane["z"]) * math.tan(math.radians(30.0))
            assert abs(pane["x"] - eye[0]) < reach * width / height and abs(pane["y"] - eye[1]) < reach, "in frame"
    config = {
        "size": DOLLY_SIZE,
        "backdrop": _checkers(folder),
        "backdrop_size": 12.0,
        "backdrop_z": -4.0,
        "sky": [0.35, 0.45, 0.6],
        "panes": panes,
        "fov": 60.0,
        "from": start,
        "to": end,
        "frames": DOLLY_FRAMES,
        **extra,
    }
    (folder / "dolly.json").write_text(json.dumps(config))
    lines = Platform(settings).build(DOLLY_CHECK, [str(folder), str(folder / "dolly.json")], rendered=True)["lines"]
    marker = "BUILD GLASSDOLLY "
    report = json.loads(next(line for line in lines if line.startswith(marker))[len(marker) :])
    assert report["panes"] == 50 and report["frames"] == DOLLY_FRAMES

    def read(name: str) -> np.ndarray:
        return np.fromfile(folder / f"{name}.f32", np.float32).reshape(height, width, 3)

    def levels(linear: np.ndarray) -> np.ndarray:
        return _srgb(np.clip(linear, 0, 1)).astype(int)

    pops: dict[int, dict[str, int]] = {}
    for i in range(DOLLY_FRAMES):
        drawn, held = read(f"{i}"), read(f"{i}_held")
        if i in report["changes"]:
            assert np.array_equal(drawn, read(f"{i}_pinned")), f"frame {i}: not the order drawn"
        else:
            assert np.array_equal(drawn, held), f"frame {i}: the order changed unseen"
        change = np.abs(levels(drawn) - levels(held)).max(axis=2)
        if change.max() > POP_LEVELS:
            pops[i] = {"levels": int(change.max()), "pixels": int((change > POP_LEVELS).sum())}
    wrong = 0
    for i, order in enumerate(report["orders"]):
        eye = np.array(start) + (np.array(end) - np.array(start)) * i / (DOLLY_FRAMES - 1)
        toward = np.array(extra["aim"]) - eye if "aim" in extra else np.array([0.0, 0.0, -1.0])
        wrong += _wrong_pairs(panes, order, eye, toward)
    changes = len(report["changes"])
    print(json.dumps({"gap": gap, "yaw": yaw, **extra, "order_changes": changes, "wrong_rays": wrong, "pops": pops}))
    if pops and (keep := os.environ.get("AAA_GLASS_OUT")):
        worst = max(pops, key=lambda i: pops[i]["pixels"])
        drawn, held = levels(read(f"{worst}")), levels(read(f"{worst}_held"))
        sheet = np.concatenate([held, drawn, np.clip(np.abs(drawn - held) * 5, 0, 255)])
        Image.fromarray(sheet.astype(np.uint8)).save(Path(keep) / f"pop_{gap}_held_drawn_change_x5.png")
    return {"changes": report["changes"], "pops": pops, "wrong_rays": wrong}


@pytest.mark.godot
@pytest.mark.render
def test_the_pop_counter_sees_only_a_seeded_swap(settings: Settings, tmp_path: Path) -> None:
    """Layers 0.6 m apart: the order changes along the dolly, but only between panes that do not overlap, so nothing
    may count as a pop until two overlapping panes change places at frame 15."""
    seeded = 15
    result = _dolly(settings, tmp_path, 0.6, swap={"frame": seeded, "panes": [12, 32]})
    assert len(result["changes"]) > 1, "the order must change along the dolly for a zero to mean anything"
    assert list(result["pops"]) == [seeded], result


@pytest.mark.godot
@pytest.mark.render
def test_no_sorting_pops_past_fifty_panes(settings: Settings, tmp_path: Path) -> None:
    """R17's criterion: 0 pops in a 50-pane window test over a dolly, with layers 0.3 m apart. Godot's own sorting
    pops there; AaaGlassSorter must not, and must draw every overlap in its true order (a wrong order that never
    changed would not pop either)."""
    for name in ("godot", "sorter"):
        (tmp_path / name).mkdir()
    plain = _dolly(settings, tmp_path / "godot", 0.3)
    assert plain["pops"] and plain["wrong_rays"], "Godot sorts this right by itself now: is the sorter still needed?"
    result = _dolly(settings, tmp_path / "sorter", 0.3, sorter=True)
    assert not result["pops"] and result["wrong_rays"] == 0, result


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.parametrize("aim", [[0.0, 0.0, -0.6], [0.3, -1.2, -0.6]], ids=["turning", "looking_down"])
def test_no_sorting_pops_past_turned_panes(settings: Settings, tmp_path: Path, aim: list[float]) -> None:
    """Panes at 15 degrees either way, whose own planes cut through their neighbours, and a camera that turns."""
    result = _dolly(settings, tmp_path, 0.3, yaw=15.0, sorter=True, aim=aim)
    assert not result["pops"] and result["wrong_rays"] == 0, result


@pytest.mark.godot
def test_the_sorter_follows_the_scene_and_gives_the_offsets_back(settings: Settings) -> None:
    script = Path(__file__).parent / "gdscripts" / "glass_sorter_life.gd"
    command = [str(settings.require_godot()), "--headless", "--path", str(settings.require_project())]
    run = process.run([*command, "--script", str(script)], timeout=120)
    marker = "BUILD GLASSSORTER "
    assert json.loads(run.lines_with(marker)[0][len(marker) :]) == {
        "order": [2, 1, 0],
        "keys_fall": True,
        "plain_offset": 0.5,
        "orthographic_offsets": [0.25, 0.0, 0.0],
        "order_from_behind": [0, 1, 2],
        "after_free": [0, 1],
        "after_adding": [0, 1, 2],
        "offsets_given_back": [0.25, 0.0, 0.0],
    }, run.output[-2000:]
    assert "SCRIPT ERROR" not in run.output, run.output[-2000:]


@pytest.mark.godot
def test_the_glass_slice_sorts_its_own_panes(settings: Settings) -> None:
    script = Path(__file__).parent / "gdscripts" / "glass_slice_order.gd"
    command = [str(settings.require_godot()), "--headless", "--path", str(settings.require_project())]
    run = process.run([*command, "--script", str(script)], timeout=120)
    marker = "BUILD GLASSSLICE "
    views = json.loads(run.lines_with(marker)[0][len(marker) :])
    print(json.dumps(views))
    assert len(views) == 6, run.output[-2000:]
    for name, order in views.items():
        assert len(order) == 14, (name, order)  # eight sample panes, green and amber, two bottles, two window panes
        assert order.index("Green") < order.index("Amber"), (name, order)
    assert "SCRIPT ERROR" not in run.output, run.output[-2000:]


def _checkers(folder: Path) -> str:
    """Coloured squares 0.125 m wide with edges softened over 1 cm, on a 2.4 m board."""
    n, metres = 1536, 2.4
    at = (np.arange(n) + 0.5) / n * metres / 0.125
    edge = np.clip(np.abs(at - np.round(at)) / 0.04, 0, 1)
    sign = np.where(np.floor(at) % 2 == 0, 1.0, -1.0) * edge
    mix = 0.5 + 0.5 * sign[:, None] * sign[None, :]
    hue = np.stack([np.linspace(0.9, 0.3, n)] * n), np.stack([np.linspace(0.3, 0.9, n)] * n).T
    light = np.stack([hue[0], hue[1], np.full((n, n), 0.55)], axis=2)
    return _picture(folder / "checkers.png", light * mix[..., None] + 0.04 * (1 - mix[..., None]))


def _ssim(a: np.ndarray, b: np.ndarray) -> float:
    from skimage.metrics import structural_similarity

    x, y = (_srgb(np.clip(v, 0, 1)) for v in (a, b))
    return float(structural_similarity(x, y, channel_axis=2))


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.blender
def test_against_cycles(settings: Settings, tmp_path: Path) -> None:
    """A turned pane in perspective, path-traced as a real slab of glass. Rough glass is R17's criterion: SSIM 0.9."""
    size = 256
    board = _checkers(tmp_path)
    view = {
        "ortho": None,
        "fov": 30.0,
        "camera_z": 1.8,
        "backdrop_size": 2.4,
        "backdrop_z": -0.6,
        "sky": [0.35, 0.45, 0.6],
    }
    green = {"thickness": 0.08, "absorption_color": [0.55, 0.9, 0.7], "absorption_distance": 0.08}

    thin = {"thickness": 0.006, "absorption_color": [0.55, 0.9, 0.7], "absorption_distance": 0.006}

    def shot(name: str, *panes: dict[str, Any]) -> dict[str, Any]:
        return {k: v for k, v in {**_shot(name, board, *panes), **view}.items() if v is not None}

    shots = [
        shot("clear", _pane(35.0, 0.0, **green)),
        shot("frost_20", _pane(35.0, 0.0, **{**green, "thickness": 0.01, "roughness": 0.2})),
        shot("frost_40", _pane(35.0, 0.0, **{**green, "thickness": 0.01, "roughness": 0.4})),
        shot("two", _pane(35.0, -0.25, **thin), _pane(-30.0, 0.55, **{**thin, "absorption_color": [0.9, 0.7, 0.5]})),
        shot("two_thick", _pane(35.0, -0.25, **green), _pane(-30.0, 0.55, **{**green, "thickness": 0.05})),
    ]
    for each in shots:
        for pane in each["panes"]:
            pane["size"] = 1.6
    ours = _render(settings, tmp_path, [shot("bare"), *shots], size)
    truth_dir = tmp_path / "cycles"
    (tmp_path / "cycles.json").write_text(json.dumps({"size": [size, size], "shots": shots}))
    Blender(settings).run_script(REFERENCE, [str(truth_dir), str(tmp_path / "cycles.json"), "256"])
    truth = _read(truth_dir, [s["name"] for s in shots], size)
    scores = {
        n: {
            "ssim": round(_ssim(ours[n], truth[n]), 4),
            "ssim_without_pane": round(_ssim(ours["bare"], truth[n]), 4),
            "mean_difference": round(float(np.abs(ours[n] - truth[n]).mean()), 4),
        }
        for n in truth
    }
    print(json.dumps(scores))
    if keep := os.environ.get("AAA_GLASS_OUT"):
        rows = [np.concatenate([ours["bare"], ours[n], truth[n]], axis=1) for n in truth]
        Image.fromarray(_srgb(np.clip(np.concatenate(rows), 0, 1))).save(Path(keep) / "bare_ours_cycles.png")
    # Two thick panes one behind the other double the picture's hard edges (glass_surface.gdshaderinc, "Blending"):
    # printed, not held to a number.
    scores.pop("two_thick")
    for name, score in scores.items():
        assert score["ssim"] >= 0.9, (name, scores)
        assert score["ssim"] > score["ssim_without_pane"], (name, scores)
