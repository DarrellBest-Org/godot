"""IESNA LM-63 photometric importer (ies.py), Godot projectors, CLI/MCP wiring and rendered floor verification (R15)."""

from __future__ import annotations

import itertools
import json
import math
import os
import shutil
from collections.abc import Callable
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import cli, ies, mcp_server
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform


def _make_ies(
    v_angles: list[float],
    h_angles: list[float],
    candela_fn: Callable[[float, float], float],
    *,
    header: str | None = "IESNA:LM-63-2002",
    keywords: list[str] | None = None,
    tilt: str = "TILT=NONE",
    tilt_block: str = "",
    num_lamps: int = 1,
    lumens_per_lamp: float = -1.0,
    candela_multiplier: float = 1.0,
    photometric_type: int = 1,
    units_type: int = 2,
    dims: tuple[float, float, float] = (0.0, 0.0, 0.0),
    ballast_factor: float = 1.0,
    future_use: float = 1.0,
    input_watts: float = 20.0,
    wrap_per_line: int | None = None,
    separator: str = " ",
) -> str:
    """Builds a valid (or intentionally modified) IESNA LM-63 file string from an analytic candela function."""
    lines: list[str] = []
    if header is not None:
        lines.append(header)
    lines.extend(keywords if keywords is not None else ["[TEST] Synthetic", "[MANUFAC] UnitTest"])
    lines.append(tilt)
    if tilt_block:
        lines.append(tilt_block)

    def fmt(nums: list[float | int]) -> str:
        items = [f"{n:g}" if isinstance(n, int) else f"{n:.6f}" for n in nums]
        if wrap_per_line is None:
            return separator.join(items)
        return "\n".join(separator.join(items[i : i + wrap_per_line]) for i in range(0, len(items), wrap_per_line))

    hdr1: list[float | int] = [
        num_lamps,
        lumens_per_lamp,
        candela_multiplier,
        len(v_angles),
        len(h_angles),
        photometric_type,
        units_type,
        *dims,
    ]
    hdr2: list[float | int] = [ballast_factor, future_use, input_watts]
    lines.append(fmt(hdr1))
    lines.append(fmt(hdr2))
    lines.append(fmt(list(v_angles)))
    lines.append(fmt(list(h_angles)))
    for h in h_angles:
        lines.append(fmt([candela_fn(v, h) for v in v_angles]))
    return "\n".join(lines) + "\n"


def _srgb_to_linear(srgb: np.ndarray) -> np.ndarray:
    """Independent IEC 61966-2-1 sRGB decode (0..1 -> linear 0..1)."""
    out: np.ndarray = np.where(srgb <= 0.04045, srgb / 12.92, np.power((srgb + 0.055) / 1.055, 2.4))
    return out


def _asymmetric_downlight(v_deg: float, h_deg: float) -> float:
    """Smooth analytic Type C downlight (0..60 deg, peak > 1000 cd) with distinct lobes in every quadrant."""
    if v_deg > 60.0 + 1e-9:
        return 0.0
    v = math.radians(v_deg)
    h = math.radians(h_deg)
    radial = 0.45 + 0.55 * math.cos(1.5 * v) ** 2
    azimuth = 1.0 + 0.35 * math.sin(v) * math.cos(h) + 0.20 * math.sin(v) * math.sin(h)
    return 1000.0 * radial * azimuth


def _asymmetric_full_sphere(v_deg: float, h_deg: float) -> float:
    """Smooth analytic 360-deg full-sphere distribution (positive everywhere, continuous at both poles)."""
    v = math.radians(v_deg)
    h = math.radians(h_deg)
    return (
        500.0
        * (0.55 + 0.35 * math.cos(v))
        * (1.0 + 0.30 * math.sin(v) * math.cos(h) + 0.20 * math.sin(v) * math.sin(h))
    )


def _bilinear_sample_linear(pixels_rgb: np.ndarray, u: float, v: float) -> float:
    """Samples an sRGB uint8 RGB image at normalized UV (u, v) in linear light via bilinear interpolation."""
    h, w, _ = pixels_rgb.shape
    lin = _srgb_to_linear(pixels_rgb[..., 0].astype(np.float64) / 255.0)
    fx = min(max(u * w - 0.5, 0.0), w - 1.0)
    fy = min(max(v * h - 0.5, 0.0), h - 1.0)
    x0, y0 = math.floor(fx), math.floor(fy)
    x1, y1 = min(x0 + 1, w - 1), min(y0 + 1, h - 1)
    tx, ty = fx - x0, fy - y0
    top = (1.0 - tx) * lin[y0, x0] + tx * lin[y0, x1]
    bot = (1.0 - tx) * lin[y1, x0] + tx * lin[y1, x1]
    return float((1.0 - ty) * top + ty * bot)


@pytest.mark.parametrize(
    ("header", "expected_version", "keywords"),
    [
        (None, "1986", ["LM-63-1986 label line 1", "label line 2"]),
        ("IESNA:LM-63-1986", "1986", ["[TEST] 1986 test"]),
        ("IESNA91", "1991", ["[TEST] 1991 test"]),
        ("IESNA:LM-63-1991", "1991", ["[TEST] 1991 test, long header"]),
        ("iesna: lm-63-1995", "1995", ["[TEST] lower case, with a space"]),
        ("IESNA:LM-63-1995", "1995", ["[TEST] 1995 test"]),
        ("IESNA:LM-63-2002", "2002", ["[TEST] 2002 test", "[MORE] continued"]),
        ("IESNA:LM-63-2019", "2019", ["[TEST] 2019 test"]),
        ("IES:LM-63-2019", "2019", ["[TEST] 2019 test, as that edition writes it"]),
    ],
)
def test_all_lm63_header_versions_parse(header: str | None, expected_version: str, keywords: list[str]) -> None:
    text = _make_ies([0.0, 90.0, 180.0], [0.0], lambda _v, _h: 100.0, header=header, keywords=keywords)
    profile = ies.parse(text)
    assert profile.version == expected_version
    assert profile.candela(45.0, 123.0) == pytest.approx(100.0)


def test_isotropic_source_lumens_is_four_pi_candela_and_scales_by_multiplier_and_ballast() -> None:
    text = _make_ies(
        [0.0, 45.0, 90.0, 135.0, 180.0],
        [0.0],
        lambda _v, _h: 100.0,
        candela_multiplier=2.5,
        ballast_factor=0.8,
    )
    profile = ies.parse(text)
    expected_cd = 100.0 * 2.5 * 0.8  # 200 cd
    assert profile.symmetry_deg == 0
    assert profile.peak_candela == pytest.approx(expected_cd)
    assert profile.candela(73.0, 219.0) == pytest.approx(expected_cd)
    assert profile.total_lumens() == pytest.approx(4.0 * math.pi * expected_cd, rel=1e-6)
    assert profile.beam_angle_deg() == pytest.approx(360.0)
    assert profile.field_angle_deg() == pytest.approx(360.0)


def test_lambertian_downlight_lumens_is_pi_times_peak_candela() -> None:
    v_angles = [float(v) for v in range(0, 95, 5)]
    peak = 500.0
    text = _make_ies(v_angles, [0.0], lambda v, _h: peak * max(0.0, math.cos(math.radians(v))))
    profile = ies.parse(text)
    assert profile.peak_candela == pytest.approx(peak)
    assert profile.total_lumens() == pytest.approx(math.pi * peak, rel=0.002)
    assert profile.beam_angle_deg() == pytest.approx(120.0, abs=0.5)
    assert profile.field_angle_deg() == pytest.approx(2.0 * math.degrees(math.acos(0.1)), abs=0.5)
    assert profile.candela(100.0, 0.0) == 0.0


def test_one_quadrant_and_bilateral_symmetry_interpolate_and_mirror() -> None:
    v_angles = [float(v) for v in range(0, 95, 5)]
    h_quad = [0.0, 15.0, 30.0, 45.0, 60.0, 75.0, 90.0]

    def quad_fn(v: float, h: float) -> float:
        vr, hr = math.radians(v), math.radians(h)
        return 400.0 * math.cos(vr) * (1.0 + 0.35 * math.sin(vr) * math.cos(2.0 * hr))

    q = ies.parse(_make_ies(v_angles, h_quad, quad_fn))
    assert q.symmetry_deg == 90
    # Quadrant mirrors: 22.5, 157.5, 202.5 and 337.5 must match identically and match the analytic value.
    ref = q.candela(32.5, 22.5)
    assert ref == pytest.approx(quad_fn(32.5, 22.5), rel=0.01)
    for mirror in (157.5, 202.5, 337.5, -22.5):
        assert q.candela(32.5, mirror) == pytest.approx(ref, rel=1e-9)
    # cos(2*phi) integrates to 0 over 2*pi, so total lumens equals pi * 400.
    assert q.total_lumens() == pytest.approx(math.pi * 400.0, rel=0.002)

    h_bi = [float(h) for h in range(0, 185, 15)]

    def bi_fn(v: float, h: float) -> float:
        return 300.0 * math.cos(math.radians(v)) * (1.0 + 0.4 * math.sin(math.radians(v)) * math.cos(math.radians(h)))

    b = ies.parse(_make_ies(v_angles, h_bi, bi_fn))
    assert b.symmetry_deg == 180
    assert b.candela(40.0, 35.0) == pytest.approx(b.candela(40.0, 325.0), rel=1e-9)
    assert b.candela(40.0, 35.0) > b.candela(40.0, 145.0)


def test_asymmetric_streetlight_0_to_360_distinguishes_all_quadrants() -> None:
    v_angles = [float(v) for v in range(0, 95, 5)]
    h_angles = [float(h) for h in range(0, 361, 15)]

    def street_fn(v: float, h: float) -> float:
        # Street-side lobe peaking near v = 50 deg, h = 90 deg; weaker house-side at h = 270 deg.
        vr, hr = math.radians(v), math.radians(h)
        lobe = math.exp(-((v - 50.0) ** 2) / (2.0 * 24.0**2))
        return 800.0 * lobe * (1.0 + 0.45 * math.sin(vr) * math.sin(hr) + 0.20 * math.sin(vr) * math.cos(hr))

    profile = ies.parse(_make_ies(v_angles, h_angles, street_fn))
    assert profile.symmetry_deg == 360
    q_vals = [profile.candela(47.5, h) for h in (35.0, 145.0, 215.0, 325.0)]
    assert len({round(x, 1) for x in q_vals}) == 4, "all four quadrants are distinct"
    for h, val in zip((35.0, 145.0, 215.0, 325.0), q_vals, strict=True):
        assert val == pytest.approx(street_fn(47.5, h), rel=0.015)

    # Independent midpoint quadrature of street_fn over the lower hemisphere.
    dv = math.radians(1.0)
    dh = math.radians(2.0)
    vs = np.arange(0.5, 90.0, 1.0)
    hs = np.arange(1.0, 360.0, 2.0)
    grid = np.array([[street_fn(float(v), float(h)) for v in vs] for h in hs])
    quad_lumens = float(np.sum(grid * np.sin(np.radians(vs))[None, :]) * dv * dh)
    assert profile.total_lumens() == pytest.approx(quad_lumens, rel=0.01)

    # Full 360 table omitting the duplicate 360.0 column wraps cleanly across 350 -> 0 -> 10.
    unclosed = ies.parse(_make_ies(v_angles, h_angles[:-1], street_fn))
    assert unclosed.candela(47.5, 352.5) == pytest.approx(profile.candela(47.5, 352.5), rel=1e-6)


def test_tilt_include_and_wrapped_comma_separated_numbers() -> None:
    v_angles = [0.0, 30.0, 60.0, 90.0]
    h_angles = [0.0, 45.0, 90.0]

    def fn(v: float, h: float) -> float:
        return 200.0 * math.cos(math.radians(v)) * (1.0 + 0.2 * math.cos(2.0 * math.radians(h)))

    plain = ies.parse(_make_ies(v_angles, h_angles, fn))
    tilt_block = "1\n4\n0, 30\n60, 90\n0.75, 0.85\n0.95, 1.0"
    tilted = ies.parse(
        _make_ies(
            v_angles,
            h_angles,
            fn,
            tilt="TILT=INCLUDE",
            tilt_block=tilt_block,
            wrap_per_line=3,
            separator=", ",
        )
    )
    assert tilted.tilt is not None
    assert tilted.tilt.geometry == 1
    assert tilted.tilt.factor_at(15.0) == pytest.approx(0.80)
    assert tilted.candela(20.0, 30.0) == pytest.approx(0.75 * plain.candela(20.0, 30.0), rel=1e-6)
    assert tilted.total_lumens() == pytest.approx(0.75 * plain.total_lumens(), rel=1e-6)


def _beam_direction(ptype: int, v_deg: float, h_deg: float) -> np.ndarray:
    """(right, up, ahead) of a Type B (2) or A (3) angle pair, by turning the beam about one axis, then the other."""
    v, h = np.radians([v_deg, h_deg])
    pitch = np.array([[1, 0, 0], [0, np.cos(v), np.sin(v)], [0, -np.sin(v), np.cos(v)]])
    turn = np.array([[np.cos(h), 0, np.sin(h)], [0, 1, 0], [-np.sin(h), 0, np.cos(h)]])
    ahead = np.array([0.0, 0.0, 1.0])
    # B: V turns the whole H plane about the horizontal pole. A: H turns the whole V plane about the vertical one.
    return pitch @ turn @ ahead if ptype == 2 else turn @ pitch @ ahead


def _lopsided_flood(right: float, up: float, ahead: float) -> float:
    """Smooth, different in all four quarters, dark behind."""
    return 1000.0 * ahead**2 * (1.0 + 0.5 * right + 0.3 * up + 0.4 * right * up) if ahead > 0 else 0.0


@pytest.mark.parametrize("ptype", [2, 3])
def test_types_a_and_b_give_the_same_light_as_the_directions_they_measure(ptype: int) -> None:
    angles = [float(angle) for angle in range(-90, 91, 2)]
    text = _make_ies(
        angles, angles, lambda v, h: _lopsided_flood(*_beam_direction(ptype, v, h)), photometric_type=ptype
    )
    profile = ies.parse(text)
    assert profile.photometric_type == {2: "B", 3: "A"}[ptype] and profile.senses_matter
    for theta in (0.0, 7.0, 33.0, 61.0, 85.0):
        for phi in (0.0, 45.0, 101.0, 180.0, 233.0, 270.0, 340.0):
            sine, cosine = np.sin(np.radians(theta)), np.cos(np.radians(theta))
            truth = _lopsided_flood(sine * np.cos(np.radians(phi)), sine * np.sin(np.radians(phi)), cosine)
            assert profile.candela(theta, phi) == pytest.approx(truth, abs=2.0), (theta, phi)
    assert profile.candela(91.0, 0.0) == 0.0
    # Its flux: the integral of cos^2 over the half sphere is 2 pi / 3; the lopsided terms cancel.
    assert profile.total_lumens() == pytest.approx(2000 * np.pi / 3, rel=2e-3)


def test_a_beam_to_one_side_is_flagged_and_an_even_one_is_not() -> None:
    angles = [float(angle) for angle in range(-90, 91, 5)]
    for spot, flagged in (((0.0, 20.0), True), ((20.0, 0.0), True), ((0.0, 0.0), False)):  # V, H
        text = _make_ies(angles, angles, lambda v, h, at=spot: 100.0 if (v, h) == at else 0.0, photometric_type=2)
        assert ies.parse(text).senses_matter == flagged, spot


def test_types_a_and_b_differ_off_the_axes_and_a_quarter_table_is_mirrored() -> None:
    corner = {
        ptype: ies.parse(
            _make_ies(
                [0.0, 30.0, 60.0, 90.0],
                [0.0, 30.0, 60.0, 90.0],
                lambda v, h: 900.0 if (v, h) == (60.0, 60.0) else 0.0,
                photometric_type=ptype,
            )
        )
        for ptype in (2, 3)
    }
    for ptype, profile in corner.items():
        right, up, ahead = _beam_direction(ptype, 60.0, 60.0)
        theta, phi = np.degrees(np.arccos(ahead)), np.degrees(np.arctan2(up, right))
        for mirrored in (phi, 180.0 - phi, 180.0 + phi, 360.0 - phi):
            assert profile.candela(theta, mirrored) == pytest.approx(900.0, abs=0.1), (
                "all four quarters have the bright spot"
            )
        assert not profile.senses_matter
    b_phi = np.degrees(np.arctan2(*_beam_direction(2, 60.0, 60.0)[[1, 0]]))
    assert corner[3].candela(np.degrees(np.arccos(0.25)), b_phi) < 0.5 * 900.0, "the poles are not the same"


@pytest.mark.parametrize("ptype", [2, 3])
@pytest.mark.parametrize("step", [0.1, 0.5, 1.0])
def test_a_narrow_beam_off_the_axis_keeps_its_peak_and_flux(ptype: int, step: float) -> None:
    half_width = max(0.3, 2.0 * step)
    angles = [round(float(angle), 3) for angle in np.arange(-24.0, 24.0 + step / 2, step)]
    beam = np.maximum(0.0, 1.0 - np.hypot(*np.meshgrid(np.array(angles) - 10.0, np.array(angles) - 13.0)) / half_width)
    rows = {(v, h): 1000.0 * beam[j, i] for j, h in enumerate(angles) for i, v in enumerate(angles)}
    profile = ies.parse(_make_ies(angles, angles, lambda v, h: rows[v, h], photometric_type=ptype))
    assert profile.peak_candela == pytest.approx(1000.0 * beam.max())
    right, up, ahead = _beam_direction(ptype, 10.0, 13.0)
    off, towards = np.degrees([np.arccos(ahead), np.arctan2(up, right)])
    assert profile.candela(off, towards) == pytest.approx(1000.0 * beam.max(), rel=1e-3)
    # A solid angle in these coordinates is the cosine of the angle measured from the pole's equator: V for A, H for B.
    from_pole = np.cos(np.radians(angles))
    weight = from_pole[None, :] if ptype == 3 else from_pole[:, None]
    truth = 1000.0 * float((beam * weight).sum()) * np.radians(step) ** 2
    assert profile.total_lumens() == pytest.approx(truth, rel=2e-3)


def test_a_sharp_cutoff_does_not_leak_above_it() -> None:
    angles = [round(float(angle), 3) for angle in np.arange(-30.0, 30.1, 0.5)]
    profile = ies.parse(_make_ies(angles, angles, lambda v, _h: 5000.0 if v <= 0 else 0.0, photometric_type=3))
    for h in (-25.0, -10.0, 5.0, 20.0):
        right, up, ahead = _beam_direction(3, 1.0, h)  # a degree above the cutoff
        light = profile.candela(np.degrees(np.arccos(ahead)), np.degrees(np.arctan2(up, right)))
        assert light < 1e-6, h


@pytest.mark.parametrize("ptype", [2, 3])
def test_a_flood_file_makes_a_spot_projector_and_says_when_its_orientation_is_a_choice(
    tmp_path: Path, ptype: int
) -> None:
    angles = [float(angle) for angle in range(-90, 91, 5)]
    source = tmp_path / "flood.ies"
    # A narrow beam 10 degrees above the axis.
    source.write_text(
        _make_ies(angles, angles, lambda v, h: 5000.0 if (v, h) == (10.0, 0.0) else 0.0, photometric_type=ptype)
    )
    report = ies.export(source, tmp_path / "flood.png", spot_angle_deg=30.0)
    assert report["photometric_type"] in "AB" and "180 degrees" in report["orientation_note"]
    row, column = np.unravel_index(np.asarray(Image.open(tmp_path / "flood.png"))[..., 0].argmax(), (256, 256))
    assert row == pytest.approx(128 - 128 * np.tan(np.radians(10)) / np.tan(np.radians(30)), abs=2), "up in the picture"
    assert column == pytest.approx(127.5, abs=1.5)


@pytest.mark.parametrize(
    ("v_angles", "h_angles", "clue"),
    [
        ([0.0, 120.0], [0.0, 90.0], "vertical"),
        ([-90.0, 90.0], [0.0], "horizontal"),
        ([10.0, 90.0], [0.0, 90.0], "beam axis"),
    ],
)
def test_type_b_angles_that_make_no_beam_are_refused(v_angles: list[float], h_angles: list[float], clue: str) -> None:
    with pytest.raises(AaaError, match=clue) as error:
        ies.parse(_make_ies(v_angles, h_angles, lambda _v, _h: 1.0, photometric_type=2))
    assert error.value.code == "bad_ies" and "Type B" in error.value.message


@pytest.mark.parametrize(
    ("bad_text", "clue"),
    [
        ("   \n\n", "empty"),
        ("IESNA:LM-63\nTILT=NONE\n", "header"),
        ("IESNA:LM-63-2002\n[TEST] no tilt\n1 100 1 2 1 1 2 0 0 0\n", "TILT="),
        ("IESNA:LM-63-2002\nTILT=lamp.dat\n", "TILT="),
        ("IESNA:LM-63-2002\nTILT=INCLUDE\n4\n2\n0 90\n1 1\n", "geometry"),
        ("IESNA:LM-63-2002\nTILT=INCLUDE\n1\n3\n0 45\n", "truncated"),
        ("IESNA:LM-63-2002\nTILT=NONE\n1 100 1\n", "end of file"),
        (_make_ies([0.0, 90.0], [0.0], lambda _v, _h: 100.0).replace("100.000000", "not_a_num", 1), "not_a_num"),
        (_make_ies([0.0, 90.0], [0.0], lambda _v, _h: 100.0, units_type=9), "units type"),
        (_make_ies([0.0, 90.0], [0.0], lambda v, _h: -5.0 if v > 0 else 10.0), "non-negative"),
        (_make_ies([0.0, 90.0], [0.0], lambda _v, _h: 100.0) + "42.0\n", "extra"),
        (_make_ies([0.0, 90.0], [0.0], lambda _v, _h: 100.0).rsplit("100.000000", 1)[0], "truncated"),
        (_make_ies([0.0, 45.0, 45.0], [0.0], lambda _v, _h: 100.0), "vertical angles"),
        (_make_ies([0.0, 90.0], [0.0, 45.0], lambda _v, _h: 100.0), "horizontal angle span"),
    ],
)
def test_broken_files_fail_with_descriptive_aaa_error(bad_text: str, clue: str) -> None:
    with pytest.raises(AaaError) as error:
        ies.parse(bad_text)
    assert error.value.code == "bad_ies"
    assert clue.lower() in error.value.message.lower(), error.value.message


def test_spot_projector_matches_analytic_candela_at_nine_directions() -> None:
    v_angles = [i * 2.5 for i in range(0, 25)]  # 0..60 deg
    h_angles = [float(h) for h in range(0, 361, 10)]
    profile = ies.parse(_make_ies(v_angles, h_angles, _asymmetric_downlight))
    spot_angle = 60.0
    pixels, chosen = ies.spot_projector(profile, spot_angle_deg=spot_angle, size=256)
    assert pixels.shape == (256, 256, 3) and chosen == spot_angle
    peak = profile.peak_candela
    tan_a = math.tan(math.radians(spot_angle))

    # Nine light-local directions (dx, dy, dz) with dz < 0 inside the 60-degree cone.
    raw_dirs = [
        (0.0, 0.0, -1.0),
        (0.5, 0.0, -1.0),
        (0.0, 0.5, -1.0),
        (-0.5, 0.0, -1.0),
        (0.0, -0.5, -1.0),
        (0.8, 0.6, -1.0),
        (-0.7, 0.7, -1.0),
        (-0.9, -0.4, -1.0),
        (0.6, -0.9, -1.0),
    ]
    for dx, dy, dz in raw_dirs:
        length = math.sqrt(dx * dx + dy * dy + dz * dz)
        nx, ny, nz = dx / length, dy / length, dz / length
        theta_deg = math.degrees(math.acos(-nz))
        phi_deg = math.degrees(math.atan2(ny, nx)) % 360.0
        expected = _asymmetric_downlight(theta_deg, phi_deg) / peak
        # Godot's SpotLight3D perspective + light_storage.cpp Y flip:
        u = 0.5 + 0.5 * (nx / (-nz * tan_a))
        v = 0.5 - 0.5 * (ny / (-nz * tan_a))
        got = _bilinear_sample_linear(pixels, u, v)
        assert got == pytest.approx(expected, rel=0.02), (dx, dy, dz, got, expected)


def _godot_omni_uv(vx: float, vy: float, vz: float) -> tuple[float, float]:
    """Exact Godot scene_forward_lights_inc.glsl (671-684) -> copy_to_fb.glsl MODE_PANORAMA_TO_DP (113-138)."""
    half_idx = 1.0 if vz >= 0.0 else 0.0
    denom = 1.0 + abs(vz)
    dp_u = (vx / denom) * 0.5 + 0.5
    dp_v = (vy / denom) * 0.5 + 0.5
    side = half_idx * 2.0 - 1.0
    nx, ny = dp_u * 2.0 - 1.0, dp_v * 2.0 - 1.0
    nz = 0.5 - 0.5 * (nx * nx + ny * ny)
    nx, ny, nz = -side * nx, -side * ny, -side * nz
    nlen = math.sqrt(nx * nx + ny * ny + nz * nz)
    nx, ny, nz = nx / nlen, ny / nlen, nz / nlen
    st_x = math.atan2(nx, nz)
    if st_x < 0.0:
        st_x += 2.0 * math.pi
    st_y = math.acos(min(max(ny, -1.0), 1.0))
    u, v = st_x / (2.0 * math.pi), st_y / math.pi
    if side < 0.0:
        u, v = 1.0 - u, 1.0 - v
    return u, v


def test_omni_projector_matches_analytic_candela_through_godot_dp_mapping_at_nine_directions() -> None:
    v_angles = [i * 2.5 for i in range(0, 73)]  # 0..180 deg
    h_angles = [float(h) for h in range(0, 361, 10)]
    profile = ies.parse(_make_ies(v_angles, h_angles, _asymmetric_full_sphere))
    pixels = ies.omni_projector(profile, size=256)
    assert pixels.shape == (256, 512, 3)
    peak = profile.peak_candela

    # Nine 3D directions spanning -Z and +Z hemispheres, lower, equator, upper and all 4 azimuth quadrants.
    raw_dirs = [
        (0.0, -1.0, -0.05),  # near nadir, -Z half
        (0.4, -0.8, -0.5),
        (-0.6, -0.5, -0.6),
        (0.7, -0.3, 0.6),  # +Z half, lower
        (-0.5, -0.4, 0.8),
        (0.9, 0.0, -0.4),  # equator, -Z half
        (-0.8, 0.0, 0.6),  # equator, +Z half
        (0.4, 0.7, -0.6),  # upper, -Z half
        (-0.3, 0.8, 0.5),  # upper, +Z half
    ]
    for dx, dy, dz in raw_dirs:
        length = math.sqrt(dx * dx + dy * dy + dz * dz)
        vx, vy, vz = dx / length, dy / length, dz / length
        u, v = _godot_omni_uv(vx, vy, vz)
        # Unified orientation: nadir -Y, horizontal 0 along +X, 90 along -Z.
        theta_deg = math.degrees(math.acos(-vy))
        phi_deg = math.degrees(math.atan2(-vz, vx)) % 360.0
        expected = _asymmetric_full_sphere(theta_deg, phi_deg) / peak
        got = _bilinear_sample_linear(pixels, u, v)
        assert got == pytest.approx(expected, rel=0.02), (dx, dy, dz, got, expected)


def test_spot_and_omni_projectors_agree_at_nine_world_directions() -> None:
    """From one asymmetric profile, a downward-aimed SpotLight3D and an unrotated OmniLight3D must read out the
    same candela through their own Godot engine mappings at nine world directions (within 2 percent)."""
    v_angles = [i * 2.5 for i in range(0, 25)] + [70.0, 90.0]
    h_angles = [float(h) for h in range(0, 361, 10)]
    profile = ies.parse(_make_ies(v_angles, h_angles, _asymmetric_downlight))
    spot_angle = 60.0
    spot_pixels, _ = ies.spot_projector(profile, spot_angle_deg=spot_angle, size=256)
    omni_pixels = ies.omni_projector(profile, size=256)
    tan_a = math.tan(math.radians(spot_angle))
    peak = profile.peak_candela

    # Nine downward world directions (wx, wy, wz) inside the 60-degree cone across all four quadrants.
    world_dirs = [
        (0.0, -1.0, 0.0),
        (0.5, -1.0, 0.0),
        (0.0, -1.0, -0.5),
        (-0.5, -1.0, 0.0),
        (0.0, -1.0, 0.5),
        (0.8, -1.0, -0.6),
        (-0.7, -1.0, -0.7),
        (-0.9, -1.0, 0.4),
        (0.6, -1.0, 0.9),
    ]
    for dx, dy, dz in world_dirs:
        length = math.sqrt(dx * dx + dy * dy + dz * dz)
        wx, wy, wz = dx / length, dy / length, dz / length
        # Spot rotated (-90, 0, 0): local (sx, sy, sz) = (wx, -wz, wy).
        sx, sy, sz = wx, -wz, wy
        u_spot = 0.5 + 0.5 * (sx / (-sz * tan_a))
        v_spot = 0.5 - 0.5 * (sy / (-sz * tan_a))
        spot_val = _bilinear_sample_linear(spot_pixels, u_spot, v_spot)

        # Omni unrotated: local = world (wx, wy, wz).
        u_omni, v_omni = _godot_omni_uv(wx, wy, wz)
        omni_val = _bilinear_sample_linear(omni_pixels, u_omni, v_omni)

        expected = _asymmetric_downlight(math.degrees(math.acos(-wy)), math.degrees(math.atan2(-wz, wx)) % 360.0) / peak
        assert spot_val == pytest.approx(omni_val, rel=0.02), (wx, wy, wz, spot_val, omni_val)
        assert spot_val == pytest.approx(expected, rel=0.02), (wx, wy, wz, spot_val, expected)


def test_cli_service_and_mcp_export_projector_and_sidecar_json(
    settings: Settings, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    import anyio
    from mcp import Client

    ies_file = tmp_path / "lamp.ies"
    v_angles = [float(v) for v in range(0, 95, 5)]
    ies_file.write_text(
        _make_ies(v_angles, [0.0], lambda v, _h: 500.0 * max(0.0, math.cos(math.radians(v)))), encoding="utf-8"
    )
    platform = Platform(settings)
    spot = platform.ies(str(ies_file), "spot", str(tmp_path / "spot.png"), spot_angle=60.0, size=128)
    again = platform.ies(str(ies_file), "spot", str(tmp_path / "spot2.png"), spot_angle=60.0, size=128)
    assert (tmp_path / "spot.png").read_bytes() == (tmp_path / "spot2.png").read_bytes()
    assert spot["ok"] and spot["size"] == [128, 128] and spot["spot_angle_deg"] == 60.0
    assert spot["peak_candela"] == pytest.approx(500.0)
    assert spot["total_lumens"] == pytest.approx(500.0 * math.pi, rel=0.002)
    assert again["beam_angle_deg"] == pytest.approx(120.0, abs=0.5)
    sidecar = json.loads((tmp_path / "spot.json").read_text(encoding="utf-8"))
    assert sidecar["image"] == "spot.png" and sidecar["color_space"] == "srgb" and sidecar["kind"] == "spot"

    # CLI path and default output under artifacts/ies/.
    code = cli.main(["ies", str(ies_file), "--kind", "omni", "--size", "64"])
    assert code == 0
    cli_report = json.loads(capsys.readouterr().out)
    assert Path(cli_report["path"]) == settings.artifacts / "ies" / "lamp_omni.png"
    assert cli_report["size"] == [128, 64] and cli_report["spot_angle_deg"] is None

    # Scope enforcement and invalid arguments.
    with pytest.raises(AaaError):
        platform.ies(str(ies_file), "spot", "/etc/ies.png")
    with pytest.raises(AaaError):
        platform.ies(str(ies_file), "spot", str(tmp_path / "bad.png"), spot_angle=95.0)

    # MCP wrapper.
    async def run_mcp() -> dict[str, Any]:
        async with Client(mcp_server.server) as client:
            res = await client.call_tool(
                "import_ies", {"source": str(ies_file), "kind": "spot", "out": str(tmp_path / "mcp.png"), "size": 64}
            )
            assert not res.is_error
            return json.loads(res.content[0].text)  # type: ignore[union-attr]

    mcp_out = anyio.run(run_mcp)
    assert mcp_out["ok"] and (tmp_path / "mcp.png").is_file() and (tmp_path / "mcp.json").is_file()


@pytest.mark.godot
@pytest.mark.render
def test_rendered_ies_spot_and_omni_match_candela_times_cos3_at_nine_floor_points(
    settings: Settings, tmp_path: Path
) -> None:
    """R15 acceptance criterion: a SpotLight3D (and OmniLight3D) driven by AaaIesLight shining onto a white matte
    floor matches candela * cos^3(theta) / H^2 within 10 percent at nine sample points."""
    ies_file = tmp_path / "asymmetric.ies"
    v_angles = [i * 2.5 for i in range(0, 25)] + [70.0, 90.0]
    h_angles = [float(h) for h in range(0, 361, 10)]
    ies_file.write_text(_make_ies(v_angles, h_angles, _asymmetric_downlight), encoding="utf-8")

    platform = Platform(settings)
    spot_meta = platform.ies(str(ies_file), "spot", str(tmp_path / "spot.png"), spot_angle=60.0, size=256)
    omni_meta = platform.ies(str(ies_file), "omni", str(tmp_path / "omni.png"), size=256)
    peak = spot_meta["peak_candela"]

    render_dir = tmp_path / "renders"
    lines = platform.build(
        "res://addons/aaa_render/ies_check.gd",
        [str(render_dir), spot_meta["json"], omni_meta["json"]],
        rendered=True,
    )["lines"]
    stats = json.loads(next(line for line in lines if line.startswith("BUILD IES ")).removeprefix("BUILD IES "))
    assert stats["spot"]["state"]["applied"] and stats["spot"]["shadow_enabled"]
    assert stats["omni"]["state"]["applied"] and stats["omni"]["shadow_enabled"]

    height = float(stats["height_m"])
    light_range = float(stats["range_m"])
    ppm = float(stats["pixels_per_meter"])
    cx, cy = stats["size"][0] * 0.5, stats["size"][1] * 0.5

    # Nine floor sample points (x, z) in meters: nadir, 4 on r = 1.0 m, 4 on r = 1.8 m (theta <= 42 deg < 60 deg).
    r2 = 1.8 / math.sqrt(2.0)
    points = [
        (0.0, 0.0),
        (1.0, 0.0),
        (0.0, -1.0),
        (-1.0, 0.0),
        (0.0, 1.0),
        (r2, -r2),
        (-r2, -r2),
        (-r2, r2),
        (r2, r2),
    ]

    def linear_frame(name: str) -> np.ndarray:
        raw = np.asarray(Image.open(render_dir / f"{name}.png").convert("RGB"), dtype=np.float64) / 255.0
        return _srgb_to_linear(raw).mean(axis=2)

    spot_img = linear_frame("spot")
    omni_img = linear_frame("omni")
    spot_energy = float(stats["spot"]["energy"])
    omni_energy = float(stats["omni"]["energy"])

    for x, z in points:
        col, row = round(cx + x * ppm), round(cy + z * ppm)
        d = math.sqrt(x * x + z * z + height * height)
        cos_theta = height / d
        theta_deg = math.degrees(math.acos(cos_theta))
        range_window = max(1.0 - (d / light_range) ** 4, 0.0) ** 2
        falloff = (cos_theta**3 / (height * height)) * range_window

        # Both lights share one world orientation: horizontal 0 along +X, 90 along -Z.
        phi = math.degrees(math.atan2(-z, x)) % 360.0
        candela_norm = _asymmetric_downlight(theta_deg, phi) / peak
        spot_expected = spot_energy * candela_norm * falloff
        omni_expected = omni_energy * candela_norm * falloff
        spot_seen = float(spot_img[row - 2 : row + 3, col - 2 : col + 3].mean())
        omni_seen = float(omni_img[row - 2 : row + 3, col - 2 : col + 3].mean())
        assert spot_seen == pytest.approx(spot_expected, rel=0.10), (x, z, spot_seen, spot_expected)
        assert omni_seen == pytest.approx(omni_expected, rel=0.10), (x, z, omni_seen, omni_expected)
        assert spot_seen == pytest.approx(omni_seen, rel=0.10), (x, z, spot_seen, omni_seen)

    # Confirm the asymmetric lit pattern agrees across the whole inner floor disc (r <= 2.0 m, well inside 60 deg).
    yy, xx = np.mgrid[0 : spot_img.shape[0], 0 : spot_img.shape[1]]
    disc = np.hypot((xx - cx) / ppm, (yy - cy) / ppm) <= 2.0
    assert float(np.abs(spot_img[disc] - omni_img[disc]).mean()) < 0.015


def _showcase_narrow(v_deg: float, _h_deg: float) -> float:
    """Narrow downlight producing a soft architectural wall scallop (beam angle ~42 deg)."""
    return 1000.0 * math.exp(-((v_deg / 24.0) ** 2.8))


def _showcase_batwing(v_deg: float, _h_deg: float) -> float:
    """Batwing distribution: dim nadir centre (6%) and crisp off-axis peak ring near 35 degrees."""
    cutoff = 1.0 if v_deg <= 52.0 else max(0.0, (66.0 - v_deg) / 14.0)
    return 1000.0 * cutoff * (0.06 + 0.94 * math.exp(-(((v_deg - 35.0) / 9.0) ** 2)))


def _showcase_street(v_deg: float, h_deg: float) -> float:
    """Asymmetric street-light distribution: strong throw along +X (phi ~ 15 deg, peak ~ 46 deg), sharp house-side
    cutoff toward -X."""
    vr = math.radians(v_deg)
    hr = math.radians(h_deg - 15.0)
    cutoff = 1.0 if v_deg <= 66.0 else max(0.0, (78.0 - v_deg) / 12.0)
    side = 0.04 + 0.96 * ((0.5 + 0.5 * math.cos(hr)) ** 3.2)
    lobe = 0.08 * max(0.0, math.cos(vr)) + 1.0 * math.exp(-(((v_deg - 46.0) / 16.0) ** 2)) * side
    pole = math.sin(min(vr * 3.0, math.pi / 2.0))
    return 1000.0 * cutoff * ((1.0 - pole) * 0.12 + pole * lobe)


@pytest.mark.godot
@pytest.mark.render
def test_showcase_renders_plain_narrow_batwing_and_street_profiles(settings: Settings, tmp_path: Path) -> None:
    """Wall-graze showcase (1280 x 720, same camera, energy and warm light): plain SpotLight3D vs narrow downlight,
    batwing and asymmetric street-light IES profiles. Copies frames to AAA_KEEP_PICTURES when set."""
    v_angles = [i * 2.5 for i in range(0, 37)]  # 0..90 deg
    h_angles = [float(h) for h in range(0, 361, 10)]
    platform = Platform(settings)

    specs: list[tuple[str, list[float], Callable[[float, float], float]]] = [
        ("narrow", [0.0], _showcase_narrow),
        ("batwing", [0.0], _showcase_batwing),
        ("street", h_angles, _showcase_street),
    ]
    jsons: list[str] = []
    for name, hs, fn in specs:
        ies_path = tmp_path / f"{name}.ies"
        ies_path.write_text(_make_ies(v_angles, hs, fn), encoding="utf-8")
        meta = platform.ies(str(ies_path), "spot", str(tmp_path / f"{name}.png"), spot_angle=78.0, size=256)
        jsons.append(meta["json"])

    render_dir = tmp_path / "showcase"
    lines = platform.build(
        "res://addons/aaa_render/ies_check.gd", ["showcase", str(render_dir), *jsons], rendered=True
    )["lines"]
    stats = json.loads(
        next(line for line in lines if line.startswith("BUILD IES SHOWCASE ")).removeprefix("BUILD IES SHOWCASE ")
    )
    assert stats["size"] == [1280, 720]
    energies = {round(float(entry["energy"]), 4) for entry in stats["frames"].values()}
    assert len(energies) == 1, f"all four frames must share one energy, got {energies}"

    names = ("plain", "narrow", "batwing", "street")
    keep_dir = os.environ.get("AAA_KEEP_PICTURES")
    if keep_dir:
        dest = Path(keep_dir)
        dest.mkdir(parents=True, exist_ok=True)
        for name in names:
            shutil.copy2(render_dir / f"{name}.png", dest / f"{name}.png")

    frames: dict[str, np.ndarray] = {}
    for name in names:
        arr = np.asarray(Image.open(render_dir / f"{name}.png").convert("RGB"), dtype=np.float64)
        assert arr.shape == (720, 1280, 3)
        clipped = float((arr.max(axis=2) >= 254.0).mean())
        assert clipped <= 0.02, f"{name}.png clipped to white over {clipped:.3%} of the frame (> 2%)"
        # Warm plaster & warm light: red channel clearly exceeds blue channel across the frame.
        assert float(arr[..., 0].mean()) > float(arr[..., 2].mean()) + 4.0, f"{name}.png is not warm"
        frames[name] = arr / 255.0

    # Every pair among the four frames must differ clearly (stated mean absolute pixel difference >= 0.025).
    min_mean_diff = 0.025
    for first, second in itertools.combinations(names, 2):
        diff = float(np.abs(frames[first] - frames[second]).mean())
        assert diff >= min_mean_diff, f"{first} vs {second} mean diff {diff:.4f} < {min_mean_diff}"

    # Street profile throws strongly to the right (+X) while plain/narrow/batwing remain left-right symmetric.
    for sym in ("plain", "narrow", "batwing"):
        left = float(frames[sym][:, :640].mean())
        right = float(frames[sym][:, 640:].mean())
        assert abs(right - left) < 0.01, f"{sym} should be symmetric: left={left:.4f} right={right:.4f}"
    street_left = float(frames["street"][:, :640].mean())
    street_right = float(frames["street"][:, 640:].mean())
    assert street_right > 1.35 * street_left, (
        f"street should throw right: left={street_left:.4f} right={street_right:.4f}"
    )

    # Batwing puts a much higher share of wall light into wide off-axis wings than the narrow downlight.
    def wing_to_centre(img: np.ndarray) -> float:
        wall = img[120:540]
        centre = float(wall[:, 540:740].mean())
        wings = float(np.concatenate([wall[:, 160:420], wall[:, 860:1120]], axis=1).mean())
        return wings / max(centre, 1e-6)

    assert wing_to_centre(frames["batwing"]) > 1.3 * wing_to_centre(frames["narrow"])
