"""End-to-end checks against the real tools. Each is marked with what it needs and skipped without it."""

from __future__ import annotations

import filecmp
import itertools
import json
import math
import time
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]


@pytest.mark.blender
def test_kit_export_is_byte_identical_for_a_seed(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    first = platform.export_kit(str(ROOT / "blender/pool_kit.py"), str(tmp_path / "a"), seed=7)
    second = platform.export_kit(str(ROOT / "blender/pool_kit.py"), str(tmp_path / "b"), seed=7)
    assert len(first["files"]) == 35 and first["files"] == second["files"]
    _, mismatch, errors = filecmp.cmpfiles(tmp_path / "a", tmp_path / "b", first["files"], shallow=False)
    assert mismatch == [] and errors == []


@pytest.mark.blender
def test_a_failing_blender_script_is_reported(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("AAA_ALLOW_ANY_SCRIPT", "1")
    script = tmp_path / "broken.py"
    script.write_text("raise RuntimeError('broken on purpose')\n", encoding="utf-8")
    with pytest.raises(AaaError) as error:
        Platform(Settings.load()).blender_script(str(script))
    assert error.value.code == "blender_script_failed"


@pytest.mark.godot
def test_scene_tool_reads_and_refuses_a_bad_batch(settings: Settings) -> None:
    platform = Platform(settings)
    tree = platform.edit_scene("res://slices/pool/pool.tscn", [{"op": "tree", "depth": 1}], save=False)
    names = {child["name"] for child in tree["results"][0]["tree"]["children"]}
    assert {"Lighting", "LightmapGI", "Player", "Views", "walkthrough"} <= names
    with pytest.raises(AaaError) as error:
        platform.edit_scene(
            "res://slices/pool/pool.tscn",
            [
                {"op": "set", "node": "Player", "property": "walk_speed", "value": 3.0},
                {"op": "delete_node", "node": "Nope"},
            ],
            save=True,
        )
    assert error.value.details.get("op_index") == 1


@pytest.mark.godot
def test_headless_playtest_walks_the_route_and_blocks_shots(settings: Settings) -> None:
    report = Platform(settings).playtest(shots=True, route="", smoke_seconds=2, headless=True)
    steps = {step["step"]: step for step in report["steps"]}
    assert steps["route"]["ok"], steps["route"].get("reason")
    assert steps["smoke"]["ok"]
    assert steps["shots"]["status"] == "blocked"  # headless can never pass a visual step
    assert report["status"] == "fail"


@pytest.mark.godot
@pytest.mark.render
def test_live_run_captures_and_moves(settings: Settings) -> None:
    platform = Platform(settings)
    started = platform.runs.start(resolution=(640, 360))
    run_id = started["run_id"]
    try:
        views = platform.runs.request(run_id, {"op": "views"})["views"]
        assert len(views) == 7
        shot = platform.runs.request(run_id, {"op": "capture", "view": views[0], "path": "live/v.png"})
        assert Path(shot["path"]).is_file() and shot["width"] == 640
        state = platform.runs.request(run_id, {"op": "place", "position": [0.0, 0.1, -4.5], "yaw_degrees": 90})
        assert abs(state["player"]["position"][0]) < 0.2
        with pytest.raises(AaaError) as error:
            platform.runs.request(run_id, {"op": "input", "action": "no_such_action"})
        assert error.value.code == "unknown_action"
    finally:
        stopped = platform.runs.stop(run_id)
    assert stopped["processes_left"] is False


@pytest.mark.godot
@pytest.mark.render
def test_the_lighting_ab_takes_the_bake_away_at_one_exposure_and_puts_it_back(settings: Settings) -> None:
    # Afterlight's sky-only vs baked A/B: what the bake adds, with exposure held so only the bake differs.
    import numpy as np
    from PIL import Image

    platform = Platform(settings)
    run_id = platform.runs.start(resolution=(640, 360))["run_id"]

    def frame(name: str) -> np.ndarray:
        shot = platform.runs.request(run_id, {"op": "capture", "view": "view_2_sunlight", "path": f"ab/{name}.png"})
        print("lighting A/B frame:", shot["path"])
        # Every capture carries the pool's AaaAutoExposure readout of the saved frame.
        assert len(shot["exposure"]) == 1 and shot["exposure"][0]["key"] == pytest.approx(-5.55), shot["exposure"]
        return np.asarray(Image.open(shot["path"]).convert("L"), dtype=np.float64)

    def exposure() -> dict:
        effects = platform.runs.request(run_id, {"op": "exposure"})["effects"]
        assert len(effects) == 1 and effects[0]["served"], effects
        return effects[0]

    try:
        # Holding starts with the first lighting call, at the exposure of that moment: switch to "baked" first, so
        # every frame of the A/B is taken at that one exposure.
        first = platform.runs.request(run_id, {"op": "lighting", "mode": "baked"})
        baked = frame("baked")
        before = exposure()
        sky = platform.runs.request(run_id, {"op": "lighting", "mode": "sky_only"})
        sky_only = frame("sky_only")
        during = exposure()
        back = platform.runs.request(run_id, {"op": "lighting", "mode": "baked"})
        baked_again = frame("baked_again")
        with pytest.raises(AaaError) as error:
            platform.runs.request(run_id, {"op": "lighting", "mode": "dark"})
    finally:
        platform.runs.stop(run_id)
    print("lighting A/B mean:", baked.mean(), sky_only.mean(), baked_again.mean(), sky)
    print("lighting A/B exposure:", before, during)
    assert sky["lighting"] == "sky_only" and sky["lightmaps"] == 1 and back["lighting"] == "baked"
    assert sky["probes_refreshed"] == 3, "the pool's three probes saw the bake: they are rendered again"
    # The pool's AaaAutoExposure is held at the baked frame's exposure, though the meter sees the sky-only light
    # change: without the hold it would re-expose the sky-only frame and hide part of the difference.
    assert first["auto_exposure_held"] == 1 and sky["auto_exposure_held"] == 1, "the pool's one AaaAutoExposure"
    assert sky["tonemap_exposure"] == back["tonemap_exposure"]
    assert during["serial"] > before["serial"]
    assert during["hold"] and during["exposure_stops"] == pytest.approx(before["exposure_stops"], abs=1e-4)
    assert abs(during["metered_log2"] - before["metered_log2"]) > 0.25, (before, during)
    # Which way depends on the scene: in the pool the unoccluded sky fill is brighter (mean 113 vs 75 of 255) and
    # flatter than the bake (2026-12-21), so only the size of the change is asserted.
    assert np.abs(sky_only - baked).mean() > 0.2 * baked.mean(), "the bake is a large part of the picture"
    assert abs(baked_again.mean() - baked.mean()) < 0.01 * baked.mean(), "the bake comes back as it was"
    assert error.value.code == "bad_mode"


@pytest.mark.godot
@pytest.mark.render
def test_a_4k_run_renders_and_captures_4k_on_any_screen(settings: Settings) -> None:
    # A window taller than the screen is shrunk to fit: on a 2560x1440 screen a 3840x2160 run came up 3840x1421 and
    # captured that (2026-12-21). The harness now renders at the size asked and scales it into the window.
    platform = Platform(settings)
    run_id = platform.runs.start(resolution=(3840, 2160))["run_id"]
    try:
        shot = platform.runs.request(run_id, {"op": "capture", "view": "view_2_sunlight", "path": "k4/v2.png"})
        run = platform.runs.request(run_id, {"op": "status"})
    finally:
        platform.runs.stop(run_id)
    print("4K run:", run.get("window_size"), run.get("render_size"))
    assert (shot["width"], shot["height"]) == (3840, 2160)
    assert run["render_size"] == [3840, 2160]


@pytest.mark.godot
@pytest.mark.render
def test_the_mouse_turns_the_same_at_4k_in_a_smaller_window(settings: Settings) -> None:
    # A render scaled into a smaller window scales mouse `relative` (4K in a 1421 px window: 1.52x), so the same mouse
    # move turned the player 1.52x further at 4K (2026-12-21). Look reads screen_relative. This replaced a route-time
    # comparison, which also depends on the frame rate (it flaked once under load, review on PR 25).
    def turn(resolution: tuple[int, int]) -> float:
        platform = Platform(settings)
        run_id = platform.runs.start(resolution=resolution)["run_id"]
        try:
            before = platform.runs.request(run_id, {"op": "look", "yaw_degrees": 0, "pitch_degrees": 0})
            platform.runs.request(run_id, {"op": "device", "device": "mouse_motion", "x": -200, "y": 0})
            after = platform.runs.request(run_id, {"op": "state"})
        finally:
            platform.runs.stop(run_id)
        return math.remainder(float(after["player"]["yaw_degrees"]) - float(before["player"]["yaw_degrees"]), 360.0)

    small, large = turn((1280, 720)), turn((3840, 2160))
    print("degrees turned 720p, 4K:", small, large)
    assert abs(small) > 1.0
    assert abs(small - large) < 0.01


@pytest.mark.godot
def test_the_pool_stained_glass_lights_the_basin_and_goes_out_with_the_sun(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(headless=True)["run_id"]
    try:
        # The lights are placed a physics frame after the scene is ready: ask until they are there.
        for _ in range(50):
            glass = platform.runs.request(run_id, {"op": "state"})["stained_glass"]["StainedGlass"]
            if glass["ready"]:
                break
            time.sleep(0.1)
        # No sun, no coloured light (review on PR 28).
        platform.runs.request(run_id, {"op": "set", "node": "Lighting/Sun", "property": "visible", "value": "false"})
        sunless = platform.runs.request(run_id, {"op": "state"})["stained_glass"]["StainedGlass"]
    finally:
        platform.runs.stop(run_id)
    print("stained glass:", glass, "without the sun:", sunless["lit"])
    assert glass["ready"] and glass["lit"] and not sunless["lit"]
    assert glass["windows"] == glass["sun_blockers"] > 1 and glass["glass_surfaces"] >= glass["windows"]
    # Soft light (owner, 2026-12-21: "too sharp on the ground, no diffused at all"): several lights over the spread.
    assert glass["lights"] == 7 and glass["scatter_degrees"] > 0
    # Through the sun-side windows along the late sun (toward -z): the middle window's light lands in the basin.
    assert -3.1 < glass["landing"][2] < 3.1


@pytest.mark.godot
@pytest.mark.render
def test_the_stained_glass_window_reads_as_coloured_glass(settings: Settings) -> None:
    import numpy as np
    from PIL import Image

    platform = Platform(settings)
    run_id = platform.runs.start(resolution=(640, 360))["run_id"]
    try:
        shot = platform.runs.request(
            run_id,
            {
                "op": "capture_at",
                "position": [-3, 1.7, 1.5],
                "rotation_degrees": [12, 180, 0],
                "fov": 70,
                "path": "glass/window.png",
            },
        )
    finally:
        platform.runs.stop(run_id)
    hsv = np.asarray(Image.open(shot["path"]).convert("HSV"), dtype=np.float64)
    # The stained window fills the middle of this frame. Clear panes there take the room's warm haze (orange), so
    # saturation alone cannot tell them apart; blue and green glass can: 6.7% of these pixels, 0% when clear
    # (2026-12-21).
    glass = hsv[40:260, 285:355]
    cool = ((glass[..., 0] > 64) & (glass[..., 0] < 200) & (glass[..., 1] > 40)).mean()
    print("cool glass share:", cool)
    assert cool > 0.03


@pytest.mark.godot
def test_scene_tool_builds_vectors_from_arrays_and_refuses_bad_values(settings: Settings) -> None:
    platform = Platform(settings)
    scene = "res://slices/pool/pool.tscn"
    moved = platform.edit_scene(
        scene, [{"op": "set", "node": "Spawn", "property": "position", "value": [1, 2, 3]}], save=False
    )
    assert moved["results"][0]["value"] == "Vector3(1, 2, 3)"
    for bad in ([1, 2], "res://no/such.tres"):
        with pytest.raises(AaaError):
            platform.edit_scene(
                scene,
                [
                    {
                        "op": "set",
                        "node": "Spawn",
                        "property": "position" if isinstance(bad, list) else "script",
                        "value": bad,
                    }
                ],
                save=False,
            )


@pytest.mark.godot
def test_a_bad_root_type_fails_fast(settings: Settings) -> None:
    with pytest.raises(AaaError) as error:
        Platform(settings).edit_scene("res://.aaa_never/x.tscn", [], save=False, create=True, root_type="Node3d")
    assert error.value.code == "bad_root_type"


@pytest.mark.godot
def test_a_live_set_loads_a_resource_instead_of_clearing_it(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(headless=True)["run_id"]
    try:
        node = "Corridor/wall_solid_2x4_009/pool_wall_solid_2x4"
        platform.runs.request(
            run_id,
            {"op": "set", "node": node, "property": "material_override", "value": "res://materials/concrete.tres"},
        )
        value = platform.runs.request(run_id, {"op": "get", "node": node, "property": "material_override"})["value"]
        assert "concrete" in value or "Resource(" in value
        with pytest.raises(AaaError) as error:
            platform.runs.request(run_id, {"op": "set", "node": node, "property": "material_override", "value": "7"})
        assert error.value.code == "set_failed"
    finally:
        platform.runs.stop(run_id)


@pytest.mark.godot
def test_the_control_port_refuses_requests_without_the_run_token(settings: Settings) -> None:
    import json
    import socket

    platform = Platform(settings)
    run_id = platform.runs.start(headless=True)["run_id"]
    try:
        port = platform.runs.runs[run_id].port
        with socket.create_connection(("127.0.0.1", port), timeout=30) as connection:
            connection.sendall(b'{"id": 1, "op": "state"}\n')
            reply = json.loads(connection.makefile().readline())
        assert reply["ok"] is False and reply["error"]["code"] == "bad_token"
        assert "player" in platform.runs.request(run_id, {"op": "state"})  # with the token it works
    finally:
        platform.runs.stop(run_id)


@pytest.mark.godot
def test_a_run_starts_at_a_spot_and_a_report_reopens_it(settings: Settings) -> None:
    import json

    platform = Platform(settings)
    run_id = platform.runs.start(headless=True, spot="0.5,0.1,-4.5,90,-10")["run_id"]
    try:
        spot = platform.runs.request(run_id, {"op": "spot"})["spot"]
        x, _, z, yaw, pitch = (float(part) for part in spot.split(","))
        assert abs(x - 0.5) < 0.1 and abs(z + 4.5) < 0.1
        assert abs(yaw - 90) < 0.5 and abs(pitch + 10) < 0.5
        moved = platform.runs.request(run_id, {"op": "spot", "spot": "1,0.1,-3,180"})["spot"]
        assert moved.startswith("1.000,") and abs(abs(float(moved.split(",")[3])) - 180) < 0.5
        with pytest.raises(AaaError) as error:
            platform.runs.request(run_id, {"op": "spot", "spot": "1,2"})
        assert error.value.code == "bad_spot"
        report = platform.runs.request(run_id, {"op": "report", "note": "seam by the door", "name": "door"})
        written = json.loads(Path(report["path"]).read_text(encoding="utf-8"))
        assert written["note"] == "seam by the door"
        # The player settles under gravity between requests, so only the height may differ: onto the deck (y 0) by
        # the basin edge, never through it (until 2026-12-21 a slit in the deck there left the player hanging at 0.1).
        spot_parts = written["spot"].split(",")
        assert spot_parts[::2] == moved.split(",")[::2] and -0.05 < float(spot_parts[1]) < 0.15
        assert written["reproduce"] == f"aaa playtest --spot={written['spot']}"  # the main scene needs no --scene
        assert "frame" not in written  # headless: no frame to keep
    finally:
        platform.runs.stop(run_id)


@pytest.mark.godot
@pytest.mark.render
def test_capture_at_renders_a_pose_without_moving_the_player(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(resolution=(320, 180))["run_id"]
    try:
        before = platform.runs.request(run_id, {"op": "spot"})["spot"]
        shot = platform.runs.request(
            run_id,
            {"op": "capture_at", "position": [0, 1.6, 2], "rotation_degrees": [-15, 30, 0], "fov": 60, "path": "a.png"},
        )
        assert Path(shot["path"]).is_file() and shot["width"] == 320
        assert [round(v, 2) for v in shot["camera"]["position"]] == [0, 1.6, 2]
        assert abs(shot["camera"]["rotation_degrees"][1] - 30) < 0.01 and shot["camera"]["fov"] == 60
        assert platform.runs.request(run_id, {"op": "spot"})["spot"] == before
        report = platform.runs.request(run_id, {"op": "report", "note": "look here"})
        assert Path(report["frame"]).is_file()
    finally:
        platform.runs.stop(run_id)


@pytest.mark.godot
@pytest.mark.render
def test_the_pool_entrance_door_has_no_seam(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(resolution=(320, 180))["run_id"]
    try:
        seams = platform.runs.request(run_id, {"op": "seams"})["seams"]
        assert [s["name"] for s in seams] == ["seam_entrance_door"]
        assert seams[0]["direction"][0] == pytest.approx(1.0, abs=1e-6)
        report = platform.seam_test(run_id)
        assert report["status"] == "pass", report["crossings"]
    finally:
        platform.runs.stop(run_id)


@pytest.mark.godot
def test_footsteps_follow_real_movement_and_zones_follow_the_listener(settings: Settings) -> None:
    import json
    import math

    report = Platform(settings).playtest(shots=False, route="", headless=True)
    assert report["status"] == "pass", report["steps"]
    events = json.loads((Path(report["artifacts"]) / "events.json").read_text(encoding="utf-8"))["events"]
    steps = [e for e in events if e["category"] == "footstep"]
    zones = [e["zone"] for e in events if e["category"] == "audio_zone"]
    assert zones[:2] == ["Corridor", "Hall"]  # starts in the corridor, walks through the door into the hall
    assert len(steps) > 50 and {"tile", "water"} <= {s["surface"] for s in steps}
    water = [s for s in steps if s["surface"] == "water"]
    assert all(s["position"][1] < -1.5 for s in water), [
        (s["position"], s["kind"]) for s in water if s["position"][1] >= -1.5
    ]  # basin floor
    walking = [(a, b) for a, b in itertools.pairwise(steps) if a["kind"] == b["kind"] == "walk"]
    gaps = [math.dist(a["position"][::2], b["position"][::2]) for a, b in walking]
    # A step every 0.8 m walked: straight-line gaps are at most the stride plus one frame's travel (less on turns).
    assert max(gaps) <= 0.85 and sorted(gaps)[len(gaps) // 2] > 0.7
    repeats = [b for a, b in walking if a["surface"] == b["surface"] and a["take"] == b["take"]]
    assert not repeats  # never the same take twice in a row
    # The pool's one-shot scatter: drips over the basin water (3-9 s apart), the roof creaking (12-30 s apart).
    oneshots = [e for e in events if e["category"] == "audio_oneshot"]
    drips = [e for e in oneshots if e["node"] == "Drips"]
    assert len(drips) >= 3 and all(abs(e["position"][1] + 1.7) <= 0.1 for e in drips), drips  # at the water
    creaks = [e for e in oneshots if e["node"] == "Creaks"]
    assert creaks and all(e["position"][1] >= 6.75 for e in creaks), oneshots  # up in the roof (the walk is ~36 s)


@pytest.mark.godot
def test_no_footsteps_against_a_wall_and_a_fall_lands(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(headless=True, spot="-11.5,0.05,2,90")["run_id"]  # facing the west wall
    try:
        since = platform.runs.request(run_id, {"op": "events"})["next"]
        platform.runs.request(run_id, {"op": "input", "action": "move_forward", "seconds": 2.0})
        pushed = platform.runs.request(run_id, {"op": "events", "category": "footstep", "since": since})["events"]
        assert len(pushed) <= 1, pushed  # at most the step that reached the wall
        platform.runs.request(run_id, {"op": "spot", "spot": "-10,3,2,0"})
        since = platform.runs.request(run_id, {"op": "events"})["next"]
        platform.runs.request(run_id, {"op": "input", "action": "jump", "seconds": 1.5})  # time to fall 3 m
        landed = platform.runs.request(run_id, {"op": "events", "category": "footstep", "since": since})["events"]
        assert [e["kind"] for e in landed][:1] == ["land"] and landed[0]["speed"] > 6
    finally:
        platform.runs.stop(run_id)


@pytest.mark.godot
@pytest.mark.render
def test_baselines_approved_from_one_run_pass_the_next(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    platform.baselines.root = tmp_path / "baselines"
    first = platform.baseline_check(resolution=(320, 180))
    assert first["status"] == "review" and {v["status"] for v in first["views"]} == {"new"}
    assert len(platform.baseline_approve(first["run_id"], note="looked at all seven")["approved"]) == 7
    second = platform.baseline_check(resolution=(320, 180))
    assert second["status"] == "pass", [(v["view"], v.get("ssim")) for v in second["views"]]


@pytest.mark.godot
@pytest.mark.render
def test_a_halved_sun_fails_on_flip_and_lpips_while_a_repeat_run_passes(settings: Settings, tmp_path: Path) -> None:
    # T2's acceptance line for the difference metrics, at the size their default thresholds were measured at
    # (1280x720, medium): a repeat run stays under them in every view, the Sun at half energy (one stop) goes
    # over them in each of the five views the sun reaches.
    sunlit = {"view_2_sunlight", "view_3_shadows", "view_4_wet_tile", "view_5_reflections", "view_7_backlit"}
    platform = Platform(settings)
    platform.baselines.root = tmp_path / "baselines"
    size = (1280, 720)
    platform.baseline_approve(platform.baseline_check(resolution=size)["run_id"], note="the test's own first run")
    repeat = platform.baseline_check(metric="flip", resolution=size)
    half_sun = ["--aaa-set=Lighting/Sun:light_energy=4.0"]
    dim = str(platform.playtest(route=None, resolution=size, overrides=half_sun)["run"]["run_id"])
    metrics = ["flip"] + (["lpips"] if repeat["views"][0]["lpips"] is not None else [])  # lpips: the perceptual extra
    for metric in metrics:
        same = platform.baseline_check(repeat["run_id"], metric=metric)
        assert same["status"] == "pass", [(v["view"], v[metric]) for v in same["views"]]
        changed = platform.baseline_check(dim, metric=metric)
        failed = {v["view"] for v in changed["views"] if v["status"] == "fail"}
        assert changed["status"] == "fail" and sunlit <= failed, [(v["view"], v[metric]) for v in changed["views"]]


@pytest.mark.godot
def test_head_bob_follows_walking_and_settles_when_blocked(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(headless=True, spot="-10,0.05,2,-90")["run_id"]  # facing +X, open deck ahead
    try:
        samples = []
        for _ in range(8):
            platform.runs.request(run_id, {"op": "input", "action": "move_forward", "seconds": 0.13})
            samples.append(platform.runs.request(run_id, {"op": "state"})["player"]["head_bob"])
        assert min(samples) < -0.005 and all(-0.036 <= s <= 0 for s in samples)
        platform.runs.request(run_id, {"op": "spot", "spot": "-11.5,0.05,2,90"})  # facing the west wall
        platform.runs.request(run_id, {"op": "input", "action": "move_forward", "seconds": 1.5})
        assert platform.runs.request(run_id, {"op": "state"})["player"]["head_bob"] == 0
    finally:
        platform.runs.stop(run_id)


@pytest.mark.godot
@pytest.mark.render
def test_a_survey_renders_each_spot_and_ranks_gaps(settings: Settings, tmp_path: Path) -> None:
    import json

    from PIL import Image

    platform = Platform(settings)
    # "Photos": flat mid-grey stand-ins; the dark pool should miss brightness the same way at both spots.
    for name in ("a", "b"):
        Image.new("RGB", (320, 180), (150, 150, 150)).save(tmp_path / f"{name}.png")
    manifest = tmp_path / "spots.json"
    camera_a = {"position": [-10, 1.7, -4.6], "rotation_degrees": [-5, -120, 0], "fov": 68}
    camera_b = {"position": [7.5, 1.7, 4.6], "rotation_degrees": [0, 60, 0]}
    manifest.write_text(
        json.dumps(
            {
                "spots": [
                    {"id": "a", "reference": "a.png", "camera": camera_a},
                    {"id": "b", "reference": "b.png", "camera": camera_b},
                ]
            }
        ),
        encoding="utf-8",
    )
    run_id = platform.runs.start(resolution=(320, 180))["run_id"]
    try:
        summary = platform.survey(run_id, str(manifest))
    finally:
        platform.runs.stop(run_id)
    assert summary["compared"] == 2 and all(Path(r["render"]).is_file() for r in summary["results"])
    assert summary["ranking"][0]["spots_missing"] == 2 and summary["map_wide"]


@pytest.mark.godot
def test_real_controls_go_through_the_bindings(settings: Settings) -> None:
    import math

    platform = Platform(settings)
    run_id = platform.runs.start(headless=True, spot="0,0.05,-4.5,0")["run_id"]
    try:
        bound = platform.runs.request(run_id, {"op": "bindings"})
        # The reference project binds every action to a pad; look is pad-only because the mouse looks directly.
        assert bound["no_controller"] == []
        assert bound["no_keyboard_or_mouse"] == ["look_down", "look_left", "look_right", "look_up"]
        assert {"device": "pad_button", "button": "a"} in bound["actions"]["jump"]

        def moved(control: dict[str, object]) -> tuple[list[str], float]:
            platform.runs.request(run_id, {"op": "place", "position": [0.0, 0.05, -4.5], "yaw_degrees": 0})
            before = platform.runs.request(run_id, {"op": "state"})["player"]["position"]
            pressed = platform.runs.request(run_id, {"op": "device", "seconds": 0.5, **control})
            after = platform.runs.request(run_id, {"op": "state"})["player"]["position"]
            return pressed["actions"], math.dist(before[::2], after[::2])

        actions, distance = moved({"device": "key", "key": "W"})
        assert actions == ["move_forward"] and distance > 0.5
        actions, distance = moved({"device": "pad_axis", "axis": "left_y", "value": -1.0})
        assert actions == ["move_forward"] and distance > 0.5
        actions, distance = moved({"device": "key", "key": "Q"})  # bound to nothing
        assert actions == [] and distance < 0.01
        light = platform.runs.request(run_id, {"op": "state"})["player"]["flashlight"]
        pressed = platform.runs.request(run_id, {"op": "device", "device": "pad_button", "button": "y"})
        assert pressed["actions"] == ["flashlight"]
        assert platform.runs.request(run_id, {"op": "state"})["player"]["flashlight"] is not light
        clicked = platform.runs.request(run_id, {"op": "device", "device": "mouse_button", "button": "left"})
        assert clicked["control"] == {"device": "mouse_button", "button": 1} and clicked["actions"] == []
        for bad in ({"device": "pad_button", "button": "turbo"}, {"device": "mouse_button", "button": "lft"}):
            with pytest.raises(AaaError) as error:
                platform.runs.request(run_id, {"op": "device", **bad})
            assert error.value.code == "unknown_control"
    finally:
        platform.runs.stop(run_id)


@pytest.mark.godot
def test_a_million_fragment_rubble_pile_keeps_only_what_shows(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    import json

    monkeypatch.delenv("AAA_RUBBLE_SCALE")  # this test asks for its counts at full scale

    def pile(count: int, seed: int) -> dict[str, Any]:
        lines = Platform(settings).build("res://addons/aaa_rubble/rubble_check.gd", [str(count), str(seed)])["lines"]
        line = next(line for line in lines if line.startswith("BUILD RUBBLE "))
        stats: dict[str, Any] = json.loads(line.removeprefix("BUILD RUBBLE "))
        return stats

    big = pile(1_000_000, 7)
    assert big["requested"] == 1_000_000 and big["drawn"] + big["hidden"] == 1_000_000
    assert big["hidden"] > big["drawn"], "most of a pile's volume is buried"
    small, medium, large = big["whole_sizes"]
    assert small > medium > large > 0, "a power law: many small pieces, few large (covered pieces included)"
    assert 0.2 < big["covered_share"] < 0.9, "pieces under others are left out"
    assert min(big["small"], big["medium"], big["large"]) > 0
    # Four kinds x three shapes x three size classes, in cells sized by their triangles. In cells of 4 m it was 531.
    assert big["seconds"] < 120, "generous: slow CI machines vary"
    assert big["multimeshes"] < 250
    kinds = big["kinds"]
    assert sum(kinds.values()) == big["drawn"]
    assert min(kinds[cut] for cut in ("concrete", "plaster", "tile", "brick")) > 0, "every cut kind of debris"
    assert kinds["timber"] == kinds["roof_tile"] == 0, "those two come only from a set of scanned pieces"
    assert kinds["concrete"] > kinds["brick"], "the default mix: concrete, plaster and tile, a fifth brick"
    # The fragment kit: closed convex pieces, each broken somewhere, and no flat piece narrower than half its
    # width (deep cuts from opposite sides once made needles that read as bristles on the heap).
    assert big["kit_meshes"] == 12 and big["kit_unbroken"] == 0
    assert big["kit_worst_closure"] < 1e-4
    assert big["kit_flat_min_aspect"] > 0.5
    # Litter gathers in the banked soil (open_share 0.12 stays on open floor), rests on top of it, reaches the
    # corners of its rectangle, and no crumb stands on the floor like a peg.
    assert big["litter_on_soil"] > 0.8 * big["litter_drawn"] > 0
    assert big["litter_lowest_on_soil"] > 0.02, "on the 5 cm of soil, not under it"
    assert big["litter_in_corners"] > 0 and big["litter_pegs"] == 0
    assert 0 < big["litter_contacts"] <= big["litter_drawn"], "a contact blot under each piece on the floor"
    # From `far_range` a heap is its biggest pieces over one simple mesh, whatever its size.
    assert 1_000 < big["far_triangles"] < 25_000 < big["triangles"]
    # Broken timbers and slabs lie on the heap (sunk 3 cm at most, plus what a hump between the probed points adds),
    # inside their bounds, each with a collision shape; a timber once came out inside out (negative volume).
    assert (big["wreck_timbers"], big["wreck_slabs"], big["wreck_shapes"]) == (12, 8, 20)
    assert big["wreck_timber_volume"] > 0 and big["wreck_flipped_faces"] == 0
    assert big["wreck_deepest"] < 0.08 and big["wreck_outside"] <= 0
    # Steel: bars and sections are closed and face outwards, nothing passes its bounds by more than a section's width
    # (the line down its middle is what is held inside), and on a bare floor it lies on it.
    assert big["metal"]["bars"] >= 6 and big["metal"]["sections"] >= 2 and big["metal"]["sheets"] >= 1
    assert big["metal_volume"] > 0 and big["metal_flipped_faces"] == 0
    assert big["metal_outside"] < 0.06 and big["metal_repeats"] and big["metal_nodes_when_empty"] == 0
    assert -0.08 < big["metal_lowest_on_floor"] < 0.02
    # A bank lies against its wall, highest there, and never inside it; wetting it leaves a shared material dry.
    assert big["bank_into_wall"] < 1e-4 and big["bank_collision_behind"] < 1e-4
    assert big["bank_heights"] == pytest.approx([0.4, 0.0]) and big["bank_collision_facing_down"] == 0
    assert big["bank_wetness"] == pytest.approx(0.8) and not big["bank_shared_material_wetness"]
    assert big["shadow_casting_cells"] > 0 and big["non_large_shadow_casting_cells"] == 0
    assert big["unbounded_small_cells"] == 0, "medium and small pieces have a draw distance"
    # A tall pile is climbable: a surface over its footprint, a hull per loose large piece, nothing for the rest.
    assert big["collision_triangles"] == 32 * (1 + 2 * 9), "10 rings x 32 segments: a fan, then quads"
    assert 0 < big["collision_hulls"] < big["large"]
    assert big["collision_shapes"] == 1 + big["collision_hulls"]
    assert big["collision_smallest_triangle"] > 0.001, "no zero-area triangles (the middle fan was once a hole)"
    assert big["collision_facing_down"] == 0, "one-sided collision: every surface triangle faces up"

    def same_seed_part(stats: dict[str, Any]) -> dict[str, Any]:
        return {key: value for key, value in stats.items() if key != "seconds"}

    # Distant versions of timbers, slabs and steel: a fraction of the triangles in nearly the same outline.
    near, far = big["wreck_triangles"]
    assert 0 < far < near / 5 and big["wreck_far_gap"] < 0.1
    assert 0 < big["metal"]["far_triangles"] < big["metal"]["triangles"] / 4 and big["metal_far_gap"] < 0.03

    first, again, other = pile(100_000, 7), pile(100_000, 7), pile(100_000, 8)
    assert same_seed_part(first) == same_seed_part(again), "a seed gives the same pile, buffers included"
    assert first["fingerprint"] != other["fingerprint"], "another seed gives another pile"
    # Cells only group the pieces: the same ones, bit for bit, as in 4 m cells, and the same collision.
    assert first["placement"] == first["placement_in_4_m_cells"]
    assert first["cells"][0] < first["cells"][1] / 4
    # What seed 7 gave before cells were sized by content.
    assert first["placement"]["pieces"] == 17073
    assert first["placement"]["sum"] == pytest.approx([2598.762, 4489.089, 849.455], abs=0.5)
    assert first["scatter_multimeshes"] <= 36, "a thin scatter is one cell, however wide (it was over 100 draw calls)"


@pytest.mark.godot
def test_both_pool_rubble_piles_report_their_state(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(headless=True)["run_id"]
    try:
        state = platform.runs.request(run_id, {"op": "state"})
    finally:
        platform.runs.stop(run_id)
    rubble, wrecks = state["rubble"], state["large_debris"]
    banks = {f"Bank{i}" for i in range(1, 4)}
    assert set(wrecks) == {"WreckDeck", "WreckBasin"} | {f"Wreck{bank}" for bank in banks}
    assert all(wreck["timbers"] > 0 and wreck["slabs"] > 0 for wreck in wrecks.values())
    steel = state["metal_debris"]
    assert set(steel) == {name.replace("Wreck", "Steel") for name in wrecks}
    assert all(metal["bars"] > 0 for metal in steel.values())
    litter_names = {f"{kind}{floor}" for kind in ("Litter", "Scatter") for floor in ("Basin", "DeckSouth", "DeckNorth")}
    assert set(rubble) == {"RubbleDeck", "RubbleBasin"} | banks | litter_names
    piles = {name: rubble[name] for name in {"RubbleDeck", "RubbleBasin"} | banks}
    # Paper, card and bags on both floors, and cable out of the three open heaps.
    assert set(state["litter"]) == {"PaperBasin", "PaperDeck"}
    assert all(floor["skipped"] == 0 and floor["bags"] > 0 for floor in state["litter"].values())
    assert set(state["loose_wire"]) == {"WireRubbleDeck", "WireRubbleBasin", "WireBank1"}
    assert all(wire["cables"] >= 5 for wire in state["loose_wire"].values())
    assert all(0 < pile["drawn"] < pile["requested"] for pile in piles.values()), "big piles cull hidden fragments"
    assert all(0 < pile["drawn"] <= pile["requested"] for pile in rubble.values())
    litter = [rubble[name]["kinds"] for name in rubble if name.startswith("Litter")]
    assert all(kinds["brick"] < 0.1 * sum(kinds.values()) for kinds in litter), "thin litter is mostly plaster"
    assert rubble["RubbleDeck"]["requested"] == 6_000, "AAA_RUBBLE_SCALE=0.1 (conftest) scales a 60000 pile"
    assert all(pile["collision_triangles"] > 0 for pile in piles.values()), "the heaps are solid"
    assert all(rubble[name]["collision_triangles"] == 0 for name in rubble if name.startswith("Litter")), (
        "a 1 cm litter layer stays walk-through"
    )


@pytest.mark.godot
def test_the_player_stands_on_the_rubble_heap_instead_of_sinking_through_it(settings: Settings) -> None:
    # The deck heap (build_pool.gd RubbleDeck: middle at 7, 0, -4.7, 0.7 m tall) was drawn only: a player dropped
    # on it fell to the deck. Its collision surface follows the pile's surface_at(), so the player stops on top.
    import time

    platform = Platform(settings)
    run_id = platform.runs.start(headless=True)["run_id"]
    try:
        platform.runs.request(run_id, {"op": "spot", "spot": "7,1.5,-4.7,0"})
        time.sleep(2.0)  # let the player fall and settle
        height = float(platform.runs.request(run_id, {"op": "spot"})["spot"].split(",")[1])
    finally:
        platform.runs.stop(run_id)
    print("player height on the heap:", height)
    # 0.665 meant the capsule bridged a hole in the middle (2026-12-21 review): the top is 0.7.
    assert 0.68 < height < 0.75, "on top of the 0.7 m heap, not on the deck (0) and not hovering"


@pytest.mark.godot
def test_a_soil_drift_banks_up_against_walls_and_thins_to_nothing_at_its_rim(settings: Settings) -> None:
    def bank(seed: int) -> dict[str, Any]:
        lines = Platform(settings).build("res://addons/aaa_drift/drift_check.gd", [str(seed)])["lines"]
        line = next(line for line in lines if line.startswith("BUILD DRIFT "))
        stats: dict[str, Any] = json.loads(line.removeprefix("BUILD DRIFT "))
        return stats

    first, again, other = bank(7), bank(7), bank(8)
    for stats in (first, other):
        assert stats["corner"] > stats["wall"] > 5 * stats["open"], "most in the corner, little on the open floor"
        assert 0.03 < stats["wall"] < 0.15 and stats["highest"] < 0.25, "centimeters, not a dune"
        assert stats["mound"] > 0.03, "soil round the foot of a heap"
        assert stats["rim_height"] < 0.005, "no step at the outline"
        assert 0.05 < stats["covered_half_meter_out"] < 0.95, "a broken outline, neither bare nor a stripe"
        assert stats["triangles_in_hole"] == 0 and stats["facing_down"] == 0
        assert stats["height_at_error"] < 1e-4, "debris placed with height_at sits on the drawn mesh"
        assert stats["asked_early_matches"], "height_at works before the bank is generated"
        assert stats["clods"] > stats["chips"] > 0 and stats["bodies"] == 0

    def same_seed_part(stats: dict[str, Any]) -> dict[str, Any]:
        return {key: value for key, value in stats.items() if key != "seconds"}

    assert same_seed_part(first) == same_seed_part(again), "a seed gives the same bank, debris included"
    assert first["fingerprint"] != other["fingerprint"], "another seed gives another bank"


@pytest.mark.godot
def test_both_pool_drifts_report_their_state_and_are_not_stored(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(headless=True)["run_id"]
    try:
        drift = platform.runs.request(run_id, {"op": "state"})["drift"]
    finally:
        platform.runs.stop(run_id)
    assert set(drift) == {"DriftBasin", "DriftDeck"}
    assert all(bank["covered_m2"] > 20 and bank["clods"] > 0 for bank in drift.values())
    scene = (ROOT / "game/slices/pool/pool.tscn").read_text(encoding="utf-8")
    assert 'parent="Props/DriftBasin"' not in scene and 'parent="Props/DriftDeck"' not in scene


@pytest.mark.godot
def test_dressing_generators_are_seeded_and_stay_on_their_surface(settings: Settings) -> None:
    lines = Platform(settings).build("res://addons/aaa_dressing/dressing_check.gd")["lines"]
    stats = json.loads(next(line for line in lines if line.startswith("BUILD DRESSING "))[len("BUILD DRESSING ") :])
    assert stats["bunting_pennants"] == 23 and stats["bunting_surfaces"] == 1
    assert abs(stats["bunting_lowest"] - 3.0) < 1e-4 and abs(stats["bunting_end_y"] - 4.0) < 1e-4
    walls, again, reseeded, floors = (
        stats[f"scatter_{k}"]["placed"] for k in ("walls_a", "walls_b", "walls_other", "floors")
    )
    assert len(walls) == len(floors) == 10, "the slabs have room for all ten at 0.5 m spacing"
    assert walls == again and walls != reseeded, "one seed gives the same decals"
    for x, y, _z, _nx, ny, _nz, _width in walls:
        assert abs(ny) < 0.25 and abs(x) <= 3.0 + 1e-3 and -1.6 <= y <= 1.5, "on a wall face, inside the slab"
    for _x, y, _z, _nx, ny, _nz, _width in floors:
        assert ny > 0.99 and abs(y + 1.5) < 1e-3, "on the floor's top face, facing up"
    positions = [(x, y, z) for x, y, z, *_ in walls]
    assert (
        min(
            sum((p - q) ** 2 for p, q in zip(a, b, strict=True)) ** 0.5
            for i, a in enumerate(positions)
            for b in positions[i + 1 :]
        )
        >= 0.5
    ), "decals keep their spacing"
    # Found in review: a box over part of a big floor, a dense mesh and a mirrored instance once placed nothing.
    for case in ("patch", "dense", "mirrored"):
        placed = stats[f"scatter_{case}"]["placed"]
        assert len(placed) == 10, f"{case}: all ten placed"
        for x, y, z, ny in placed:
            assert ny > 0.99 and abs(y) < 1e-3 and abs(x) <= 2.0 and abs(z) <= 2.0, (
                f"{case}: on the top face, in the box"
            )


@pytest.mark.godot
def test_glass_is_split_off_so_the_rest_of_a_module_casts_shadows_and_takes_the_lightmap(settings: Settings) -> None:
    # The roof module mixes timber boarding with a glazed skylight. Turning the whole node off once let the sun
    # straight through the pool's roof (found with `aaa reference`, 2026-12-20).
    lines = Platform(settings).build("res://addons/aaa_assets/split_check.gd", ["res://kit/pool/pool_vault_4_a.glb"])
    meshes = json.loads(next(line for line in lines["lines"] if line.startswith("BUILD SPLIT "))[len("BUILD SPLIT ") :])
    by_name = {mesh["name"]: mesh for mesh in meshes}
    roof, glass = by_name["pool_vault_4_a"], by_name["pool_vault_4_a_glass"]
    assert "glass" not in roof["slots"] and roof["casts_shadow"] and roof["baked"] and roof["has_uv2"]
    assert glass["slots"] == ["glass"] and not glass["casts_shadow"] and not glass["baked"]


@pytest.mark.godot
def test_a_mirror_owns_its_materials_and_reclaims_them_when_re_added(settings: Settings) -> None:
    # The second mirror's claim is a configuration mistake the mirror reports as an engine error, so the run
    # counts as failed; its stats line is in the output tail.
    with pytest.raises(AaaError) as error:
        Platform(settings).build("res://addons/aaa_render/mirror_check.gd")
    tail = str(error.value.details["tail"])
    assert "already belongs to mirror" in tail
    line = next(line for line in tail.splitlines() if line.startswith("BUILD MIRROR "))
    stats = json.loads(line[len("BUILD MIRROR ") :])
    # A mirror that needs the oblique near plane claims its receivers only on an engine that has it (the fork's).
    assert stats == {
        "first_added": 1,
        "second_while_first_holds": 0,
        "first_removed": 0,
        "first_re_added": 1,
        "texture_set": True,
        "engine_has_oblique": stats["engine_has_oblique"],
        "needs_oblique_claims": 1 if stats["engine_has_oblique"] else 0,
        # What the mirror shows: its own layers and reach, never the main camera's screen-space passes or auto exposure
        # (the reflection would be exposed twice), and an environment that follows the scene's as it changes.
        # On an engine without the oblique near plane the receiving layer (20) is left out; 0xF does not hold it.
        "view_layers": 0xF,
        "view_far": 120.0,
        "view_far_unlimited": 500.0,
        "view_fog_density": pytest.approx(0.04),
        "view_background_energy": pytest.approx(0.25),
        "view_ssr": False,
        "view_auto_exposure": False,
        "view_late_environment_linear": True,
    }


@pytest.mark.godot
def test_reparenting_in_a_scene_file_keeps_the_node_where_it_was(settings: Settings) -> None:
    def node(op: str, **values: Any) -> dict[str, Any]:
        return {"op": op, **values}

    build = [
        node("add_node", parent=".", type="Node3D", name="From"),
        node("add_node", parent=".", type="Node3D", name="To"),
        node("add_node", parent="From", type="Node3D", name="Lamp"),
        node("set", node="From", property="position", value=[5, 0, 0]),
        node("set", node="To", property="position", value=[0, 0, 7]),
        node("set", node="Lamp", property="position", value=[1, 2, 3]),
    ]
    build[-1]["node"] = "From/Lamp"
    get = node("get", node="To/Lamp", property="position")
    for keep, expected in ((True, "Vector3(6, 2, -4)"), (False, "Vector3(1, 2, 3)")):
        move = node("reparent_node", node="From/Lamp", parent="To", keep_global_transform=keep)
        report = Platform(settings).edit_scene("res://.aaa_never/x.tscn", [*build, move, get], save=False, create=True)
        assert report["results"][-1]["value"] == expected


@pytest.mark.godot
@pytest.mark.parametrize(
    ("property", "value"),
    [
        ("position", {"value_text": "Vector3(1, 2"}),
        ("position", {"value": {"x": 1, "y": 2, "z": 3}}),
        ("position", {}),
        ("visible", {"value": "False"}),
        ("gizmo_extents", {"value": "wide"}),
    ],
)
def test_a_value_that_does_not_fit_the_property_is_refused_not_zeroed(
    settings: Settings, property: str, value: dict[str, Any]
) -> None:
    ops = [
        {"op": "add_node", "parent": ".", "type": "Marker3D", "name": "A"},
        {"op": "set", "node": "A", "property": property, **value},
    ]
    with pytest.raises(AaaError) as error:
        Platform(settings).edit_scene("res://.aaa_never/x.tscn", ops, save=False, create=True)
    assert error.value.code == "set_failed" and property in error.value.message


@pytest.mark.godot
def test_values_that_do_fit_still_convert(settings: Settings) -> None:
    def put(property: str, **value: Any) -> dict[str, Any]:
        return {"op": "set", "node": "A", "property": property, **value}

    ops = [
        {"op": "add_node", "parent": ".", "type": "Label3D", "name": "A"},
        put("position", value=[1, 2, 3]),
        put("visible", value=0),
        put("pixel_size", value="0.25"),
        put("font_size", value=12.0),
        put("text", value="wet floor"),
        put("name", value="A"),
        put("modulate", value_text="Color(1, 0, 0, 1)"),
        put("material_override", value=None),
        put("position:x", value=4),
        put("offset", value_text="Vector2i(3, 4)"),
    ]
    results = Platform(settings).edit_scene("res://.aaa_never/x.tscn", ops, save=False, create=True)["results"]
    values = [result["value"] for result in results[1:]]
    assert values[:5] == ["Vector3(1, 2, 3)", "false", "0.25", "12", '"wet floor"'], values
    assert values[6:] == ["Color(1, 0, 0, 1)", "null", "4.0", "Vector2(3, 4)"], values


@pytest.mark.godot
def test_a_live_request_that_changed_nothing_is_not_ok(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(headless=True)["run_id"]
    tile = {"op": "set_shader", "resource": "res://materials/tile_wall.tres"}
    try:
        good = {**tile, "parameter": "tile_color_a", "value": "Color(1, 0, 1, 1)"}
        assert platform.runs.request(run_id, good) == {"set": "tile_color_a"}
        for request, code in (
            ({**tile, "parameter": "tile_colour_a", "value": "Color(1, 0, 1, 1)"}, "set_failed"),  # no such uniform
            ({"op": "place", "position": ["1", 0, 0]}, "op_failed"),  # a script error inside the op
            ({"op": "look", "yaw_degrees": None}, "op_failed"),
        ):
            with pytest.raises(AaaError) as error:
                platform.runs.request(run_id, request)
            assert error.value.code == code, request
        assert "player" in platform.runs.request(run_id, {"op": "state"})  # and the run still answers
    finally:
        platform.runs.stop(run_id)


@pytest.mark.godot
def test_a_route_does_not_pass_from_a_floor_below_its_checkpoints(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(headless=True)["run_id"]
    try:
        # The checkpoints a storey up, as for a player who fell through the floor: right under one is not there.
        lift = {"op": "set", "node": "walkthrough", "property": "position", "value": "Vector3(0, 4, 0)"}
        platform.runs.request(run_id, lift)
        result = platform.runs.request(run_id, {"op": "route"})
    finally:
        platform.runs.stop(run_id)
    assert not result["ok"], result
    assert result["checkpoints"] == [] and "4.0 m below" in result["reason"], result
