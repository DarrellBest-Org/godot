"""IESNA LM-63 photometric profiles (R15): parsing, photometry and Godot light projector textures.

Parses IESNA LM-63 files of photometric Types C, B and A (1986, 1991, 1995, 2002 and 2019 headers; ``TILT=NONE`` and
``TILT=INCLUDE``;
lateral symmetries 0, 90, 180 and 360 degrees; candela multiplier and ballast factor; wrapped lines and comma or
space separators) and turns them into sRGB-encoded projector PNGs plus a JSON sidecar for ``AaaIesLight``
(``addons/aaa_render/ies_light.gd``).

Godot projector conventions (verified against ``origin/aaa/4.7``):

- **Colour space**: ``TextureStorage::update_decal_atlas`` copies each projector texture as raw UNORM texels into
  ``decal_atlas.texture`` (``R8G8B8A8_UNORM``), and ``scene_forward_lights_inc.glsl`` samples it through the shared
  ``R8G8B8A8_SRGB`` view ``decal_atlas_srgb`` (lines 723, 726, 926, 929). Normalized candela values are therefore
  sRGB-encoded when written to 8-bit PNGs, so GPU sampling decodes back to linear relative intensity and dark fringes
  keep extra precision.
- **SpotLight3D**: perspective projection over a square ``size x size`` PNG spanning ``2 * spot_angle`` (half-angle
  ``spot_angle`` < 90 deg, since Godot's shadowed spots reject >= 90 deg). Optical axis (IES nadir, vertical 0 deg)
  maps to light-local ``-Z``, ``+X`` to right (``phi = 0``), ``+Y`` to top of the PNG (``phi = 90``). Aimed straight
  down (``rotation_degrees = (-90, 0, 0)``), vertical 0 deg points along world ``-Y`` and horizontal 0/90/180/270 deg
  point along world ``+X/-Z/-X/+Z``.
- **OmniLight3D**: ``light_storage.cpp`` adds omni projectors to the decal atlas with ``p_panorama_to_dp = true``,
  where ``copy_to_fb.glsl`` (``MODE_PANORAMA_TO_DP``) converts a 2:1 equirectangular panorama into two stacked
  dual-paraboloid hemispheres sampled by ``scene_forward_lights_inc.glsl`` (lines 670-728). Composing both steps
  maps any light-local unit direction ``d`` identically across both hemispheres to
  ``u = (atan2(-d.x, -d.z) mod 2*pi) / (2*pi)`` and ``v = arccos(-d.y) / pi``: top row (``v = 0``) is nadir
  (``-Y``, vertical 0 deg) and bottom row (``v = 1``) is zenith (``+Y``, vertical 180 deg). Rolling the panorama
  azimuth by ``+90 deg`` (``phi = (360 * u + 90) mod 360 = atan2(-d.z, d.x) mod 360``) aligns an unrotated omni
  light identically with a downward-aimed spot light: horizontal 0 deg along ``+X`` and 90 deg along ``-Z``.

Types B (floodlights) and A (headlamps) measure ``V`` and ``H``, both -90 to 90 deg, from the beam axis. The beam is
taken as nadir, so a ``SpotLight3D`` shines along it; intensities are read from the file's own table (``BeamTable``).
With the beam along ``-Z``:

- Type A, pole vertical: direction ``(cos V sin H, sin V, -cos V cos H)``.
- Type B, pole horizontal, along ``X``: direction ``(sin H, cos H sin V, -cos H cos V)``.

The poles are those of figure 6 in I. Ashdown, "Thinking Photometrically II". The senses of ``+V`` and ``+H`` are not
certain: that text says the literature shows ``H`` both ways, and its figure draws B half a turn round from A. Here they
are up and right for both. For a file where that matters the report says so (``orientation_note``).
"""

from __future__ import annotations

import json
import math
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image
from scipy.interpolate import RegularGridInterpolator

from aaa_platform.errors import AaaError

DEFAULT_SIZE = 256
MIN_SIZE = 32
MAX_SIZE = 4096
MIN_SPOT_ANGLE_DEG = 1.0
MAX_SPOT_ANGLE_DEG = 89.0  # Godot's shadowed SpotLight3D refuses spot_angle >= 90 degrees
DEFAULT_MAX_SPOT_ANGLE_DEG = 85.0
PHOTOMETRIC_TYPES = {1: "C", 2: "B", 3: "A"}  # LM-63's numbers

_TILT_RE = re.compile(r"^\s*TILT\s*=\s*(.+?)\s*$", re.IGNORECASE)
_KEYWORD_RE = re.compile(r"^\s*\[([A-Za-z0-9_/\-]+)\]\s*(.*)$")
# "IESNA91" (1991), "IESNA:LM-63-<year>" for every edition, and "IES:LM-63-2019" as the 2019 edition writes it.
_HEADER_RE = re.compile(r"^(?:IESNA(91)|IES(?:NA)?:\s*LM-63-(\d{4}))$", re.IGNORECASE)
_SPLIT_RE = re.compile(r"[\s,]+")


@dataclass(frozen=True)
class IesTilt:
    """Lamp-to-luminaire tilt table from a ``TILT=INCLUDE`` block."""

    geometry: int  # 1: vertical base up/down, 2: horizontal along 0 deg, 3: horizontal along 90 deg
    angles_deg: np.ndarray
    factors: np.ndarray

    def factor_at(self, tilt_deg: float = 0.0) -> float:
        """Linearly interpolated lamp output factor at luminaire tilt ``tilt_deg`` (clamped to table ends)."""
        return float(np.interp(tilt_deg, self.angles_deg, self.factors))


@dataclass(frozen=True)
class BeamTable:
    """A Type A or B table (candela) in its own angles about the beam axis."""

    type_name: str  # "A" or "B"
    vertical: np.ndarray  # V, degrees, increasing within -90..90
    horizontal: np.ndarray  # H, the same
    candela: np.ndarray  # shape (len(horizontal), len(vertical))

    def at(self, vertical_deg: np.ndarray, horizontal_deg: np.ndarray) -> np.ndarray:
        """Bilinear intensity at the table's own kind of angles; 0 outside it."""
        read = RegularGridInterpolator((self.horizontal, self.vertical), self.candela, bounds_error=False, fill_value=0)
        # Rounded: an angle on the table's edge must not fall outside it by the sine's last digit.
        found: np.ndarray = read(np.stack([np.round(horizontal_deg, 9), np.round(vertical_deg, 9)], axis=-1))
        return found.reshape(np.shape(vertical_deg))  # a single point comes back as an array of one

    def about_beam(self, theta_deg: np.ndarray, phi_deg: np.ndarray) -> np.ndarray:
        """Intensity ``theta`` degrees off the beam, towards ``phi`` (0 right, 90 up). None behind the lamp."""
        theta, phi = np.radians(theta_deg), np.radians(phi_deg)
        right, up, ahead = np.sin(theta) * np.cos(phi), np.sin(theta) * np.sin(phi), np.cos(theta)
        if self.type_name == "A":
            v, h = np.arcsin(np.clip(up, -1.0, 1.0)), np.arctan2(right, ahead)
        else:
            v, h = np.arctan2(up, ahead), np.arcsin(np.clip(right, -1.0, 1.0))
        lit: np.ndarray = np.where(theta_deg > 90.0 + 1e-9, 0.0, self.at(np.degrees(v), np.degrees(h)))
        return lit

    def lumens(self) -> float:
        """The table's exact flux: bilinear intensity times the cosine of the angle from the pole's equator."""
        along, table = np.radians(self.vertical), self.candela
        across = np.radians(self.horizontal)
        if self.type_name == "B":
            along, across, table = across, along, table.T
        d = np.diff(along)
        w1 = np.sin(along[1:]) + (np.cos(along[1:]) - np.cos(along[:-1])) / d
        w0 = np.sin(along[1:]) - np.sin(along[:-1]) - w1
        strips = (table[:, :-1] * w0 + table[:, 1:] * w1).sum(axis=1)
        return float((0.5 * (strips[:-1] + strips[1:]) * np.diff(across)).sum())


@dataclass(frozen=True)
class IesProfile:
    """Parsed IESNA LM-63 photometric distribution (candela already scaled by multiplier, ballast and tilt), as Type C
    angles. ``beam``: a Type A or B file's own table, which intensity, peak and lumens come from; ``candela_table`` is
    then only its resampling, for the cone angles."""

    version: str
    metadata: dict[str, str]
    tilt: IesTilt | None
    num_lamps: int
    lumens_per_lamp: float
    candela_multiplier: float
    ballast_factor: float
    units: str  # "feet" or "meters"
    dimensions: tuple[float, float, float]  # width, length, height in `units`
    input_watts: float
    symmetry_deg: int  # 0 (axial), 90 (quadrant), 180 (bilateral), or 360 (full)
    vertical_angles: np.ndarray  # strictly increasing, degrees in [0, 180]
    horizontal_angles: np.ndarray  # strictly increasing, degrees in [0, 360]
    candela_table: np.ndarray  # shape (len(horizontal_angles), len(vertical_angles)), in candela
    beam: BeamTable | None = None

    @property
    def photometric_type(self) -> str:
        """What the file was measured in: "A", "B" or "C"."""
        return "C" if self.beam is None else self.beam.type_name

    @property
    def senses_matter(self) -> bool:
        """For Types A and B: whether +V or +H pointing the other way changes the light by over 1 % of its peak."""
        if self.beam is None:
            return False
        v, h = np.meshgrid(self.beam.vertical, self.beam.horizontal)
        flipped = (self.beam.at(-v, h), self.beam.at(v, -h))
        return bool(max(np.abs(other - self.beam.candela).max() for other in flipped) > 0.01 * self.peak_candela)

    @property
    def peak_candela(self) -> float:
        """Maximum luminous intensity in the table (candela)."""
        return float((self.candela_table if self.beam is None else self.beam.candela).max())

    def _horizontal_lookup(self) -> tuple[np.ndarray, np.ndarray]:
        """Horizontal knots and table, closing a 0..<360 full table periodically at 360 deg."""
        if self.symmetry_deg == 360 and self.horizontal_angles[-1] < 360.0 - 1e-6:
            angles = np.append(self.horizontal_angles, 360.0)
            table = np.vstack([self.candela_table, self.candela_table[0:1]])
            return angles, table
        return self.horizontal_angles, self.candela_table

    def _fold_horizontal(self, horizontal_deg: np.ndarray) -> np.ndarray:
        """Maps any azimuth (degrees) into the table's horizontal domain according to lateral symmetry."""
        h: np.ndarray = np.mod(horizontal_deg, 360.0)
        if self.symmetry_deg == 90:
            h = np.minimum(h, 360.0 - h)
            folded: np.ndarray = np.minimum(h, 180.0 - h)
            return folded
        if self.symmetry_deg == 180:
            if math.isclose(float(self.horizontal_angles[0]), 90.0, abs_tol=1e-6):
                shifted = np.mod(h - 90.0, 360.0)
                folded_90: np.ndarray = 90.0 + np.minimum(shifted, 360.0 - shifted)
                return folded_90
            folded_180: np.ndarray = np.minimum(h, 360.0 - h)
            return folded_180
        return h

    def candela_array(self, vertical_deg: np.ndarray, horizontal_deg: np.ndarray) -> np.ndarray:
        """Bilinear candela lookup (cd) for broadcastable arrays of vertical (0=nadir..180=zenith) and horizontal
        angles in degrees. Angles outside the file's vertical range return 0."""
        v, h = np.broadcast_arrays(
            np.asarray(vertical_deg, dtype=np.float64), np.asarray(horizontal_deg, dtype=np.float64)
        )
        if self.beam is not None:
            return self.beam.about_beam(v, h)
        v_angles = self.vertical_angles
        outside = (v < v_angles[0] - 1e-9) | (v > v_angles[-1] + 1e-9)
        vc = np.clip(v, v_angles[0], v_angles[-1])
        vi1 = np.clip(np.searchsorted(v_angles, vc, side="right"), 1, len(v_angles) - 1)
        vi0 = vi1 - 1
        tv = (vc - v_angles[vi0]) / (v_angles[vi1] - v_angles[vi0])

        if self.symmetry_deg == 0:
            values = (1.0 - tv) * self.candela_table[0, vi0] + tv * self.candela_table[0, vi1]
        else:
            h_angles, table = self._horizontal_lookup()
            hf = np.clip(self._fold_horizontal(h), h_angles[0], h_angles[-1])
            hi1 = np.clip(np.searchsorted(h_angles, hf, side="right"), 1, len(h_angles) - 1)
            hi0 = hi1 - 1
            th = (hf - h_angles[hi0]) / (h_angles[hi1] - h_angles[hi0])
            c0 = (1.0 - tv) * table[hi0, vi0] + tv * table[hi0, vi1]
            c1 = (1.0 - tv) * table[hi1, vi0] + tv * table[hi1, vi1]
            values = (1.0 - th) * c0 + th * c1

        out: np.ndarray = np.where(outside, 0.0, values)
        return out

    def candela(self, vertical_deg: float, horizontal_deg: float = 0.0) -> float:
        """Luminous intensity (candela) at ``(vertical_deg, horizontal_deg)`` with symmetry-aware bilinear lookup."""
        return float(self.candela_array(np.asarray(vertical_deg), np.asarray(horizontal_deg)))

    def _vertical_mean(self) -> np.ndarray:
        """Exact azimuthal mean intensity I_bar(theta) at each vertical angle knot (candela)."""
        if self.symmetry_deg == 0:
            row: np.ndarray = self.candela_table[0].copy()
            return row
        h_angles, table = self._horizontal_lookup()
        dh = np.diff(h_angles)
        weighted = 0.5 * (table[:-1] + table[1:]) * dh[:, None]
        mean: np.ndarray = weighted.sum(axis=0) / (h_angles[-1] - h_angles[0])
        return mean

    def total_lumens(self) -> float:
        """Total luminous flux (lm) integrated analytically over the sphere for the piecewise-bilinear profile."""
        if self.beam is not None:
            return self.beam.lumens()
        v_mean = self._vertical_mean()
        theta = np.radians(self.vertical_angles)
        dt = np.diff(theta)
        # Exact integral of ((1 - t) I0 + t I1) * sin(theta) dtheta on each segment [theta_i, theta_{i+1}].
        sin_slope = (np.sin(theta[1:]) - np.sin(theta[:-1])) / dt
        w0 = np.cos(theta[:-1]) - sin_slope
        w1 = -np.cos(theta[1:]) + sin_slope
        return float(2.0 * math.pi * np.sum(w0 * v_mean[:-1] + w1 * v_mean[1:]))

    def _cutoff_angle_deg(self, fraction: float) -> float:
        """Full cone angle (degrees, 0..360) where azimuthally-averaged intensity falls to ``fraction`` of its peak."""
        v = self.vertical_angles
        y = self._vertical_mean()
        peak = float(y.max())
        if peak <= 0.0:
            return 0.0
        target = fraction * peak
        peak_idx = int(np.argmax(y))
        # Pure uplights peak at zenith (180 deg) instead of nadir (0 deg).
        if peak_idx == len(y) - 1 and v[-1] >= 180.0 - 1e-6 and y[0] < target:
            above = np.flatnonzero(y >= target)
            first = int(above[0])
            if first == 0:
                return 360.0
            t = (y[first] - target) / (y[first] - y[first - 1])
            cross = float(v[first] - t * (v[first] - v[first - 1]))
            return 2.0 * (180.0 - cross)
        above = np.flatnonzero(y[peak_idx:] >= target)
        last = peak_idx + int(above[-1])
        if last == len(y) - 1:
            return 360.0 if v[-1] >= 180.0 - 1e-6 else float(2.0 * v[-1])
        t = (y[last] - target) / (y[last] - y[last + 1])
        cross = float(v[last] + t * (v[last + 1] - v[last]))
        return 2.0 * cross

    def beam_angle_deg(self) -> float:
        """Full cone angle (degrees) at 50 percent of peak azimuthally-averaged intensity."""
        return self._cutoff_angle_deg(0.5)

    def field_angle_deg(self) -> float:
        """Full cone angle (degrees) at 10 percent of peak azimuthally-averaged intensity."""
        return self._cutoff_angle_deg(0.1)

    def recommended_spot_angle_deg(self) -> float:
        """Godot ``SpotLight3D.spot_angle`` half-angle (degrees, clamped to 1..85) covering >1% of peak candela."""
        peak = self.peak_candela
        if peak <= 0.0:
            return DEFAULT_MAX_SPOT_ANGLE_DEG
        by_v = self.candela_table.max(axis=0)
        lit = np.flatnonzero(by_v >= 0.01 * peak)
        if len(lit) == 0:
            return DEFAULT_MAX_SPOT_ANGLE_DEG
        last = int(lit[-1])
        outer = float(self.vertical_angles[min(last + 1, len(self.vertical_angles) - 1)])
        return float(min(max(outer, MIN_SPOT_ANGLE_DEG), DEFAULT_MAX_SPOT_ANGLE_DEG))


class _TokenReader:
    """Consumes whitespace/comma-separated numeric tokens with clear AaaError messages on failure."""

    def __init__(self, tokens: list[str], source: str) -> None:
        self._tokens = tokens
        self._source = source
        self.cursor = 0

    @property
    def remaining(self) -> int:
        return len(self._tokens) - self.cursor

    def take_float(self, label: str) -> float:
        if self.cursor >= len(self._tokens):
            raise AaaError("bad_ies", f"{self._source}: unexpected end of file while reading {label}.")
        raw = self._tokens[self.cursor]
        self.cursor += 1
        try:
            value = float(raw)
        except ValueError:
            raise AaaError("bad_ies", f"{self._source}: expected number for {label}, got {raw!r}.") from None
        if not math.isfinite(value):
            raise AaaError("bad_ies", f"{self._source}: non-finite number {raw!r} for {label}.")
        return value

    def take_int(self, label: str) -> int:
        value = self.take_float(label)
        if not value.is_integer():
            raise AaaError("bad_ies", f"{self._source}: expected integer for {label}, got {value:g}.")
        return int(value)

    def take_floats(self, count: int, label: str) -> np.ndarray:
        if self.remaining < count:
            raise AaaError(
                "bad_ies", f"{self._source}: truncated {label}: expected {count} values, found {self.remaining}."
            )
        return np.array([self.take_float(label) for _ in range(count)], dtype=np.float64)


def parse(text: str, source: str = "<memory>") -> IesProfile:
    """Parses an IESNA LM-63 file (1986, 1991, 1995, 2002 or 2019; Type C, B or A photometry) into an ``IesProfile``."""
    cleaned = text.lstrip("\ufeff")
    lines = cleaned.splitlines()
    first_idx = next((i for i, line in enumerate(lines) if line.strip()), None)
    if first_idx is None:
        raise AaaError("bad_ies", f"{source}: IES file is empty.")

    first_line = lines[first_idx].strip()
    if re.match(r"IES(NA|:)", first_line, re.IGNORECASE):
        header = _HEADER_RE.match(first_line)
        if header is None:
            raise AaaError(
                "bad_ies",
                f"{source}: unsupported IES header {first_line!r}; expected IESNA91, IESNA:LM-63-<year> or no header.",
            )
        version = header.group(2) or "1991"
        scan_start = first_idx + 1
    else:
        version = "1986"
        scan_start = first_idx

    metadata: dict[str, str] = {}
    last_key: str | None = None
    tilt_line_idx: int | None = None
    tilt_value = ""
    for i in range(scan_start, len(lines)):
        match = _TILT_RE.match(lines[i])
        if match:
            tilt_line_idx = i
            tilt_value = match.group(1).strip()
            break
        kw = _KEYWORD_RE.match(lines[i])
        if kw:
            key, val = kw.group(1).upper(), kw.group(2).strip()
            if key == "MORE" and last_key is not None:
                metadata[last_key] = f"{metadata[last_key]}\n{val}".strip()
            else:
                metadata[key] = f"{metadata[key]}\n{val}" if key in metadata else val
                last_key = key
        elif lines[i].strip():
            existing = metadata.get("LABELS", "")
            metadata["LABELS"] = f"{existing}\n{lines[i].strip()}".strip()

    if tilt_line_idx is None:
        raise AaaError("bad_ies", f"{source}: missing TILT= line.")

    body = "\n".join(lines[tilt_line_idx + 1 :])
    tokens = [tok for tok in _SPLIT_RE.split(body.strip()) if tok]
    reader = _TokenReader(tokens, source)

    tilt: IesTilt | None = None
    tilt_upper = tilt_value.upper()
    if tilt_upper == "NONE":
        tilt = None
    elif tilt_upper == "INCLUDE":
        geometry = reader.take_int("TILT=INCLUDE lamp-to-luminaire geometry")
        if geometry not in (1, 2, 3):
            raise AaaError("bad_ies", f"{source}: invalid TILT=INCLUDE geometry {geometry}; expected 1, 2 or 3.")
        n_tilt = reader.take_int("TILT=INCLUDE pair count")
        if n_tilt < 1:
            raise AaaError("bad_ies", f"{source}: TILT=INCLUDE pair count must be at least 1, got {n_tilt}.")
        tilt_angles = reader.take_floats(n_tilt, "TILT=INCLUDE angles")
        if n_tilt > 1 and np.any(np.diff(tilt_angles) < 0.0):
            raise AaaError("bad_ies", f"{source}: TILT=INCLUDE angles must be non-decreasing.")
        tilt_factors = reader.take_floats(n_tilt, "TILT=INCLUDE multiplying factors")
        if np.any(tilt_factors < 0.0):
            raise AaaError("bad_ies", f"{source}: TILT=INCLUDE multiplying factors must be non-negative.")
        tilt = IesTilt(geometry=geometry, angles_deg=tilt_angles, factors=tilt_factors)
    else:
        raise AaaError("bad_ies", f"{source}: unsupported TILT={tilt_value!r}; expected TILT=NONE or TILT=INCLUDE.")

    num_lamps = reader.take_int("number of lamps")
    lumens_per_lamp = reader.take_float("lumens per lamp")
    candela_multiplier = reader.take_float("candela multiplier")
    num_vertical = reader.take_int("number of vertical angles")
    num_horizontal = reader.take_int("number of horizontal angles")
    photometric_type = reader.take_int("photometric type")
    units_type = reader.take_int("units type")
    width = reader.take_float("luminous opening width")
    length = reader.take_float("luminous opening length")
    height = reader.take_float("luminous opening height")
    ballast_factor = reader.take_float("ballast factor")
    _future_use = reader.take_float("ballast-lamp / future-use factor")
    input_watts = reader.take_float("input watts")

    if photometric_type not in PHOTOMETRIC_TYPES:
        raise AaaError(
            "bad_ies", f"{source}: invalid photometric type {photometric_type}; expected 1 (Type C), 2 (B) or 3 (A)."
        )
    type_name = PHOTOMETRIC_TYPES[photometric_type]
    if units_type not in (1, 2):
        raise AaaError("bad_ies", f"{source}: invalid units type {units_type}; expected 1 (feet) or 2 (meters).")
    if num_lamps < 1:
        raise AaaError("bad_ies", f"{source}: number of lamps must be at least 1, got {num_lamps}.")
    if lumens_per_lamp < 0.0 and not math.isclose(lumens_per_lamp, -1.0, abs_tol=1e-6):
        raise AaaError("bad_ies", f"{source}: lumens per lamp must be >= 0 or -1 (absolute), got {lumens_per_lamp:g}.")
    if candela_multiplier <= 0.0:
        raise AaaError("bad_ies", f"{source}: candela multiplier must be positive, got {candela_multiplier:g}.")
    if ballast_factor <= 0.0:
        raise AaaError("bad_ies", f"{source}: ballast factor must be positive, got {ballast_factor:g}.")
    if input_watts < 0.0:
        raise AaaError("bad_ies", f"{source}: input watts must be non-negative, got {input_watts:g}.")
    if num_vertical < 2:
        raise AaaError("bad_ies", f"{source}: at least 2 vertical angles are required, got {num_vertical}.")
    if num_horizontal < 1:
        raise AaaError("bad_ies", f"{source}: at least 1 horizontal angle is required, got {num_horizontal}.")

    v_angles = reader.take_floats(num_vertical, "vertical angles")
    if type_name != "C":
        _check_beam_angles(v_angles, "vertical", type_name, source)
    elif v_angles[0] < 0.0 or v_angles[-1] > 180.0 or np.any(np.diff(v_angles) <= 0.0):
        raise AaaError("bad_ies", f"{source}: vertical angles must be strictly increasing within 0..180 degrees.")

    h_angles = reader.take_floats(num_horizontal, "horizontal angles")
    if type_name != "C":
        _check_beam_angles(h_angles, "horizontal", type_name, source)
    elif h_angles[0] < 0.0 or h_angles[-1] > 360.0 or (num_horizontal > 1 and np.any(np.diff(h_angles) <= 0.0)):
        raise AaaError("bad_ies", f"{source}: horizontal angles must be strictly increasing within 0..360 degrees.")

    symmetry_deg = _detect_symmetry(h_angles, source) if type_name == "C" else 360
    raw_candela = reader.take_floats(num_horizontal * num_vertical, "candela values").reshape(
        num_horizontal, num_vertical
    )
    if reader.remaining > 0:
        raise AaaError("bad_ies", f"{source}: {reader.remaining} unexpected extra numeric value(s) after candela data.")
    if np.any(raw_candela < 0.0):
        raise AaaError("bad_ies", f"{source}: candela values must be non-negative.")

    scale = candela_multiplier * ballast_factor * (tilt.factor_at(0.0) if tilt is not None else 1.0)
    candela = raw_candela * scale
    beam: BeamTable | None = None
    if type_name != "C":
        beam = _beam_table(v_angles, h_angles, candela, type_name)
        v_angles = np.unique(
            np.round(np.concatenate([np.abs(beam.vertical), np.abs(beam.horizontal), np.arange(91.0)]), 6)
        )
        h_angles = np.arange(0.0, 360.0, 1.0)
        candela = beam.about_beam(*np.meshgrid(v_angles, h_angles))
    return IesProfile(
        version=version,
        metadata=metadata,
        tilt=tilt,
        num_lamps=num_lamps,
        lumens_per_lamp=lumens_per_lamp,
        candela_multiplier=candela_multiplier,
        ballast_factor=ballast_factor,
        units="feet" if units_type == 1 else "meters",
        dimensions=(width, length, height),
        input_watts=input_watts,
        symmetry_deg=symmetry_deg,
        vertical_angles=v_angles,
        horizontal_angles=h_angles,
        candela_table=candela,
        beam=beam,
    )


def _check_beam_angles(angles: np.ndarray, which: str, type_name: str, source: str) -> None:
    """Type A and B angles: from -90, or from 0 (then the other side is taken to be the same, which LM-63
    says for the horizontal ones only), up to 90 degrees."""
    if len(angles) < 2 or np.any(np.diff(angles) <= 0.0) or angles[0] < -90.0 or angles[-1] > 90.0:
        raise AaaError(
            "bad_ies",
            f"{source}: Type {type_name} {which} angles must be 2 or more, strictly increasing within -90..90 deg.",
        )
    if angles[0] > 1e-6 or angles[-1] <= 0.0:
        raise AaaError(
            "bad_ies",
            f"{source}: Type {type_name} {which} angles {angles[0]:g}..{angles[-1]:g} deg leave the beam axis (0) out.",
        )


def _beam_table(vertical: np.ndarray, horizontal: np.ndarray, candela: np.ndarray, type_name: str) -> BeamTable:
    """The table of a Type A or B file (rows: horizontal angles), mirrored to the other side where it starts at 0."""
    if abs(vertical[0]) < 1e-6:
        vertical = np.concatenate([-vertical[:0:-1], vertical])
        candela = np.hstack([candela[:, :0:-1], candela])
    if abs(horizontal[0]) < 1e-6:
        horizontal = np.concatenate([-horizontal[:0:-1], horizontal])
        candela = np.vstack([candela[:0:-1], candela])
    return BeamTable(type_name, vertical, horizontal, candela)


def _detect_symmetry(h_angles: np.ndarray, source: str) -> int:
    """Validates Type C horizontal angle span and returns 0, 90, 180 or 360 degrees."""
    first, last = float(h_angles[0]), float(h_angles[-1])
    if len(h_angles) == 1:
        if math.isclose(first, 0.0, abs_tol=1e-6):
            return 0
        raise AaaError("bad_ies", f"{source}: single horizontal angle must be 0 degrees, got {first:g}.")
    if math.isclose(first, 0.0, abs_tol=1e-6):
        if math.isclose(last, 90.0, abs_tol=1e-6):
            return 90
        if math.isclose(last, 180.0, abs_tol=1e-6):
            return 180
        if last > 180.0:
            return 360
    if math.isclose(first, 90.0, abs_tol=1e-6) and math.isclose(last, 270.0, abs_tol=1e-6):
        return 180
    raise AaaError(
        "bad_ies",
        f"{source}: unsupported Type C horizontal angle span {first:g}..{last:g} deg; "
        "expected 0, 0..90, 0..180, 90..270 or 0..360.",
    )


def load(path: Path) -> IesProfile:
    """Reads and parses an ``.ies`` file from disk."""
    if not path.is_file():
        raise AaaError("no_file", f"No IES file at {path}.")
    try:
        text = path.read_text(encoding="utf-8")
    except UnicodeDecodeError:
        text = path.read_text(encoding="latin-1")
    return parse(text, source=path.name)


def linear_to_srgb(linear: np.ndarray) -> np.ndarray:
    """IEC 61966-2-1 linear-to-sRGB transfer function matching Vulkan ``R8G8B8A8_SRGB`` decoding."""
    clipped = np.clip(linear, 0.0, 1.0)
    out: np.ndarray = np.where(
        clipped <= 0.0031308,
        12.92 * clipped,
        1.055 * np.power(np.maximum(clipped, 0.0031308), 1.0 / 2.4) - 0.055,
    )
    return out


def srgb_to_linear(srgb: np.ndarray) -> np.ndarray:
    """Exact inverse of ``linear_to_srgb``."""
    clipped = np.clip(srgb, 0.0, 1.0)
    out: np.ndarray = np.where(clipped <= 0.04045, clipped / 12.92, np.power((clipped + 0.055) / 1.055, 2.4))
    return out


def _encode_projector(normalized: np.ndarray) -> np.ndarray:
    """Encodes linear normalized candela (0..1) into sRGB uint8 RGB pixels for Godot's ``decal_atlas_srgb``."""
    gray = np.round(linear_to_srgb(normalized) * 255.0).astype(np.uint8)
    return np.repeat(gray[..., None], 3, axis=-1)


def spot_projector(
    profile: IesProfile, spot_angle_deg: float | None = None, size: int = DEFAULT_SIZE
) -> tuple[np.ndarray, float]:
    """Square perspective projector image (``size x size`` RGB8 sRGB) for Godot's ``SpotLight3D``.

    Returns ``(pixels, spot_angle_deg)``. Texel ``(x, y)`` has UV ``((x + 0.5) / size, (y + 0.5) / size)`` and maps
    through Godot's inverse spot shadow matrix (``spot_angle`` half-angle, Y flipped in ``light_storage.cpp``) to
    light-local direction ``normalize((2u - 1) tan(a), (1 - 2v) tan(a), -1)``.
    """
    if not (MIN_SIZE <= size <= MAX_SIZE):
        raise AaaError("bad_request", f"size must be {MIN_SIZE} to {MAX_SIZE}, got {size}.")
    peak = profile.peak_candela
    if peak <= 0.0:
        raise AaaError("bad_ies", "Profile has zero peak candela; cannot normalize projector texture.")
    angle = profile.recommended_spot_angle_deg() if spot_angle_deg is None else float(spot_angle_deg)
    if not math.isfinite(angle) or not (MIN_SPOT_ANGLE_DEG <= angle <= MAX_SPOT_ANGLE_DEG):
        raise AaaError(
            "bad_request",
            f"spot_angle must be {MIN_SPOT_ANGLE_DEG:g} to {MAX_SPOT_ANGLE_DEG:g} degrees (Godot shadowed spots "
            f"must be below 90), got {angle:g}.",
        )
    u = (np.arange(size, dtype=np.float64) + 0.5) / size
    v = (np.arange(size, dtype=np.float64) + 0.5) / size
    tan_a = math.tan(math.radians(angle))
    tx = (2.0 * u[None, :] - 1.0) * tan_a
    ty = (1.0 - 2.0 * v[:, None]) * tan_a
    theta_deg = np.degrees(np.arctan(np.hypot(tx, ty)))
    phi_deg = np.mod(np.degrees(np.arctan2(ty, tx)), 360.0)
    normalized = profile.candela_array(theta_deg, phi_deg) / peak
    return _encode_projector(normalized), angle


def omni_projector(profile: IesProfile, size: int = DEFAULT_SIZE) -> np.ndarray:
    """2:1 equirectangular panorama projector image (``size x 2*size`` RGB8 sRGB) for Godot's ``OmniLight3D``.

    Godot converts omni projectors from panorama to dual-paraboloid when populating ``decal_atlas``
    (``copy_to_fb.glsl`` ``MODE_PANORAMA_TO_DP``). Top row (``v = 0``) maps to light-local ``-Y`` (nadir, vertical
    0 deg) and bottom row (``v = 1``) to ``+Y`` (zenith, vertical 180 deg). Column ``u`` is rolled by +90 deg so
    ``phi = (360 * u + 90) mod 360 = atan2(-dz, dx) mod 360``: horizontal 0 deg points along ``+X``, 90 deg along
    ``-Z``, 180 deg along ``-X`` and 270 deg along ``+Z``, matching a ``SpotLight3D`` aimed straight down.
    """
    if not (MIN_SIZE <= size <= MAX_SIZE // 2):
        raise AaaError("bad_request", f"omni height size must be {MIN_SIZE} to {MAX_SIZE // 2}, got {size}.")
    peak = profile.peak_candela
    if peak <= 0.0:
        raise AaaError("bad_ies", "Profile has zero peak candela; cannot normalize projector texture.")
    width = 2 * size
    u = (np.arange(width, dtype=np.float64) + 0.5) / width
    v = (np.arange(size, dtype=np.float64) + 0.5) / size
    theta_deg = 180.0 * v[:, None]
    phi_deg = np.mod(360.0 * u[None, :] + 90.0, 360.0)
    normalized = profile.candela_array(theta_deg, phi_deg) / peak
    return _encode_projector(normalized)


def export(
    source: Path,
    out: Path,
    *,
    kind: str = "spot",
    spot_angle_deg: float | None = None,
    size: int = DEFAULT_SIZE,
) -> dict[str, Any]:
    """Parses ``source``, writes the projector PNG to ``out`` and a JSON sidecar beside it, and returns the report."""
    if kind not in ("spot", "omni"):
        raise AaaError("bad_request", f"kind must be 'spot' or 'omni', got {kind!r}.")
    profile = load(source)
    if kind == "spot":
        pixels, chosen_angle = spot_projector(profile, spot_angle_deg=spot_angle_deg, size=size)
        layout = "perspective"
    else:
        if spot_angle_deg is not None:
            raise AaaError("bad_request", "spot_angle applies only to kind='spot', not 'omni'.")
        pixels = omni_projector(profile, size=size)
        chosen_angle = None
        layout = "panorama"

    out.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(pixels, "RGB").save(out)
    sidecar: dict[str, Any] = {
        "source": source.name,
        "version": profile.version,
        "photometric_type": profile.photometric_type,
        "kind": kind,
        "layout": layout,
        "image": out.name,
        "size": [int(pixels.shape[1]), int(pixels.shape[0])],
        "color_space": "srgb",
        "symmetry_deg": profile.symmetry_deg,
        "peak_candela": round(profile.peak_candela, 4),
        "total_lumens": round(profile.total_lumens(), 4),
        "beam_angle_deg": round(profile.beam_angle_deg(), 3),
        "field_angle_deg": round(profile.field_angle_deg(), 3),
        "spot_angle_deg": round(chosen_angle, 3) if chosen_angle is not None else None,
        "input_watts": profile.input_watts,
        "metadata": profile.metadata,
    }
    if profile.senses_matter:
        sidecar["orientation_note"] = (
            f"Type {profile.photometric_type}, not the same on all sides: +V is taken as up and +H as right, which not "
            "every source does. Upside down: turn the light 180 degrees about its beam. Mirrored left to right: the "
            "file's H runs the other way, which turning the light cannot correct."
        )
    json_path = out.with_suffix(".json")
    json_path.write_text(json.dumps(sidecar, indent=2) + "\n", encoding="utf-8")
    return {"ok": True, "path": str(out), "json": str(json_path), **sidecar}
