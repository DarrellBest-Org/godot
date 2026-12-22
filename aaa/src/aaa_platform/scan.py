"""Photogrammetry and material-scan ingest: de-lighting, albedo range clamping, seamless tiling and provenance.

``aaa scan-material`` turns a photo-scanned albedo (and optional tangent-space normal, height and roughness maps)
into a game-ready, de-lit, tileable material with a provenance JSON record beside the textures:

- **Linear light & 16-bit I/O.** Albedo is decoded from sRGB to linear light before shading math and encoded back
  only on write; normal, height and roughness stay linear. 16-bit grayscale inputs are scaled by 65535 (never
  clamped to 8-bit) and 16-bit height/roughness outputs stay 16-bit.
- **De-lighting.** Runs in log luminance so multiplicative reflectance ratios survive: six non-isotropic
  second-order spherical-harmonic modes over surface normals via Tukey IRLS (excluding radially symmetric
  ``n_z``/``3*n_z^2-1`` steepness terms, masking deep recessed joints when a height map is given), horizon-based
  cavity occlusion from height with a clamped fitted undo share (<= 75 %, <= 2x per-pixel lift), and a smooth
  degree-2 2D Legendre shading field fitted to edge-masked multi-lag pairwise differences on a coarse macro grid.
  Every stage is gated by physics-based separability checks beyond 4-quadrant cross-validation: opposite-slope
  normal support and odd-vs-even symmetry, height-class-vs-direction variance stratification, physical Lambertian
  and ambient-occlusion slope bounds, and neutral-light chromaticity invariance. When light cannot be separated
  from a repeating surface pattern, that component is left untouched and noted in the report. Mean linear
  reflectance is kept.
  *How real colour variation survives:* isotropic steepness-vs-albedo contrast is excluded from SH; one-sided
  overlapping patterns (roof tiles, shingles) fail opposite-slope support and dipole bounds; dark symmetric
  grooves fail odd-vs-even symmetry and AO slope bounds; moss, rust and dirt joints shift chromaticity with the
  fitted shading and are rejected; hard material borders are masked to zero weight in pairwise differences so
  smooth shading interpolates across them without equalising sides.
  *Where it cannot tell them apart:* a very broad, smooth, achromatic albedo fade at vignette scale (no sharp
  edge and no hue shift); a pattern whose geometry is one-sided or whose colour tracks slope everywhere (left
  unchanged and reported as not separable rather than corrupting the scan); hard-edged cast shadows; and coloured
  directional light tinting shaded facets.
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

import itertools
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
WORK_MAX_SIDE = 20  # macro grid for multi-lag low-frequency fit (averages out tile/brick/grain noise)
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
            "directional_rms_log": 0.0,
            "low_frequency_rms_log": 0.0,
            "directional_status": "none_detected" if normal is not None else "not_provided",
            "occlusion_status": "none_detected" if height is not None else "not_provided",
            "low_frequency_status": "none_detected",
            "notes": [],
        }

    log_y = np.log(np.maximum(luminance(albedo_lin), 1e-4))
    log_chroma = np.stack(
        [
            np.log(np.maximum(albedo_lin[..., 0], 1e-4)) - log_y,
            np.log(np.maximum(albedo_lin[..., 2], 1e-4)) - log_y,
        ],
        axis=-1,
    )
    sigma = max(4.0, min(log_y.shape) / 16.0)
    hp_chroma = log_chroma - ndimage.gaussian_filter(log_chroma, sigma=(sigma, sigma, 0.0), mode="reflect")

    ao = cavity_occlusion(height, normal=normal) if height is not None else None
    ao_log = np.log(ao) if ao is not None else None
    hp_height = (
        height - ndimage.gaussian_filter(height, sigma=sigma, mode="reflect")
        if height is not None
        else (_reconstruct_hp_height(normal, sigma) if normal is not None else None)
    )
    open_mask: NDArray[np.bool_] | None = None
    if ao is not None and float(ao.std()) > 0.03:
        ao_cut = min(0.75, float(np.percentile(ao, 35)))
        open_mask = ao >= ao_cut

    sh_cache = _prepare_sh_basis(normal, log_y.shape) if normal is not None else None
    s_dir = np.zeros_like(log_y)
    s_occ = np.zeros_like(log_y)
    s_lf = np.zeros_like(log_y)
    occ_share = 0.0
    dir_status = "not_provided"
    occ_status = "not_provided"
    lf_status = "none_detected"

    for _ in range(2 if (normal is not None or height is not None) else 1):
        if sh_cache is not None and normal is not None and hp_height is not None:
            s_dir, dir_status = _fit_sh_shading(
                log_y - s_lf - s_occ, normal, sh_cache, log_chroma, hp_chroma, hp_height, open_mask
            )
        if ao_log is not None and hp_height is not None:
            s_occ, occ_share, occ_status = _fit_occlusion_shading(log_y - s_lf - s_dir, ao_log, hp_chroma, hp_height)
        s_lf, lf_status = _fit_low_frequency(log_y - s_dir - s_occ, log_chroma)

    notes: list[str] = []
    if dir_status == "not_separable":
        notes.append("directional light not separable, left as it is")
    if occ_status == "not_separable":
        notes.append("cavity occlusion not separable, left as it is")
    if lf_status == "not_separable":
        notes.append("low-frequency light not separable, left as it is")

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
        "directional_status": dir_status,
        "occlusion_status": occ_status,
        "low_frequency_status": lf_status,
        "notes": notes,
    }


def _smoothstep(edge0: float, edge1: float, value: float) -> float:
    """Hermite smoothstep from 0 at ``edge0`` to 1 at ``edge1`` (supports descending ``edge0 > edge1``)."""
    if edge0 > edge1:
        return 1.0 - _smoothstep(edge1, edge0, value)
    t = max(0.0, min(1.0, (value - edge0) / max(edge1 - edge0, 1e-12)))
    return t * t * (3.0 - 2.0 * t)


def _safe_corr(a: FloatArray, b: FloatArray) -> float:
    sa, sb = float(np.std(a)), float(np.std(b))
    if sa <= 1e-9 or sb <= 1e-9:
        return 0.0
    ca, cb = a - float(a.mean()), b - float(b.mean())
    return float(np.clip(np.dot(ca, cb) / (len(a) * sa * sb), -1.0, 1.0))


def _reconstruct_hp_height(normal: FloatArray, sigma: float) -> FloatArray:
    """Integrates tangent-space normal slopes via FFT Poisson and high-passes at ``sigma`` for height stratification."""
    h, w = normal.shape[:2]
    if float(np.var(normal[..., :2])) <= 1e-8:
        return np.zeros((h, w), dtype=np.float64)
    nz = np.maximum(normal[..., 2], 0.2)
    p = -normal[..., 0] / nz
    q = normal[..., 1] / nz  # row increases downward while OpenGL +Y points up
    fy = np.fft.fftfreq(h)[:, None] * (2.0 * math.pi)
    fx = np.fft.rfftfreq(w)[None, :] * (2.0 * math.pi)
    denom = fx * fx + fy * fy
    denom[0, 0] = 1.0
    h_hat = (-1j * fx * np.fft.rfft2(p) - 1j * fy * np.fft.rfft2(q)) / denom
    h_hat[0, 0] = 0.0
    h_rec: FloatArray = np.fft.irfft2(h_hat, s=(h, w))
    result: FloatArray = h_rec - ndimage.gaussian_filter(h_rec, sigma=sigma, mode="reflect")
    return result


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


def _directional_separability(
    sub_y: FloatArray,
    sub_b: FloatArray,
    sub_nx: FloatArray,
    sub_ny: FloatArray,
    sub_c0: FloatArray,
    sub_c1: FloatArray,
    sub_h: FloatArray,
    dx: float,
    dy: float,
) -> float:
    """Physics-based separability score in [0, 1] distinguishing real directional light from slope-correlated patterns:
    physical Lambertian dipole bound, opposite-slope normal support, matched-bin odd-vs-even symmetry, chromaticity
    invariance, and height-class vs direction variance stratification."""
    d_mag = math.hypot(dx, dy)
    if d_mag <= 1e-6:
        return 0.0
    ux, uy = dx / d_mag, dy / d_mag
    n_par = sub_nx * ux + sub_ny * uy
    n_par_hp = sub_b[:, 0] * ux + sub_b[:, 1] * uy

    # 1) Physical Lambertian dipole slope bound (open diffuse + ambient light cannot exceed ~2 log units/rad).
    slope_gate = _smoothstep(2.2, 1.7, d_mag)

    # 2) Opposite-slope normal support: one-sided overlapping patterns (tiles, shingles) lack matching opposite faces.
    pos_e = float(np.mean(np.maximum(n_par, 0.0) ** 2))
    neg_e = float(np.mean(np.maximum(-n_par, 0.0) ** 2))
    sym_gate = _smoothstep(0.35, 0.58, min(pos_e, neg_e) / max(pos_e, neg_e, 1e-9))

    # 3) Matched opposite-slope bins: real light moves +t and -t oppositely (odd); dark joints drop both (even).
    edges = (0.05, 0.15, 0.25, 0.35, 0.50, 0.70, 0.95)
    flat_m = np.abs(n_par) <= 0.08
    y0 = float(np.median(sub_y[flat_m])) if int(flat_m.sum()) >= 20 else float(np.median(sub_y))
    w_sum, odd_num, odd_den, even_num, y_odd_sq, c_odd_sq = 0.0, 0.0, 0.0, 0.0, 0.0, 0.0
    for lo, hi in itertools.pairwise(edges):
        mp = (n_par >= lo) & (n_par < hi)
        mn = (n_par <= -lo) & (n_par > -hi)
        mw = float(min(int(mp.sum()), int(mn.sum())))
        if mw < 15.0:
            continue
        t_mid = 0.5 * (lo + hi)
        yp, yn = float(np.median(sub_y[mp])), float(np.median(sub_y[mn]))
        odd = 0.5 * (yp - yn)
        even = 0.5 * (yp + yn) - y0
        w_sum += mw
        odd_num += mw * t_mid * odd
        odd_den += mw * t_mid * t_mid
        even_num += mw * abs(even)
        y_odd_sq += mw * odd * odd
        c0_odd = 0.5 * (float(np.median(sub_c0[mp])) - float(np.median(sub_c0[mn])))
        c1_odd = 0.5 * (float(np.median(sub_c1[mp])) - float(np.median(sub_c1[mn])))
        c_odd_sq += mw * (c0_odd * c0_odd + c1_odd * c1_odd)
    if w_sum <= 0.0 or odd_num <= 0.0:
        return 0.0
    odd_rms = math.sqrt(y_odd_sq / w_sum)
    even_mean = even_num / w_sum
    odd_gate = _smoothstep(0.95, 1.35, odd_rms / max(even_mean, 1e-4))

    # 4) Neutral light chromaticity invariance (moss, rust, dirt and mortar shift hue alongside fitted shading).
    c_odd_ratio = math.sqrt(c_odd_sq / max(y_odd_sq, 1e-12))
    c_odd_gate = _smoothstep(0.15, 0.09, c_odd_ratio)
    chroma_std = math.hypot(float(np.std(sub_c0)), float(np.std(sub_c1)))
    if chroma_std > 0.01:
        r_y = abs(_safe_corr(n_par_hp, sub_y))
        r_c = math.hypot(_safe_corr(n_par_hp, sub_c0), _safe_corr(n_par_hp, sub_c1))
        chroma_corr_gate = _smoothstep(0.80, 0.45, r_c / max(r_y, 1e-4))
    else:
        chroma_corr_gate = 1.0

    # 5) Height-class vs direction stratification: at the same normal, colour must not vary more by height class than
    #    by direction within a height class.
    if float(np.std(sub_h)) > 1e-6:
        hq = np.quantile(sub_h, (1.0 / 3.0, 2.0 / 3.0))
        h_cls = np.digitize(sub_h, hq)
        nq = np.quantile(n_par, np.linspace(0.05, 0.95, 7))
        n_cls = np.digitize(n_par, nq)
        v_dir_list: list[float] = []
        for hc in range(3):
            mh = h_cls == hc
            meds = [
                float(np.median(sub_y[mh & (n_cls == nc)])) for nc in range(8) if int((mh & (n_cls == nc)).sum()) >= 25
            ]
            if len(meds) >= 3:
                v_dir_list.append(float(np.var(meds)))
        v_h_list: list[float] = []
        for nc in range(8):
            mn = n_cls == nc
            meds = [
                float(np.median(sub_y[mn & (h_cls == hc)])) for hc in range(3) if int((mn & (h_cls == hc)).sum()) >= 25
            ]
            if len(meds) >= 2:
                v_h_list.append(float(np.var(meds)))
        if v_dir_list and v_h_list:
            place_gate = _smoothstep(0.95, 1.45, float(np.mean(v_dir_list)) / max(float(np.mean(v_h_list)), 1e-9))
        else:
            place_gate = 1.0
    else:
        place_gate = 1.0

    return slope_gate * sym_gate * odd_gate * c_odd_gate * chroma_corr_gate * place_gate


def _fit_sh_shading(
    log_y: FloatArray,
    normal: FloatArray,
    sh_cache: tuple[FloatArray, FloatArray, float, bool],
    log_chroma: FloatArray,
    hp_chroma: FloatArray,
    hp_height: FloatArray,
    open_mask: NDArray[np.bool_] | None,
) -> tuple[FloatArray, str]:
    """Fits non-isotropic 2nd-order SH log-shading by Tukey IRLS on open faces (masking deep joints when height is
    available), gated by 4-quadrant CV, block consistency, dipole dominance and physics separability checks."""
    full_basis, src_b, sigma, use_hp = sh_cache
    if float(np.var(full_basis[..., :2])) <= 1e-8:
        return np.zeros_like(log_y), "none_detected"

    src_y = log_y - ndimage.gaussian_filter(log_y, sigma=sigma, mode="reflect") if use_hp else log_y
    src_c = hp_chroma if use_hp else (log_chroma - log_chroma.mean(axis=(0, 1), keepdims=True))
    step = _stride_step(log_y.shape)
    reg = np.array([0.0, 5e-4, 5e-4, 3e-3, 3e-3, 3e-3, 3e-3], dtype=np.float64)

    def fit_subset(y_arr: FloatArray, b_arr: FloatArray, iters: int) -> FloatArray:
        design = np.column_stack([np.ones(len(y_arr), dtype=np.float64), b_arr - b_arr.mean(axis=0)])
        return _tukey_irls(design, y_arr, reg, floor_sigma=0.02, iterations=iters)

    h, w = log_y.shape
    hy, hx = h // 2, w // 2
    blocks = (
        (slice(0, hy), slice(0, hx)),
        (slice(0, hy), slice(hx, w)),
        (slice(hy, h), slice(0, hx)),
        (slice(hy, h), slice(hx, w)),
    )
    use_mask = open_mask is not None and all(int(open_mask[sy, sx][::step, ::step].sum()) >= 32 for sy, sx in blocks)
    sub_mask = open_mask[::step, ::step].ravel() if (use_mask and open_mask is not None) else None

    sub_y_all = src_y[::step, ::step].ravel()
    sub_b_all = src_b[::step, ::step].reshape(-1, 6)
    sub_nx_all = normal[..., 0][::step, ::step].ravel()
    sub_ny_all = normal[..., 1][::step, ::step].ravel()
    sub_c0_all = src_c[..., 0][::step, ::step].ravel()
    sub_c1_all = src_c[..., 1][::step, ::step].ravel()
    sub_h_all = hp_height[::step, ::step].ravel()

    if sub_mask is not None:
        sub_y, sub_b = sub_y_all[sub_mask], sub_b_all[sub_mask]
        sub_nx, sub_ny = sub_nx_all[sub_mask], sub_ny_all[sub_mask]
        sub_c0, sub_c1, sub_h = sub_c0_all[sub_mask], sub_c1_all[sub_mask], sub_h_all[sub_mask]
    else:
        sub_y, sub_b = sub_y_all, sub_b_all
        sub_nx, sub_ny = sub_nx_all, sub_ny_all
        sub_c0, sub_c1, sub_h = sub_c0_all, sub_c1_all, sub_h_all

    coeffs = fit_subset(sub_y, sub_b, iters=6)

    blk_y: list[FloatArray] = []
    blk_b: list[FloatArray] = []
    for sy, sx in blocks:
        by = src_y[sy, sx][::step, ::step].ravel()
        bb = src_b[sy, sx][::step, ::step].reshape(-1, 6)
        if use_mask and open_mask is not None:
            bm = open_mask[sy, sx][::step, ::step].ravel()
            by, bb = by[bm], bb[bm]
        blk_y.append(by)
        blk_b.append(bb)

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
    has_candidate = r2_cv >= 0.015 and alpha_cv > 0.2

    r2_gate = _smoothstep(0.025, 0.06, r2_cv)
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

    phys_open = _directional_separability(
        sub_y, sub_b, sub_nx, sub_ny, sub_c0, sub_c1, sub_h, float(coeffs[1]), float(coeffs[2])
    )
    if sub_mask is not None:
        # Also verify separability on the full-surface dipole so joint masking cannot hide sawtooth or pattern bias.
        full_dipole = _tukey_irls(
            np.column_stack(
                [np.ones(len(sub_y_all), dtype=np.float64), sub_b_all[:, :2] - sub_b_all[:, :2].mean(axis=0)]
            ),
            sub_y_all,
            np.array([0.0, 5e-4, 5e-4], dtype=np.float64),
            floor_sigma=0.02,
            iterations=4,
        )
        phys_full = _directional_separability(
            sub_y_all,
            sub_b_all,
            sub_nx_all,
            sub_ny_all,
            sub_c0_all,
            sub_c1_all,
            sub_h_all,
            float(full_dipole[1]),
            float(full_dipole[2]),
        )
        phys_gate = min(phys_open, phys_full)
    else:
        phys_gate = phys_open
    sep_gate = cons_gate * dipole_gate * phys_gate
    gain = alpha_cv * r2_gate * sep_gate
    if sep_gate < 0.25 or gain <= 1e-4:
        return np.zeros_like(log_y), ("not_separable" if has_candidate else "none_detected")

    shading: FloatArray = gain * np.tensordot(full_basis, coeffs[1:], axes=([-1], [0]))
    shading -= float(shading.mean())
    result: FloatArray = np.clip(shading, -2.0, 2.0)
    return result, "applied"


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


def _fit_occlusion_shading(
    log_y: FloatArray, ao_log: FloatArray, hp_chroma: FloatArray, hp_height: FloatArray
) -> tuple[FloatArray, float, str]:
    """Fits how much cavity occlusion is baked into ``log_y``, gated by 4-quadrant CV, physical AO slope bounds,
    neutral chromaticity invariance and horizon-cavity specificity, undoing a clamped share."""
    if float(ao_log.std()) < 1e-4:
        return np.zeros_like(log_y), 0.0, "none_detected"
    sigma = max(4.0, min(log_y.shape) / 16.0)
    hp_y = log_y - ndimage.gaussian_filter(log_y, sigma=sigma, mode="reflect")
    hp_ao = ao_log - ndimage.gaussian_filter(ao_log, sigma=sigma, mode="reflect")
    step = _stride_step(log_y.shape)
    x = hp_ao[::step, ::step].ravel()
    y = hp_y[::step, ::step].ravel()
    c0 = hp_chroma[..., 0][::step, ::step].ravel()
    c1 = hp_chroma[..., 1][::step, ::step].ravel()
    sh = hp_height[::step, ::step].ravel()

    reg = np.array([0.0, 2e-3], dtype=np.float64)
    coeffs = _tukey_irls(
        np.column_stack([np.ones_like(x), x - float(x.mean())]), y, reg, floor_sigma=0.02, iterations=5
    )
    irls_slope = float(coeffs[1])
    raw_share = float(np.clip(irls_slope, 0.0, MAX_OCCLUSION_UNDO))
    if raw_share <= 1e-4:
        return np.zeros_like(log_y), 0.0, "none_detected"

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
    has_candidate = r2_cv >= 0.01 and alpha_cv > 0.2 and irls_slope > 0.02

    # 1) Physical AO slope bound: pure ambient occlusion has log-log slope in (0, 1]; deep dark cracks/joints
    #    produce unphysical OLS slopes > 1.5 and large OLS-to-IRLS outlier ratios.
    xc, yc = x - float(x.mean()), y - float(y.mean())
    ols_slope = float(np.dot(xc, yc) / max(float(np.dot(xc, xc)), 1e-12))
    ols_gate = _smoothstep(1.50, 1.15, ols_slope)
    gap_gate = _smoothstep(2.6, 1.8, ols_slope / max(irls_slope, 1e-6))

    # 2) Chromaticity invariance: dirt, moss, mortar and rust in recessed joints shift hue with cavity depth.
    ao_ry = _safe_corr(x, y)
    chroma_std = math.hypot(float(np.std(c0)), float(np.std(c1)))
    if chroma_std > 0.01 and ao_ry > 1e-4:
        ao_rc = math.hypot(_safe_corr(x, c0), _safe_corr(x, c1))
        chroma_gate = _smoothstep(0.42, 0.20, ao_rc / ao_ry)
    else:
        chroma_gate = 1.0

    # 3) Horizon cavity specificity: must correlate with horizon blocking after controlling for raw local height.
    if float(np.std(sh)) > 1e-6 and ao_ry > 1e-4:
        hc = sh - float(sh.mean())
        hh = max(float(np.dot(hc, hc)), 1e-12)
        res_y = yc - (float(np.dot(hc, yc)) / hh) * hc
        res_ao = xc - (float(np.dot(hc, xc)) / hh) * hc
        ao_part = _safe_corr(res_ao, res_y)
        cavity_gate = _smoothstep(0.35, 0.65, ao_part / ao_ry)
    else:
        cavity_gate = 1.0

    sep_gate = ols_gate * gap_gate * chroma_gate * cavity_gate
    share = raw_share * alpha_cv * _smoothstep(0.01, 0.04, r2_cv) * sep_gate
    if sep_gate < 0.25 or share <= 1e-4:
        return np.zeros_like(log_y), 0.0, ("not_separable" if has_candidate else "none_detected")

    shading = np.maximum(share * ao_log, -math.log(MAX_OCCLUSION_LIFT))
    shading -= float(shading.mean())
    return shading, share, "applied"


def _block_average(array: FloatArray, step_y: int, step_x: int) -> FloatArray:
    if step_y == 1 and step_x == 1:
        return array
    h, w = (array.shape[0] // step_y) * step_y, (array.shape[1] // step_x) * step_x
    oy, ox = (array.shape[0] - h) // 2, (array.shape[1] - w) // 2
    shape = (h // step_y, step_y, w // step_x, step_x, *array.shape[2:])
    result: FloatArray = array[oy : oy + h, ox : ox + w].reshape(shape).mean(axis=(1, 3))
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


def _fit_low_frequency(log_y: FloatArray, log_chroma: FloatArray) -> tuple[FloatArray, str]:
    """Fits a smooth low-frequency shading field from edge-masked multi-lag log-luminance differences on a coarse
    macro grid, gated by 4-quadrant CV, quadrant support and neutral chromaticity invariance."""
    full_h, full_w = log_y.shape
    step_y, step_x = max(1, full_h // WORK_MAX_SIDE), max(1, full_w // WORK_MAX_SIDE)
    wy, wc = _block_average(log_y, step_y, step_x), _block_average(log_chroma, step_y, step_x)
    h, w = wy.shape

    sy_x, sy_y = np.abs(np.diff(wy, axis=1)), np.abs(np.diff(wy, axis=0))
    all_sy = np.concatenate([sy_x.ravel(), sy_y.ravel()])
    med_y = float(np.median(all_sy))
    tau_y = max(0.16, 4.0 / min(h, w), med_y + 3.5 * 1.4826 * float(np.median(np.abs(all_sy - med_y))))

    sc_x = np.hypot(np.diff(wc[..., 0], axis=1), np.diff(wc[..., 1], axis=1))
    sc_y = np.hypot(np.diff(wc[..., 0], axis=0), np.diff(wc[..., 1], axis=0))
    all_sc = np.concatenate([sc_x.ravel(), sc_y.ravel()])
    med_c = float(np.median(all_sc))
    tau_c = max(0.08, med_c + 3.5 * 1.4826 * float(np.median(np.abs(all_sc - med_c))))

    edge_x = (sy_x > tau_y) | (sc_x > tau_c)
    edge_y = (sy_y > tau_y) | (sc_y > tau_c)
    # Also flag 2-cell steps so a hard material border straddling the middle of a coarse block is still masked.
    if w >= 3:
        span_x = (np.abs(wy[:, 2:] - wy[:, :-2]) > 1.35 * tau_y) | (
            np.hypot(wc[:, 2:, 0] - wc[:, :-2, 0], wc[:, 2:, 1] - wc[:, :-2, 1]) > 1.35 * tau_c
        )
        edge_x[:, :-1] |= span_x
        edge_x[:, 1:] |= span_x
    if h >= 3:
        span_y = (np.abs(wy[2:, :] - wy[:-2, :]) > 1.35 * tau_y) | (
            np.hypot(wc[2:, :, 0] - wc[:-2, :, 0], wc[2:, :, 1] - wc[:-2, :, 1]) > 1.35 * tau_c
        )
        edge_y[:-1, :] |= span_y
        edge_y[1:, :] |= span_y
    cum_x = np.pad(np.cumsum(edge_x.astype(np.int32), axis=1), ((0, 0), (1, 0)))
    cum_y = np.pad(np.cumsum(edge_y.astype(np.int32), axis=0), ((1, 0), (0, 0)))

    modes, degrees = _legendre_modes(h, w, SHADING_DEGREE)
    num_modes = len(degrees)
    gy, gx = np.mgrid[0:h, 0:w]
    fold_grid = (gy >= h // 2).astype(np.int32) * 2 + (gx >= w // 2).astype(np.int32)
    design_parts: list[FloatArray] = []
    target_parts: list[FloatArray] = []
    c0_parts: list[FloatArray] = []
    c1_parts: list[FloatArray] = []
    weight_parts: list[FloatArray] = []
    fold_parts: list[NDArray[np.int32]] = []

    def add(sl_a: tuple[slice, slice], sl_b: tuple[slice, slice], same: NDArray[np.bool_]) -> None:
        dc0 = wc[sl_b][..., 0] - wc[sl_a][..., 0]
        dc1 = wc[sl_b][..., 1] - wc[sl_a][..., 1]
        chroma_ok = np.hypot(dc0, dc1) <= tau_c * 1.5
        design_parts.append((modes[(slice(None), *sl_b)] - modes[(slice(None), *sl_a)]).reshape(num_modes, -1).T)
        target_parts.append((wy[sl_b] - wy[sl_a]).ravel())
        c0_parts.append(dc0.ravel())
        c1_parts.append(dc1.ravel())
        weight_parts.append((same & chroma_ok).astype(np.float64).ravel())
        fold_parts.append(fold_grid[sl_a].ravel())

    lags = [d for d in (2, 4, 8) if d < min(h, w) // 2] or [1]
    all_s = slice(None)
    for d in lags:
        add((all_s, slice(None, -d)), (all_s, slice(d, None)), cum_x[:, d:] == cum_x[:, :-d])
        add((slice(None, -d), all_s), (slice(d, None), all_s), cum_y[d:, :] == cum_y[:-d, :])
        if d >= 2:
            nh1, nv1 = cum_x[:-d, d:] == cum_x[:-d, :-d], cum_y[d:, d:] == cum_y[:-d, d:]
            nh2, nv2 = cum_x[d:, d:] == cum_x[d:, :-d], cum_y[d:, :-d] == cum_y[:-d, :-d]
            add((slice(None, -d), slice(None, -d)), (slice(d, None), slice(d, None)), (nh1 & nv1) | (nh2 & nv2))
            add((slice(d, None), slice(None, -d)), (slice(None, -d), slice(d, None)), (nh2 & nv1) | (nh1 & nv2))

    design, target = np.vstack(design_parts), np.concatenate(target_parts)
    c0_all, c1_all = np.concatenate(c0_parts), np.concatenate(c1_parts)
    base_weights = np.concatenate(weight_parts)
    folds = np.concatenate(fold_parts)
    if float(base_weights.mean()) < 0.15:
        base_weights = np.ones_like(target)

    reg = 5e-4 * (degrees**2)
    coeffs = _tukey_irls(design, target, reg, base_weights=base_weights, floor_sigma=0.015)

    # 4-quadrant leave-one-out CV: global vignettes extrapolate cleanly across quadrants; local patches do not.
    num, den, y2 = 0.0, 0.0, 0.0
    pos_folds = 0
    for fold in range(4):
        tr = folds != fold
        va = (folds == fold) & (base_weights > 0.0)
        if not (tr.any() and va.any()):
            continue
        cf = _tukey_irls(design[tr], target[tr], reg, base_weights=base_weights[tr], floor_sigma=0.015, iterations=4)
        pred = design[va] @ cf
        t_va = target[va]
        fn, fd, fy = float(np.dot(t_va, pred)), float(np.dot(pred, pred)), float(np.dot(t_va, t_va))
        num += fn
        den += fd
        y2 += fy
        if 2.0 * fn - fd > 0.0:
            pos_folds += 1

    alpha_cv = float(np.clip(num / max(den, 1e-12), 0.0, 1.0))
    r2_cv = (2.0 * num - den) / max(y2, 1e-12)
    has_candidate = r2_cv >= 0.015 and alpha_cv > 0.3

    # Achromaticity check on active smooth pairs: broad moss/rust/weathering shifts chroma with luminance.
    active = base_weights > 0.0
    pred_act = (design @ coeffs)[active]
    vp = float(np.var(pred_act))
    if vp > 1e-8:
        pc = pred_act - float(pred_act.mean())
        c0_a = c0_all[active] - float(c0_all[active].mean())
        c1_a = c1_all[active] - float(c1_all[active].mean())
        cs_pair = math.hypot(float(np.dot(pc, c0_a)) / (len(pc) * vp), float(np.dot(pc, c1_a)) / (len(pc) * vp))
    else:
        cs_pair = 0.0

    fold_gate = 1.0 if pos_folds >= 3 else 0.0
    chroma_gate = _smoothstep(0.45, 0.25, cs_pair)
    sep_gate = fold_gate * chroma_gate
    gain = alpha_cv * _smoothstep(0.05, 0.12, r2_cv) * sep_gate
    if sep_gate < 0.25 or gain <= 1e-4:
        return np.zeros_like(log_y), ("not_separable" if has_candidate else "none_detected")

    full_modes, _ = _legendre_modes(full_h, full_w, SHADING_DEGREE)
    shading: FloatArray = gain * np.tensordot(coeffs, full_modes, axes=([0], [0]))
    shading -= float(shading.mean())
    result: FloatArray = np.clip(shading, -2.5, 2.5)
    return result, "applied"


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
