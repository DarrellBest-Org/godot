from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform import compare
from aaa_platform.errors import AaaError


def _scene(seed: int = 3, size: tuple[int, int] = (160, 120)) -> np.ndarray:
    """A textured test picture: smooth gradients plus blocks, so SSIM and alignment have structure."""
    rng = np.random.default_rng(seed)
    width, height = size
    y, x = np.mgrid[0:height, 0:width]
    image = np.stack([x / width, y / height, 0.5 + 0.5 * np.sin(x / 7.0) * np.cos(y / 9.0)], axis=2)
    for _ in range(12):
        x0, y0 = rng.integers(0, width - 20), rng.integers(0, height - 20)
        image[y0 : y0 + 18, x0 : x0 + 18] = rng.random(3)
    return (np.clip(image, 0, 1) * 255).astype(np.uint8)


def _save(array: np.ndarray, path: Path) -> Path:
    Image.fromarray(array).save(path)
    return path


def test_identical_images_match_perfectly(tmp_path: Path) -> None:
    picture = _save(_scene(), tmp_path / "a.png")
    report = compare.compare(picture, picture, tmp_path / "out", threshold=0.99)
    assert report["ssim"] == pytest.approx(1.0)
    assert report["mean_abs_error"] == 0.0
    assert report["passed"] is True
    assert json.loads((tmp_path / "out" / "report.json").read_text(encoding="utf-8"))["ssim"] == report["ssim"]
    assert report["psnr_db"] is None
    json.dumps(report, allow_nan=False)  # what a strict JSON reader (jq, JavaScript) accepts
    assert Path(report["heatmap"]).is_file() and Path(report["side_by_side"]).is_file()


def test_flip_scores_what_a_viewer_sees(tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    # NVIDIA FLIP: 0 for the same picture, near 0 for a change below what the eye sees (1/255 dither), and a large
    # score for the change baselines exist to catch (the whole frame one stop darker). Its map is written too.
    before = _scene()
    noise = np.random.default_rng(1).integers(-1, 2, before.shape)
    dither = np.clip(before.astype(int) + noise, 0, 255).astype(np.uint8)
    linear = (before / 255.0) ** 2.2
    stop_darker = ((linear / 2.0) ** (1 / 2.2) * 255.0 + 0.5).astype(np.uint8)
    a = _save(before, tmp_path / "a.png")
    same = compare.compare(a, a, tmp_path / "same")
    unseen = compare.compare(a, _save(dither, tmp_path / "d.png"), tmp_path / "dither")
    darker = compare.compare(a, _save(stop_darker, tmp_path / "s.png"), tmp_path / "stop")
    # FLIP's native code writes nothing to stdout (the CLI's JSON goes there), checked at the file descriptor.
    assert capfd.readouterr().out == ""
    print("FLIP same, dither, one stop darker:", same["flip"], unseen["flip"], darker["flip"], darker["flip_p99"])
    # The scale COMMANDS.md quotes.
    assert same["flip"] == 0.0 and darker["flip_ppd"] == pytest.approx(67.02)
    assert unseen["flip"] == pytest.approx(0.014, abs=0.004)
    assert darker["flip"] == pytest.approx(0.63, abs=0.03) and darker["flip_p99"] >= darker["flip"]
    assert Path(darker["flip_heatmap"]).is_file()


def test_lpips_ranks_lost_detail_above_an_unseen_change(tmp_path: Path) -> None:
    # LPIPS (the `perceptual` extra): 0 for the same picture, near 0 for a 1/255 dither, clearly more for the same
    # picture blurred (detail lost: what texture streaming or a low LOD does).
    pytest.importorskip("lpips")
    from PIL import ImageFilter

    before = _scene(size=(256, 192))
    noise = np.random.default_rng(1).integers(-1, 2, before.shape)
    dither = np.clip(before.astype(int) + noise, 0, 255).astype(np.uint8)
    blurred = np.asarray(Image.fromarray(before).filter(ImageFilter.GaussianBlur(2)))
    a = _save(before, tmp_path / "a.png")
    same = compare.compare(a, a, tmp_path / "same")["lpips"]
    unseen = compare.compare(a, _save(dither, tmp_path / "d.png"), tmp_path / "dither")["lpips"]
    soft = compare.compare(a, _save(blurred, tmp_path / "b.png"), tmp_path / "blur")["lpips"]
    print("LPIPS same, dither, blur:", same, unseen, soft)
    assert same == pytest.approx(0.0, abs=1e-4)
    assert unseen < 0.02 and soft > 5 * unseen and soft > 0.05


POOL_BASELINES = Path(__file__).parents[1] / "game" / "baselines" / "slices__pool__pool"


def test_dinov2_ranks_a_missing_object_below_an_exposure_change_where_ssim_does_the_opposite(tmp_path: Path) -> None:
    # DINOv2 (the `perceptual` extra) scores content: on a real pool view, one stop darker keeps it near 1 while
    # SSIM falls far, and a grey box over 1/16 of the frame (an object gone) costs it more, while SSIM barely moves.
    pytest.importorskip("timm")
    profile = POOL_BASELINES / "forward-plus-on-nvidia-geforce-rtx-3080-medium-1280x720"
    view = profile / "view_2_sunlight.png"
    if not view.is_file():
        pytest.skip(f"no approved pool baseline at {view}")
    before = np.asarray(Image.open(view).convert("RGB"))
    darker = (before.astype(np.float64) * 0.5).round().astype(np.uint8)
    boxed = before.copy()
    height, width = boxed.shape[:2]
    boxed[height // 3 : height // 3 + height // 4, width // 3 : width // 3 + width // 4] = 128
    other = profile / "view_5_reflections.png"  # same profile, so the same 1280x720 size
    a = _save(before, tmp_path / "a.png")
    runs = {
        name: compare.compare(a, _save(image, tmp_path / f"{name}.png"), tmp_path / name)
        for name, image in (("same", before), ("darker", darker), ("boxed", boxed))
    }
    runs["other view"] = compare.compare(a, other, tmp_path / "other", align=False)
    for name, run in runs.items():
        print("DINOV2", name, run["dinov2"], "SSIM", run["ssim"])
    assert runs["same"]["dinov2"] == pytest.approx(1.0, abs=1e-4)
    assert runs["darker"]["dinov2"] > runs["boxed"]["dinov2"] > runs["other view"]["dinov2"]
    assert runs["darker"]["ssim"] < runs["boxed"]["ssim"], "SSIM ranks them the other way round"


def test_dinov2_is_none_without_the_extra(monkeypatch: pytest.MonkeyPatch) -> None:
    import builtins

    real_import = builtins.__import__

    def no_timm(name: str, *args: object, **kwargs: object) -> object:
        if name in ("timm", "torch"):
            raise ImportError(name, name=name)
        return real_import(name, *args, **kwargs)  # type: ignore[arg-type]

    monkeypatch.setattr(builtins, "__import__", no_timm)
    picture = _scene().astype(np.float64) / 255.0
    assert compare.dinov2_similarity(picture, picture) is None


def test_lpips_is_skipped_for_a_masked_compare(tmp_path: Path) -> None:
    # LPIPS scores the whole frame, so a masked compare reports None rather than a number for other pixels.
    picture = _save(_scene(), tmp_path / "a.png")
    mask = np.zeros(_scene().shape[:2], dtype=np.uint8)
    mask[10:40, 10:40] = 255
    Image.fromarray(mask).save(tmp_path / "mask.png")
    masked = compare.compare(picture, picture, tmp_path / "out", mask=tmp_path / "mask.png")
    assert masked["lpips"] is None and masked["dinov2"] is None


def test_lpips_is_none_without_the_extra(monkeypatch: pytest.MonkeyPatch) -> None:
    import builtins

    real_import = builtins.__import__

    def no_torch(name: str, *args: object, **kwargs: object) -> object:
        if name in ("lpips", "torch"):
            raise ImportError(name)
        return real_import(name, *args, **kwargs)  # type: ignore[arg-type]

    monkeypatch.setattr(builtins, "__import__", no_torch)
    picture = _scene().astype(np.float64) / 255.0
    assert compare.lpips_distance(picture, picture) is None


def test_a_changed_region_fails_and_is_named_as_the_worst_tile(tmp_path: Path) -> None:
    before = _scene()
    after = before.copy()
    after[0:30, 0:40] = 255 - after[0:30, 0:40]  # the top-left 2 x 2 tiles (tiles are 20 x 15 px here)
    report = compare.compare(
        _save(before, tmp_path / "a.png"), _save(after, tmp_path / "b.png"), tmp_path / "out", threshold=0.99
    )
    assert report["passed"] is False
    x, y, _, _ = report["worst_tiles"][0]["box_xywh"]
    assert x < 40 and y < 30


def test_mask_ignores_the_excluded_area(tmp_path: Path) -> None:
    before = _scene()
    after = before.copy()
    after[0:30, 0:40] = 0
    mask = np.full(before.shape, 255, dtype=np.uint8)
    mask[0:40, 0:50] = 0
    report = compare.compare(
        _save(before, tmp_path / "a.png"),
        _save(after, tmp_path / "b.png"),
        tmp_path / "out",
        mask=_save(mask, tmp_path / "m.png"),
    )
    assert report["mean_abs_error"] < 0.01
    assert report["flip"] < 0.01, "the masked-out change is not in the FLIP score either"


def test_alignment_recovers_a_small_camera_shift(tmp_path: Path) -> None:
    before = _scene()
    after = np.roll(before, (3, -4), axis=(0, 1))
    plain = compare.compare(_save(before, tmp_path / "a.png"), _save(after, tmp_path / "b.png"), tmp_path / "o1")
    aligned = compare.compare(tmp_path / "a.png", tmp_path / "b.png", tmp_path / "o2", align=True)
    assert aligned["ssim"] > plain["ssim"] + 0.1
    assert [abs(round(v)) for v in aligned["alignment_shift_px"]] == [3, 4]


def test_look_mode_ranks_a_darker_render_and_says_what_to_do(tmp_path: Path) -> None:
    photo = _scene()
    render = (photo * 0.45).astype(np.uint8)
    report = compare.compare(
        _save(photo, tmp_path / "photo.png"),
        _save(render, tmp_path / "render.png"),
        tmp_path / "out",
        mode="look",
        threshold=1.0,
    )
    names = [gap["metric"] for gap in report["gaps"][:3]]
    assert "brightness" in names or "highlights" in names
    brightness = next(gap for gap in report["gaps"] if gap["metric"] == "brightness")
    assert brightness["delta"] < 0 and "darker" in brightness["advice"]
    assert report["passed"] is False
    assert report["work_on_next"]


def test_look_mode_of_the_same_image_has_no_gaps(tmp_path: Path) -> None:
    picture = _save(_scene(), tmp_path / "a.png")
    report = compare.compare(picture, picture, tmp_path / "out", mode="look")
    assert report["worst_gap"] == 0.0 and report["work_on_next"] == []


def test_different_sizes_are_resized_to_the_reference(tmp_path: Path) -> None:
    big = _save(_scene(size=(320, 240)), tmp_path / "big.png")
    small = _save(_scene(size=(160, 120)), tmp_path / "small.png")
    assert compare.compare(small, big, tmp_path / "out")["size"] == [160, 120]


def test_errors_are_reported_with_codes(tmp_path: Path) -> None:
    picture = _save(_scene(), tmp_path / "a.png")
    with pytest.raises(AaaError) as missing:
        compare.compare(picture, tmp_path / "nope.png", tmp_path / "out")
    assert missing.value.code == "no_image"
    with pytest.raises(AaaError) as mode:
        compare.compare(picture, picture, tmp_path / "out", mode="vibes")
    assert mode.value.code == "bad_mode"
    black = _save(np.zeros((120, 160, 3), dtype=np.uint8), tmp_path / "black.png")
    with pytest.raises(AaaError) as empty:
        compare.compare(picture, picture, tmp_path / "out", mask=black)
    assert empty.value.code == "empty_mask"


def test_a_different_viewpoint_is_flagged_for_alignment_review(tmp_path: Path) -> None:
    picture = _scene(seed=3)
    recoloured = picture.copy()
    recoloured[..., 0] = 255 - recoloured[..., 0]
    other_view = np.ascontiguousarray(picture[::-1, ::-1])
    same = compare.compare(_save(picture, tmp_path / "a.png"), _save(recoloured, tmp_path / "b.png"), tmp_path / "o1")
    moved = compare.compare(tmp_path / "a.png", _save(other_view, tmp_path / "c.png"), tmp_path / "o2")
    assert same["alignment_review"] is False  # a colour change is a scene defect, not a camera problem
    assert moved["alignment_review"] is True


def test_tiny_images_are_refused_with_a_code(tmp_path: Path) -> None:
    tiny = _save(np.zeros((5, 5, 3), dtype=np.uint8), tmp_path / "tiny.png")
    with pytest.raises(AaaError) as error:
        compare.compare(tiny, tiny, tmp_path / "out")
    assert error.value.code == "image_too_small"


def _shadowed(picture: np.ndarray) -> np.ndarray:
    """The picture lit by a sun through a window: hard-edged diagonal shadow bars (mullions) across it."""
    height, width = picture.shape[:2]
    y, x = np.mgrid[0:height, 0:width]
    bars = (x + y) % 42 < 9
    return (picture * np.where(bars, 0.5, 1.0)[..., None]).astype(np.uint8)


def test_the_edge_agreement_band_tells_light_from_camera(tmp_path: Path) -> None:
    """The same view with its sun switched off (shadow edges gone, darker) is a scene change, judged by SSIM;
    a small pan is a camera problem, sent to review. These pin MIN_EDGE_AGREEMENT's band from both sides."""
    picture = _scene(seed=5, size=(320, 180))
    sunlit = _save(_shadowed(picture), tmp_path / "sunlit.png")
    sun_off = _save((picture * 0.55).astype(np.uint8), tmp_path / "off.png")
    panned = _save(np.ascontiguousarray(np.roll(_shadowed(picture), 13, axis=1)), tmp_path / "pan.png")
    light = compare.compare(sunlit, sun_off, tmp_path / "o1", threshold=0.95)
    camera = compare.compare(sunlit, panned, tmp_path / "o2", threshold=0.95)
    assert light["alignment_review"] is False and light["verdict"] == "fail", light["edge_agreement"]
    assert light["edge_agreement"] >= compare.MIN_EDGE_AGREEMENT
    assert camera["alignment_review"] is True and camera["edge_agreement"] < compare.MIN_EDGE_AGREEMENT
