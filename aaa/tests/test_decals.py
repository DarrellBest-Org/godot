"""Procedural graffiti decals: deterministic, refused bad input, reachable from the CLI and MCP surface."""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform import decals
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform
from glb_compare import picture_differences


def test_a_seed_gives_the_same_tag_and_another_seed_another(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    first = platform.graffiti("KAOS", 3, str(tmp_path / "a.png"), (512, 256))
    again = platform.graffiti("KAOS", 3, str(tmp_path / "b.png"), (512, 256))
    other = platform.graffiti("KAOS", 4, str(tmp_path / "c.png"), (512, 256))
    a, b, c = (np.asarray(Image.open(tmp_path / f"{n}.png")) for n in "abc")
    assert a.shape == (256, 512, 4) and np.array_equal(a, b) and not np.array_equal(a, c)
    assert 0.1 < first["coverage"] < 0.8 and first["text"] == "KAOS" and again["coverage"] == first["coverage"]
    assert other["path"].endswith("c.png")


def test_age_fades_the_paint(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    fresh = platform.graffiti("ZEPH", 1, str(tmp_path / "fresh.png"), (512, 256), age=0.0)
    old = platform.graffiti("ZEPH", 1, str(tmp_path / "old.png"), (512, 256), age=1.0)
    assert old["coverage"] < fresh["coverage"]


def test_a_machine_without_the_listed_fonts_uses_the_bundled_one(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv("AAA_DECAL_FONT", raising=False)
    monkeypatch.setattr(decals, "FONT_CANDIDATES", (str(tmp_path / "absent.ttf"),))
    assert decals.find_font() == decals.BUNDLED_FONT
    tag = Platform(settings).graffiti("KAOS", 3, str(tmp_path / "tag.png"), (512, 256))
    assert 0.1 < tag["coverage"] < 0.8
    monkeypatch.setattr(decals, "FONT_CANDIDATES", (decals.__file__,))  # any file that exists
    assert decals.find_font() == Path(decals.__file__)  # a listed font still comes first: its tags do not change


def test_a_chosen_font_that_is_missing_is_an_error(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("AAA_DECAL_FONT", str(tmp_path / "absent.ttf"))
    with pytest.raises(AaaError, match="AAA_DECAL_FONT") as error:
        decals.find_font()
    assert error.value.code == "font_not_found"


@pytest.mark.parametrize("text", ["", "TOO LONG TEXT", "../x", "ÅÄÖ"])
def test_bad_text_is_refused(settings: Settings, tmp_path: Path, text: str) -> None:
    with pytest.raises(AaaError) as error:
        Platform(settings).graffiti(text, 0, str(tmp_path / "x.png"))
    assert error.value.code == "bad_request"


def test_writes_outside_the_scope_are_refused(settings: Settings) -> None:
    with pytest.raises(AaaError):
        Platform(settings).graffiti("KAOS", 0, "/etc/graffiti.png")


def test_default_path_is_under_the_artifacts(settings: Settings) -> None:
    result = Platform(settings).graffiti("DRIFT", 2, size=(256, 128))
    assert Path(result["path"]) == settings.artifacts / "decals" / "graffiti_drift_2.png"
    assert Path(result["path"]).is_file()


def test_a_leaf_is_deterministic_and_has_a_cut_out_shape(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    first = platform.leaf(5, str(tmp_path / "a.png"), 128)
    platform.leaf(5, str(tmp_path / "b.png"), 128)
    a, b = (np.asarray(Image.open(tmp_path / f"{n}.png")) for n in "ab")
    assert a.shape == (128, 128, 4) and np.array_equal(a, b)
    assert 0.1 < first["coverage"] < 0.6
    assert a[2, 2, 3] == 0 and a[70, 64, 3] == 255, "transparent corner, opaque leaf centre"


def test_stained_glass_lets_near_white_light_through(settings: Settings, tmp_path: Path) -> None:
    """Green glass in most grounds and leaves lit the pool's floor green, and pale rubble with it."""
    platform = Platform(settings)
    for seed in (3, 4, 5):
        out = platform.stained_glass(seed, str(tmp_path / f"{seed}.png"), (144, 512))["path"]
        pixels = np.asarray(Image.open(out), np.float32) / 255.0
        glass = pixels[pixels[..., 3] < 0.96][:, :3] ** 2.2
        red, green, _blue = glass.mean(axis=0)
        assert green < red, f"seed {seed}: the light through the window is green ({green:.2f} against {red:.2f} red)"
        lower = pixels[320:][pixels[320:, :, 3] < 0.96][:, :3] ** 2.2  # the leaves, whose light lands nearest
        red, green, _blue = lower.mean(axis=0)
        assert green < 1.2 * red, f"seed {seed}: the light through the leaves is green ({green / red:.2f} times red)"


def test_stained_glass_is_deterministic_mirrored_and_its_alpha_is_opacity(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    first = platform.stained_glass(3, str(tmp_path / "a.png"), (256, 512))
    platform.stained_glass(3, str(tmp_path / "b.png"), (256, 512))
    other = platform.stained_glass(4, str(tmp_path / "c.png"), (256, 512))
    a = np.asarray(Image.open(tmp_path / "a.png"))
    assert first["size"] == [256, 512] and first["panes"] >= 28
    assert np.array_equal(a, np.asarray(Image.open(tmp_path / "b.png"))), "same seed, same image"
    assert not np.array_equal(a, np.asarray(Image.open(tmp_path / "c.png"))) and other["seed"] == 4
    # Mirrored left to right, pixel for pixel.
    assert np.array_equal(a, a[:, ::-1])
    alpha = a[..., 3]
    assert alpha.min() == 240 and alpha.max() == 255, "glass 0.94 opaque, lead fully"
    assert 0.1 < first["lead"] < 0.35
    # Pale enough to light a room, and really coloured: its panes hold every main hue.
    hsv = np.asarray(Image.open(tmp_path / "a.png").convert("RGB").convert("HSV"))[alpha == 240].astype(float)
    assert hsv[:, 2].mean() > 160
    hues = np.histogram(hsv[hsv[:, 1] > 90][:, 0], bins=6, range=(0, 256))[0]
    assert (hues / len(hsv) > 0.01).sum() >= 4, hues
    with pytest.raises(AaaError):
        platform.stained_glass(1, str(tmp_path / "d.png"), (10, 10))


def test_a_stain_is_deterministic_runs_down_and_fades_before_its_border(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    first = platform.stain(4, str(tmp_path / "a.png"), (256, 384))
    platform.stain(4, str(tmp_path / "b.png"), (256, 384))
    platform.stain(5, str(tmp_path / "c.png"), (256, 384))
    a, b, c = (np.asarray(Image.open(tmp_path / f"{n}.png")) for n in "abc")
    assert a.shape == (384, 256, 4) and np.array_equal(a, b) and not np.array_equal(a, c)
    alpha = a[..., 3].astype(float)
    assert 0.03 < first["coverage"] < 0.3
    assert alpha[0].max() == 0 and alpha[-1].max() == 0 and alpha[:, 0].max() == 0, "no visible rectangle"
    assert alpha[: 384 // 2].mean() > 2 * alpha[384 // 2 :].mean(), "the leak is at the top"


def test_a_crack_is_deterministic_thin_and_dark(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    first = platform.crack(4, str(tmp_path / "a.png"), 256)
    platform.crack(4, str(tmp_path / "b.png"), 256)
    a, b = (np.asarray(Image.open(tmp_path / f"{n}.png")) for n in "ab")
    assert np.array_equal(a, b)
    assert 0.002 < first["coverage"] < 0.05, "a crack covers little of its square"
    solid = a[..., 3] > 200
    faint = (a[..., 3] > 0) & (a[..., 3] < 60)
    assert solid.any() and a[..., :3][solid].mean() < 0.5 * a[..., :3][faint].mean(), "dark core, paler chipped edge"
    assert a[0, :, 3].max() == 0 and a[:, -1, 3].max() == 0, "no visible rectangle"


def test_poster_is_deterministic_aged_and_its_text_is_drawn(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    lines = ["SWIMMING GALA", "SATURDAY 14 JUNE", "ENTRY 20p"]
    first = platform.poster(lines, "paper", 5, str(tmp_path / "a.png"), (256, 362), 0.6)
    platform.poster(lines, "paper", 5, str(tmp_path / "b.png"), (256, 362), 0.6)
    assert (tmp_path / "a.png").read_bytes() == (tmp_path / "b.png").read_bytes()
    paper = np.asarray(Image.open(tmp_path / "a.png"), np.float64)
    # A corner is torn off (alpha 0 there), the rest is opaque paper.
    assert 0.85 < first["coverage"] < 0.995 and paper[..., 3].min() == 0
    # Body text: dark ink on light paper in the lower half.
    body = paper[190:330, 20:236, :3].mean(axis=2)
    assert (body < 100).mean() > 0.02 and (body > 180).mean() > 0.4
    fresh = platform.poster(lines, "paper", 5, str(tmp_path / "c.png"), (256, 362), 0.0)
    assert fresh["coverage"] == 1.0  # no age: no tear
    # Sign: rounded corners (alpha 0 at the very corner), opaque inside, chips darken some of the enamel.
    platform.poster(["NO DIVING"], "sign", 2, str(tmp_path / "s.png"), (320, 200), 0.8)
    sign = np.asarray(Image.open(tmp_path / "s.png"), np.float64)
    assert sign[0, 0, 3] == 0 and sign[100, 160, 3] == 255
    rgb = sign[..., :3]
    chipped = (rgb.max(axis=2) < 70) & (sign[..., 3] == 255)  # dark steel showing through
    rusty = (rgb[..., 0] > rgb[..., 2] + 40) & (rgb[..., 0] < 160)  # rust-brown rims and runs
    assert chipped.mean() > 0.005 and rusty.mean() > 0.005, (chipped.mean(), rusty.mean())
    with pytest.raises(AaaError):  # too many lines for the size
        platform.poster(["T"] + ["line"] * 40, "paper", 1, str(tmp_path / "z.png"), (128, 128))
    for bad in [dict(style="glass"), dict(age=2.0), dict(size=(10, 10))]:
        with pytest.raises(AaaError):
            platform.poster(lines, **{"style": "paper", "seed": 1, "out": str(tmp_path / "x.png"), **bad})
    with pytest.raises(AaaError):
        platform.poster([" "], "paper", 1, str(tmp_path / "y.png"))


LIGHT_PLASTER, DARK_CONCRETE = (205, 198, 186), (80, 78, 75)  # sRGB


def _linear(srgb: np.ndarray) -> np.ndarray:
    value = np.asarray(srgb, np.float64) / 255
    return np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)


def _on_wall(path: Path, wall: tuple[int, int, int], mips: int = 0) -> tuple[np.ndarray, np.ndarray]:
    """How bright a wall is under the texture, 1 = as without it, and the texture's alpha, as a Godot Decal draws it:
    the atlas halves straight (not premultiplied) sRGB texels into mipmaps, the shader blends in linear light."""
    texels = np.asarray(Image.open(path), np.float64)
    for _ in range(mips):
        texels = (texels[::2, ::2] + texels[1::2, ::2] + texels[::2, 1::2] + texels[1::2, 1::2]) / 4
    alpha = texels[..., 3:] / 255
    luminance = np.array([0.2126, 0.7152, 0.0722])
    painted = _linear(np.array(wall)) * (1 - alpha) + _linear(texels[..., :3]) * alpha
    return painted @ luminance / (_linear(np.array(wall)) @ luminance), alpha[..., 0]


@pytest.mark.parametrize("seed", [1, 2, 3, 4])
def test_a_stain_darkens_a_light_wall_and_a_dark_one(settings: Settings, tmp_path: Path, seed: int) -> None:
    # The old stain's salt was so pale and strong that a dark wall got bright outlines and no dark stain (2026-12-22).
    path = tmp_path / "stain.png"
    Platform(settings).stain(seed, str(path))
    for wall, darker in ((LIGHT_PLASTER, 0.72), (DARK_CONCRETE, 0.8)):
        for mips in (0, 3):
            left, alpha = _on_wall(path, wall, mips)
            assert left[alpha > 0.1].mean() < darker, "the stained part is clearly darker"
            assert np.percentile(left[alpha > 0.1], 2) < darker - 0.2, "its tide lines darker still"
            assert np.maximum(left - 1, 0).sum() < 0.02 * np.maximum(1 - left, 0).sum(), "salt is a minor part"
    rgb = np.asarray(Image.open(path), np.float64)
    solid = rgb[..., 3] > 60
    assert rgb[..., 0][solid].mean() > 1.2 * rgb[..., 2][solid].mean(), "warm brown"


@pytest.mark.parametrize("seed", [1, 2, 3])
def test_a_crack_stays_dark_on_both_walls_and_in_its_mipmaps(settings: Settings, tmp_path: Path, seed: int) -> None:
    path = tmp_path / "crack.png"
    Platform(settings).crack(seed, str(path))
    core, alpha = _on_wall(path, LIGHT_PLASTER)
    assert (core < 0.05).mean() > 0.0025, "a near-black gap"
    widths = [int((row > 0.9).sum()) for row in np.maximum(alpha, alpha.T) if (row > 0.9).any()]
    assert max(widths) >= 3 * min(widths), "its width varies"
    # Each mipmap halves the picture. At 3 m a 1 m crack is drawn from mip 1; mip 3 is about 10 m away.
    for wall in (LIGHT_PLASTER, DARK_CONCRETE):
        for mips, darkest, share in ((2, 0.45, 0.015), (3, 0.62, 0.02)):
            left, _ = _on_wall(path, wall, mips)
            assert np.percentile(left, 0.3) < darkest, (wall, mips)
            assert (left < 0.85).mean() > share, (wall, mips)
            assert np.maximum(left - 1, 0).sum() < 0.05 * np.maximum(1 - left, 0).sum(), "no pale outline"


def test_the_pool_uses_what_the_tools_draw_now(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    for name, seeds, draw in (("stain", (1, 2, 3, 4), platform.stain), ("crack", (1, 2, 3), platform.crack)):
        for seed in seeds:
            draw(seed, str(tmp_path / "now.png"))
            draw(seed, str(tmp_path / "again.png"))
            now = (tmp_path / "now.png").read_bytes()
            assert now == (tmp_path / "again.png").read_bytes(), "same seed, byte-identical file"
            committed = settings.project / "decals" / f"{name}_{seed}.png"
            assert picture_differences(committed, tmp_path / "now.png") == []


@pytest.mark.godot
def test_the_scatter_finds_what_a_full_walk_finds_and_reads_only_what_is_near(settings: Settings) -> None:
    lines = Platform(settings).build("res://addons/aaa_dressing/scatter_check.gd")["lines"]
    stats = json.loads(next(line for line in lines if line.startswith("BUILD SCATTER "))[len("BUILD SCATTER ") :])
    cases = stats["cases"]
    assert len(cases) == 135 and sum(case["found"] > 0 for case in cases) > 60, "the boxes do hold triangles"
    assert [case for case in cases if not case["same"]] == [], "the same triangles, order and weights as a full walk"
    # A 1.5 m box over 30 m of ground: 0.25 % of it, a few cells once the box is turned.
    small = [case for case in cases if case["mesh"] == "terrain" and case["region"] == 1.5]
    assert len(small) == 15 and all(0 < case["visited"] < 0.05 * case["total"] for case in small), small
    burst = stats["burst"]
    assert burst["added"] == burst["placed"] == 7, "six changes in a frame scatter once"
    assert burst["changed"] and burst["settled"] and burst["deferred"] == 3 and burst["re_entered"] == 4, burst
    assert burst["albedo_mix"] == 1.0, "the texture's alpha is the whole coverage: 0.85 left a black gap mid-grey"
    cache = stats["cache"]
    assert cache["first_build"] == 1 and cache["second_build"] == 0, "two instances share a mesh's grid"
    assert cache["changed_same"] and cache["primitive_same"], "Mesh.changed drops the grid"
    assert cache["held"] > 0 and cache["held_after_clear"] == 0
