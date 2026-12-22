"""Photogrammetry and material-scan ingest: de-lighting, albedo range clamping, seamless tiling and provenance.

``aaa scan-material`` turns a photo-scanned albedo (and optional tangent-space normal, height and roughness maps)
into a game-ready, de-lit, tileable material with a provenance JSON record beside the textures:

- **Linear light & 16-bit I/O.** Albedo is decoded from sRGB to linear light before shading math and encoded back
  only on write; normal, height and roughness stay linear. 16-bit grayscale inputs are scaled by 65535 (never
  clamped to 8-bit) and 16-bit height/roughness outputs stay 16-bit.
- **De-lighting.** Runs in log luminance so multiplicative reflectance ratios survive: six non-isotropic
  second-order spherical-harmonic modes over surface normals via Tukey IRLS (excluding radially symmetric
  ``n_z``/``3*n_z^2-1`` steepness terms that confound smooth/rough albedo with light, high-passed identically on
  luminance and basis when local relief is present), horizon-based cavity occlusion from height with a clamped
  fitted undo share (<= 75 %, <= 2x per-pixel lift), and a smooth degree-2 2D Legendre shading field fitted to
  multi-lag pairwise differences whose border-crossing pairs are masked to zero weight. All three terms are
  shrunk toward zero by 4-quadrant leave-one-out cross-validation (plus block light-direction consistency and
  dipole dominance for directional SH) so clean scans stay untouched when lighting evidence is weak. Mean linear
  reflectance is kept.
  *How real colour variation survives:* isotropic steepness-vs-albedo contrast (e.g. rough dark concrete vs smooth
  pale plaster) is excluded from SH; hard material borders carry sharp luminance and/or lighting-invariant
  chromaticity steps masked to zero weight so smooth shading interpolates across them without equalising sides;
  localized stains and patchy albedo fail 4-quadrant CV and Tukey IRLS.
  *Where it cannot tell them apart:* broad neutral albedo fades at vignette scale, directional brightness truly
  baked into an input scan (e.g. outdoor sunlight on one side of rocks), crevice-correlated grime, hard-edged
  cast shadows, and coloured directional light tinting shaded facets.
- **Albedo range.** Checks linear luminance against ``validate.DARKEST_ALBEDO``..``validate.BRIGHTEST_ALBEDO``
  (channels <= 1), fails with ``AaaError`` above ``max_clamp``, and clamps out-of-range pixels preserving hue.
- **Seamless tiling.** One shared Efros & Freeman minimum-error boundary cut (periodic on the second axis)
  applied to all maps together; for albedo, height and roughness, a two-band split blends only low frequencies
  across the overlap band with a linear ramp while high frequencies keep the sharp cut so large-area tone steps
  disappear without blurring detail. Normals keep the sharp cut and are renormalised; roughness is never invented.
- **Provenance.** Requires non-empty ``source`` and ``author`` and a CC0 or unrestricted CC BY ``licence``; writes
  ``<out>.json`` beside the textures in the asset metadata shape used alongside ``aaa_assets.json``.
"""

from __future__ import annotations

import json
import math
import re
from pathlib import Path
from typing import Any

import numpy as np
from numpy.typing import NDArray
from PIL import Image
from scipy import ndimage

from aaa_platform.errors import AaaError
from aaa_platform.validate import BRIGHTEST_ALBEDO, DARKEST_ALBEDO

FloatArray = NDArray[np.float64]

LUMA = np.array([0.2126, 0.7152, 0.0722], dtype=np.float64)
DEFAULT_MAX_CLAMP = 0.15
MAX_OCCLUSION_UNDO = 0.75
MAX_OCCLUSION_LIFT = 2.0
MIN_SIDE = 16
SHADING_DEGREE = 2  # 5 smooth 2D Legendre modes (u, v, u^2, uv, v^2): vignettes and broad light ramps
WORK_MAX_SIDE = 64  # working grid for multi-lag low-frequency fit
SH_SAMPLE_LIMIT = 25_000  # deterministic stride target for SH and occlusion IRLS
HORIZON_DIRS: tuple[tuple[int, int], ...] = ((1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0), (-1, -1), (0, -1), (1, -1))
_LICENCE_RE = re.compile(
    r"^(?:cc0(?:[\s-]+1\.0(?:\s+universal)?)?|cc[\s-]+by(?:[\s-]+(1\.0|2\.0|2\.5|3\.0|4\.0))?)$",
    re.IGNORECASE,
)


def ingest(
    albedo: Path,
    out: Path,
    *,
    source: str,
    author: str,
    licence: str,
    normal: Path | None = None,
    height: Path | None = None,
    roughness: Path | None = None,
    max_clamp: float = DEFAULT_MAX_CLAMP,
    tile: bool = True,
) -> dict[str, Any]:
    """Full material-scan ingest pipeline. Writes ``<out>_albedo.png``, optional maps and ``<out>.json``."""
    clean_source, clean_author, canonical_licence = validate_provenance(source, author, licence)
    if not math.isfinite(max_clamp) or not 0.0 <= max_clamp <= 1.0:
        raise AaaError("bad_request", "max_clamp must be between 0 and 1.")
    if out.is_dir():
        raise AaaError("bad_path", f"{out} is a folder: give a prefix inside it, such as {out / 'material'}.")

    albedo_srgb, _ = _load_image(albedo, "albedo", rgb=True)
    size = (albedo_srgb.shape[0], albedo_srgb.shape[1])
    if min(size) < MIN_SIDE:
        raise AaaError("bad_image", f"albedo is {size[1]}x{size[0]}; minimum size is {MIN_SIDE}x{MIN_SIDE} px.")

    loaded: dict[str, FloatArray] = {}
    sixteen_bit: dict[str, bool] = {}
    for kind, path, is_rgb in (("normal", normal, True), ("height", height, False), ("roughness", roughness, False)):
        if path is None:
            continue
        arr, is_16 = _load_image(path, kind, rgb=is_rgb)
        if arr.shape[:2] != size:
            raise AaaError(
                "size_mismatch",
                f"{kind} is {arr.shape[1]}x{arr.shape[0]}, albedo is {size[1]}x{size[0]}; all maps must match.",
            )
        loaded[kind] = _renormalise(arr * 2.0 - 1.0) if kind == "normal" else arr
        sixteen_bit[kind] = is_16

    delit_lin, delight_stats = delight(
        srgb_to_linear(albedo_srgb), normal=loaded.get("normal"), height=loaded.get("height")
    )
    clamped_lin, clamp_stats = clamp_albedo(delit_lin, max_clamp=max_clamp)

    if tile:
        tiled = make_tileable(
            clamped_lin, normal=loaded.get("normal"), height=loaded.get("height"), roughness=loaded.get("roughness")
        )
        final: dict[str, FloatArray] = {
            k: tiled[k] for k in ("albedo", "normal", "height", "roughness") if tiled.get(k) is not None
        }
        # Keep every tiled pixel strictly within validate.py's bounds after the two-band seam blend.
        final["albedo"], _ = clamp_albedo(final["albedo"], max_clamp=1.0)
        tile_stats: dict[str, Any] = tiled["stats"]
    else:
        final = {"albedo": clamped_lin, **loaded}
        tile_stats = {"tiled": False, "overlap": [0, 0]}

    out.parent.mkdir(parents=True, exist_ok=True)
    written: dict[str, str] = {}
    files_record: dict[str, str] = {}
    for kind in ("albedo", "normal", "height", "roughness"):
        if kind not in final:
            continue
        path = out.with_name(f"{out.name}_{kind}.png")
        if kind == "albedo":
            _save_albedo(final[kind], path)
        elif kind == "normal":
            _save_normal(final[kind], path)
        else:
            _save_scalar(final[kind], path, sixteen_bit=sixteen_bit.get(kind, False))
        written[kind] = str(path)
        files_record[path.name] = kind

    out_h, out_w = final["albedo"].shape[:2]
    maps_list = list(written)
    record = {
        "id": out.name,
        "maps": maps_list,
        "resolution": f"{out_w}x{out_h}",
        "format": "png",
        "source": clean_source,
        "author": clean_author,
        "licence": canonical_licence,
        "files": files_record,
    }
    record_path = out.with_name(f"{out.name}.json")
    record_path.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")

    return {
        "ok": True,
        "id": out.name,
        "size": [out_w, out_h],
        "input_size": [size[1], size[0]],
        "maps": maps_list,
        "record": str(record_path),
        "provenance": {"source": clean_source, "author": clean_author, "licence": canonical_licence},
        "delight": delight_stats,
        "albedo_range": clamp_stats,
        "tiling": tile_stats,
        **written,
    }


# --- provenance and licences ------------------------------------------------------------------------------------


def validate_licence(licence: str) -> str:
    """Validates and normalises ``licence``. Accepts CC0 and unrestricted CC BY only."""
    cleaned = " ".join(licence.strip().split())
    match = _LICENCE_RE.match(cleaned)
    if match is None:
        raise AaaError(
            "bad_licence",
            f"Refused licence {licence!r}: only CC0 and CC BY (without SA, NC or ND restrictions) are accepted.",
        )
    if cleaned.lower().startswith("cc0"):
        return "CC0 1.0"
    version = match.group(1)
    return f"CC BY {version}" if version else "CC BY"


def validate_provenance(source: str, author: str, licence: str) -> tuple[str, str, str]:
    clean_source, clean_author = source.strip(), author.strip()
    if not clean_source:
        raise AaaError("bad_request", "--source is required and must not be empty.")
    if not clean_author:
        raise AaaError("bad_request", "--author is required and must not be empty.")
    return clean_source, clean_author, validate_licence(licence)


# --- colour space and image I/O ---------------------------------------------------------------------------------


def srgb_to_linear(srgb: FloatArray) -> FloatArray:
    c = np.clip(srgb, 0.0, 1.0)
    result: FloatArray = np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)
    return result


def linear_to_srgb(linear: FloatArray) -> FloatArray:
    c = np.clip(linear, 0.0, 1.0)
    result: FloatArray = np.where(c <= 0.0031308, c * 12.92, 1.055 * np.power(c, 1.0 / 2.4) - 0.055)
    return result


def luminance(rgb: FloatArray) -> FloatArray:
    result: FloatArray = rgb @ LUMA
    return result


def _load_image(path: Path, kind: str, *, rgb: bool) -> tuple[FloatArray, bool]:
    if not path.is_file():
        raise AaaError("no_image", f"No {kind} image at {path}.")
    try:
        with Image.open(path) as img:
            if img.mode.startswith("I") or img.mode == "F":
                # 16-bit grayscale PNG/TIFF: Pillow's convert() would clamp values >= 256 to 255.
                scale = 1.0 if img.mode == "F" else 65535.0
                gray = np.clip(np.asarray(img, dtype=np.float64) / scale, 0.0, 1.0)
                return (np.repeat(gray[..., None], 3, axis=2) if rgb else gray), True
            converted = img.convert("RGB" if rgb else "L")
            return np.asarray(converted, dtype=np.float64) / 255.0, False
    except (OSError, ValueError) as error:
        raise AaaError("bad_image", f"Cannot read {kind} image {path}: {error}.") from None


def _renormalise(normal: FloatArray) -> FloatArray:
    length = np.linalg.norm(normal, axis=-1, keepdims=True)
    safe = length > 1e-6
    fallback = np.broadcast_to(np.array([0.0, 0.0, 1.0], dtype=np.float64), normal.shape)
    result: FloatArray = np.where(safe, normal / np.where(safe, length, 1.0), fallback)
    return result


def _save_albedo(linear_rgb: FloatArray, path: Path) -> None:
    """Encodes linear RGB to 8-bit sRGB PNG, nudging boundary bytes by <= 1 LSB so none round out of bounds."""
    out = np.round(linear_to_srgb(linear_rgb) * 255.0).clip(0, 255).astype(np.uint8)
    luma_q = luminance(srgb_to_linear(out.astype(np.float64) / 255.0))
    too_dark = luma_q < DARKEST_ALBEDO
    if too_dark.any():
        out = np.where(too_dark[..., None], np.minimum(out.astype(np.int16) + 1, 255).astype(np.uint8), out)
    too_bright = luma_q > BRIGHTEST_ALBEDO
    if too_bright.any():
        out = np.where(too_bright[..., None], np.maximum(out.astype(np.int16) - 1, 0).astype(np.uint8), out)
    Image.fromarray(out, "RGB").save(path)


def _save_normal(normal: FloatArray, path: Path) -> None:
    packed = np.round(np.clip(_renormalise(normal) * 0.5 + 0.5, 0.0, 1.0) * 255.0).astype(np.uint8)
    Image.fromarray(packed, "RGB").save(path)


def _save_scalar(field: FloatArray, path: Path, *, sixteen_bit: bool) -> None:
    clipped = np.clip(field, 0.0, 1.0)
    if sixteen_bit:
        Image.fromarray(np.round(clipped * 65535.0).astype(np.uint16)).save(path)
    else:
        Image.fromarray(np.round(clipped * 255.0).astype(np.uint8), "L").save(path)


# --- de-lighting ------------------------------------------------------------------------------------------------


def delight(
    albedo_lin: FloatArray, *, normal: FloatArray | None = None, height: FloatArray | None = None
) -> tuple[FloatArray, dict[str, Any]]:
    """Removes baked lighting from linear RGB albedo, keeping mean linear reflectance."""
    mean_in = float(luminance(albedo_lin).mean())
    if mean_in <= 1e-6:
        return albedo_lin.copy(), {
            "directional": normal is not None,
            "occlusion": height is not None,
            "occlusion_undo": 0.0,
            "shading_rms_log": 0.0,
        }

    log_y = np.log(np.maximum(luminance(albedo_lin), 1e-4))
    log_chroma = np.stack(
        [
            np.log(np.maximum(albedo_lin[..., 0], 1e-4)) - log_y,
            np.log(np.maximum(albedo_lin[..., 2], 1e-4)) - log_y,
        ],
        axis=-1,
    )
    ao_log = np.log(cavity_occlusion(height, normal=normal)) if height is not None else None
    sh_cache = _prepare_sh_basis(normal, log_y.shape) if normal is not None else None
    s_dir = np.zeros_like(log_y)
    s_occ = np.zeros_like(log_y)
    s_lf = np.zeros_like(log_y)
    occ_share = 0.0

    for _ in range(2 if (normal is not None or height is not None) else 1):
        if sh_cache is not None:
            s_dir = _fit_sh_shading(log_y - s_lf - s_occ, sh_cache)
        if ao_log is not None:
            s_occ, occ_share = _fit_occlusion_shading(log_y - s_lf - s_dir, ao_log)
        s_lf = _fit_low_frequency(log_y - s_dir - s_occ, log_chroma)

    shading = np.clip(s_dir + s_occ + s_lf, -2.5, 2.5)
    shading -= float(shading.mean())
    corrected = albedo_lin / np.exp(shading)[..., None]
    mean_out = float(luminance(corrected).mean())
    if mean_out > 1e-8:
        corrected = corrected * (mean_in / mean_out)

    return corrected, {
        "directional": normal is not None,
        "occlusion": height is not None,
        "occlusion_undo": round(occ_share, 4),
        "shading_rms_log": round(float(np.sqrt(np.mean(shading**2))), 5),
        "directional_rms_log": round(float(np.sqrt(np.mean(s_dir**2))), 5),
        "low_frequency_rms_log": round(float(np.sqrt(np.mean(s_lf**2))), 5),
    }


def _smoothstep(low: float, high: float, value: float) -> float:
    t = max(0.0, min(1.0, (value - low) / max(high - low, 1e-12)))
    return t * t * (3.0 - 2.0 * t)


def _sh_basis(normal: FloatArray) -> FloatArray:
    """Six non-isotropic 2nd-order SH modes (x, y, xy, y*(z-z0), x*(z-z0), x^2-y^2).

    Radially symmetric steepness terms (n_z, 3*n_z^2-1) are excluded because they are confounded with isotropic
    albedo-vs-steepness variation (smooth pale plaster vs rough dark concrete, pale rock tops vs steep dark gaps).
    Centering z in the y*z and x*z terms keeps 1st-order dipole energy cleanly separated from 2nd-order curvature.
    """
    x, y, z = normal[..., 0], normal[..., 1], normal[..., 2]
    dz = z - float(z.mean())
    return np.stack([x, y, x * y, y * dz, x * dz, x * x - y * y], axis=-1)


def _stride_step(shape: tuple[int, int]) -> int:
    return max(1, math.ceil(math.sqrt((shape[0] * shape[1]) / SH_SAMPLE_LIMIT)))


def _prepare_sh_basis(normal: FloatArray, shape: tuple[int, int]) -> tuple[FloatArray, FloatArray, float, bool]:
    """Precomputes full and high-passed SH basis once so multi-pass de-lighting does not re-filter normals."""
    full_basis = _sh_basis(normal)
    raw_var = float(np.var(full_basis[..., :2]))
    sigma = max(4.0, min(shape) / 16.0)
    if raw_var <= 1e-8:
        return full_basis, full_basis, sigma, False
    hp_basis = full_basis - ndimage.gaussian_filter(full_basis, sigma=(sigma, sigma, 0.0), mode="reflect")
    use_hp = float(np.var(hp_basis[..., :2])) >= 0.15 * raw_var
    return full_basis, (hp_basis if use_hp else full_basis), sigma, use_hp


def _fit_sh_shading(log_y: FloatArray, sh_cache: tuple[FloatArray, FloatArray, float, bool]) -> FloatArray:
    """Fits non-isotropic 2nd-order SH log-shading by Tukey IRLS, gated by 4-quadrant CV, block consistency and
    dipole dominance so clean scans stay untouched when evidence for directional light is weak."""
    full_basis, src_b, sigma, use_hp = sh_cache
    if float(np.var(full_basis[..., :2])) <= 1e-8:
        return np.zeros_like(log_y)

    src_y = log_y - ndimage.gaussian_filter(log_y, sigma=sigma, mode="reflect") if use_hp else log_y
    step = _stride_step(log_y.shape)
    reg = np.array([0.0, 5e-4, 5e-4, 3e-3, 3e-3, 3e-3, 3e-3], dtype=np.float64)

    def fit_subset(y_arr: FloatArray, b_arr: FloatArray, iters: int) -> FloatArray:
        design = np.column_stack([np.ones(len(y_arr), dtype=np.float64), b_arr - b_arr.mean(axis=0)])
        return _tukey_irls(design, y_arr, reg, floor_sigma=0.02, iterations=iters)

    sub_y = src_y[::step, ::step].ravel()
    sub_b = src_b[::step, ::step].reshape(-1, 6)
    coeffs = fit_subset(sub_y, sub_b, iters=6)

    # 4-quadrant cross-validation and per-block light-direction consistency.
    h, w = log_y.shape
    hy, hx = h // 2, w // 2
    blocks = (
        (slice(0, hy), slice(0, hx)),
        (slice(0, hy), slice(hx, w)),
        (slice(hy, h), slice(0, hx)),
        (slice(hy, h), slice(hx, w)),
    )
    blk_y = [src_y[sy, sx][::step, ::step].ravel() for sy, sx in blocks]
    blk_b = [src_b[sy, sx][::step, ::step].reshape(-1, 6) for sy, sx in blocks]

    num, den, y2 = 0.0, 0.0, 0.0
    dipoles: list[FloatArray] = []
    for i in range(4):
        if len(blk_y[i]) < 8:
            continue
        ci = fit_subset(
            np.concatenate([blk_y[j] for j in range(4) if j != i]),
            np.vstack([blk_b[j] for j in range(4) if j != i]),
            iters=4,
        )
        va_y = blk_y[i] - float(blk_y[i].mean())
        va_b = blk_b[i] - blk_b[i].mean(axis=0)
        pred = va_b @ ci[1:]
        num += float(np.dot(va_y, pred))
        den += float(np.dot(pred, pred))
        y2 += float(np.dot(va_y, va_y))
        qi = _tukey_irls(
            np.column_stack([np.ones(len(va_y), dtype=np.float64), va_b[:, :2]]),
            va_y,
            np.array([0.0, 5e-4, 5e-4], dtype=np.float64),
            floor_sigma=0.02,
            iterations=3,
        )
        dipoles.append(qi[1:3])

    alpha_cv = float(np.clip(num / max(den, 1e-12), 0.0, 1.0))
    r2_cv = (2.0 * num - den) / max(y2, 1e-12)
    r2_gate = _smoothstep(0.005, 0.025, r2_cv)
    if dipoles:
        mean_vec = np.mean(dipoles, axis=0)
        mean_mag = float(np.mean([np.linalg.norm(v) for v in dipoles]))
        consistency = float(np.linalg.norm(mean_vec)) / max(mean_mag, 1e-6)
    else:
        consistency = 0.0
    cons_gate = _smoothstep(0.45, 0.75, consistency)

    # A physical positive directional light is dipole-dominated (1st-order shading energy > 2nd-order).
    e1 = float(np.var(sub_b[:, :2] @ coeffs[1:3]))
    e2 = float(np.var(sub_b[:, 2:] @ coeffs[3:7]))
    dipole_gate = _smoothstep(0.35, 0.65, e1 / max(e1 + e2, 1e-12))

    gain = alpha_cv * r2_gate * cons_gate * dipole_gate
    if gain <= 1e-4:
        return np.zeros_like(log_y)

    shading: FloatArray = gain * np.tensordot(full_basis, coeffs[1:], axes=([-1], [0]))
    shading -= float(shading.mean())
    result: FloatArray = np.clip(shading, -2.0, 2.0)
    return result


def cavity_occlusion(height: FloatArray, *, normal: FloatArray | None = None) -> FloatArray:
    """Horizon-based ambient occlusion in [0.15, 1.0] from a height map across eight compass directions."""
    h, w = height.shape
    dy, dx = np.gradient(height)
    grad_h = np.hypot(dx, dy)
    if float(np.max(grad_h)) < 1e-7:
        return np.ones_like(height)

    if normal is not None:
        grad_n = np.hypot(normal[..., 0], normal[..., 1]) / np.maximum(normal[..., 2], 0.15)
        active = grad_h > max(float(np.median(grad_h)), 1e-4)
        scale = float(np.median(grad_n[active] / grad_h[active])) if active.any() else 0.05 * min(h, w)
        relief_scale = float(np.clip(scale, 0.5, 200.0))
    else:
        relief_scale = 0.05 * min(h, w)

    max_radius = max(1, min(16, min(h, w) // 8))
    radii = [r for r in (1, 2, 4, 8, 16) if r <= max_radius]
    padded = np.pad(height, max_radius, mode="reflect")
    occ = np.zeros_like(height)
    for step_y, step_x in HORIZON_DIRS:
        dist_unit = math.hypot(step_y, step_x)
        max_slope = np.zeros_like(height)
        for radius in radii:
            oy, ox = max_radius + radius * step_y, max_radius + radius * step_x
            slope = (padded[oy : oy + h, ox : ox + w] - height) * relief_scale / (radius * dist_unit)
            max_slope = np.maximum(max_slope, slope)
        occ += max_slope / np.sqrt(1.0 + max_slope * max_slope)
    result: FloatArray = np.clip(1.0 - occ / len(HORIZON_DIRS), 0.15, 1.0)
    return result


def _fit_occlusion_shading(log_y: FloatArray, ao_log: FloatArray) -> tuple[FloatArray, float]:
    """Fits how much cavity occlusion is baked into ``log_y``, gated by 4-quadrant CV, and undoes a clamped share."""
    if float(ao_log.std()) < 1e-4:
        return np.zeros_like(log_y), 0.0
    sigma = max(4.0, min(log_y.shape) / 16.0)
    hp_y = log_y - ndimage.gaussian_filter(log_y, sigma=sigma, mode="reflect")
    hp_ao = ao_log - ndimage.gaussian_filter(ao_log, sigma=sigma, mode="reflect")
    step = _stride_step(log_y.shape)
    x, y = hp_ao[::step, ::step].ravel(), hp_y[::step, ::step].ravel()
    reg = np.array([0.0, 2e-3], dtype=np.float64)
    coeffs = _tukey_irls(
        np.column_stack([np.ones_like(x), x - float(x.mean())]), y, reg, floor_sigma=0.02, iterations=5
    )
    raw_share = float(np.clip(coeffs[1], 0.0, MAX_OCCLUSION_UNDO))
    if raw_share <= 1e-4:
        return np.zeros_like(log_y), 0.0

    # Verify occlusion correlation holds out of sample across quadrants.
    h, w = log_y.shape
    hy, hx = h // 2, w // 2
    blocks = (
        (slice(0, hy), slice(0, hx)),
        (slice(0, hy), slice(hx, w)),
        (slice(hy, h), slice(0, hx)),
        (slice(hy, h), slice(hx, w)),
    )
    blk_y = [hp_y[sy, sx][::step, ::step].ravel() for sy, sx in blocks]
    blk_x = [hp_ao[sy, sx][::step, ::step].ravel() for sy, sx in blocks]
    num, den, y2 = 0.0, 0.0, 0.0
    for i in range(4):
        tx = np.concatenate([blk_x[j] for j in range(4) if j != i])
        ty = np.concatenate([blk_y[j] for j in range(4) if j != i])
        ci = _tukey_irls(
            np.column_stack([np.ones_like(tx), tx - float(tx.mean())]), ty, reg, floor_sigma=0.02, iterations=4
        )
        vx = blk_x[i] - float(blk_x[i].mean())
        vy = blk_y[i] - float(blk_y[i].mean())
        pred = float(np.clip(ci[1], 0.0, MAX_OCCLUSION_UNDO)) * vx
        num += float(np.dot(vy, pred))
        den += float(np.dot(pred, pred))
        y2 += float(np.dot(vy, vy))
    alpha_cv = float(np.clip(num / max(den, 1e-12), 0.0, 1.0))
    r2_cv = (2.0 * num - den) / max(y2, 1e-12)
    share = raw_share * alpha_cv * _smoothstep(0.003, 0.015, r2_cv)
    if share <= 1e-4:
        return np.zeros_like(log_y), 0.0

    shading = np.maximum(share * ao_log, -math.log(MAX_OCCLUSION_LIFT))
    shading -= float(shading.mean())
    return shading, share


def _block_average(array: FloatArray, step_y: int, step_x: int) -> FloatArray:
    if step_y == 1 and step_x == 1:
        return array
    h, w = (array.shape[0] // step_y) * step_y, (array.shape[1] // step_x) * step_x
    shape = (h // step_y, step_y, w // step_x, step_x, *array.shape[2:])
    result: FloatArray = array[:h, :w].reshape(shape).mean(axis=(1, 3))
    return result


def _legendre_modes(h: int, w: int, degree: int) -> tuple[FloatArray, FloatArray]:
    """2D Legendre modes of total degree 1..``degree`` on ``(h, w)``, with each mode's degree."""

    def poly_1d(n_pts: int) -> list[FloatArray]:
        t = (np.arange(n_pts, dtype=np.float64) + 0.5) / n_pts * 2.0 - 1.0
        polys: list[FloatArray] = [np.ones_like(t), t]
        for k in range(2, degree + 1):
            polys.append(((2 * k - 1) * t * polys[-1] - (k - 1) * polys[-2]) / k)
        return polys

    lu, lv = poly_1d(w), poly_1d(h)
    modes = [lv[d - ix][:, None] * lu[ix][None, :] for d in range(1, degree + 1) for ix in range(d + 1)]
    degrees = [d for d in range(1, degree + 1) for _ in range(d + 1)]
    return np.stack(modes, axis=0), np.array(degrees, dtype=np.float64)


def _fit_low_frequency(log_y: FloatArray, log_chroma: FloatArray) -> FloatArray:
    """Fits a smooth low-frequency shading field from edge-masked multi-lag log-luminance differences, shrunk toward
    zero by 4-quadrant cross-validation when evidence for global smooth lighting is weak."""
    full_h, full_w = log_y.shape
    step_y, step_x = max(1, full_h // WORK_MAX_SIDE), max(1, full_w // WORK_MAX_SIDE)
    wy, wc = _block_average(log_y, step_y, step_x), _block_average(log_chroma, step_y, step_x)
    h, w = wy.shape

    sy_x, sy_y = np.abs(np.diff(wy, axis=1)), np.abs(np.diff(wy, axis=0))
    all_sy = np.concatenate([sy_x.ravel(), sy_y.ravel()])
    med_y = float(np.median(all_sy))
    tau_y = max(0.14, 12.0 / min(h, w), med_y + 3.5 * 1.4826 * float(np.median(np.abs(all_sy - med_y))))

    sc_x = np.hypot(np.diff(wc[..., 0], axis=1), np.diff(wc[..., 1], axis=1))
    sc_y = np.hypot(np.diff(wc[..., 0], axis=0), np.diff(wc[..., 1], axis=0))
    all_sc = np.concatenate([sc_x.ravel(), sc_y.ravel()])
    med_c = float(np.median(all_sc))
    tau_c = max(0.06, med_c + 3.5 * 1.4826 * float(np.median(np.abs(all_sc - med_c))))

    cum_x = np.pad(np.cumsum(((sy_x > tau_y) | (sc_x > tau_c)).astype(np.int32), axis=1), ((0, 0), (1, 0)))
    cum_y = np.pad(np.cumsum(((sy_y > tau_y) | (sc_y > tau_c)).astype(np.int32), axis=0), ((1, 0), (0, 0)))

    modes, degrees = _legendre_modes(h, w, SHADING_DEGREE)
    num_modes = len(degrees)
    gy, gx = np.mgrid[0:h, 0:w]
    fold_grid = (gy >= h // 2).astype(np.int32) * 2 + (gx >= w // 2).astype(np.int32)
    design_parts: list[FloatArray] = []
    target_parts: list[FloatArray] = []
    weight_parts: list[FloatArray] = []
    fold_parts: list[NDArray[np.int32]] = []

    def add(sl_a: tuple[slice, slice], sl_b: tuple[slice, slice], same: NDArray[np.bool_]) -> None:
        chroma_ok = np.hypot(wc[sl_b][..., 0] - wc[sl_a][..., 0], wc[sl_b][..., 1] - wc[sl_a][..., 1]) <= tau_c * 1.5
        design_parts.append((modes[(slice(None), *sl_b)] - modes[(slice(None), *sl_a)]).reshape(num_modes, -1).T)
        target_parts.append((wy[sl_b] - wy[sl_a]).ravel())
        weight_parts.append((same & chroma_ok).astype(np.float64).ravel())
        fold_parts.append(fold_grid[sl_a].ravel())

    lags = [d for d in (2, 4, 8, 16) if d < min(h, w) // 2] or [1]
    all_s = slice(None)
    for d in lags:
        add((all_s, slice(None, -d)), (all_s, slice(d, None)), cum_x[:, d:] == cum_x[:, :-d])
        add((slice(None, -d), all_s), (slice(d, None), all_s), cum_y[d:, :] == cum_y[:-d, :])
        if d >= 4:
            nh1, nv1 = cum_x[:-d, d:] == cum_x[:-d, :-d], cum_y[d:, d:] == cum_y[:-d, d:]
            nh2, nv2 = cum_x[d:, d:] == cum_x[d:, :-d], cum_y[d:, :-d] == cum_y[:-d, :-d]
            add((slice(None, -d), slice(None, -d)), (slice(d, None), slice(d, None)), (nh1 & nv1) | (nh2 & nv2))
            add((slice(d, None), slice(None, -d)), (slice(None, -d), slice(d, None)), (nh2 & nv1) | (nh1 & nv2))

    design, target = np.vstack(design_parts), np.concatenate(target_parts)
    base_weights = np.concatenate(weight_parts)
    folds = np.concatenate(fold_parts)
    if float(base_weights.mean()) < 0.15:
        base_weights = np.ones_like(target)

    reg = 5e-4 * (degrees**2)
    coeffs = _tukey_irls(design, target, reg, base_weights=base_weights, floor_sigma=0.015)

    # 4-quadrant leave-one-out CV: global vignettes extrapolate cleanly across quadrants; local patches do not.
    cv_step = max(1, len(target) // 24_000)
    d_cv, t_cv, w_cv, f_cv = design[::cv_step], target[::cv_step], base_weights[::cv_step], folds[::cv_step]
    num, den, y2 = 0.0, 0.0, 0.0
    for fold in range(4):
        tr = f_cv != fold
        va = (f_cv == fold) & (w_cv > 0.0)
        if not (tr.any() and va.any()):
            continue
        cf = _tukey_irls(d_cv[tr], t_cv[tr], reg, base_weights=w_cv[tr], floor_sigma=0.015, iterations=4)
        pred = d_cv[va] @ cf
        t_va = t_cv[va]
        num += float(np.dot(t_va, pred))
        den += float(np.dot(pred, pred))
        y2 += float(np.dot(t_va, t_va))

    alpha_cv = float(np.clip(num / max(den, 1e-12), 0.0, 1.0))
    r2_cv = (2.0 * num - den) / max(y2, 1e-12)
    gain = alpha_cv * _smoothstep(0.002, 0.015, r2_cv)
    if gain <= 1e-4:
        return np.zeros_like(log_y)

    full_modes, _ = _legendre_modes(full_h, full_w, SHADING_DEGREE)
    shading: FloatArray = gain * np.tensordot(coeffs, full_modes, axes=([0], [0]))
    shading -= float(shading.mean())
    result: FloatArray = np.clip(shading, -2.5, 2.5)
    return result


def _tukey_irls(
    design: FloatArray,
    target: FloatArray,
    reg: FloatArray,
    *,
    base_weights: FloatArray | None = None,
    floor_sigma: float = 0.01,
    iterations: int = 6,
) -> FloatArray:
    """Weighted ridge regression iterated with Tukey's biweight (c = 4.685 sigma) to reject sharp outliers."""
    w0 = np.ones(len(target), dtype=np.float64) if base_weights is None else base_weights
    active = w0 > 0.0
    if not active.any():
        return np.zeros(design.shape[1], dtype=np.float64)

    weights, reg_diag = w0.copy(), np.diag(reg)
    coeffs = np.zeros(design.shape[1], dtype=np.float64)
    for _ in range(iterations):
        total = float(weights.sum())
        if total <= 1e-12:
            break
        wn = weights / total
        coeffs = np.linalg.solve(design.T @ (design * wn[:, None]) + reg_diag, design.T @ (target * wn))
        residual = target - design @ coeffs
        act_res = residual[active]
        sigma = max(1.4826 * float(np.median(np.abs(act_res - float(np.median(act_res))))), floor_sigma)
        u = residual / (4.685 * sigma)
        weights = w0 * np.where(np.abs(u) < 1.0, (1.0 - u * u) ** 2, 0.0)
    return coeffs


# --- albedo range enforcement -----------------------------------------------------------------------------------


def clamp_albedo(albedo_lin: FloatArray, *, max_clamp: float = DEFAULT_MAX_CLAMP) -> tuple[FloatArray, dict[str, Any]]:
    """Brings linear albedo into ``[DARKEST_ALBEDO, BRIGHTEST_ALBEDO]`` preserving hue; fails above ``max_clamp``."""
    y = luminance(albedo_lin)
    too_dark = y < DARKEST_ALBEDO
    too_bright = (y > BRIGHTEST_ALBEDO) | (albedo_lin.max(axis=-1) > 1.0)
    clamped_share = float((too_dark | too_bright).mean())
    dark_share, bright_share = float(too_dark.mean()), float(too_bright.mean())

    if clamped_share > max_clamp:
        raise AaaError(
            "albedo_out_of_range",
            f"{clamped_share:.1%} of pixels fall outside the valid linear albedo range "
            f"[{DARKEST_ALBEDO}, {BRIGHTEST_ALBEDO}] (limit {max_clamp:.1%}).",
            clamped_share=round(clamped_share, 5),
            too_dark_share=round(dark_share, 5),
            too_bright_share=round(bright_share, 5),
            limit=max_clamp,
        )

    out = np.maximum(albedo_lin, 0.0).copy()
    if too_dark.any():
        y_dark = y[too_dark]
        out[too_dark] = np.where(
            (y_dark > 1e-6)[:, None],
            out[too_dark] * (DARKEST_ALBEDO / np.maximum(y_dark, 1e-6))[:, None],
            DARKEST_ALBEDO,
        )
    y_mid = luminance(out)
    over_luma = y_mid > BRIGHTEST_ALBEDO
    if over_luma.any():
        out[over_luma] *= (BRIGHTEST_ALBEDO / y_mid[over_luma])[:, None]
    peak = out.max(axis=-1)
    over_chan = peak > 1.0
    if over_chan.any():
        y_c, p_c = luminance(out[over_chan])[:, None], peak[over_chan][:, None]
        out[over_chan] = y_c + ((1.0 - y_c) / np.maximum(p_c - y_c, 1e-9)) * (out[over_chan] - y_c)

    out = np.clip(out, 0.0, 1.0)
    final_y = luminance(out)
    return out, {
        "clamped_share": round(clamped_share, 5),
        "too_dark_share": round(dark_share, 5),
        "too_bright_share": round(bright_share, 5),
        "max_clamp": max_clamp,
        "min_luminance": round(float(np.min(final_y)), 5),
        "max_luminance": round(float(np.max(final_y)), 5),
        "mean_luminance": round(float(np.mean(final_y)), 5),
    }


# --- seamless tiling (minimum-error boundary cut) ---------------------------------------------------------------


def _overlap_width(side: int) -> int:
    raw = min(side // 4, 256)
    return max(8, (raw // 4) * 4) if side >= 32 else max(4, raw)


def make_tileable(
    albedo: FloatArray,
    *,
    normal: FloatArray | None = None,
    height: FloatArray | None = None,
    roughness: FloatArray | None = None,
) -> dict[str, Any]:
    """Makes all maps seamless in X and Y using one shared minimum-error boundary cut plus a two-band low-frequency
    blend across the overlap so large-area tone steps vanish while high-frequency detail keeps the sharp cut."""
    h, w = albedo.shape[:2]
    ox, oy = _overlap_width(w), _overlap_width(h)
    maps: dict[str, FloatArray] = {
        k: v
        for k, v in (("albedo", albedo), ("normal", normal), ("height", height), ("roughness", roughness))
        if v is not None
    }
    maps, cut_x_raw = _stitch_horizontal(maps, ox, periodic=False)
    transposed = {k: np.swapaxes(v, 0, 1) for k, v in maps.items()}
    transposed, cut_y = _stitch_horizontal(transposed, oy, periodic=True)
    maps = {k: np.swapaxes(v, 0, 1) for k, v in transposed.items()}
    if "normal" in maps:
        maps["normal"] = _renormalise(maps["normal"])
    cut_x_seam = np.where(np.arange(oy) >= cut_y[ox // 2], cut_x_raw[:oy], cut_x_raw[-oy:])
    cut_x = np.concatenate([cut_x_seam, cut_x_raw[oy:-oy]])
    return {
        "albedo": maps["albedo"],
        "normal": maps.get("normal"),
        "height": maps.get("height"),
        "roughness": maps.get("roughness"),
        "cut_x": cut_x,
        "cut_y": cut_y,
        "stats": {"tiled": True, "overlap": [ox, oy]},
    }


def _overlap_error(maps: dict[str, FloatArray], overlap: int) -> FloatArray:
    err = np.zeros((maps["albedo"].shape[0], overlap), dtype=np.float64)
    weights = {"albedo": 1.0, "normal": 0.5, "height": 0.5, "roughness": 0.25}
    for name, arr in maps.items():
        var = float(np.var(arr))
        if var < 1e-8:
            continue
        left, right = arr[:, :overlap], arr[:, -overlap:]
        diff, step = left - right, left[:, 1:] - right[:, :-1]
        sq = (diff * diff).mean(axis=-1) if arr.ndim == 3 else diff * diff
        sq[:, 1:] += (step * step).mean(axis=-1) if arr.ndim == 3 else step * step
        err += weights[name] * sq / var
    return err


def _dp_path(cost: FloatArray, *, start_col: int | None = None, end_col: int | None = None) -> NDArray[np.intp]:
    rows, cols = cost.shape
    dp = np.full((rows, cols), np.inf, dtype=np.float64)
    back = np.zeros((rows, cols), dtype=np.intp)
    if start_col is None:
        dp[0] = cost[0]
    else:
        dp[0, start_col] = cost[0, start_col]

    idx = np.arange(cols, dtype=np.intp)
    for r in range(1, rows):
        prev = dp[r - 1]
        left = np.concatenate(([np.inf], prev[:-1]))
        right = np.concatenate((prev[1:], [np.inf]))
        choices = np.stack((left, prev, right))
        pick = np.argmin(choices, axis=0)
        dp[r] = cost[r] + choices[pick, idx]
        back[r] = np.clip(idx + pick - 1, 0, cols - 1)

    path = np.empty(rows, dtype=np.intp)
    if end_col is None:
        path[-1] = int(np.argmin(dp[-1]))
    else:
        lo, hi = max(0, end_col - 1), min(cols, end_col + 2)
        path[-1] = lo + int(np.argmin(dp[-1, lo:hi]))
    for r in range(rows - 1, 0, -1):
        path[r - 1] = back[r, path[r]]
    return path


def _stitch_horizontal(
    maps: dict[str, FloatArray], overlap: int, *, periodic: bool
) -> tuple[dict[str, FloatArray], NDArray[np.intp]]:
    cost = _overlap_error(maps, overlap)
    margin = 2 if overlap >= 8 else 1
    cost[:, :margin] = np.inf
    cost[:, overlap - margin :] = np.inf
    cut = _dp_path(cost)
    if periodic:
        mid = cost.shape[0] // 2
        anchor = int(cut[mid])
        cut = np.roll(_dp_path(np.roll(cost, -mid, axis=0), start_col=anchor, end_col=anchor), mid, axis=0)

    cols = np.arange(overlap, dtype=np.intp)[None, :]
    hard_mask = np.where(cols > cut[:, None], 1.0, np.where(cols == cut[:, None], 0.5, 0.0))
    ramp = np.linspace(0.0, 1.0, overlap, dtype=np.float64)[None, :]
    sigma_lp = max(3.0, overlap / 10.0)
    mode_y = "wrap" if periodic else "nearest"

    out: dict[str, FloatArray] = {}
    for name, arr in maps.items():
        if name == "normal":
            w_arr = hard_mask[..., None]
            seam = (1.0 - w_arr) * arr[:, -overlap:] + w_arr * arr[:, :overlap]
            out[name] = np.concatenate([seam, arr[:, overlap:-overlap]], axis=1)
            continue
        # Two-band blend: linear ramp on low frequencies hides macro steps across the cut, while high frequencies
        # keep the sharp minimum-error cut so fine detail stays unblurred.
        if arr.ndim == 3:
            low = ndimage.gaussian_filter(arr, sigma=(sigma_lp, sigma_lp, 0.0), mode=(mode_y, "nearest", "nearest"))
            w_lp, w_hp = ramp[..., None], hard_mask[..., None]
        else:
            low = ndimage.gaussian_filter(arr, sigma=(sigma_lp, sigma_lp), mode=(mode_y, "nearest"))
            w_lp, w_hp = ramp, hard_mask
        high = arr - low
        seam_lp = (1.0 - w_lp) * low[:, -overlap:] + w_lp * low[:, :overlap]
        seam_hp = (1.0 - w_hp) * high[:, -overlap:] + w_hp * high[:, :overlap]
        stitched = np.concatenate([seam_lp + seam_hp, arr[:, overlap:-overlap]], axis=1)
        out[name] = np.clip(stitched, 0.0, 1.0)
    return out, cut
