"""Scanned material ingest (scan.py, aaa scan-material, MCP scan_material): de-lighting against known synthetic
truth, albedo range enforcement, seamless minimum-error cut tiling, provenance/licence and scope checks."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from mcp import Client
from PIL import Image
from scipy import ndimage

from aaa_platform import cli, mcp_server, provenance, scan
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform
from aaa_platform.validate import BRIGHTEST_ALBEDO, DARKEST_ALBEDO

PROVENANCE = {"source": "https://example.org/scans/wall_01", "author": "Test Photographer", "licence": "CC0 1.0"}


def _fractal_noise(rng: np.random.Generator, size: int, freqs: tuple[tuple[float, float], ...]) -> np.ndarray:
    """Zero-mean unit-std multi-octave smooth noise (non-periodic so tiling is genuinely tested)."""
    pad = size + size // 2
    fy, fx = np.meshgrid(np.fft.fftfreq(pad) * pad, np.fft.rfftfreq(pad) * pad, indexing="ij")
    radius = np.hypot(fx, fy)
    field = np.zeros((pad, pad), dtype=np.float64)
    for freq, amp in freqs:
        band = np.exp(-0.5 * ((radius - freq) / max(freq * 0.45, 1.0)) ** 2) * (radius > 0.5)
        part = np.fft.irfft2(band * np.exp(2j * np.pi * rng.random(radius.shape)), s=(pad, pad))
        field += amp * part / max(float(part.std()), 1e-9)
    crop = field[:size, :size]
    result: np.ndarray = (crop - crop.mean()) / max(float(crop.std()), 1e-9)
    return result


def _synthetic_scan(
    size: int = 256,
    *,
    seed: int = 7,
    bake_occlusion: bool = False,
    achromatic_split: bool = False,
    diagonal_border: bool = False,
) -> dict[str, np.ndarray]:
    """Known ground-truth material: two materials with a hard border, noise, dark stains, height, normals and light."""
    rng = np.random.default_rng(seed)
    y, x = np.mgrid[0:size, 0:size]
    u, v = (x + 0.5) / size * 2.0 - 1.0, (y + 0.5) / size * 2.0 - 1.0

    side_mask = (x + y < size) if diagonal_border else (x < size // 2)
    mat_a = np.array([0.46, 0.46, 0.46] if achromatic_split else [0.48, 0.45, 0.40])
    mat_b = np.array([0.22, 0.22, 0.22] if achromatic_split else [0.26, 0.16, 0.12])
    grain = _fractal_noise(rng, size, ((10.0, 0.6), (26.0, 0.4), (60.0, 0.25)))
    albedo = np.where(side_mask[..., None], mat_a, mat_b) * np.exp(0.10 * grain[..., None])

    stain_mask = np.zeros((size, size), dtype=bool)
    stain_factor = np.ones((size, size, 3), dtype=np.float64)
    for cx, cy, rad in ((44, 48, 12), (82, 165, 10), (55, 205, 14), (178, 60, 11), (205, 140, 13), (168, 210, 9)):
        r2 = ((x - cx) ** 2 + (y - cy) ** 2) / float(rad**2)
        stain_mask |= r2 < 0.7
        stain_factor *= 1.0 - np.exp(-0.5 * (r2**1.5))[..., None] * np.array([0.42, 0.48, 0.55])
    albedo = np.clip(albedo * stain_factor, 0.03, 0.85)

    height_raw = _fractal_noise(rng, size, ((6.0, 0.55), (16.0, 0.35), (36.0, 0.20)))
    for px, py, rad in ((64, 110, 5), (190, 95, 6), (110, 200, 4), (150, 175, 5)):
        height_raw -= 2.2 * np.exp(-((x - px) ** 2 + (y - py) ** 2) / (2.0 * rad**2))
    height = (height_raw - height_raw.min()) / max(float(height_raw.max() - height_raw.min()), 1e-9)

    dh_dy, dh_dx = np.gradient(height)
    normals = np.stack([-10.0 * dh_dx, 10.0 * dh_dy, np.ones_like(height)], axis=-1)
    normals /= np.linalg.norm(normals, axis=-1, keepdims=True)

    sun_dir = np.array([0.55, 0.38, 0.743], dtype=np.float64)
    sun_dir /= np.linalg.norm(sun_dir)
    ndotl = np.maximum(0.0, np.tensordot(normals, sun_dir, axes=([-1], [0])))
    ao = scan.cavity_occlusion(height, normal=normals) if bake_occlusion else np.ones_like(height)
    vignette = np.exp(-0.42 * (u**2 + v**2) + 0.20 * u - 0.14 * v)
    lit = albedo * (0.32 * ao + 0.78 * ndotl)[..., None] * vignette[..., None]
    lit *= 0.88 / max(float(lit.max()), 1e-6)
    return {
        "true_albedo": albedo,
        "lit_albedo": lit,
        "normal": normals,
        "height": height,
        "side_mask": side_mask,
        "stain_mask": stain_mask,
    }


def _scale_matched_rms(est: np.ndarray, truth: np.ndarray) -> float:
    scale = float(np.sum(est * truth) / max(float(np.sum(est * est)), 1e-12))
    return float(np.sqrt(np.mean((est * scale - truth) ** 2)))


def _save_srgb(linear_rgb: np.ndarray, path: Path) -> None:
    Image.fromarray(np.round(scan.linear_to_srgb(linear_rgb) * 255.0).clip(0, 255).astype(np.uint8), "RGB").save(path)


def _save_normal(normals: np.ndarray, path: Path) -> None:
    Image.fromarray(np.round(np.clip(normals * 0.5 + 0.5, 0.0, 1.0) * 255.0).astype(np.uint8), "RGB").save(path)


def _save_gray(field: np.ndarray, path: Path, *, sixteen_bit: bool = False) -> None:
    clipped = np.clip(field, 0.0, 1.0)
    if sixteen_bit:
        Image.fromarray(np.round(clipped * 65535.0).astype(np.uint16)).save(path)
    else:
        Image.fromarray(np.round(clipped * 255.0).astype(np.uint8), "L").save(path)


def _ratio(linear_rgb: np.ndarray, mask: np.ndarray) -> float:
    luma = scan.luminance(linear_rgb)
    return float(luma[mask].mean() / luma[~mask].mean())


# --- de-lighting accuracy ---------------------------------------------------------------------------------------


def test_delighting_removes_sun_and_vignette_while_keeping_materials_and_stains() -> None:
    scene = _synthetic_scan(256, seed=7)
    truth, lit, side = scene["true_albedo"], scene["lit_albedo"], scene["side_mask"]
    raw_rms, true_ratio = _scale_matched_rms(lit, truth), _ratio(truth, side)

    with_normals, stats_n = scan.delight(lit, normal=scene["normal"], height=scene["height"])
    red_n = 1.0 - _scale_matched_rms(with_normals, truth) / raw_rms
    assert red_n >= 0.60, f"expected >= 60% RMS reduction with normals, got {red_n:.1%} ({stats_n})"
    assert abs(_ratio(with_normals, side) - true_ratio) / true_ratio < 0.05

    low_only, stats_lf = scan.delight(lit)
    red_lf = 1.0 - _scale_matched_rms(low_only, truth) / raw_rms
    assert red_lf >= 0.40, f"expected >= 40% RMS reduction from low-freq alone, got {red_lf:.1%} ({stats_lf})"
    assert abs(_ratio(low_only, side) - true_ratio) / true_ratio < 0.05

    assert float(scan.luminance(with_normals).mean()) == pytest.approx(float(scan.luminance(lit).mean()), rel=1e-4)
    clean_l, stain_l = side & ~scene["stain_mask"], side & scene["stain_mask"]
    true_drop = float(scan.luminance(truth)[stain_l].mean() / scan.luminance(truth)[clean_l].mean())
    got_drop = float(scan.luminance(with_normals)[stain_l].mean() / scan.luminance(with_normals)[clean_l].mean())
    assert abs(got_drop - true_drop) < 0.05


@pytest.mark.parametrize(("achromatic", "diagonal"), [(True, False), (False, True)])
def test_hard_material_borders_survive_achromatic_and_diagonal_splits(achromatic: bool, diagonal: bool) -> None:
    scene = _synthetic_scan(256, seed=11, achromatic_split=achromatic, diagonal_border=diagonal)
    true_ratio = _ratio(scene["true_albedo"], scene["side_mask"])
    delit, _ = scan.delight(scene["lit_albedo"], normal=scene["normal"])
    assert abs(_ratio(delit, scene["side_mask"]) - true_ratio) / true_ratio < 0.05


@pytest.mark.parametrize("seed", [7, 19, 31])
def test_evenly_lit_input_is_left_almost_unchanged(seed: int) -> None:
    scene = _synthetic_scan(256, seed=seed)
    truth = scene["true_albedo"]
    truth_rms = float(np.sqrt(np.mean(truth**2)))
    flat_n = np.broadcast_to(np.array([0.0, 0.0, 1.0]), truth.shape).copy()
    cases: tuple[dict[str, Any], ...] = (
        {},
        {"normal": scene["normal"]},
        {"normal": scene["normal"], "height": scene["height"]},
        {"normal": flat_n, "height": np.full(truth.shape[:2], 0.5)},
    )
    for kwargs in cases:
        out, _ = scan.delight(truth, **kwargs)
        rel_change = float(np.sqrt(np.mean((out - truth) ** 2))) / truth_rms
        assert rel_change < 0.02, f"seed {seed} evenly lit input changed {rel_change:.2%} with {list(kwargs)}"


def test_cavity_occlusion_improves_baked_crevices_and_is_clamped() -> None:
    scene = _synthetic_scan(256, seed=23, bake_occlusion=True)
    truth, lit = scene["true_albedo"], scene["lit_albedo"]
    no_h, _ = scan.delight(lit, normal=scene["normal"])
    with_h, stats = scan.delight(lit, normal=scene["normal"], height=scene["height"])
    assert 0.05 < stats["occlusion_undo"] <= scan.MAX_OCCLUSION_UNDO
    assert _scale_matched_rms(with_h, truth) < _scale_matched_rms(no_h, truth)


# --- albedo range enforcement -----------------------------------------------------------------------------------


def test_albedo_range_clamps_within_limit_and_refuses_excessive_clamping(settings: Settings, tmp_path: Path) -> None:
    rng = np.random.default_rng(3)
    base = np.full((64, 64, 3), 0.30, dtype=np.float64) + rng.normal(0.0, 0.02, (64, 64, 3))
    base[:4, :52] = 0.002  # ~5% below DARKEST_ALBEDO
    base[-3:, :40] = 0.99  # ~3% above BRIGHTEST_ALBEDO (8% total < 15% limit)
    _save_srgb(base, tmp_path / "scan.png")

    result = Platform(settings).scan_material(
        str(tmp_path / "scan.png"), str(tmp_path / "out"), tile=False, **PROVENANCE
    )
    assert 0.04 < result["albedo_range"]["clamped_share"] <= 0.15
    saved = scan.srgb_to_linear(np.asarray(Image.open(result["albedo"]).convert("RGB"), np.float64) / 255.0)
    saved_luma = scan.luminance(saved)
    assert float(saved_luma.min()) >= DARKEST_ALBEDO and float(saved_luma.max()) <= BRIGHTEST_ALBEDO

    with pytest.raises(AaaError) as error:
        Platform(settings).scan_material(
            str(tmp_path / "scan.png"), str(tmp_path / "fail_out"), max_clamp=0.02, tile=False, **PROVENANCE
        )
    assert error.value.code == "albedo_out_of_range" and not (tmp_path / "fail_out_albedo.png").exists()


# --- seamless tiling seam test ----------------------------------------------------------------------------------


def test_tiling_removes_wrapped_seams_without_blurring_and_shares_one_cut(settings: Settings, tmp_path: Path) -> None:
    rng = np.random.default_rng(41)
    size = 192
    y, x = np.mgrid[0:size, 0:size]
    tex = _fractal_noise(rng, size, ((8.0, 0.5), (20.0, 0.4), (48.0, 0.3)))
    mottle = np.sin(x / size * 2.1 + 0.3) * np.cos(y / size * 2.4 - 0.5)
    base = np.stack([0.36 + 0.09 * tex, 0.32 + 0.08 * tex, 0.28 + 0.07 * tex], axis=-1)
    albedo = np.clip(base * (1.0 + 0.25 * mottle[..., None]), 0.05, 0.80)
    height = np.clip(0.5 + 0.22 * tex + 0.15 * mottle, 0.0, 1.0)
    dh_dy, dh_dx = np.gradient(height)
    normals = np.stack([-8.0 * dh_dx, 8.0 * dh_dy, np.ones_like(height)], axis=-1)
    normals /= np.linalg.norm(normals, axis=-1, keepdims=True)
    roughness = np.clip(0.65 - 0.12 * tex, 0.1, 0.95)

    def border_vs_p99(img: np.ndarray) -> tuple[float, float, float, float]:
        p99_x = float(np.percentile(np.linalg.norm(np.diff(img, axis=1), axis=-1), 99))
        p99_y = float(np.percentile(np.linalg.norm(np.diff(img, axis=0), axis=-1), 99))
        wrap_x = float(np.linalg.norm(img[:, 0] - img[:, -1], axis=-1).mean())
        wrap_y = float(np.linalg.norm(img[0, :] - img[-1, :], axis=-1).mean())
        return wrap_x, p99_x, wrap_y, p99_y

    def grad_energy(img: np.ndarray) -> float:
        return float(np.mean(np.diff(img, axis=1) ** 2) + np.mean(np.diff(img, axis=0) ** 2))

    raw_wx, raw_px, raw_wy, raw_py = border_vs_p99(albedo)
    assert raw_wx > raw_px * 0.5 or raw_wy > raw_py * 0.5, "raw scan must actually have a border seam"

    _save_srgb(albedo, tmp_path / "albedo.png")
    _save_normal(normals, tmp_path / "normal.png")
    _save_gray(height, tmp_path / "height.png")
    _save_gray(roughness, tmp_path / "rough.png")

    platform = Platform(settings)
    untiled = platform.scan_material(
        str(tmp_path / "albedo.png"),
        str(tmp_path / "untiled"),
        normal=str(tmp_path / "normal.png"),
        height=str(tmp_path / "height.png"),
        tile=False,
        **PROVENANCE,
    )
    assert "roughness" not in untiled and not (tmp_path / "untiled_roughness.png").exists()

    tiled = platform.scan_material(
        str(tmp_path / "albedo.png"),
        str(tmp_path / "tiled"),
        normal=str(tmp_path / "normal.png"),
        height=str(tmp_path / "height.png"),
        roughness=str(tmp_path / "rough.png"),
        **PROVENANCE,
    )
    assert tiled["tiling"]["tiled"] and tiled["size"][0] % 4 == 0 and tiled["size"][1] % 4 == 0

    untiled_lin = scan.srgb_to_linear(np.asarray(Image.open(untiled["albedo"]), np.float64) / 255.0)
    tiled_lin = scan.srgb_to_linear(np.asarray(Image.open(tiled["albedo"]), np.float64) / 255.0)
    wrap_x, p99_x, wrap_y, p99_y = border_vs_p99(tiled_lin)
    assert wrap_x <= p99_x and wrap_y <= p99_y
    ox, oy = tiled["tiling"]["overlap"]
    assert float(np.percentile(np.linalg.norm(np.diff(tiled_lin[:, :ox], axis=1), axis=-1), 95)) <= p99_x
    assert float(np.percentile(np.linalg.norm(np.diff(tiled_lin[:oy, :], axis=0), axis=-1), 95)) <= p99_y
    assert abs(grad_energy(tiled_lin) - grad_energy(untiled_lin)) / grad_energy(untiled_lin) < 0.10

    out_n = np.asarray(Image.open(tiled["normal"]), np.float64) / 255.0 * 2.0 - 1.0
    assert float(np.max(np.abs(np.linalg.norm(out_n, axis=-1) - 1.0))) < 0.03
    out_h = np.asarray(Image.open(tiled["height"]), np.float64) / 255.0
    out_r = np.asarray(Image.open(tiled["roughness"]), np.float64) / 255.0
    assert out_h.shape == out_r.shape == tiled_lin.shape[:2]
    assert float(np.corrcoef(out_h.ravel(), out_r.ravel())[0, 1]) < -0.5, "shared cut keeps maps aligned"


# --- provenance, licences, scope, 16-bit, mismatches, determinism, CLI & MCP ------------------------------------


@pytest.mark.parametrize(
    ("raw", "expected"),
    [
        ("CC0", "CC0 1.0"),
        ("cc0-1.0", "CC0 1.0"),
        ("CC BY", "CC BY"),
        ("cc-by-4.0", "CC BY 4.0"),
        ("CC BY 3.0", "CC BY 3.0"),
    ],
)
def test_accepted_licences_normalise_cleanly(raw: str, expected: str) -> None:
    assert provenance.validate_licence(raw) == expected


@pytest.mark.parametrize(
    "bad_licence",
    [
        "",
        "   ",
        "MIT",
        "GPL-3.0",
        "Proprietary",
        "CC BY-SA 4.0",
        "CC BY-NC 4.0",
        "CC BY-ND 4.0",
        "CC BY-NC-SA 4.0",
        "CC0 2.0",
    ],
)
def test_disallowed_licences_and_empty_provenance_are_refused(
    settings: Settings, tmp_path: Path, bad_licence: str
) -> None:
    _save_srgb(np.full((32, 32, 3), 0.3), tmp_path / "a.png")
    platform = Platform(settings)
    with pytest.raises(AaaError) as error:
        platform.scan_material(str(tmp_path / "a.png"), str(tmp_path / "o"), **{**PROVENANCE, "licence": bad_licence})
    assert error.value.code == "bad_licence"
    for field in ("source", "author"):
        with pytest.raises(AaaError) as missing:
            platform.scan_material(str(tmp_path / "a.png"), str(tmp_path / "o"), **{**PROVENANCE, field: "  "})
        assert missing.value.code == "bad_request"


def test_scope_refusals_for_inputs_and_outputs(settings: Settings, tmp_path: Path) -> None:
    outside = tmp_path.parent / f"{tmp_path.name}-outside"
    outside.mkdir()
    _save_srgb(np.full((32, 32, 3), 0.3), tmp_path / "in.png")
    _save_srgb(np.full((32, 32, 3), 0.3), outside / "out.png")
    platform = Platform(settings)
    calls: list[Any] = [
        lambda: platform.scan_material(str(outside / "out.png"), str(tmp_path / "o"), **PROVENANCE),
        lambda: platform.scan_material(
            str(tmp_path / "in.png"), str(tmp_path / "o"), normal=str(outside / "out.png"), **PROVENANCE
        ),
        lambda: platform.scan_material(
            str(tmp_path / "in.png"), str(tmp_path / "o"), height=str(outside / "out.png"), **PROVENANCE
        ),
        lambda: platform.scan_material(
            str(tmp_path / "in.png"), str(tmp_path / "o"), roughness=str(outside / "out.png"), **PROVENANCE
        ),
        lambda: platform.scan_material(str(tmp_path / "in.png"), str(outside / "o"), **PROVENANCE),
        lambda: platform.scan_material(str(tmp_path / "in.png"), str(settings.artifacts), **PROVENANCE),
        lambda: platform.scan_material(str(tmp_path / "in.png"), "res://", **PROVENANCE),
        lambda: platform.scan_material(
            str(tmp_path / "in.png"), str(settings.root / "src" / "aaa_platform" / "x"), **PROVENANCE
        ),
        lambda: platform.scan_material(str(tmp_path / "in.png"), str(settings.root / "blender" / "x"), **PROVENANCE),
    ]
    for call in calls:
        with pytest.raises(AaaError) as error:
            call()
        assert error.value.code == "bad_path"


def test_16bit_inputs_and_size_mismatches(settings: Settings, tmp_path: Path) -> None:
    y, x = np.mgrid[0:64, 0:64]
    _save_gray(0.25 + 0.50 * (x / 63.0), tmp_path / "albedo16.png", sixteen_bit=True)
    _save_gray(0.2 + 0.6 * np.sin(y / 10.0) ** 2, tmp_path / "height16.png", sixteen_bit=True)
    _save_gray(0.4 + 0.3 * (y / 63.0), tmp_path / "rough16.png", sixteen_bit=True)

    platform = Platform(settings)
    result = platform.scan_material(
        str(tmp_path / "albedo16.png"),
        str(tmp_path / "out16"),
        height=str(tmp_path / "height16.png"),
        roughness=str(tmp_path / "rough16.png"),
        **PROVENANCE,
    )
    out_albedo = np.asarray(Image.open(result["albedo"]), np.float64) / 255.0
    assert 0.25 < float(out_albedo.mean()) < 0.75, "16-bit grayscale albedo must not clip to white"
    for key in ("height", "roughness"):
        with Image.open(result[key]) as img:
            assert img.mode.startswith("I")
            arr = np.asarray(img, np.float64) / 65535.0
            assert float(arr.min()) < 0.5 < float(arr.max())

    _save_srgb(np.full((48, 64, 3), 0.5), tmp_path / "wrong.png")
    for opt in ("normal", "height", "roughness"):
        with pytest.raises(AaaError) as error:
            platform.scan_material(
                str(tmp_path / "albedo16.png"),
                str(tmp_path / "bad"),
                **{opt: str(tmp_path / "wrong.png")},
                **PROVENANCE,
            )
        assert error.value.code == "size_mismatch"


def test_determinism_and_provenance_record(settings: Settings, tmp_path: Path) -> None:
    scene = _synthetic_scan(128, seed=5)
    _save_srgb(scene["lit_albedo"], tmp_path / "lit.png")
    _save_normal(scene["normal"], tmp_path / "nor.png")
    _save_gray(scene["height"], tmp_path / "disp.png")

    platform = Platform(settings)
    first = platform.scan_material(
        str(tmp_path / "lit.png"),
        str(tmp_path / "a" / "brick"),
        normal=str(tmp_path / "nor.png"),
        height=str(tmp_path / "disp.png"),
        source="https://example.org/brick",
        author="Ada",
        licence="cc-by-4.0",
    )
    second = platform.scan_material(
        str(tmp_path / "lit.png"),
        str(tmp_path / "b" / "brick"),
        normal=str(tmp_path / "nor.png"),
        height=str(tmp_path / "disp.png"),
        source="https://example.org/brick",
        author="Ada",
        licence="CC BY 4.0",
    )
    for key in ("albedo", "normal", "height", "record"):
        assert Path(first[key]).read_bytes() == Path(second[key]).read_bytes(), key
    assert json.loads(Path(first["record"]).read_text(encoding="utf-8")) == {
        "id": "brick",
        "maps": ["albedo", "normal", "height"],
        "resolution": f"{first['size'][0]}x{first['size'][1]}",
        "format": "png",
        "source": "https://example.org/brick",
        "author": "Ada",
        "licence": "CC BY 4.0",
        "files": {"brick_albedo.png": "albedo", "brick_normal.png": "normal", "brick_height.png": "height"},
    }


@pytest.mark.anyio
async def test_cli_and_mcp_wire_scan_material(capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    scene = _synthetic_scan(64, seed=9)
    _save_srgb(scene["lit_albedo"], tmp_path / "in.png")
    _save_normal(scene["normal"], tmp_path / "in_nor.png")
    _save_srgb(np.full((32, 32, 3), 0.99), tmp_path / "hot.png")

    ok = cli.main(
        [
            "scan-material",
            str(tmp_path / "in.png"),
            str(tmp_path / "cli_mat"),
            "--normal",
            str(tmp_path / "in_nor.png"),
            "--source",
            "https://example.org/cli",
            "--author",
            "CLI Author",
            "--licence",
            "CC0",
        ]
    )
    out = json.loads(capsys.readouterr().out)
    assert ok == 0 and out["ok"] and Path(out["albedo"]).is_file() and Path(out["record"]).is_file()

    bad_lic = cli.main(
        [
            "scan-material",
            str(tmp_path / "in.png"),
            str(tmp_path / "b1"),
            "--source",
            "s",
            "--author",
            "a",
            "--licence",
            "MIT",
        ]
    )
    assert bad_lic == 2 and json.loads(capsys.readouterr().out)["error"]["code"] == "bad_licence"

    bad_range = cli.main(
        [
            "scan-material",
            str(tmp_path / "hot.png"),
            str(tmp_path / "b2"),
            "--source",
            "s",
            "--author",
            "a",
            "--licence",
            "CC0",
        ]
    )
    assert bad_range == 1 and json.loads(capsys.readouterr().out)["error"]["code"] == "albedo_out_of_range"

    async with Client(mcp_server.server) as client:
        reply = await client.call_tool(
            "scan_material",
            {
                "albedo": str(tmp_path / "in.png"),
                "out": str(tmp_path / "mcp_mat"),
                "source": "https://example.org/mcp",
                "author": "MCP Author",
                "licence": "CC BY 4.0",
            },
        )
    assert not reply.is_error and json.loads(reply.content[0].text)["ok"]


# --- real-scan checks (Poly Haven textures already in the repo) -------------------------------------------------

POLYHAVEN_ROOT = Path(__file__).resolve().parents[1] / "game" / "assets" / "polyhaven"
LFS_HEADER = b"version https://git-lfs.github.com/spec/v1"


def _is_lfs_pointer(path: Path) -> bool:
    with path.open("rb") as f:
        return f.read(len(LFS_HEADER)) == LFS_HEADER


def _load_polyhaven(name: str, size: int = 512) -> tuple[np.ndarray, np.ndarray]:
    diff_p = POLYHAVEN_ROOT / name / f"{name}_diff_2k.jpg"
    nor_p = POLYHAVEN_ROOT / name / f"{name}_nor_gl_2k.jpg"
    if not (diff_p.is_file() and nor_p.is_file()):
        pytest.skip(f"Poly Haven scan {name!r} not present under {POLYHAVEN_ROOT}")
    if _is_lfs_pointer(diff_p) or _is_lfs_pointer(nor_p):
        pytest.skip(f"Poly Haven scan {name!r} is an unfetched Git LFS pointer")
    scale = size / 1024.0
    r0, r1 = round(60 * scale), round(960 * scale)
    c0, c1 = round(40 * scale), round(940 * scale)
    diff_img = Image.open(diff_p).convert("RGB").resize((size, size), Image.Resampling.LANCZOS)
    nor_img = Image.open(nor_p).convert("RGB").resize((size, size), Image.Resampling.LANCZOS)
    orig = scan.srgb_to_linear(np.asarray(diff_img, np.float64) / 255.0)[r0:r1, c0:c1]
    nor = scan._renormalise(np.asarray(nor_img, np.float64) / 255.0 * 2.0 - 1.0)[r0:r1, c0:c1]
    return orig, nor


def _relight_scan(orig: np.ndarray, nor: np.ndarray) -> np.ndarray:
    sun = np.array([0.62, 0.45, 0.64], dtype=np.float64)
    sun /= np.linalg.norm(sun)
    h, w = orig.shape[:2]
    y, x = np.mgrid[0:h, 0:w]
    u, v = (x + 0.5) / w * 2.0 - 1.0, (y + 0.5) / h * 2.0 - 1.0
    ndotl = np.maximum(0.0, np.tensordot(nor, sun, axes=([-1], [0])))
    vig = np.exp(-0.38 * (u**2 + v**2) + 0.3 * u - 0.2 * v)
    lit = orig * (0.3 + 0.9 * ndotl)[..., None] * vig[..., None]
    p999 = float(np.percentile(lit, 99.9))
    result: np.ndarray = lit * (0.9 / p999) if p999 > 0.9 else lit
    return result


def _low_pass_seam_ratio(img: np.ndarray, cut: np.ndarray, axis: int, sigma: float) -> tuple[float, float, float]:
    """Low-pass difference across the two sides of ``cut`` vs the median along 24 random interior paths."""
    arr = img if axis == 0 else np.swapaxes(img, 0, 1)
    h, w = arr.shape[:2]
    lp = ndimage.gaussian_filter(arr, sigma=(sigma, sigma, 0.0), mode="wrap")
    rows = np.arange(h)
    off = max(4, round(sigma))

    def path_diff(path: np.ndarray) -> float:
        return float(np.sqrt(np.mean((lp[rows, (path + off) % w] - lp[rows, (path - off) % w]) ** 2)))

    cut_val = path_diff(cut)
    rng = np.random.default_rng(0)
    lo = max(2 * off, 16)
    shifts = rng.integers(lo, max(lo + 1, w - lo), size=24)
    med_interior = float(np.median([path_diff((cut + int(s)) % w) for s in shifts]))
    return cut_val, med_interior, cut_val / max(med_interior, 1e-9)


def test_two_band_tile_hides_low_pass_step_across_cut_without_blurring() -> None:
    """Two-band seam blending hides broad patch steps across the cut compared with a hard cut without blurring."""
    rng = np.random.default_rng(77)
    size = 256
    macro = _fractal_noise(rng, size, ((3.0, 0.7), (6.0, 0.4)))
    fine = _fractal_noise(rng, size, ((16.0, 0.5), (36.0, 0.4), (70.0, 0.3)))
    albedo = np.clip((0.40 + 0.16 * macro + 0.05 * fine)[..., None] * np.array([1.0, 0.95, 0.9]), 0.04, 0.90)
    tiled = scan.make_tileable(albedo)
    ta = tiled["albedo"]
    ox, oy = tiled["stats"]["overlap"]
    sig = max(6.0, ox / 8.0)

    # Compare against a plain hard cut using the exact same cut paths (proves the low-freq blend does real work).
    cols_x = np.arange(ox)[None, :]
    cost_x = scan._overlap_error({"albedo": albedo}, ox)
    cost_x[:, :2] = cost_x[:, ox - 2 :] = np.inf
    cut_x_raw = scan._dp_path(cost_x)
    hard_x = np.concatenate(
        [np.where((cols_x >= cut_x_raw[:, None])[..., None], albedo[:, :ox], albedo[:, -ox:]), albedo[:, ox:-ox]],
        axis=1,
    )
    cols_y = np.arange(oy)[None, :]
    hard_t = np.swapaxes(hard_x, 0, 1)
    cut_y = tiled["cut_y"]
    hard_xy = np.swapaxes(
        np.concatenate(
            [np.where((cols_y >= cut_y[:, None])[..., None], hard_t[:, :oy], hard_t[:, -oy:]), hard_t[:, oy:-oy]],
            axis=1,
        ),
        0,
        1,
    )

    cut_2b_x, _, rx = _low_pass_seam_ratio(ta, tiled["cut_x"], 0, sigma=sig)
    cut_2b_y, _, ry = _low_pass_seam_ratio(ta, cut_y, 1, sigma=sig)
    cut_hd_x, _, _ = _low_pass_seam_ratio(hard_xy, tiled["cut_x"], 0, sigma=sig)
    cut_hd_y, _, _ = _low_pass_seam_ratio(hard_xy, cut_y, 1, sigma=sig)
    assert rx <= 1.35 and ry <= 1.35, f"visible low-pass step across cut: rx={rx:.2f}x ry={ry:.2f}x"
    assert cut_2b_x < cut_hd_x * 0.75 and cut_2b_y < cut_hd_y * 0.75
    ge_before = float(np.mean(np.diff(albedo, axis=1) ** 2) + np.mean(np.diff(albedo, axis=0) ** 2))
    ge_after = float(np.mean(np.diff(ta, axis=1) ** 2) + np.mean(np.diff(ta, axis=0) ** 2))
    assert abs(ge_after - ge_before) / ge_before < 0.10


def _clean_change_metrics(est: np.ndarray, ref: np.ndarray) -> tuple[float, float]:
    """Scale-matched linear RMS change (relative to ``ref`` RMS) and share of pixels whose luminance moved > 10%."""
    ref_rms = float(np.sqrt(np.mean(ref**2)))
    rms = _scale_matched_rms(est, ref) / max(ref_rms, 1e-12)
    scale = float(np.sum(est * ref) / max(float(np.sum(est * est)), 1e-12))
    y_ref = np.maximum(scan.luminance(ref), 1e-4)
    y_est = scan.luminance(est * scale)
    moved10 = float((np.abs(y_est - y_ref) / y_ref > 0.10).mean())
    return rms, moved10


def test_real_scans_delighting_and_clean_stability() -> None:
    """Checks de-lighting and clean-scan stability on real Poly Haven scans in the repo at 512 px."""
    # Painted plaster wall and concrete wall: clean scans stay under 2% RMS and < 2% pixels > 10%; lit beats baselines.
    for name, min_with_nor, min_no_nor in (
        ("painted_plaster_wall", 0.91, 0.72),
        ("concrete_wall_003", 0.52, 0.43),
    ):
        orig, nor = _load_polyhaven(name, 512)
        lit = _relight_scan(orig, nor)
        raw_rms = _scale_matched_rms(lit, orig)

        clean_n, _ = scan.delight(orig, normal=nor)
        clean_lf, _ = scan.delight(orig)
        lit_n, _ = scan.delight(lit, normal=nor)
        lit_lf, _ = scan.delight(lit)
        cn_pct, cn_m10 = _clean_change_metrics(clean_n, orig)
        cl_pct, cl_m10 = _clean_change_metrics(clean_lf, orig)
        ln_pct = 1.0 - _scale_matched_rms(lit_n, orig) / raw_rms
        ll_pct = 1.0 - _scale_matched_rms(lit_lf, orig) / raw_rms
        assert cn_pct < 0.02 and cn_m10 < 0.02, f"{name} clean+nor drifted ({cn_pct:.2%}, >10%: {cn_m10:.2%})"
        assert cl_pct < 0.02 and cl_m10 < 0.02, f"{name} clean_lf drifted ({cl_pct:.2%}, >10%: {cl_m10:.2%})"
        assert ln_pct >= min_with_nor, f"{name} lit+nor too low ({ln_pct:.1%})"
        assert ll_pct >= min_no_nor, f"{name} lit_lf too low ({ll_pct:.1%})"

    # brown_mud_rocks_01: clean scan stays untouched across all map combos when light is not separable from the
    # mud/rock pattern, notes the skipped stages, and lit cases never get worse than the lit input.
    rocks, rocks_nor = _load_polyhaven("brown_mud_rocks_01", 512)
    disp_p = POLYHAVEN_ROOT / "brown_mud_rocks_01" / "brown_mud_rocks_01_disp_2k.jpg"
    rocks_hgt: np.ndarray | None = None
    if disp_p.is_file() and not _is_lfs_pointer(disp_p):
        r0, r1, c0, c1 = round(60 * 0.5), round(960 * 0.5), round(40 * 0.5), round(940 * 0.5)
        disp_img = Image.open(disp_p).convert("L").resize((512, 512), Image.Resampling.LANCZOS)
        rocks_hgt = (np.asarray(disp_img, np.float64) / 255.0)[r0:r1, c0:c1]

    rocks_lit = _relight_scan(rocks, rocks_nor)
    rocks_raw_rms = _scale_matched_rms(rocks_lit, rocks)
    combos: list[tuple[str, dict[str, Any]]] = [("none", {}), ("nor", {"normal": rocks_nor})]
    if rocks_hgt is not None:
        combos += [("hgt", {"height": rocks_hgt}), ("n+h", {"normal": rocks_nor, "height": rocks_hgt})]
    for tag, kw in combos:
        c_out, c_stats = scan.delight(rocks, **kw)
        c_rms, c_m10 = _clean_change_metrics(c_out, rocks)
        assert c_rms < 0.02 and c_m10 < 0.02, f"brown_mud_rocks_01 clean {tag} drifted ({c_rms:.2%}, >10%: {c_m10:.2%})"
        if "normal" in kw:
            assert "directional light not separable, left as it is" in c_stats["notes"]
        if "height" in kw:
            assert "cavity occlusion not separable, left as it is" in c_stats["notes"]
        l_out, _ = scan.delight(rocks_lit, **kw)
        assert _scale_matched_rms(l_out, rocks) <= rocks_raw_rms + 1e-9, f"brown_mud_rocks_01 lit {tag} got worse"


def test_real_scans_tiling_hides_low_pass_cut_step_and_keeps_sharpness() -> None:
    """Real cropped scans tile with low-pass cut step near interior variation and interior gradient energy intact."""
    for name in ("painted_plaster_wall", "concrete_wall_003", "brown_mud_rocks_01"):
        orig, nor = _load_polyhaven(name, 512)
        tiled = scan.make_tileable(orig, normal=nor)
        ta = tiled["albedo"]
        sig = max(6.0, tiled["stats"]["overlap"][0] / 8.0)

        _, _, rx = _low_pass_seam_ratio(ta, tiled["cut_x"], 0, sigma=sig)
        _, _, ry = _low_pass_seam_ratio(ta, tiled["cut_y"], 1, sigma=sig)
        assert rx <= 1.5 and ry <= 1.5, f"{name}: low-pass seam ratio too high (rx={rx:.2f}x, ry={ry:.2f}x)"

        p99_x = float(np.percentile(np.linalg.norm(np.diff(ta, axis=1), axis=-1), 99))
        p99_y = float(np.percentile(np.linalg.norm(np.diff(ta, axis=0), axis=-1), 99))
        assert float(np.linalg.norm(ta[:, 0] - ta[:, -1], axis=-1).mean()) <= p99_x
        assert float(np.linalg.norm(ta[0, :] - ta[-1, :], axis=-1).mean()) <= p99_y

        ge_before = float(np.mean(np.diff(orig, axis=1) ** 2) + np.mean(np.diff(orig, axis=0) ** 2))
        ge_after = float(np.mean(np.diff(ta, axis=1) ** 2) + np.mean(np.diff(ta, axis=0) ** 2))
        assert abs(ge_after - ge_before) / ge_before < 0.10, (
            f"{name}: gradient energy drifted {ge_after / ge_before:.3f}"
        )


# --- committed 256 px pattern-scan fixtures (Poly Haven, CC0) ---------------------------------------------------

SCAN_FIXTURE_ROOT = Path(__file__).resolve().parent / "data" / "scans"
PATTERN_SCANS = ("roof_tiles_14", "cobblestone_floor_08", "wood_planks_grey")


def _load_fixture_scan(name: str, *, crop: bool = True) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    folder = SCAN_FIXTURE_ROOT / name
    diff_p, nor_p, disp_p = folder / "diff.jpg", folder / "nor_gl.jpg", folder / "disp.jpg"
    assert diff_p.is_file() and nor_p.is_file() and disp_p.is_file(), f"missing fixture maps in {folder}"
    diff = scan.srgb_to_linear(np.asarray(Image.open(diff_p).convert("RGB"), np.float64) / 255.0)
    nor = scan._renormalise(np.asarray(Image.open(nor_p).convert("RGB"), np.float64) / 255.0 * 2.0 - 1.0)
    hgt = np.asarray(Image.open(disp_p).convert("L"), np.float64) / 255.0
    if crop:
        h, w = diff.shape[:2]
        r0, r1 = round(60 * h / 1024.0), round(960 * h / 1024.0)
        c0, c1 = round(40 * w / 1024.0), round(940 * w / 1024.0)
        diff, nor, hgt = diff[r0:r1, c0:c1], nor[r0:r1, c0:c1], hgt[r0:r1, c0:c1]
    return diff, nor, hgt


def test_scan_fixture_files_and_sources_record() -> None:
    """Committed 256 px scan fixtures stay under 60 KB per map and record Poly Haven CC0 provenance."""
    sources_path = SCAN_FIXTURE_ROOT / "SOURCES.md"
    sources_text = sources_path.read_text(encoding="utf-8")
    assert "Poly Haven" in sources_text and "CC0" in sources_text
    for name in PATTERN_SCANS:
        assert f"https://polyhaven.com/a/{name}" in sources_text
        for filename in ("diff.jpg", "nor_gl.jpg", "disp.jpg"):
            path = SCAN_FIXTURE_ROOT / name / filename
            assert path.is_file(), f"missing fixture {path}"
            assert path.stat().st_size < 60_000, f"{path} exceeds 60 KB ({path.stat().st_size} bytes)"
            with Image.open(path) as img:
                assert img.size == (256, 256)


@pytest.mark.parametrize("name", PATTERN_SCANS)
def test_pattern_scans_stay_clean_and_improve_when_lit(name: str) -> None:
    """Clean repeating-pattern scans stay under 2% RMS and < 2% pixels > 10% across all map combos (full and cropped),
    report non-separable stages clearly, and never get worse when lit."""
    for crop in (False, True):
        orig, nor, hgt = _load_fixture_scan(name, crop=crop)
        combos: tuple[tuple[str, dict[str, Any]], ...] = (
            ("none", {}),
            ("nor", {"normal": nor}),
            ("hgt", {"height": hgt}),
            ("n+h", {"normal": nor, "height": hgt}),
        )
        for tag, kw in combos:
            clean_out, clean_stats = scan.delight(orig, **kw)
            c_rms, c_m10 = _clean_change_metrics(clean_out, orig)
            assert c_rms < 0.02 and c_m10 < 0.02, (
                f"{name} ({'crop' if crop else 'full'}) clean {tag}: rms={c_rms:.2%}, >10%={c_m10:.2%}"
            )
            if name == "roof_tiles_14" and tag == "n+h":
                assert "directional light not separable, left as it is" in clean_stats["notes"]
                assert "cavity occlusion not separable, left as it is" in clean_stats["notes"]

    orig, nor, hgt = _load_fixture_scan(name, crop=True)
    lit = _relight_scan(orig, nor)
    raw_rms = _scale_matched_rms(lit, orig)
    for tag, kw in (
        ("none", {}),
        ("nor", {"normal": nor}),
        ("hgt", {"height": hgt}),
        ("n+h", {"normal": nor, "height": hgt}),
    ):
        lit_out, _ = scan.delight(lit, **kw)
        after_rms = _scale_matched_rms(lit_out, orig)
        assert after_rms <= raw_rms + 1e-9, f"{name} lit {tag} got worse ({raw_rms:.4f} -> {after_rms:.4f})"
        assert 1.0 - after_rms / raw_rms >= 0.15, (
            f"{name} lit {tag} did not remove separable shading ({1.0 - after_rms / raw_rms:.1%})"
        )
