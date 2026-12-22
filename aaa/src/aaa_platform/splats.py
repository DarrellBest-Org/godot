"""3D Gaussian splat importer: standard 3DGS binary PLY to the compact Godot-space ``.splat`` (``ASP1``) format.

Standard 3DGS PLY files (Kerbl et al., SIGGRAPH 2023) use a right-handed OpenCV/COLMAP world frame (+X right, +Y down,
+Z forward), log scales, logit opacity, unnormalized wxyz quaternions, and channel-major spherical harmonics
(``f_rest_0..K-1`` red, ``f_rest_K..2K-1`` green, ``f_rest_2K..3K-1`` blue) for degrees 0 to 3.

Coordinate conversion: this importer rotates positions, quaternions AND spherical harmonics into Godot's right-handed
frame (+X right, +Y up, -Z forward) via the 180-degree X-axis rotation ``C = diag(1, -1, -1)``:

- Position: ``(x, -y, -z)``.
- Rotation: conjugation ``q_C * q * q_C^-1 = (w, x, -y, -z)``, which satisfies
  ``R(q_godot) S^2 R(q_godot)^T = C (R(q_3dgs) S^2 R(q_3dgs)^T) C^T`` and leaves an identity splat as identity.
- Spherical harmonics: every real SH basis of degree 0..3 has fixed parity in ``(y, z)``, so ``C`` simply flips the
  signs of bases with odd ``y + z`` exponent (``SH_FLIP_SIGNS``), with no cross-term mixing. The binary file is
  therefore wholly in Godot's frame and the shader evaluates standard SH on the Godot-space view direction.

Binary format ``ASP1`` (all little-endian):

- 48-byte header: ``"ASP1"`` (4 B), ``version`` (uint32 = 1), ``count`` (uint32), ``sh_degree`` (uint32, 0..3),
  ``bounds_min`` (3 x float32, metres, 3-sigma padded), ``bounds_max`` (3 x float32), ``meta_bytes`` (uint32, multiple
  of 4), ``flags`` (uint32 = 0).
- ``meta_bytes`` bytes: UTF-8 JSON metadata (``source``, ``author``, ``licence``, ``min_opacity``, ``dropped``,
  ``coordinate_frame``, ``sh_frame``), space-padded to 4-byte alignment.
- ``positions_opacity``: ``count * 4`` float32 (16 B/splat) as ``(x, y, z, opacity)``.
- ``scales_rot``: ``count * 8`` float16 (16 B/splat) as ``(sx, sy, sz, qw, qx, qy, qz, 0)``.
- ``sh``: ``count * SH_TEXELS[sh_degree] * 4`` float16 (8 * texels B/splat), basis-major interleaved RGB
  ``[dc_rgb, sh1_rgb, ...]`` zero-padded to ``SH_TEXELS[sh_degree] * 4`` floats (1, 3, 7, or 12 RGBA16F texels).
"""

from __future__ import annotations

import json
import math
import re
import struct
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np

from aaa_platform.errors import AaaError

MAGIC = b"ASP1"
VERSION = 1
HEADER_STRUCT = struct.Struct("<4sIII3f3fII")
HEADER_SIZE = HEADER_STRUCT.size  # 48 bytes
DEFAULT_MIN_OPACITY = 0.005
FLOAT16_MAX = float(np.finfo(np.float16).max)

REQUIRED_FIELDS = (
    "x",
    "y",
    "z",
    "f_dc_0",
    "f_dc_1",
    "f_dc_2",
    "opacity",
    "scale_0",
    "scale_1",
    "scale_2",
    "rot_0",
    "rot_1",
    "rot_2",
    "rot_3",
)
#: Total ``f_rest_*`` count -> SH degree.
REST_COUNT_TO_DEGREE = {0: 0, 9: 1, 24: 2, 45: 3}
#: Number of RGBA16F texels per splat needed to store ``3 * (degree + 1)^2`` SH floats.
SH_TEXELS = {0: 1, 1: 3, 2: 7, 3: 12}
#: Parity signs applied to non-DC real SH bases 1..15 under ``(x, y, z) -> (x, -y, -z)`` (odd y+z degree flips).
SH_FLIP_SIGNS = np.array(
    [-1.0, -1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0], dtype=np.float64
)
PLY_TYPES: dict[str, str] = {
    "char": "<i1",
    "int8": "<i1",
    "uchar": "<u1",
    "uint8": "<u1",
    "short": "<i2",
    "int16": "<i2",
    "ushort": "<u2",
    "uint16": "<u2",
    "int": "<i4",
    "int32": "<i4",
    "uint": "<u4",
    "uint32": "<u4",
    "float": "<f4",
    "float32": "<f4",
    "double": "<f8",
    "float64": "<f8",
}
REST_PATTERN = re.compile(r"^f_rest_(\d+)$")


@dataclass(frozen=True)
class SplatCloud:
    """In-memory representation of a Godot-space splat cloud (matching an ``ASP1`` binary file)."""

    positions: np.ndarray  # (N, 3) float32, metres in Godot space
    opacity: np.ndarray  # (N,) float32, [0, 1]
    scales: np.ndarray  # (N, 3) float16, metres (standard deviations)
    rotations: np.ndarray  # (N, 4) float16, unit quaternion (w, x, y, z) in Godot space
    sh: np.ndarray  # (N, (degree + 1)^2, 3) float16, basis-major RGB in Godot space
    sh_degree: int
    bounds_min: tuple[float, float, float]
    bounds_max: tuple[float, float, float]
    metadata: dict[str, Any]

    @property
    def count(self) -> int:
        return int(self.positions.shape[0])


def _parse_ply_header(raw: bytes, path: Path) -> tuple[int, np.dtype[Any], int]:
    """Parses and validates a binary little-endian 3DGS PLY header; returns ``(vertex_count, dtype, body_offset)``."""
    marker = b"end_header"
    end_index = raw.find(marker)
    if end_index < 0:
        raise AaaError("bad_ply", f"PLY {path} has no end_header line.")
    newline = raw.find(b"\n", end_index)
    if newline < 0:
        raise AaaError("bad_ply", f"PLY {path} end_header is not newline-terminated.")
    try:
        header_text = raw[: newline + 1].decode("ascii")
    except UnicodeDecodeError as error:
        raise AaaError("bad_ply", f"PLY {path} header is not ASCII: {error}.") from error

    lines = [line.strip() for line in header_text.splitlines() if line.strip()]
    if not lines or lines[0] != "ply":
        raise AaaError("bad_ply", f"PLY {path} does not start with 'ply'.")

    fmt: str | None = None
    vertex_count: int | None = None
    in_vertex = False
    fields: list[tuple[str, str]] = []
    seen: set[str] = set()
    for line in lines[1:]:
        if line == "end_header":
            break
        parts = line.split()
        head = parts[0]
        if head in ("comment", "obj_info"):
            continue
        if head == "format":
            if len(parts) < 3:
                raise AaaError("bad_ply", f"PLY {path} has malformed format line: {line!r}.")
            fmt = parts[1]
        elif head == "element":
            if len(parts) != 3:
                raise AaaError("bad_ply", f"PLY {path} has malformed element line: {line!r}.")
            if parts[1] == "vertex":
                if vertex_count is not None:
                    raise AaaError("bad_ply", f"PLY {path} defines element vertex more than once.")
                try:
                    vertex_count = int(parts[2])
                except ValueError as error:
                    raise AaaError("bad_ply", f"PLY {path} has invalid vertex count {parts[2]!r}.") from error
                if vertex_count < 0:
                    raise AaaError("bad_ply", f"PLY {path} has negative vertex count {vertex_count}.")
                in_vertex = True
            else:
                in_vertex = False
        elif head == "property":
            if not in_vertex:
                continue
            if len(parts) >= 2 and parts[1] == "list":
                raise AaaError("bad_ply", f"PLY {path} vertex element contains unsupported list property: {line!r}.")
            if len(parts) != 3:
                raise AaaError("bad_ply", f"PLY {path} has malformed property line: {line!r}.")
            ply_type, name = parts[1], parts[2]
            if ply_type not in PLY_TYPES:
                raise AaaError("bad_ply", f"PLY {path} has unsupported property type {ply_type!r} for {name!r}.")
            if name in seen:
                raise AaaError("bad_ply", f"PLY {path} defines duplicate vertex property {name!r}.")
            seen.add(name)
            fields.append((name, PLY_TYPES[ply_type]))

    if fmt != "binary_little_endian":
        raise AaaError("bad_ply", f"PLY {path} must be binary_little_endian, got {fmt!r}.")
    if vertex_count is None:
        raise AaaError("bad_ply", f"PLY {path} has no 'element vertex' declaration.")
    return vertex_count, np.dtype(fields), newline + 1


def _validate_fields(names: tuple[str, ...], path: Path) -> int:
    """Checks required 3DGS fields and contiguous ``f_rest_*`` fields; returns the SH degree (0..3)."""
    present = set(names)
    missing = [field for field in REQUIRED_FIELDS if field not in present]
    if missing:
        raise AaaError("bad_ply", f"PLY {path} is missing required field(s): {', '.join(missing)}.")
    rest_indices = sorted(int(match.group(1)) for name in names if (match := REST_PATTERN.match(name)))
    count = len(rest_indices)
    if count not in REST_COUNT_TO_DEGREE:
        valid = ", ".join(str(k) for k in sorted(REST_COUNT_TO_DEGREE))
        raise AaaError("bad_ply", f"PLY {path} has {count} f_rest_* fields; expected one of {valid} (SH degree 0..3).")
    if rest_indices != list(range(count)):
        expected = set(range(count))
        missing_rest = sorted(expected - set(rest_indices))
        raise AaaError("bad_ply", f"PLY {path} has non-contiguous f_rest_* fields (missing index {missing_rest[:4]}).")
    return REST_COUNT_TO_DEGREE[count]


def _quat_to_matrices(q: np.ndarray) -> np.ndarray:
    """Unit wxyz quaternions ``(N, 4)`` -> right-handed rotation matrices ``(N, 3, 3)``."""
    w, x, y, z = q[:, 0], q[:, 1], q[:, 2], q[:, 3]
    out = np.empty((q.shape[0], 3, 3), dtype=np.float64)
    out[:, 0, 0] = 1.0 - 2.0 * (y * y + z * z)
    out[:, 0, 1] = 2.0 * (x * y - w * z)
    out[:, 0, 2] = 2.0 * (x * z + w * y)
    out[:, 1, 0] = 2.0 * (x * y + w * z)
    out[:, 1, 1] = 1.0 - 2.0 * (x * x + z * z)
    out[:, 1, 2] = 2.0 * (y * z - w * x)
    out[:, 2, 0] = 2.0 * (x * z - w * y)
    out[:, 2, 1] = 2.0 * (y * z + w * x)
    out[:, 2, 2] = 1.0 - 2.0 * (x * x + y * y)
    return out


def _canonical_sign(q: np.ndarray) -> np.ndarray:
    """Picks a deterministic sign for each unit quaternion (first non-zero component positive)."""
    first_neg = np.zeros(q.shape[0], dtype=bool)
    undecided = np.ones(q.shape[0], dtype=bool)
    for col in range(4):
        nonzero = undecided & (np.abs(q[:, col]) > 1e-12)
        first_neg |= nonzero & (q[:, col] < 0.0)
        undecided &= ~nonzero
    return np.where(first_neg[:, None], -q, q)


def read_ply(
    path: Path,
    *,
    min_opacity: float = DEFAULT_MIN_OPACITY,
    source: str = "",
    author: str = "",
    licence: str = "",
) -> tuple[SplatCloud, int]:
    """Reads and converts a standard 3DGS binary little-endian PLY to Godot space. Returns ``(cloud, input_count)``."""
    if not math.isfinite(min_opacity) or not 0.0 <= min_opacity <= 1.0:
        raise AaaError("bad_request", "min_opacity must be between 0 and 1.")
    if not path.is_file():
        raise AaaError("no_ply", f"No PLY file at {path}.")
    raw = path.read_bytes()
    vertex_count, dtype, body_offset = _parse_ply_header(raw, path)
    sh_degree = _validate_fields(dtype.names or (), path)

    expected_bytes = vertex_count * dtype.itemsize
    actual_bytes = len(raw) - body_offset
    if actual_bytes < expected_bytes:
        raise AaaError(
            "truncated_ply",
            f"PLY {path} is truncated: expected {expected_bytes} bytes for {vertex_count} splats, got {actual_bytes}.",
        )

    records = np.frombuffer(raw, dtype=dtype, count=vertex_count, offset=body_offset)
    pos = np.column_stack([records[k].astype(np.float64) for k in ("x", "y", "z")])
    dc = np.column_stack([records[f"f_dc_{i}"].astype(np.float64) for i in range(3)])
    logit = records["opacity"].astype(np.float64)
    log_scales = np.column_stack([records[f"scale_{i}"].astype(np.float64) for i in range(3)])
    rot = np.column_stack([records[f"rot_{i}"].astype(np.float64) for i in range(4)])

    rest_per_channel = (sh_degree + 1) ** 2 - 1
    if rest_per_channel:
        rest_flat = np.column_stack([records[f"f_rest_{i}"].astype(np.float64) for i in range(3 * rest_per_channel)])
    else:
        rest_flat = np.empty((vertex_count, 0), dtype=np.float64)

    for label, array in (
        ("positions", pos),
        ("f_dc", dc),
        ("f_rest", rest_flat),
        ("opacity", logit),
        ("scales", log_scales),
        ("rotations", rot),
    ):
        if not np.isfinite(array).all():
            raise AaaError("bad_ply", f"PLY {path} contains NaN or infinite values in {label}.")

    rot_norm = np.linalg.norm(rot, axis=1)
    if np.any(rot_norm <= 1e-12):
        raise AaaError("bad_ply", f"PLY {path} contains a zero-length rotation quaternion.")
    rot = rot / rot_norm[:, None]

    with np.errstate(over="ignore"):
        scales = np.exp(log_scales)
    if not np.isfinite(scales).all() or (scales.size > 0 and float(scales.max()) > FLOAT16_MAX):
        raise AaaError("bad_ply", f"PLY {path} has scale values that overflow float16 (> {FLOAT16_MAX:g} m).")

    with np.errstate(over="ignore"):
        opacity = np.where(logit >= 0.0, 1.0 / (1.0 + np.exp(-logit)), np.exp(logit) / (1.0 + np.exp(logit)))

    keep = opacity >= min_opacity
    kept = int(keep.sum())
    dropped = vertex_count - kept
    pos, dc, rest_flat, opacity, scales, rot = (
        pos[keep],
        dc[keep],
        rest_flat[keep],
        opacity[keep],
        scales[keep],
        rot[keep],
    )

    # Convert 3DGS (+X right, +Y down, +Z forward) -> Godot (+X right, +Y up, -Z forward) via C = diag(1, -1, -1).
    pos[:, 1] *= -1.0
    pos[:, 2] *= -1.0
    rot[:, 2] *= -1.0
    rot[:, 3] *= -1.0
    rot = _canonical_sign(rot)

    if rest_per_channel:
        # 3DGS PLY stores f_rest channel-major: (N, 3, K) -> basis-major (N, K, 3), then apply parity signs.
        rest = rest_flat.reshape(kept, 3, rest_per_channel).transpose(0, 2, 1)
        rest = rest * SH_FLIP_SIGNS[:rest_per_channel][None, :, None]
        sh = np.concatenate([dc[:, None, :], rest], axis=1)
    else:
        sh = dc[:, None, :]

    if kept > 0:
        mats = _quat_to_matrices(rot)
        # Exact 3-sigma axis-aligned half-extent of each ellipsoid: 3 * sqrt(diag(R * diag(s^2) * R^T)).
        extents = 3.0 * np.sqrt(np.einsum("nij,nj->ni", mats * mats, scales * scales))
        low = (pos - extents).min(axis=0)
        high = (pos + extents).max(axis=0)
        bounds_min = (float(low[0]), float(low[1]), float(low[2]))
        bounds_max = (float(high[0]), float(high[1]), float(high[2]))
    else:
        bounds_min = (0.0, 0.0, 0.0)
        bounds_max = (0.0, 0.0, 0.0)

    sh_f16 = sh.astype("<f2")
    if not np.isfinite(sh_f16).all():
        raise AaaError("bad_ply", f"PLY {path} has spherical harmonic values that overflow float16.")

    metadata = {
        "author": author,
        "coordinate_frame": "godot_y_up_neg_z_forward",
        "dropped": dropped,
        "licence": licence,
        "min_opacity": float(min_opacity),
        "sh_frame": "godot_y_up_neg_z_forward",
        "source": source,
    }
    cloud = SplatCloud(
        positions=pos.astype("<f4"),
        opacity=opacity.astype("<f4"),
        scales=scales.astype("<f2"),
        rotations=rot.astype("<f2"),
        sh=sh_f16,
        sh_degree=sh_degree,
        bounds_min=bounds_min,
        bounds_max=bounds_max,
        metadata=metadata,
    )
    return cloud, vertex_count


def write_splats(cloud: SplatCloud, out_path: Path) -> int:
    """Writes a ``SplatCloud`` in ``ASP1`` binary format and returns the number of bytes written."""
    meta_raw = json.dumps(cloud.metadata, sort_keys=True, separators=(",", ":")).encode("utf-8")
    pad = (-len(meta_raw)) % 4
    meta_bytes = meta_raw + b" " * pad

    count = cloud.count
    sh_texels = SH_TEXELS[cloud.sh_degree]

    pos_op = np.empty((count, 4), dtype="<f4")
    pos_op[:, :3] = cloud.positions
    pos_op[:, 3] = cloud.opacity

    scale_rot = np.zeros((count, 8), dtype="<f2")
    scale_rot[:, :3] = cloud.scales
    scale_rot[:, 3:7] = cloud.rotations  # (w, x, y, z)

    sh_packed = np.zeros((count, sh_texels * 4), dtype="<f2")
    sh_flat = cloud.sh.reshape(count, -1)
    sh_packed[:, : sh_flat.shape[1]] = sh_flat

    header = HEADER_STRUCT.pack(
        MAGIC,
        VERSION,
        count,
        cloud.sh_degree,
        *cloud.bounds_min,
        *cloud.bounds_max,
        len(meta_bytes),
        0,
    )
    payload = b"".join((header, meta_bytes, pos_op.tobytes(), scale_rot.tobytes(), sh_packed.tobytes()))
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(payload)
    return len(payload)


def read_splats(path: Path) -> SplatCloud:
    """Reads an ``ASP1`` binary file back into a ``SplatCloud``."""
    if not path.is_file():
        raise AaaError("no_splat", f"No splat file at {path}.")
    raw = path.read_bytes()
    if len(raw) < HEADER_SIZE:
        raise AaaError("bad_splat", f"Splat file {path} is shorter than the {HEADER_SIZE}-byte header.")
    magic, version, count, sh_degree, bmin_x, bmin_y, bmin_z, bmax_x, bmax_y, bmax_z, meta_len, flags = (
        HEADER_STRUCT.unpack_from(raw, 0)
    )
    if magic != MAGIC or version != VERSION or flags != 0:
        raise AaaError("bad_splat", f"Splat file {path} has unsupported header ({magic!r}, v{version}, flags={flags}).")
    if sh_degree not in SH_TEXELS or meta_len % 4 != 0:
        raise AaaError("bad_splat", f"Splat file {path} has invalid sh_degree={sh_degree} or meta_bytes={meta_len}.")

    sh_texels = SH_TEXELS[sh_degree]
    pos_bytes = count * 16
    sr_bytes = count * 16
    sh_bytes = count * sh_texels * 8
    expected = HEADER_SIZE + meta_len + pos_bytes + sr_bytes + sh_bytes
    if len(raw) != expected:
        raise AaaError("bad_splat", f"Splat file {path} size {len(raw)} does not match expected {expected} bytes.")

    offset = HEADER_SIZE
    try:
        metadata = json.loads(raw[offset : offset + meta_len].decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as error:
        raise AaaError("bad_splat", f"Splat file {path} has corrupt metadata JSON: {error}.") from error
    offset += meta_len

    pos_op = np.frombuffer(raw, dtype="<f4", count=count * 4, offset=offset).reshape(count, 4).copy()
    offset += pos_bytes
    scale_rot = np.frombuffer(raw, dtype="<f2", count=count * 8, offset=offset).reshape(count, 8).copy()
    offset += sr_bytes
    sh_packed = np.frombuffer(raw, dtype="<f2", count=count * sh_texels * 4, offset=offset).reshape(
        count, sh_texels * 4
    )
    sh_coeffs = (sh_degree + 1) ** 2
    sh = sh_packed[:, : sh_coeffs * 3].reshape(count, sh_coeffs, 3).copy()

    return SplatCloud(
        positions=pos_op[:, :3],
        opacity=pos_op[:, 3],
        scales=scale_rot[:, :3],
        rotations=scale_rot[:, 3:7],
        sh=sh,
        sh_degree=sh_degree,
        bounds_min=(bmin_x, bmin_y, bmin_z),
        bounds_max=(bmax_x, bmax_y, bmax_z),
        metadata=metadata,
    )


def convert_ply(
    ply_path: Path,
    out_path: Path,
    *,
    min_opacity: float = DEFAULT_MIN_OPACITY,
    source: str = "",
    author: str = "",
    licence: str = "",
) -> dict[str, Any]:
    """Converts a 3DGS PLY to ``ASP1`` binary format and returns a JSON-ready summary."""
    if out_path.is_dir():
        raise AaaError("bad_path", f"{out_path} is a directory; pass a file path ending in .splat.")
    cloud, input_count = read_ply(ply_path, min_opacity=min_opacity, source=source, author=author, licence=licence)
    written = write_splats(cloud, out_path)
    return {
        "ok": True,
        "path": str(out_path),
        "count": cloud.count,
        "input_count": input_count,
        "dropped": input_count - cloud.count,
        "sh_degree": cloud.sh_degree,
        "bounds_min": list(cloud.bounds_min),
        "bounds_max": list(cloud.bounds_max),
        "bytes": written,
        "source": source,
        "author": author,
        "licence": licence,
    }
