"""Approved baselines on hand-made runs: approve, check (pass, fail, new), profiles, refusals."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import cli, process
from aaa_platform.baselines import BaselineStore, profile
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot

CAMERA = {"position": [0, 1, 2], "rotation_degrees": [0, 90, 0], "fov": 68}
RUN = {
    "scene": "res://slices/pool/pool.tscn",
    "renderer": "forward_plus on llvmpipe (LLVM 19.1.1, 256 bits)",
    "quality": "medium",
    "resolution": [160, 90],
    "revision": "abc123",
}


def make_run(settings: Settings, run_id: str, frames: dict[str, np.ndarray], errors: int = 0, **run: Any) -> str:
    folder = settings.artifacts / "runs" / run_id
    folder.mkdir(parents=True, exist_ok=True)
    shots = []
    for view, pixels in frames.items():
        path = folder / "shots" / f"{view}.png"
        path.parent.mkdir(parents=True, exist_ok=True)
        Image.fromarray(pixels).save(path)
        path.with_suffix(".json").write_text(json.dumps({"camera": CAMERA}), encoding="utf-8")
        shots.append({"view": view, "path": str(path)})
    result = {
        "status": "pass",
        "run": {**RUN, "run_id": run_id, **run},
        "steps": [{"step": "shots", "ok": True, "shots": shots}],
        "log": {"error_count": errors},
    }
    (folder / "result.json").write_text(json.dumps(result), encoding="utf-8")
    return run_id


def picture(seed: int = 1, lamp: bool = False) -> np.ndarray:
    pixels = (np.random.default_rng(seed).random((90, 160, 3)) * 140).astype(np.uint8)
    if lamp:
        pixels[10:60, 30:110] = 250
    return pixels


@pytest.fixture
def store(settings: Settings, tmp_path: Path) -> BaselineStore:
    baselines = BaselineStore(settings)
    baselines.root = tmp_path / "baselines"
    return baselines


def test_approved_frames_pass_and_a_changed_frame_fails(settings: Settings, store: BaselineStore) -> None:
    first = make_run(settings, "run-a", {"hall": picture(), "door": picture(2)})
    approved = store.approve(first, note="looked at both")
    assert approved["approved"] == ["door", "hall"] and (store.root / ".gdignore").is_file()
    record = json.loads((Path(approved["folder"]) / "hall.json").read_text(encoding="utf-8"))
    assert record["run_id"] == "run-a" and record["note"] == "looked at both" and record["camera"]

    same = store.check(make_run(settings, "run-b", {"hall": picture(), "door": picture(2)}))
    assert same["status"] == "pass" and all(v["ssim"] == 1.0 and v["flip"] == 0.0 for v in same["views"])

    changed = store.check(make_run(settings, "run-c", {"hall": picture(lamp=True), "door": picture(2)}))
    assert changed["status"] == "fail"
    hall = next(v for v in changed["views"] if v["view"] == "hall")
    assert hall["status"] == "fail" and Path(hall["side_by_side"]).is_file()
    assert hall["flip"] > 0.0 and Path(hall["flip_heatmap"]).is_file()
    assert "hall: fail" in Path(changed["review"]).read_text(encoding="utf-8")
    assert f"FLIP {hall['flip']}" in Path(changed["review"]).read_text(encoding="utf-8")
    try:
        import lpips  # noqa: F401

        assert isinstance(hall["lpips"], float) and hall["lpips"] > 0  # the `perceptual` extra is installed
    except ImportError:
        assert hall["lpips"] is None
    try:
        import timm  # noqa: F401

        assert isinstance(hall["dinov2"], float) and hall["dinov2"] < 0.99999  # rounded to 5 places
    except ImportError:
        assert hall["dinov2"] is None


def test_a_new_view_needs_review_and_other_profiles_are_kept_apart(settings: Settings, store: BaselineStore) -> None:
    store.approve(make_run(settings, "run-a", {"hall": picture()}))
    grown = store.check(make_run(settings, "run-b", {"hall": picture(), "pool": picture(3)}))
    assert grown["status"] == "review" and {v["view"]: v["status"] for v in grown["views"]}["pool"] == "new"

    other = store.check(make_run(settings, "run-c", {"hall": picture()}, quality="high"))
    assert other["status"] == "review" and other["profile"] != grown["profile"]  # nothing approved for "high"
    assert len(store.entries()["baselines"]) == 1


def test_a_moved_camera_is_sent_to_review(settings: Settings, store: BaselineStore) -> None:
    store.approve(make_run(settings, "run-a", {"hall": picture()}))
    run_id = make_run(settings, "run-b", {"hall": picture()})
    shot = settings.artifacts / "runs" / run_id / "shots" / "hall.json"
    shot.write_text(json.dumps({"camera": {**CAMERA, "fov": 75}}), encoding="utf-8")
    checked = store.check(run_id)
    assert checked["status"] == "review" and checked["views"][0]["camera_moved"]


def test_runs_with_errors_or_without_shots_are_refused(settings: Settings, store: BaselineStore) -> None:
    for run_id, frames, errors, code in (
        ("broken", {"hall": picture()}, 2, "run_has_errors"),
        ("blind", {}, 0, "no_shots"),
    ):
        make_run(settings, run_id, frames, errors)
        with pytest.raises(AaaError) as error:
            store.approve(run_id)
        assert error.value.code == code
    with pytest.raises(AaaError) as error:
        store.check("../escape")
    assert error.value.code == "bad_run"


def test_profile_names_renderer_gpu_quality_and_size() -> None:
    assert profile(RUN) == "forward-plus-on-llvmpipe-medium-160x90"
    newer_driver = {**RUN, "renderer": "forward_plus on llvmpipe (LLVM 20.1.0, 256 bits)"}
    assert profile(newer_driver) == profile(RUN)  # a driver update keeps its baselines


def test_a_stretching_project_keeps_its_sizes_apart(settings: Settings, store: BaselineStore) -> None:
    """There "resolution" is the project's base size whatever size the run asked for."""
    store.approve(make_run(settings, "run-a", {"hall": picture()}, render_size=[160, 90]))
    larger = picture().repeat(2, axis=0).repeat(2, axis=1)
    checked = store.check(make_run(settings, "run-b", {"hall": larger}, render_size=[320, 180]))
    assert checked["profile"].endswith("-320x180")
    assert checked["views"][0]["status"] == "new", "a frame of another size is not compared"


def test_a_driver_update_is_compared_and_reported(settings: Settings, store: BaselineStore) -> None:
    store.approve(make_run(settings, "run-a", {"hall": picture()}))
    renderer = "forward_plus on llvmpipe (LLVM 20.1.0, 256 bits)"
    checked = store.check(make_run(settings, "run-b", {"hall": picture()}, renderer=renderer))
    assert checked["status"] == "pass" and checked["environment_changed"] == ["renderer"]


def test_cli_baseline_exit_codes(settings: Settings, capsys: pytest.CaptureFixture[str]) -> None:
    make_run(settings, "run-a", {"hall": picture()})
    # Unapproved view: the check runs but needs review, so the CLI exits 1.
    assert cli.main(["baseline", "check", "--run", "run-a"]) == 1
    assert json.loads(capsys.readouterr().out)["status"] == "review"
    assert cli.main(["baseline", "check", "--run", "nope"]) == 2


POOL_VIEW = (
    Path(__file__).parents[1]
    / "game/baselines/slices__pool__pool/forward-plus-on-nvidia-geforce-rtx-3080-medium-1280x720/view_2_sunlight.png"
)


def test_the_verdict_can_be_made_on_dinov2_instead_of_ssim(settings: Settings, store: BaselineStore) -> None:
    # A real pool view one stop darker fails on SSIM (0.72) but passes on DINOv2 (0.997: the same content), and the
    # same view with an object boxed out fails on both (DINOv2 0.964) though SSIM barely moves.
    pytest.importorskip("timm")
    if not POOL_VIEW.is_file():
        pytest.skip(f"no approved pool baseline at {POOL_VIEW}")
    before = np.asarray(Image.open(POOL_VIEW).convert("RGB"))
    darker = (before.astype(np.float64) * 0.5).round().astype(np.uint8)
    boxed = before.copy()
    height, width = boxed.shape[:2]
    boxed[height // 3 : height // 3 + height // 4, width // 3 : width // 3 + width // 4] = 128
    store.approve(make_run(settings, "pool-a", {"hall": before}))
    dark_run = make_run(settings, "pool-dark", {"hall": darker})
    box_run = make_run(settings, "pool-box", {"hall": boxed})

    assert store.check(dark_run)["status"] == "fail", "SSIM, the default, fails a lighting change"
    try:
        on_content = store.check(dark_run, metric="dinov2")
    except AaaError as error:
        if error.code == "missing_extra":  # timm is installed but the weights could not be fetched (offline)
            pytest.skip(str(error))
        raise
    assert on_content["status"] == "pass" and on_content["metric"] == "dinov2" and on_content["threshold"] == 0.99
    assert "verdict on DINOV2, threshold 0.99" in Path(on_content["review"]).read_text(encoding="utf-8")
    assert store.check(box_run, metric="dinov2")["status"] == "fail", "a missing object still fails"


def test_difference_metrics_pass_below_the_threshold(settings: Settings, store: BaselineStore) -> None:
    store.approve(make_run(settings, "flip-a", {"hall": picture()}))
    changed = make_run(settings, "flip-b", {"hall": picture(lamp=True)})
    flip = next(v for v in store.check(changed)["views"])["flip"]
    assert store.check(changed, threshold=flip + 0.01, metric="flip")["status"] == "pass", "lower is better"
    assert store.check(changed, threshold=flip - 0.01, metric="flip")["status"] == "fail"
    with pytest.raises(AaaError, match="metric must be one of"):
        store.check(changed, metric="psnr")


def test_flip_and_lpips_have_measured_default_thresholds(settings: Settings, store: BaselineStore) -> None:
    # The defaults sit between the pool's run-to-run noise and a one-stop lighting change (see VERDICT_METRICS).
    # Here: a real pool view with a 1/255 dither (no visible change) passes on both without a threshold, and the
    # same view one stop darker fails on both.
    if not POOL_VIEW.is_file():
        pytest.skip(f"no approved pool baseline at {POOL_VIEW}")
    before = np.asarray(Image.open(POOL_VIEW).convert("RGB"))
    dither = np.random.default_rng(7).integers(-1, 2, before.shape)
    dithered = np.clip(before.astype(np.int16) + dither, 0, 255).astype(np.uint8)
    darker = (before.astype(np.float64) * 0.5).round().astype(np.uint8)
    store.approve(make_run(settings, "pool-a", {"hall": before}))
    same_run = make_run(settings, "pool-dither", {"hall": dithered})
    dark_run = make_run(settings, "pool-dark", {"hall": darker})

    on_flip = store.check(same_run, metric="flip")
    assert on_flip["status"] == "pass" and on_flip["threshold"] == 0.05, on_flip["views"][0]["flip"]
    assert "verdict on FLIP, threshold 0.05" in Path(on_flip["review"]).read_text(encoding="utf-8")
    assert store.check(dark_run, metric="flip")["status"] == "fail"
    assert cli.main(["baseline", "check", "--run", dark_run, "--metric", "flip"]) == 1, "a verdict, not a usage error"
    if on_flip["views"][0]["lpips"] is None:  # the `perceptual` extra is not installed, or its weights are offline
        with pytest.raises(AaaError, match="lpips is not available"):
            store.check(same_run, metric="lpips")
        pytest.skip("FLIP default checked; LPIPS default not checked: the perceptual extra is not available")
    on_lpips = store.check(same_run, metric="lpips")
    assert on_lpips["status"] == "pass" and on_lpips["threshold"] == 0.013, on_lpips["views"][0]["lpips"]
    assert store.check(dark_run, metric="lpips")["status"] == "fail"


def test_a_run_that_lost_an_approved_view_does_not_pass(settings: Settings, store: BaselineStore) -> None:
    make_run(settings, "run-a", {"hall": picture(1), "pool": picture(2)})
    store.approve("run-a")
    make_run(settings, "run-b", {"hall": picture(1)})
    report = store.check("run-b")
    assert report["baselines_without_shot"] == ["pool"]
    assert report["status"] == "review", "the missing view was never compared, so the run cannot pass"


def test_a_run_that_failed_neither_passes_nor_becomes_a_baseline(settings: Settings, store: BaselineStore) -> None:
    """Its frames can match all the same: an autoload's error before the harness listens, a crash on quit."""
    store.approve(make_run(settings, "run-a", {"hall": picture()}))
    folder = settings.artifacts / "runs" / make_run(settings, "run-b", {"hall": picture()})
    output = "ERROR: no save folder\nHARNESS READY run=run-b\n"
    assert Godot(settings)._result(folder, process.Completed(0, output, 1.0))["status"] == "fail"
    checked = store.check("run-b")
    assert checked["views"][0]["status"] == "pass" and checked["run_failed"]
    assert checked["status"] == "fail"
    assert "The run itself failed" in Path(checked["review"]).read_text(encoding="utf-8")
    with pytest.raises(AaaError) as error:
        store.approve("run-b")
    assert error.value.code == "run_has_errors"
