"""Image comparison: how far a render is from a reference, as numbers an agent can act on and pictures a person
can check.

Two modes, because the two questions differ:

- ``pixel``: the same viewpoint twice (a render against an earlier render, a bake against no bake, a
  reference render). Optional alignment by phase correlation, an optional mask (white = compare), then SSIM,
  PSNR, mean absolute error, NVIDIA FLIP (perceived difference at 67 pixels per degree, 0 = identical, 1 = as
  different as can be; LDR, sRGB) and the worst tiles, plus heat maps of the plain and the FLIP error.
- ``look``: a photograph against a render of roughly the same place (for example a street-level photo and the
  game at the same coordinates). Pixels never line up, so it compares the image's statistics: brightness,
  contrast, highlights and shadows, saturation, colour temperature, fine detail and edge density, and ranks the
  gaps so the biggest one is the next thing to work on.

Both write ``report.json``, a side-by-side image and (pixel mode) a heat map into the output directory.
"""

from __future__ import annotations

import json
import sys
import threading
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
from numpy.typing import NDArray
from PIL import Image

from aaa_platform.errors import AaaError

FloatImage = NDArray[np.float64]
TILES = 8
MIN_SIDE = 16  # SSIM's 7 px window and the 8 x 8 tile grid need room
# Below this the frames likely show different viewpoints. Measured on the pool (640x360, 2026-12-20): the same view
# with the sun switched off 0.50 (shadow edges vanish), the view panned 25 px 0.13, another view 0.01-0.07.
MIN_EDGE_AGREEMENT = 0.3
MAX_ALIGN_SHIFT = 0.05  # an alignment shift above 5 % of the image means the camera itself was off


@dataclass(frozen=True)
class LookMetric:
    """One statistic of an image, how much of a gap matters, and what to change when it is too low or high."""

    name: str
    scale: float  # a gap of this size counts as 1.0 (noticeable)
    when_low: str
    when_high: str


LOOK_METRICS: tuple[LookMetric, ...] = (
    LookMetric(
        "brightness",
        0.06,
        "render is darker: raise exposure or sky energy",
        "render is brighter: lower exposure or sky energy",
    ),
    LookMetric(
        "contrast",
        0.03,
        "render is flatter: stronger key light, less ambient or fog, check tone mapping",
        "render is harsher: more fill or bounce light, softer tone mapping",
    ),
    LookMetric(
        "shadows",
        0.04,
        "render's darks are crushed: lift ambient and bounce light",
        "render's darks are washed out: less ambient, more occlusion",
    ),
    LookMetric(
        "highlights",
        0.05,
        "render lacks bright highlights: stronger sun, specular, sky",
        "render's highlights are too hot: lower sun energy or exposure",
    ),
    LookMetric(
        "saturation",
        0.04,
        "render is greyer: richer albedo or light colour",
        "render is more saturated: desaturate albedo, check grading",
    ),
    LookMetric(
        "warmth", 0.03, "render is cooler: warmer sun or white balance", "render is warmer: cooler sun or white balance"
    ),
    LookMetric(
        "fine_detail",
        0.6,
        "render lacks surface detail: normal maps, wear, decals, texture density",
        "render is noisier than life: soften textures, check aliasing",
    ),
    LookMetric(
        "edge_density",
        0.6,
        "render has fewer edges: more props, clutter, geometric detail",
        "render is busier than life: simplify clutter, check aliasing",
    ),
)


def load(path: Path, size: tuple[int, int] | None = None) -> FloatImage:
    """An RGB image as floats in [0, 1], resized (Lanczos) when ``size`` is given."""
    if not path.is_file():
        raise AaaError("no_image", f"No image at {path}.")
    try:
        with Image.open(path) as image:
            rgb = image.convert("RGB")
            if size is not None and rgb.size != size:
                rgb = rgb.resize(size, Image.Resampling.LANCZOS)
            return np.asarray(rgb, dtype=np.float64) / 255.0
    except OSError as error:
        raise AaaError("bad_image", f"Cannot read {path}: {error}.") from None


def luminance(rgb: FloatImage) -> FloatImage:
    result: FloatImage = rgb @ np.array([0.2126, 0.7152, 0.0722])
    return result


def compare(
    reference: Path,
    candidate: Path,
    out: Path,
    *,
    mode: str = "pixel",
    mask: Path | None = None,
    align: bool = False,
    threshold: float | None = None,
) -> dict[str, Any]:
    """Compares ``candidate`` against ``reference`` and writes the report and pictures to ``out``.

    ``threshold``: in pixel mode the lowest SSIM that passes; in look mode the highest weighted gap that
    passes. Without it the report has no verdict (``passed`` is None).
    """
    if mode not in ("pixel", "look"):
        raise AaaError("bad_mode", f"Unknown mode {mode!r}: use pixel or look.")
    ref = load(reference)
    height, width = ref.shape[:2]
    if min(height, width) < MIN_SIDE:
        raise AaaError(
            "image_too_small", f"{reference} is {width}x{height}; comparison needs at least {MIN_SIDE} px a side."
        )
    cand = load(candidate, (width, height))
    out.mkdir(parents=True, exist_ok=True)
    report: dict[str, Any] = {
        "ok": True,
        "mode": mode,
        "reference": str(reference),
        "candidate": str(candidate),
        "size": [width, height],
    }
    if mode == "pixel":
        weights = load(mask, (width, height))[..., 0] > 0.5 if mask is not None else None
        report.update(_pixel(ref, cand, weights, align, out))
        if threshold is not None:
            # A score from frames that may show different viewpoints is not a verdict: a person or agent
            # must look at the side-by-side first.
            report["passed"] = None if report["alignment_review"] else report["ssim"] >= threshold
    else:
        report.update(_look(ref, cand))
        if threshold is not None:
            report["passed"] = report["worst_gap"] <= threshold
    report.setdefault("passed", None)
    report["verdict"] = (
        "review"
        if report.get("alignment_review")
        else "none"
        if report["passed"] is None
        else "pass"
        if report["passed"]
        else "fail"
    )
    report["threshold"] = threshold
    _side_by_side(ref, cand, out / "side_by_side.png")
    report["side_by_side"] = str(out / "side_by_side.png")
    (out / "report.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    report["report"] = str(out / "report.json")
    return report


# --- pixel mode ----------------------------------------------------------------------------------------------


def _pixel(ref: FloatImage, cand: FloatImage, mask: NDArray[np.bool_] | None, align: bool, out: Path) -> dict[str, Any]:
    from skimage.metrics import structural_similarity

    shift = [0.0, 0.0]
    if align:
        from scipy.ndimage import shift as shift_image
        from skimage.registration import phase_cross_correlation

        found, _, _ = phase_cross_correlation(luminance(ref), luminance(cand), upsample_factor=4)  # type: ignore[no-untyped-call]
        shift = [float(found[0]), float(found[1])]
        cand = np.clip(shift_image(cand, (shift[0], shift[1], 0.0), order=1, mode="nearest"), 0.0, 1.0)

    # Do the two frames show the same structure? Edges survive material and light changes but not a camera
    # that moved, so low agreement means the score measures the camera, not the scene: flag it for review.
    agreement = _edge_agreement(ref, cand)
    too_far = max(abs(shift[0]), abs(shift[1])) > MAX_ALIGN_SHIFT * min(ref.shape[:2])
    review = agreement < MIN_EDGE_AGREEMENT or too_far
    _, ssim_map = structural_similarity(ref, cand, channel_axis=2, data_range=1.0, full=True)  # type: ignore[no-untyped-call]
    ssim_map = ssim_map.mean(axis=2)
    error = np.abs(ref - cand).mean(axis=2)
    masked = mask is not None
    if mask is None:
        mask = np.ones(error.shape, dtype=bool)
    if not mask.any():
        raise AaaError("empty_mask", "The mask selects no pixels (white marks the area to compare).")
    mse = float(((ref - cand) ** 2).mean(axis=2)[mask].mean())
    tiles = _worst_tiles(ssim_map, mask)
    heat = out / "heatmap.png"
    _heatmap(ref, error, heat)
    flip, flip_ppd = _flip(ref, cand)
    learned = None if masked else lpips_distance(ref, cand)  # LPIPS is whole-frame: no number beside a masked SSIM
    content = None if masked else dinov2_similarity(ref, cand)  # whole-frame too
    flip_heat = out / "flip_heatmap.png"
    _heatmap(ref, flip, flip_heat, scale=1.0)  # FLIP is absolute: full red = maximal difference
    return {
        "ssim": round(float(ssim_map[mask].mean()), 5),
        # None for identical frames: it is infinite, and "Infinity" is not JSON.
        "psnr_db": round(float(10 * np.log10(1.0 / mse)), 3) if mse > 0 else None,
        "mean_abs_error": round(float(error[mask].mean()), 5),
        "changed_fraction": round(float((error[mask] > 0.1).mean()), 5),
        "alignment_shift_px": [round(s, 2) for s in shift],
        "edge_agreement": round(agreement, 3),
        "alignment_review": review,
        "flip": round(float(flip[mask].mean()), 5),
        "flip_p99": round(float(np.percentile(flip[mask], 99)), 5),
        "flip_ppd": round(flip_ppd, 2),
        # LPIPS (AlexNet, v0.1): learned perceptual distance, 0 = same; None without the `perceptual` extra or with a
        # mask.
        "lpips": None if learned is None else round(learned, 5),
        # DINOv2 (ViT-S/14): cosine similarity of the two frames' features, 1 = same content; None without the
        # `perceptual` extra or with a mask.
        "dinov2": None if content is None else round(content, 5),
        "worst_tiles": tiles,
        "heatmap": str(heat),
        "flip_heatmap": str(flip_heat),
    }


_LPIPS_MODEL: list[Any] = []
_LPIPS_LOCK = threading.Lock()  # the MCP server may compare from several threads: build the model once


def lpips_distance(ref: FloatImage, cand: FloatImage) -> float | None:
    """LPIPS (Zhang et al. 2018, AlexNet features with the v0.1 learned weights): how different two images look to
    a person, trained on human judgements; texture and structure count, a small exposure shift counts little.
    None when torch and lpips are not installed (``pip install -e .[perceptual]``). The AlexNet backbone is
    downloaded once into TORCH_HOME on first use. Whole frame, no mask."""
    try:
        import lpips
        import torch
    except (ImportError, OSError) as error:  # OSError: a torch DLL that fails to load on Windows
        if not isinstance(error, ImportError) or error.name not in ("lpips", "torch"):
            print(f"LPIPS off: {error}", file=sys.stderr)  # stderr: the CLI prints its JSON on stdout
        return None
    with _LPIPS_LOCK:
        if not _LPIPS_MODEL:
            _LPIPS_MODEL.append(_load_lpips(lpips, torch))

    def tensor(image: FloatImage) -> Any:  # HxWx3 in [0, 1] -> 1x3xHxW in [-1, 1]
        return torch.from_numpy(np.ascontiguousarray(image.transpose(2, 0, 1), dtype=np.float32))[None] * 2.0 - 1.0

    with torch.no_grad():
        return float(_LPIPS_MODEL[0](tensor(ref), tensor(cand)).item())


def _load_lpips(lpips: Any, torch: Any) -> Any:
    """Builds the LPIPS model with lpips' own bundled v0.1 layer weights.

    lpips 0.1.4 torch.loads them with torch's default weights_only=True, which torch 2.6+ refuses for that old
    checkpoint format. They ship inside the installed lpips package (code we already run), so they are loaded from
    that package folder only, with weights_only=False."""
    import warnings

    with warnings.catch_warnings():  # torchvision's "pretrained is deprecated", from inside lpips
        warnings.simplefilter("ignore", UserWarning)
        model = lpips.LPIPS(pretrained=False, net="alex", version="0.1", verbose=False)
    weights = Path(lpips.__file__).parent / "weights" / "v0.1" / "alex.pth"
    loaded = model.load_state_dict(torch.load(weights, map_location="cpu", weights_only=False), strict=False)
    # The file's lin0..lin4 alias lins.0..4 (same tensors), so lins.* show as missing even when loaded; net.* (the
    # AlexNet backbone) comes from torchvision; scaling_layer.* are constants set in lpips' code. Anything else
    # missing, or any extra key, means an untrained layer.
    expected = ("lins.", "net.", "scaling_layer.")
    stray = loaded.unexpected_keys + [k for k in loaded.missing_keys if not k.startswith(expected)]
    if stray:
        raise AaaError("lpips_weights", f"LPIPS weights did not fit the model: {stray[:3]}")
    model.eval()
    return model


_DINO_MODEL: list[Any] = []
_DINO_FAILED: list[str] = []  # why the model could not load: tried once per process, not on every compare
_DINO_LOCK = threading.Lock()
DINO_NAME = "vit_small_patch14_dinov2.lvd142m"  # timm's DINOv2 ViT-S/14 (Meta, Apache-2.0), 85 MB
DINO_HEIGHT = 224  # input height; the width keeps the frame's aspect, in whole 14-pixel patches


def dinov2_similarity(ref: FloatImage, cand: FloatImage) -> float | None:
    """DINOv2 (Oquab et al. 2023) feature similarity: the cosine of the two frames' image embeddings (CLS token,
    ViT-S/14), 1 = same content. It is about what is in the picture, not its pixels: an exposure change or a few
    pixels of shift barely move it, a missing or swapped object moves it more, a different view a lot. None when
    torch and timm are not installed (``pip install -e .[perceptual]``) or the weights cannot be fetched; they
    download once into HF_HOME. The whole frame is resized, not cropped. Whole frame, no mask."""
    try:
        import timm
        import torch
    except (ImportError, OSError) as error:  # OSError: a torch DLL that fails to load on Windows
        if not isinstance(error, ImportError) or error.name not in ("timm", "torch"):
            print(f"DINOv2 off: {error}", file=sys.stderr)
        return None
    with _DINO_LOCK:
        if _DINO_FAILED:
            return None
        if not _DINO_MODEL:
            try:
                model = timm.create_model(DINO_NAME, pretrained=True, num_classes=0, dynamic_img_size=True)
            except Exception as error:  # offline, a refused or corrupt download: report it once, compare without
                _DINO_FAILED.append(str(error))
                print(f"DINOv2 off: {error}", file=sys.stderr)
                return None
            _DINO_MODEL.append(model.eval())
    model = _DINO_MODEL[0]
    mean = np.asarray(model.pretrained_cfg["mean"], dtype=np.float32)
    std = np.asarray(model.pretrained_cfg["std"], dtype=np.float32)

    def embed(image: FloatImage) -> Any:
        width = max(1, round(DINO_HEIGHT * image.shape[1] / image.shape[0] / 14)) * 14
        small = Image.fromarray((np.clip(image, 0, 1) * 255).round().astype(np.uint8)).resize(
            (width, DINO_HEIGHT), Image.Resampling.BICUBIC
        )
        pixels = (np.asarray(small, dtype=np.float32) / 255.0 - mean) / std
        with torch.no_grad():
            feature = model(torch.from_numpy(np.ascontiguousarray(pixels.transpose(2, 0, 1)))[None])[0]
        return feature / feature.norm()

    return float(embed(ref) @ embed(cand))


def _flip(ref: FloatImage, cand: FloatImage) -> tuple[FloatImage, float]:
    """NVIDIA FLIP's per-pixel error map (LDR, sRGB inputs, default 67 pixels per degree): what a viewer at a
    normal desk distance sees as different, weighting edges, colour and contrast the way the eye does. Pixels per
    degree are fixed, not scaled with the frame, so scores compare only between frames of one resolution. Returns
    the map and the pixels per degree used. About 1.8 s for a 3840 x 2160 pair (CPU, i9-9900KS)."""
    import flip_evaluator

    error_map, _, parameters = flip_evaluator.evaluate(
        np.ascontiguousarray(ref, dtype=np.float32),
        np.ascontiguousarray(cand, dtype=np.float32),
        "LDR",
        applyMagma=False,
        computeMeanError=False,
    )
    return np.asarray(error_map, dtype=np.float64).reshape(ref.shape[:2]), float(parameters["ppd"])


def _edge_agreement(ref: FloatImage, cand: FloatImage) -> float:
    """Correlation of the two edge maps, in [-1, 1]: about 1 for the same view, near 0 for unrelated views."""
    edges = []
    for image in (ref, cand):
        gy, gx = np.gradient(box_blur(luminance(image), 1))
        magnitude = np.hypot(gx, gy)
        edges.append(magnitude - magnitude.mean())
    norm = float(np.sqrt((edges[0] ** 2).sum() * (edges[1] ** 2).sum()))
    return float((edges[0] * edges[1]).sum() / norm) if norm > 1e-12 else 1.0


def _worst_tiles(ssim_map: FloatImage, mask: NDArray[np.bool_], count: int = 5) -> list[dict[str, Any]]:
    """The ``count`` grid tiles (of TILES x TILES) with the lowest SSIM: where to look first."""
    height, width = ssim_map.shape
    tiles: list[dict[str, Any]] = []
    for row in range(TILES):
        for col in range(TILES):
            y0, y1 = row * height // TILES, (row + 1) * height // TILES
            x0, x1 = col * width // TILES, (col + 1) * width // TILES
            selected = mask[y0:y1, x0:x1]
            if selected.any():
                tiles.append(
                    {
                        "box_xywh": [x0, y0, x1 - x0, y1 - y0],
                        "ssim": round(float(ssim_map[y0:y1, x0:x1][selected].mean()), 4),
                    }
                )
    tiles.sort(key=lambda tile: float(tile["ssim"]))
    return tiles[:count]


def _heatmap(ref: FloatImage, error: FloatImage, path: Path, scale: float | None = None) -> None:
    """The reference in gray with the error laid over it in red: bright red is where they differ most (``scale``
    is the error drawn fully red; default the largest error in the picture)."""
    gray = luminance(ref)[..., None] * 0.5
    full = scale if scale is not None else max(float(np.max(error)), 1e-6)
    strength = np.clip(error / full, 0.0, 1.0)[..., None]
    red = np.concatenate([np.ones_like(strength), np.zeros_like(strength), np.zeros_like(strength)], axis=2)
    picture = np.clip(gray * (1 - strength) + red * strength, 0.0, 1.0)
    Image.fromarray((picture * 255).astype(np.uint8)).save(path)


# --- look mode -----------------------------------------------------------------------------------------------


def statistics(rgb: FloatImage) -> dict[str, float]:
    """Global statistics that describe how an image looks, each roughly in [0, 1]."""
    luma = luminance(rgb)
    peak = rgb.max(axis=2)
    low = rgb.min(axis=2)
    saturation = np.where(peak > 1e-6, (peak - low) / np.maximum(peak, 1e-6), 0.0)
    gy, gx = np.gradient(luma)
    gradient = np.hypot(gx, gy)
    blurred = box_blur(luma, 2)
    return {
        "brightness": float(luma.mean()),
        "contrast": float(luma.std()),
        "shadows": float(np.percentile(luma, 5)),
        "highlights": float(np.percentile(luma, 95)),
        "saturation": float(saturation.mean()),
        "warmth": float((rgb[..., 0] - rgb[..., 2]).mean()),
        # Log scale: detail varies over orders of magnitude between a bare wall and a cluttered street.
        "fine_detail": float(np.log10(1e-4 + np.abs(luma - blurred).mean())),
        "edge_density": float(np.log10(1e-4 + (gradient > 0.08).mean())),
    }


def _look(ref: FloatImage, cand: FloatImage) -> dict[str, Any]:
    want = statistics(ref)
    have = statistics(cand)
    gaps: list[dict[str, Any]] = []
    for metric in LOOK_METRICS:
        delta = have[metric.name] - want[metric.name]
        weighted = abs(delta) / metric.scale
        gaps.append(
            {
                "metric": metric.name,
                "reference": round(want[metric.name], 4),
                "candidate": round(have[metric.name], 4),
                "delta": round(delta, 4),
                "weighted_gap": round(weighted, 3),
                "advice": (metric.when_low if delta < 0 else metric.when_high) if weighted >= 1.0 else "",
            }
        )
    gaps.sort(key=lambda gap: float(gap["weighted_gap"]), reverse=True)
    return {
        "gaps": gaps,
        "worst_gap": gaps[0]["weighted_gap"],
        "work_on_next": [gap["advice"] for gap in gaps if gap["advice"]][:3],
    }


def box_blur(values: FloatImage, radius: int) -> FloatImage:
    """A separable box blur by cumulative sums (no SciPy needed for look mode)."""
    size = 2 * radius + 1
    padded = np.pad(values, radius, mode="edge")
    summed = np.cumsum(np.cumsum(np.pad(padded, ((1, 0), (1, 0))), axis=0), axis=1)
    window: FloatImage = (
        summed[size:, size:] - summed[:-size, size:] - summed[size:, :-size] + summed[:-size, :-size]
    ) / (size * size)
    return window


def _side_by_side(ref: FloatImage, cand: FloatImage, path: Path) -> None:
    """Reference on the left, candidate on the right, at most 1280 px wide each."""
    height, width = ref.shape[:2]
    scale = min(1.0, 1280 / width)
    size = (max(1, int(width * scale)), max(1, int(height * scale)))
    left = Image.fromarray((ref * 255).astype(np.uint8)).resize(size)
    right = Image.fromarray((cand * 255).astype(np.uint8)).resize(size)
    sheet = Image.new("RGB", (size[0] * 2 + 8, size[1]), (20, 20, 20))
    sheet.paste(left, (0, 0))
    sheet.paste(right, (size[0] + 8, 0))
    sheet.save(path)
