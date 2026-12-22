"""3D Gaussian splats (R24 step 1): importer (splats.py), CLI/service wiring and renderer (AaaSplatCloud)."""

from __future__ import annotations

import dataclasses
import json
import math
import os
import shutil
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import cli, splats
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

SH_C0 = 0.28209479177387814
SH_C1 = 0.4886025119029199
SH_C2 = (1.0925484305920792, -1.0925484305920792, 0.31539156525252005, -1.0925484305920792, 0.5462742152960396)
SH_C3 = (
    -0.5900435899266435,
    2.890611442640554,
    -0.4570457994644658,
    0.3731763325901154,
    -0.4570457994644658,
    1.445305721320277,
    -0.5900435899266435,
)


def _write_ply(
    path: Path,
    *,
    pos: np.ndarray,
    dc: np.ndarray,
    opacity_logit: np.ndarray,
    log_scale: np.ndarray,
    rot_wxyz: np.ndarray,
    rest_channel_major: np.ndarray | None = None,
    include_normals: bool = False,
) -> Path:
    """Writes a binary little-endian 3DGS PLY file from numpy arrays."""
    count = int(pos.shape[0])
    rest_cols = 0 if rest_channel_major is None else int(rest_channel_major.shape[1])
    fields: list[tuple[str, str]] = [("x", "<f4"), ("y", "<f4"), ("z", "<f4")]
    if include_normals:
        fields += [("nx", "<f4"), ("ny", "<f4"), ("nz", "<f4")]
    fields += [(f"f_dc_{i}", "<f4") for i in range(3)]
    fields += [(f"f_rest_{i}", "<f4") for i in range(rest_cols)]
    fields += [("opacity", "<f4")]
    fields += [(f"scale_{i}", "<f4") for i in range(3)]
    fields += [(f"rot_{i}", "<f4") for i in range(4)]

    header_lines = ["ply", "format binary_little_endian 1.0", f"element vertex {count}"]
    header_lines += [f"property float {name}" for name, _ in fields]
    header_lines.append("end_header")
    header = ("\n".join(header_lines) + "\n").encode("ascii")

    arr = np.zeros(count, dtype=np.dtype(fields))
    arr["x"], arr["y"], arr["z"] = pos[:, 0], pos[:, 1], pos[:, 2]
    for i in range(3):
        arr[f"f_dc_{i}"] = dc[:, i]
        arr[f"scale_{i}"] = log_scale[:, i]
    for i in range(rest_cols):
        assert rest_channel_major is not None
        arr[f"f_rest_{i}"] = rest_channel_major[:, i]
    arr["opacity"] = opacity_logit
    for i in range(4):
        arr[f"rot_{i}"] = rot_wxyz[:, i]

    path.write_bytes(header + arr.tobytes())
    return path


def _dc_for_srgb(rgb: tuple[float, float, float]) -> np.ndarray:
    """Inverse of ``c_srgb = SH_C0 * f_dc + 0.5``."""
    return np.array([[(c - 0.5) / SH_C0 for c in rgb]], dtype=np.float32)


def _quat_mul(a: np.ndarray, b: np.ndarray) -> np.ndarray:
    w1, x1, y1, z1 = a
    w2, x2, y2, z2 = b
    return np.array(
        [
            w1 * w2 - x1 * x2 - y1 * y2 - z1 * z2,
            w1 * x2 + x1 * w2 + y1 * z2 - z1 * y2,
            w1 * y2 - x1 * z2 + y1 * w2 + z1 * x2,
            w1 * z2 + x1 * y2 - y1 * x2 + z1 * w2,
        ],
        dtype=np.float64,
    )


def _quat_matrix(q: np.ndarray) -> np.ndarray:
    w, x, y, z = q / np.linalg.norm(q)
    return np.array(
        [
            [1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y)],
            [2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x)],
            [2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y)],
        ],
        dtype=np.float64,
    )


def _eval_sh_basis_major(sh: np.ndarray, direction: np.ndarray) -> np.ndarray:
    """Independent evaluation of real SH (degree 0..3) on basis-major ``(K, 3)`` coefficients."""
    x, y, z = (float(v) for v in direction / np.linalg.norm(direction))
    out = SH_C0 * sh[0]
    if sh.shape[0] >= 4:
        out = out + SH_C1 * (-y * sh[1] + z * sh[2] - x * sh[3])
    if sh.shape[0] >= 9:
        xx, yy, zz = x * x, y * y, z * z
        out = (
            out
            + SH_C2[0] * (x * y) * sh[4]
            + SH_C2[1] * (y * z) * sh[5]
            + SH_C2[2] * (2 * zz - xx - yy) * sh[6]
            + SH_C2[3] * (x * z) * sh[7]
            + SH_C2[4] * (xx - yy) * sh[8]
        )
    if sh.shape[0] >= 16:
        xx, yy, zz = x * x, y * y, z * z
        out = (
            out
            + SH_C3[0] * y * (3 * xx - yy) * sh[9]
            + SH_C3[1] * (x * y * z) * sh[10]
            + SH_C3[2] * y * (4 * zz - xx - yy) * sh[11]
            + SH_C3[3] * z * (2 * zz - 3 * xx - 3 * yy) * sh[12]
            + SH_C3[4] * x * (4 * zz - xx - yy) * sh[13]
            + SH_C3[5] * z * (xx - yy) * sh[14]
            + SH_C3[6] * x * (xx - 3 * yy) * sh[15]
        )
    return np.asarray(out + 0.5, dtype=np.float64)


def _srgb_to_linear(img: np.ndarray) -> np.ndarray:
    s = img / 255.0
    return np.where(s <= 0.04045, s / 12.92, ((s + 0.055) / 1.055) ** 2.4)


def _principal_axis_deg(linear_rgb: np.ndarray) -> float:
    """Principal axis angle in degrees in camera (+right, +up) coordinates, in [-90, 90)."""
    w = linear_rgb.mean(axis=2)
    ys, xs = np.indices(w.shape, dtype=np.float64)
    total = float(w.sum())
    assert total > 0.0
    cx = float((w * xs).sum() / total)
    cy = float((w * ys).sum() / total)
    dx = xs - cx
    dy = -(ys - cy)  # image row runs down; camera +Y runs up
    cxx = float((w * dx * dx).sum() / total)
    cyy = float((w * dy * dy).sum() / total)
    cxy = float((w * dx * dy).sum() / total)
    return 0.5 * math.degrees(math.atan2(2.0 * cxy, cxx - cyy))


def _angle_diff_deg(a: float, b: float) -> float:
    """Unsigned angle difference between two undirected lines in degrees (period 180)."""
    diff = (a - b + 90.0) % 180.0 - 90.0
    return abs(diff)


# --- pure Python tests --------------------------------------------------------------------------------------


@pytest.mark.parametrize("degree", [0, 1, 2, 3])
def test_round_trip_degrees_culling_bounds_and_metadata(tmp_path: Path, degree: int) -> None:
    rng = np.random.default_rng(100 + degree)
    n = 6
    pos = rng.uniform(-2.0, 2.0, size=(n, 3)).astype(np.float32)
    dc = rng.uniform(-1.0, 1.0, size=(n, 3)).astype(np.float32)
    rest_k = (degree + 1) ** 2 - 1
    rest = rng.uniform(-0.5, 0.5, size=(n, 3 * rest_k)).astype(np.float32) if rest_k else None
    # Two splats below opacity 0.05, four above.
    logits = np.array([-8.0, -4.0, 0.0, 1.5, 3.0, 5.0], dtype=np.float32)
    log_scales = np.log(np.full((n, 3), 0.2, dtype=np.float32))
    rot = np.tile(np.array([[1.0, 0.0, 0.0, 0.0]], dtype=np.float32), (n, 1))

    ply = _write_ply(
        tmp_path / f"deg{degree}.ply",
        pos=pos,
        dc=dc,
        opacity_logit=logits,
        log_scale=log_scales,
        rot_wxyz=rot,
        rest_channel_major=rest,
        include_normals=(degree == 3),
    )
    out = tmp_path / f"deg{degree}.splat"
    report = splats.convert_ply(
        ply, out, min_opacity=0.05, source="https://example.org/scan", author="Test Author", licence="CC0 1.0"
    )
    assert report["ok"] is True
    assert report["input_count"] == n
    assert report["count"] == 4
    assert report["dropped"] == 2
    assert report["sh_degree"] == degree

    cloud = splats.read_splats(out)
    assert cloud.count == 4
    assert cloud.sh_degree == degree
    assert cloud.metadata["source"] == "https://example.org/scan"
    assert cloud.metadata["author"] == "Test Author"
    assert cloud.metadata["licence"] == "CC0 1.0"
    assert cloud.metadata["dropped"] == 2

    kept_pos = pos[2:].copy()
    kept_pos[:, 1] *= -1.0
    kept_pos[:, 2] *= -1.0
    assert np.allclose(cloud.positions, kept_pos, atol=1e-6)
    expected_opacity = 1.0 / (1.0 + np.exp(-logits[2:]))
    assert np.allclose(cloud.opacity, expected_opacity, atol=1e-6)
    assert np.allclose(cloud.scales.astype(np.float32), 0.2, atol=1e-3)
    assert np.allclose(cloud.rotations.astype(np.float32), [1.0, 0.0, 0.0, 0.0], atol=1e-3)
    assert np.allclose(cloud.sh[:, 0, :].astype(np.float32), dc[2:], atol=2e-3)
    # Bounds must enclose every kept splat's 3-sigma extent (0.6 m around each isotropic 0.2 m splat).
    assert np.allclose(cloud.bounds_min, kept_pos.min(axis=0) - 0.6, atol=1e-3)
    assert np.allclose(cloud.bounds_max, kept_pos.max(axis=0) + 0.6, atol=1e-3)


def test_axis_conversion_anisotropic_covariance_and_sh(tmp_path: Path) -> None:
    """Checks 3DGS (+Y down, +Z forward) -> Godot (+Y up, -Z forward) on a known 3D anisotropic degree-3 splat."""
    c_mat = np.diag([1.0, -1.0, -1.0])
    pos_3dgs = np.array([[1.25, -2.5, 3.75]], dtype=np.float32)
    scales = np.array([0.45, 0.15, 0.05], dtype=np.float64)
    # Compose +30 deg around Z and +25 deg around X in 3DGS, scaled by 2.5 to verify normalization.
    qz = np.array([math.cos(math.radians(15.0)), 0.0, 0.0, math.sin(math.radians(15.0))])
    qx = np.array([math.cos(math.radians(12.5)), math.sin(math.radians(12.5)), 0.0, 0.0])
    q_3dgs = _quat_mul(qx, qz)
    r_3dgs = _quat_matrix(q_3dgs)
    sigma_3dgs = r_3dgs @ np.diag(scales * scales) @ r_3dgs.T
    sigma_expected = c_mat @ sigma_3dgs @ c_mat.T

    rng = np.random.default_rng(7)
    dc = rng.uniform(-0.4, 0.4, size=(1, 3)).astype(np.float32)
    rest_ch = rng.uniform(-0.3, 0.3, size=(1, 45)).astype(np.float32)
    sh_3dgs = np.concatenate([dc[0:1], rest_ch.reshape(3, 15).T], axis=0).astype(np.float64)

    ply = _write_ply(
        tmp_path / "aniso.ply",
        pos=pos_3dgs,
        dc=dc,
        opacity_logit=np.array([4.0], dtype=np.float32),
        log_scale=np.log(scales)[None, :].astype(np.float32),
        rot_wxyz=(q_3dgs * 2.5)[None, :].astype(np.float32),
        rest_channel_major=rest_ch,
    )
    out = tmp_path / "aniso.splat"
    splats.convert_ply(ply, out)
    cloud = splats.read_splats(out)

    assert np.allclose(cloud.positions[0], c_mat @ pos_3dgs[0], atol=1e-6)
    r_godot = _quat_matrix(cloud.rotations[0].astype(np.float64))
    s_godot = cloud.scales[0].astype(np.float64)
    sigma_godot = r_godot @ np.diag(s_godot * s_godot) @ r_godot.T
    assert np.allclose(sigma_godot, sigma_expected, atol=2e-3)

    # Every view direction d in 3DGS maps to C @ d in Godot and must evaluate to the same SH colour.
    sh_godot = cloud.sh[0].astype(np.float64)
    for _ in range(20):
        d_3dgs = rng.normal(size=3)
        d_3dgs /= np.linalg.norm(d_3dgs)
        c_3dgs = _eval_sh_basis_major(sh_3dgs, d_3dgs)
        c_godot = _eval_sh_basis_major(sh_godot, c_mat @ d_3dgs)
        assert np.allclose(c_godot, c_3dgs, atol=5e-3)


def test_error_cases(settings: Settings, tmp_path: Path) -> None:
    def valid_ply(name: str) -> Path:
        return _write_ply(
            tmp_path / name,
            pos=np.zeros((2, 3), np.float32),
            dc=np.zeros((2, 3), np.float32),
            opacity_logit=np.ones(2, np.float32),
            log_scale=np.zeros((2, 3), np.float32),
            rot_wxyz=np.tile([1.0, 0.0, 0.0, 0.0], (2, 1)).astype(np.float32),
        )

    # Missing file
    with pytest.raises(AaaError) as err:
        splats.convert_ply(tmp_path / "missing.ply", tmp_path / "out.splat")
    assert err.value.code == "no_ply"

    # ASCII PLY rejected
    ascii_ply = tmp_path / "ascii.ply"
    ascii_ply.write_text("ply\nformat ascii 1.0\nelement vertex 0\nend_header\n", encoding="ascii")
    with pytest.raises(AaaError) as err:
        splats.convert_ply(ascii_ply, tmp_path / "out.splat")
    assert err.value.code == "bad_ply" and "binary_little_endian" in err.value.message

    # Missing required field named in error
    missing_field = tmp_path / "missing_rot.ply"
    missing_field.write_text(
        "ply\nformat binary_little_endian 1.0\nelement vertex 0\n"
        + "".join(f"property float {f}\n" for f in splats.REQUIRED_FIELDS if f != "rot_3")
        + "end_header\n",
        encoding="ascii",
    )
    with pytest.raises(AaaError) as err:
        splats.convert_ply(missing_field, tmp_path / "out.splat")
    assert err.value.code == "bad_ply" and "rot_3" in err.value.message

    # Bad f_rest count
    bad_rest = tmp_path / "bad_rest.ply"
    bad_rest.write_text(
        "ply\nformat binary_little_endian 1.0\nelement vertex 0\n"
        + "".join(f"property float {f}\n" for f in splats.REQUIRED_FIELDS)
        + "".join(f"property float f_rest_{i}\n" for i in range(7))
        + "end_header\n",
        encoding="ascii",
    )
    with pytest.raises(AaaError) as err:
        splats.convert_ply(bad_rest, tmp_path / "out.splat")
    assert err.value.code == "bad_ply" and "f_rest" in err.value.message

    # Truncated binary body
    good = valid_ply("trunc.ply")
    raw = good.read_bytes()
    good.write_bytes(raw[:-4])
    with pytest.raises(AaaError) as err:
        splats.convert_ply(good, tmp_path / "out.splat")
    assert err.value.code == "truncated_ply" and "truncated" in err.value.message

    # NaN in positions
    nan_pos = _write_ply(
        tmp_path / "nan.ply",
        pos=np.array([[0.0, np.nan, 0.0]], np.float32),
        dc=np.zeros((1, 3), np.float32),
        opacity_logit=np.ones(1, np.float32),
        log_scale=np.zeros((1, 3), np.float32),
        rot_wxyz=np.array([[1.0, 0.0, 0.0, 0.0]], np.float32),
    )
    with pytest.raises(AaaError) as err:
        splats.convert_ply(nan_pos, tmp_path / "out.splat")
    assert err.value.code == "bad_ply" and "NaN" in err.value.message

    # Zero quaternion
    zero_q = _write_ply(
        tmp_path / "zero_q.ply",
        pos=np.zeros((1, 3), np.float32),
        dc=np.zeros((1, 3), np.float32),
        opacity_logit=np.ones(1, np.float32),
        log_scale=np.zeros((1, 3), np.float32),
        rot_wxyz=np.zeros((1, 4), np.float32),
    )
    with pytest.raises(AaaError) as err:
        splats.convert_ply(zero_q, tmp_path / "out.splat")
    assert err.value.code == "bad_ply" and "quaternion" in err.value.message

    # Invalid min_opacity and unsafe path through Platform
    ok_ply = valid_ply("ok.ply")
    with pytest.raises(AaaError) as err:
        Platform(settings).splats(str(ok_ply), str(tmp_path / "x.splat"), min_opacity=1.5)
    assert err.value.code == "bad_request"
    with pytest.raises(AaaError) as err:
        Platform(settings).splats(str(ok_ply), "res://../escape.splat")
    assert err.value.code == "bad_path"


def test_determinism_and_cli_wiring(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    q = np.array([[0.8, 0.2, -0.4, 0.4]], np.float32)
    ply_a = _write_ply(
        tmp_path / "a.ply",
        pos=np.array([[0.5, -1.0, 2.0]], np.float32),
        dc=_dc_for_srgb((0.4, 0.6, 0.8)),
        opacity_logit=np.array([2.0], np.float32),
        log_scale=np.log([[0.1, 0.2, 0.3]]).astype(np.float32),
        rot_wxyz=q,
    )
    # Negated quaternion represents the identical rotation and must produce identical bytes.
    ply_b = _write_ply(
        tmp_path / "b.ply",
        pos=np.array([[0.5, -1.0, 2.0]], np.float32),
        dc=_dc_for_srgb((0.4, 0.6, 0.8)),
        opacity_logit=np.array([2.0], np.float32),
        log_scale=np.log([[0.1, 0.2, 0.3]]).astype(np.float32),
        rot_wxyz=-q,
    )
    out_a, out_b = tmp_path / "a.splat", tmp_path / "b.splat"
    meta_args = ["--source", "https://example.org", "--author", "A", "--licence", "CC0"]
    assert cli.main(["splats", str(ply_a), "--out", str(out_a), *meta_args]) == 0
    printed = json.loads(capsys.readouterr().out)
    assert printed["ok"] is True and printed["licence"] == "CC0" and printed["count"] == 1
    assert cli.main(["splats", str(ply_b), "--out", str(out_b), *meta_args]) == 0
    capsys.readouterr()
    assert out_a.read_bytes() == out_b.read_bytes()


# --- rendered Godot tests -----------------------------------------------------------------------------------


@pytest.fixture(scope="module")
def rendered(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    """Generates all test .splat files and renders them in one Godot run via splat_check.gd."""
    work = tmp_path_factory.mktemp("splats_render")

    def make(name: str, **kwargs: Any) -> None:
        ply = _write_ply(work / f"{name}.ply", **kwargs)
        splats.convert_ply(ply, work / f"{name}.splat", min_opacity=0.0)

    id_q = np.array([[1.0, 0.0, 0.0, 0.0]], np.float32)
    origin = np.zeros((1, 3), np.float32)

    # 1. Isotropic white splat (s = 0.25 m) and mid-grey sRGB 0.5 splat.
    make(
        "iso",
        pos=origin,
        dc=_dc_for_srgb((1.0, 1.0, 1.0)),
        opacity_logit=np.array([10.0], np.float32),
        log_scale=np.log([[0.25, 0.25, 0.25]]).astype(np.float32),
        rot_wxyz=id_q,
    )
    make(
        "grey",
        pos=origin,
        dc=_dc_for_srgb((0.5, 0.5, 0.5)),
        opacity_logit=np.array([10.0], np.float32),
        log_scale=np.log([[0.25, 0.25, 0.25]]).astype(np.float32),
        rot_wxyz=id_q,
    )

    # 2. Long splat turned +30 deg around Z (in 3DGS) and long splat turned +30 deg around X (in 3DGS).
    qz30 = np.array([[math.cos(math.radians(15.0)), 0.0, 0.0, math.sin(math.radians(15.0))]], np.float32)
    make(
        "aniso_z30",
        pos=origin,
        dc=_dc_for_srgb((1.0, 1.0, 1.0)),
        opacity_logit=np.array([10.0], np.float32),
        log_scale=np.log([[0.45, 0.05, 0.05]]).astype(np.float32),
        rot_wxyz=qz30,
    )
    qx30 = np.array([[math.cos(math.radians(15.0)), math.sin(math.radians(15.0)), 0.0, 0.0]], np.float32)
    make(
        "aniso_x30",
        pos=origin,
        dc=_dc_for_srgb((1.0, 1.0, 1.0)),
        opacity_logit=np.array([10.0], np.float32),
        log_scale=np.log([[0.05, 0.45, 0.05]]).astype(np.float32),
        rot_wxyz=qx30,
    )

    # 3. Two overlapping splats: Red at Godot z=+0.5 (3DGS z=-0.5), Green at Godot z=-0.5 (3DGS z=+0.5), alpha=0.7.
    logit_07 = float(math.log(0.7 / 0.3))
    make(
        "overlap",
        pos=np.array([[0.0, 0.0, -0.5], [0.0, 0.0, 0.5]], np.float32),
        dc=np.vstack([_dc_for_srgb((1.0, 0.0, 0.0)), _dc_for_srgb((0.0, 1.0, 0.0))]),
        opacity_logit=np.array([logit_07, logit_07], np.float32),
        log_scale=np.log([[0.3, 0.3, 0.3], [0.3, 0.3, 0.3]]).astype(np.float32),
        rot_wxyz=np.vstack([id_q, id_q]),
    )

    # 4. Occlusion splat: Red (alpha=0.5) at origin, behind a blue box (left) and ahead of a green box (right).
    make(
        "occlude",
        pos=origin,
        dc=_dc_for_srgb((1.0, 0.0, 0.0)),
        opacity_logit=np.array([0.0], np.float32),
        log_scale=np.log([[0.35, 0.35, 0.35]]).astype(np.float32),
        rot_wxyz=id_q,
    )

    # 5. Degree-1 SH view-dependence: f_rest_1 (Red Z) = +0.4/SH_C1, f_rest_7 (Blue Z) = -0.4/SH_C1.
    rest_sh = np.zeros((1, 9), np.float32)
    rest_sh[0, 1] = 0.4 / SH_C1
    rest_sh[0, 7] = -0.4 / SH_C1
    make(
        "sh_view",
        pos=origin,
        dc=_dc_for_srgb((0.5, 0.5, 0.5)),
        opacity_logit=np.array([10.0], np.float32),
        log_scale=np.log([[0.25, 0.25, 0.25]]).astype(np.float32),
        rot_wxyz=id_q,
        rest_channel_major=rest_sh,
    )

    # 6. 50,000 splats drawn in one MultiMesh without engine errors.
    rng = np.random.default_rng(42)
    n50 = 50_000
    make(
        "fifty_k",
        pos=rng.uniform(-1.0, 1.0, size=(n50, 3)).astype(np.float32),
        dc=rng.uniform(-1.0, 1.0, size=(n50, 3)).astype(np.float32),
        opacity_logit=np.full(n50, 1.0, np.float32),
        log_scale=np.full((n50, 3), math.log(0.02), np.float32),
        rot_wxyz=np.tile(id_q, (n50, 1)),
    )

    # 7. Real textured Poly Haven scan sampled to 150,000 flat surface Gaussians in 3DGS PLY, then converted by splats.
    scan_model = "res://assets/polyhaven/Barrel_02/Barrel_02_1k.gltf"
    scan_ply = work / "scan.ply"
    scan_splat = work / "scan.splat"
    base_settings = Settings.load()
    sample_lines = Platform(base_settings).build(
        "res://addons/aaa_splats/splat_check.gd",
        ["sample", scan_model, str(scan_ply), "150000", "7"],
        rendered=False,
    )["lines"]
    sample_report = json.loads(
        next(line for line in sample_lines if line.startswith("BUILD SAMPLE ")).removeprefix("BUILD SAMPLE ")
    )
    scan_settings = dataclasses.replace(base_settings, artifacts=work)
    Platform(scan_settings).splats(
        str(scan_ply),
        str(scan_splat),
        min_opacity=0.005,
        source="https://polyhaven.com/a/Barrel_02",
        author="Jorge Camacho",
        licence="CC0 1.0",
    )

    lines = Platform(base_settings).build(
        "res://addons/aaa_splats/splat_check.gd", [str(work), scan_model, str(scan_splat)], rendered=True
    )["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD SPLATS ")).removeprefix("BUILD SPLATS "))
    report["sample"] = sample_report
    frames = {
        Path(name).stem: np.asarray(Image.open(work / name).convert("RGB"), np.float64) for name in report["files"]
    }
    return {"report": report, "frames": frames, "work": work}


@pytest.mark.godot
@pytest.mark.render
def test_isotropic_profile_matches_camera_math_and_srgb_is_linearized(rendered: dict[str, Any]) -> None:
    report = rendered["report"]
    size = int(report["size"])
    focal_px = size / (2.0 * math.tan(math.radians(report["fov_deg"] * 0.5)))
    sigma_px = focal_px * 0.25 / float(report["dist_m"])
    alpha0 = 1.0 / (1.0 + math.exp(-10.0))

    iso_lin = _srgb_to_linear(rendered["frames"]["iso"]).mean(axis=2)
    ys, xs = np.indices((size, size), dtype=np.float64)
    center = size * 0.5 - 0.5
    r2 = (xs - center) ** 2 + (ys - center) ** 2
    expected = alpha0 * np.exp(-0.5 * r2 / (sigma_px * sigma_px))

    # Every pixel inside 2.5 sigma (where E >= 0.05) matches exp(-r^2 / 2 sigma^2) within 5 %.
    bright = expected >= 0.05
    rel_err = float(np.max(np.abs(iso_lin[bright] - expected[bright]) / expected[bright]))
    assert rel_err < 0.05, f"max relative error {rel_err:.4f} vs sigma_px={sigma_px:.2f}"
    # Outside the 3-sigma cutoff quad, no stray light.
    assert float(iso_lin[r2 > (3.2 * sigma_px) ** 2].max()) < 0.002

    # Mid-grey sRGB 0.5 splat must land at sRGB 0.50 (linear 0.214), not double-gamma sRGB 0.73.
    grey_srgb = rendered["frames"]["grey"][size // 2, size // 2] / 255.0
    assert np.allclose(grey_srgb, 0.5, atol=0.02), grey_srgb


@pytest.mark.godot
@pytest.mark.render
def test_anisotropic_principal_axis_straight_and_side(rendered: dict[str, Any]) -> None:
    frames = rendered["frames"]
    # +30 deg around Z in 3DGS -> (cos 30, -sin 30, 0) in Godot -> -30 deg in camera (+right, +up).
    straight = _principal_axis_deg(_srgb_to_linear(frames["aniso_z30_straight"]))
    assert _angle_diff_deg(straight, -30.0) < 2.0, straight

    # Same splat seen 60 deg to the right: projected axis (cos 30 * cos 60, -sin 30).
    expected_side = math.degrees(math.atan2(-math.sin(math.radians(30.0)), math.cos(math.radians(30.0)) * 0.5))
    side = _principal_axis_deg(_srgb_to_linear(frames["aniso_z30_side"]))
    assert _angle_diff_deg(side, expected_side) < 2.0, (side, expected_side)

    # +30 deg around X in 3DGS (long along Y) -> Godot (0, -cos 30, -sin 30), seen from +X side -> -60 deg.
    side_x = _principal_axis_deg(_srgb_to_linear(frames["aniso_x30_side"]))
    assert _angle_diff_deg(side_x, -60.0) < 2.0, side_x


@pytest.mark.godot
@pytest.mark.render
def test_overlapping_splats_composite_front_and_behind(rendered: dict[str, Any]) -> None:
    gens = rendered["report"]["overlap_generations"]
    assert gens[0] >= 1 and gens[1] > gens[0], f"expected dynamic re-sort, got generations {gens}"
    size = int(rendered["report"]["size"])
    mid = size // 2

    # Front: Red (alpha=0.7) over Green (alpha=0.7) -> R = 0.70, G = 0.3 * 0.7 = 0.21 in linear light.
    front = _srgb_to_linear(rendered["frames"]["overlap_front"])[mid, mid]
    assert np.allclose(front, [0.70, 0.21, 0.0], atol=0.03), front

    # Behind: Green (alpha=0.7) over Red (alpha=0.7) -> R = 0.21, G = 0.70 in linear light.
    back = _srgb_to_linear(rendered["frames"]["overlap_back"])[mid, mid]
    assert np.allclose(back, [0.21, 0.70, 0.0], atol=0.03), back


@pytest.mark.godot
@pytest.mark.render
def test_mesh_in_front_hides_splat_and_mesh_behind_shows_through(rendered: dict[str, Any]) -> None:
    size = int(rendered["report"]["size"])
    mid = size // 2
    lin = _srgb_to_linear(rendered["frames"]["occlude"])

    # Left of centre: opaque blue box at z=+1 hides the red splat at z=0 completely.
    in_front = lin[mid, mid - 12]
    assert in_front[2] > 0.95 and in_front[0] < 0.02 and in_front[1] < 0.02, in_front

    # Right of centre inside splat: red splat (alpha=0.5) blends over the opaque green box at z=-1.
    over_back = lin[mid, mid + 12]
    assert over_back[0] > 0.20 and over_back[1] > 0.45 and over_back[2] < 0.02, over_back
    assert abs((over_back[0] + over_back[1]) - 1.0) < 0.05, over_back

    # Far right outside the splat: unobstructed green box.
    bare_back = lin[mid, mid + 70]
    assert bare_back[1] > 0.95 and bare_back[0] < 0.02, bare_back


@pytest.mark.godot
@pytest.mark.render
def test_sh_changes_colour_with_view_direction(rendered: dict[str, Any]) -> None:
    mid = int(rendered["report"]["size"]) // 2
    front = rendered["frames"]["sh_front"][mid, mid] / 255.0
    back = rendered["frames"]["sh_back"][mid, mid] / 255.0
    assert np.allclose(front, [0.9, 0.5, 0.1], atol=0.04), front
    assert np.allclose(back, [0.1, 0.5, 0.9], atol=0.04), back


@pytest.mark.godot
@pytest.mark.render
def test_fifty_thousand_splats_draw_without_error(rendered: dict[str, Any]) -> None:
    report = rendered["report"]
    assert report["fifty_k_count"] == 50_000
    assert report["fifty_k_sort_generation"] >= 1
    frame = rendered["frames"]["fifty_k"]
    assert float((frame.max(axis=2) > 5.0).mean()) > 0.05


@pytest.mark.godot
@pytest.mark.render
def test_textured_scan_matches_unshaded_mesh_in_two_views(rendered: dict[str, Any]) -> None:
    """Real Poly Haven scan (150,000 flat surface Gaussians) vs unshaded textured mesh at 1280 x 720."""
    from skimage.metrics import structural_similarity

    report = rendered["report"]
    scan = report["scan"]
    frames = rendered["frames"]
    work: Path = rendered["work"]
    assert scan["count"] == 150_000
    assert scan["size"] == [1280, 720]

    keep = os.environ.get("AAA_KEEP_PICTURES")
    if keep:
        keep_dir = Path(keep)
        for view in ("view1", "view2"):
            (keep_dir / view).mkdir(parents=True, exist_ok=True)
            shutil.copyfile(work / f"scan_{view}_mesh.png", keep_dir / view / "mesh.png")
            shutil.copyfile(work / f"scan_{view}_splats.png", keep_dir / view / "splats.png")
        shutil.copyfile(work / "scan_closeup.png", keep_dir / "closeup.png")

    metrics: dict[str, dict[str, float]] = {}
    for view in ("view1", "view2"):
        mesh_img = frames[f"scan_{view}_mesh"]
        splat_img = frames[f"scan_{view}_splats"]
        assert mesh_img.shape == (720, 1280, 3) and splat_img.shape == (720, 1280, 3)
        bg = mesh_img[0, 0]
        mesh_fg = np.abs(mesh_img - bg).max(axis=2) > 6.0
        splat_fg = np.abs(splat_img - bg).max(axis=2) > 6.0
        union = mesh_fg | splat_fg
        iou = float((mesh_fg & splat_fg).sum()) / float(union.sum())
        ys, xs = np.nonzero(union)
        crop = (slice(int(ys.min()), int(ys.max()) + 1), slice(int(xs.min()), int(xs.max()) + 1))
        ssim = float(
            structural_similarity(mesh_img[crop] / 255.0, splat_img[crop] / 255.0, channel_axis=2, data_range=1.0)
        )
        metrics[view] = {"ssim": round(ssim, 4), "iou": round(iou, 4)}

    summary = {
        "metrics": metrics,
        "sort_ms": scan["sort_ms"],
        "processor": scan["processor"],
        "spacing_mm": round(report["sample"]["spacing_mm"], 2),
        "area_m2": round(report["sample"]["area_m2"], 3),
    }
    (work / "scan_metrics.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary))
    for view, m in metrics.items():
        assert m["ssim"] >= 0.85, f"{view}: SSIM {m['ssim']:.4f} < 0.85 (IoU {m['iou']:.4f}); all={metrics}"
        assert m["iou"] >= 0.97, f"{view}: silhouette IoU {m['iou']:.4f} < 0.97 (SSIM {m['ssim']:.4f}); all={metrics}"

    closeup = frames["scan_closeup"]
    assert closeup.shape == (720, 1280, 3)
    assert float((np.abs(closeup - closeup[0, 0]).max(axis=2) > 6.0).mean()) > 0.2
