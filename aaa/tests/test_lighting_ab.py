"""The lighting A/B sheet (T4): its switches on a small baked room, and its sums on receipts made here."""

from __future__ import annotations

import dataclasses
import json
import shutil
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import lighting_ab, perf_gate
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ADDONS = Path(__file__).resolve().parents[1] / "game" / "addons"
SIZE = (320, 180)
PROJECT = """config_version=5
[application]
config/name="lighting ab"
run/main_scene="res://room.tscn"
[autoload]
Harness="*res://addons/aaa_harness/harness.gd"
[editor_plugins]
enabled=PackedStringArray("res://addons/aaa_bake/plugin.cfg")
[rendering]
renderer/rendering_method="forward_plus"
lightmapping/bake_quality/low_quality_ray_count=16
"""
# A floor, a red wall that bounces onto it, a box that casts a shadow and a metal ball that shows the probe. The sun's
# bounce is baked, its direct light and shadow are not. The camera's own auto exposure must be held, then given back.
ROOM = """[gd_scene format=3]
[sub_resource type="StandardMaterial3D" id="red"]
albedo_color = Color(0.9, 0.1, 0.1, 1)
[sub_resource type="StandardMaterial3D" id="metal"]
metallic = 1.0
roughness = 0.1
[sub_resource type="BoxMesh" id="floor"]
size = Vector3(6, 0.2, 6)
add_uv2 = true
[sub_resource type="BoxMesh" id="wall"]
material = SubResource("red")
size = Vector3(0.2, 3, 6)
add_uv2 = true
[sub_resource type="BoxMesh" id="box"]
add_uv2 = true
[sub_resource type="SphereMesh" id="ball"]
material = SubResource("metal")
[sub_resource type="Environment" id="env"]
background_mode = 1
background_color = Color(0.3, 0.4, 0.6, 1)
ambient_light_source = 1
ssao_enabled = true
ssao_intensity = 8.0
[sub_resource type="CameraAttributesPractical" id="eye"]
auto_exposure_enabled = true
[node name="Room" type="Node3D"]
[node name="World" type="WorldEnvironment" parent="."]
environment = SubResource("env")
[node name="Sun" type="DirectionalLight3D" parent="."]
transform = Transform3D(0.7, 0.5, -0.5, 0, 0.7, 0.7, 0.7, -0.5, 0.5, 0, 4, 0)
light_bake_mode = 2
shadow_enabled = true
[node name="Floor" type="MeshInstance3D" parent="."]
mesh = SubResource("floor")
[node name="Wall" type="MeshInstance3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 2, 1.5, 0)
mesh = SubResource("wall")
[node name="Box" type="MeshInstance3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0.6, 0)
mesh = SubResource("box")
[node name="Ball" type="MeshInstance3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, -1.2, 0.6, 1)
mesh = SubResource("ball")
[node name="Probe" type="ReflectionProbe" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, -1, 1.5, 1)
size = Vector3(8, 4, 8)
[node name="Lamp" type="OmniLight3D" parent="."]
visible = false
shadow_enabled = true
[node name="LightmapGI" type="LightmapGI" parent="."]
quality = 0
bounces = 2
[node name="corner" type="Camera3D" parent="." groups=["aaa_view"]]
transform = Transform3D(0.8, -0.25, 0.55, 0, 0.91, 0.41, -0.6, -0.33, 0.73, 2.4, 2.6, 4.5)
attributes = SubResource("eye")
[node name="Game" type="Camera3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 5)
current = true
"""


# Every switch the room does not use. The fork's engine has a ProbeGIVolume, which stock Godot cannot name in a scene.
EFFECTS = """[gd_scene format=3]
[ext_resource type="Script" path="res://probe_gi.gd" id="1"]
[sub_resource type="Environment" id="env"]
sdfgi_enabled = true
ssr_enabled = true
ssil_enabled = true
volumetric_fog_enabled = true
[node name="Effects" type="Node3D"]
[node name="World" type="WorldEnvironment" parent="."]
environment = SubResource("env")
[node name="Voxels" type="VoxelGI" parent="."]
[node name="Hidden" type="VoxelGI" parent="."]
visible = false
[node name="Probes" type="Node3D" parent="."]
script = ExtResource("1")
"""


def _project(folder: Path) -> Path:
    project = folder / "game"
    for addon in ("aaa_bake", "aaa_harness", "aaa_core", "aaa_render"):
        shutil.copytree(ADDONS / addon, project / "addons" / addon)
    shutil.copyfile(ADDONS.parent / "slices" / "pool" / "pool_probe_gi.gd", project / "probe_gi.gd")
    (project / "project.godot").write_text(PROJECT, encoding="utf-8")
    (project / "room.tscn").write_text(ROOM, encoding="utf-8")
    (project / "effects.tscn").write_text(EFFECTS, encoding="utf-8")
    return project


@pytest.fixture(scope="module")
def baked_room(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """The room's project, baked once for the module."""
    project = _project(tmp_path_factory.mktemp("lighting"))
    settings = dataclasses.replace(Settings.load(), project=project, artifacts=project.parent / "artifacts")
    platform = Platform(settings)
    platform.godot.import_assets()
    assert platform.godot.bake("res://room.tscn", quality="low")["ok"]
    return project


@pytest.fixture
def room(baked_room: Path, tmp_path: Path) -> Platform:
    return Platform(dataclasses.replace(Settings.load(), project=baked_room, artifacts=tmp_path))


@pytest.mark.godot
@pytest.mark.render
def test_the_sheet_shows_every_switch_the_room_uses_and_leaves_the_room_as_it_was(room: Platform) -> None:
    # Not medium: its 2x MSAA is a sample count llvmpipe lacks (it has 1 and 4), and ambient occlusion then draws none.
    report = room.lighting_ab(None, "corner", seconds=0.2, resolution=SIZE, quality="high")
    print(json.dumps({key: report[key] for key in ("coverage", "restored", "exposure", "on_spread_ms")}, indent=1))
    rows = {row["id"]: row for row in report["toggles"]}
    assert set(rows) == {"baked_light", "reflection_probes", "shadows", "ssao"}
    assert rows["shadows"]["count"] == 1, "the hidden lamp's shadow is not counted"
    for name, row in rows.items():
        assert row["difference"] > 0.0005, f"{name} off looks like {name} on"
    assert report["exposure"]["auto_exposure_held"] == 1
    assert report["ok"] and report["restored"]["state"] and report["restored"]["changed"] == []
    assert report["restored"]["frame_difference"] < 0.001
    assert Image.open(report["sheet"]).width > 3 * 400
    total = report["coverage"]
    assert total["on_sheet"] == list(rows) and not total["target_met"]
    assert set(total["on_sheet"]) | set(total["unused_in_scene"]) | set(total["missing"]) == {
        entry["id"] for entry in report["manifest"]
    }
    if report["run"]["hardware"]["gpu_is_software"]:
        assert total["timed"] == [] and report["on_spread_ms"] is None
        for row in rows.values():  # no number at all, only why
            assert set(row["timing"]) == {"status", "reason"} and "unavailable" in row["timing"]["reason"]


@pytest.mark.godot
@pytest.mark.render
def test_switches_undo_exactly_and_refuse_what_they_cannot_do(room: Platform) -> None:
    run_id = room.runs.start(resolution=SIZE)["run_id"]

    def ask(**fields: Any) -> dict[str, Any]:
        return room.runs.request(run_id, {"op": "lighting", **fields})

    try:
        start = ask()["state"]
        assert ask(begin="corner")["auto_exposure_held"] == 1
        assert ask(toggle="shadows", on=False)["changed"] == 1
        assert ask(toggle="shadows", on=False)["changed"] == 0, "already off"
        off = ask()
        assert off["state"]["/root/Room/Sun"] != start["/root/Room/Sun"]
        assert off["state"]["/root/Room/Lamp"] == start["/root/Room/Lamp"]
        assert off["state"]["paused"] == 1
        assert next(e for e in off["toggles"] if e["id"] == "shadows")["status"] == "available", "off, not unused"
        sky = ask(mode="sky_only")
        assert (sky["lighting"], sky["lightmaps"], sky["auto_exposure_held"], sky["probes_refreshed"]) == (
            "sky_only",
            1,
            1,
            1,
        )
        assert ask(mode="baked")["changed"] == 1
        ask(toggle="baked_light", on=False)
        ask(restore=True)
        assert ask()["state"] == start
        ask(toggle="ssao", on=False)
        room.runs.request(run_id, {"op": "reset"})
        assert next(e for e in ask()["toggles"] if e["id"] == "ssao")["count"] == 1, "a reset brings it back"
        for fields, code in (
            ({"toggle": "path_tracing", "on": False}, "bad_toggle"),
            ({"toggle": "nonsense"}, "bad_toggle"),
            ({"begin": "nowhere"}, "no_view"),
            ({"mode": "dark"}, "bad_mode"),
        ):
            with pytest.raises(AaaError) as error:
                ask(**fields)
            assert error.value.code == code
    finally:
        room.runs.stop(run_id)


@pytest.mark.godot
def test_every_other_switch_turns_its_feature_off_and_back_on(tmp_path: Path) -> None:
    settings = dataclasses.replace(Settings.load(), project=_project(tmp_path), artifacts=tmp_path / "artifacts")
    platform = Platform(settings)
    run_id = platform.runs.start(scene="res://effects.tscn", quality="high", headless=True)["run_id"]

    def ask(**fields: Any) -> dict[str, Any]:
        return platform.runs.request(run_id, {"op": "lighting", **fields})

    try:
        first = ask()
        used = {entry["id"]: entry["count"] for entry in first["toggles"] if entry["status"] == "available"}
        has_probe_gi = used.pop("probe_gi", None)
        print("probe GI volumes in this engine:", has_probe_gi)
        assert has_probe_gi in (None, 1)
        assert used == {"sdfgi": 1, "voxel_gi": 1, "ssr": 1, "ssil": 1, "volumetric_fog": 1}, "not the hidden one"
        for name in [*used, *(["probe_gi"] if has_probe_gi else [])]:
            assert ask(toggle=name, on=False)["changed"] == 1
            assert ask()["state"] != first["state"], name
            assert ask(toggle=name, on=True)["changed"] == 1
            assert ask()["state"] == first["state"], name
        with pytest.raises(AaaError) as error:
            ask(begin="")
        assert error.value.code == "no_renderer"
    finally:
        platform.runs.stop(run_id)


@pytest.mark.godot
@pytest.mark.render
def test_a_live_recording_is_a_receipt_but_for_what_only_a_real_gpu_can_say(room: Platform) -> None:
    run_id = room.runs.start(scene="res://room.tscn", resolution=SIZE, quality="high", gpu_profile=True)["run_id"]
    receipts = {}
    try:
        for side in ("on", "off"):
            room.runs.request(run_id, {"op": "lighting", "toggle": "ssao", "on": side == "on"})
            answer = room.runs.request(run_id, {"op": "perf", "seconds": 0.2, "receipt": f"{side}.json"})
            receipts[side] = Path(answer["path"])
        with pytest.raises(AaaError) as error:
            room.runs.request(run_id, {"op": "perf", "seconds": 0.2, "receipt": "../out.json"})
        assert error.value.code == "bad_path"
    finally:
        room.runs.stop(run_id)
    for path in receipts.values():
        data = json.loads(path.read_text(encoding="utf-8"))
        if data["run"]["hardware"]["gpu_is_software"]:  # stand-ins for the graphics card and a committed project
            data["run"] |= {"revision": "c" * 12, "renderer": "forward_plus on GPU"}
            data["run"]["hardware"] |= {"gpu": "GPU", "gpu_is_software": False, "gpu_driver": ["driver", "1.0"]}
            path.write_text(json.dumps(data), encoding="utf-8")
        perf_gate.validate_receipt(path, [])
    ran = {
        entry["pass"]: (entry["on_ms"], entry["off_ms"]) for entry in lighting_ab.pass_costs(receipts, "ssao")["passes"]
    }
    on, off = ran["viewport 0/Process SSAO"]
    assert on is not None and off is None, "the named pass goes with its feature"


MANIFEST = [
    {"id": "shadows", "label": "Shadows", "switch": "Light3D.shadow_enabled", "status": "available"},
    {"id": "ssao", "label": "Ambient occlusion", "switch": "Environment.ssao_enabled", "status": "available"},
    {"id": "sdfgi", "label": "SDFGI", "switch": "Environment.sdfgi_enabled", "status": "unused"},
    {"id": "path_tracing", "label": "Path tracing", "status": "missing", "missing": "not built yet"},
]


def test_only_features_the_scene_uses_can_be_chosen() -> None:
    def ids(wanted: list[str] | None) -> list[str]:
        return [entry["id"] for entry in lighting_ab.choose(MANIFEST, wanted)]

    assert ids(None) == ["shadows", "ssao"] and ids(["ssao"]) == ["ssao"]
    for name, message in (("sdfgi", "no sdfgi"), ("path_tracing", "not built yet"), ("fog", "No lighting feature")):
        with pytest.raises(AaaError, match=message) as error:
            lighting_ab.choose(MANIFEST, [name])
        assert error.value.code == "bad_toggle"
    with pytest.raises(AaaError) as error:
        lighting_ab.choose(MANIFEST[2:], None)
    assert error.value.code == "nothing_to_compare"


def test_coverage_counts_only_features_shown_with_a_cost_toward_the_target() -> None:
    def rows(*statuses: str) -> list[dict[str, Any]]:
        return [{"id": str(i), "timing": {"status": status}} for i, status in enumerate(statuses)]

    mixed = lighting_ab.coverage(MANIFEST, rows("measured", "unavailable"))
    assert (mixed["features"], mixed["switchable"], mixed["switchable_percent"]) == (4, 3, 75.0)
    assert mixed["timed"] == ["0"] and mixed["missing"] == {"path_tracing": "not built yet"}
    assert not mixed["target_met"]
    assert lighting_ab.coverage(MANIFEST, rows(*["measured"] * 4))["target_met"]
    assert not lighting_ab.coverage(MANIFEST, rows(*["measured"] * 3, "unavailable"))["target_met"]


def _lighting(*off: str) -> dict[str, Any]:
    exposure = {"effects": [{"stops": 1.25, "hold": True}], "tonemap": 1.0, "auto": False}
    return {"off": list(off), "scene": "res://room.tscn", "paused": True, "camera": {"fov": 75}, "exposure": exposure}


def _receipt(path: Path, total: list[float], passes: dict[str, float], *off: str) -> Path:
    """A complete native receipt with these GPU frame times and pass medians."""
    count = len(total)
    run = {
        "run_id": "ab", "engine": "4.7.2", "scene": "res://room.tscn", "quality": "high", "renderer": "GPU (vulkan)",
        "rendering_driver": "vulkan", "display_server": "x11", "engine_hash": "a" * 40, "engine_sha256": "b" * 64,
        "revision": "c" * 12, "debug_build": True, "render_size": [320, 180],
        "hardware": {"gpu": "GPU", "gpu_api": "1.4", "gpu_is_software": False, "gpu_driver": ["driver", "1.0"]},
    }  # fmt: skip
    perf = {
        "ok": True, "during": "idle", "frames": count, "gpu_frames": count, "main_viewport": "viewport 0",
        "conditions": {"during": "idle", "route": "", "seconds": 1.0, "spot": "", "overrides": [], "vsync": False,
                       "max_fps": 0, "lighting": _lighting(*off)},
        "samples": {"frame_ms": [5.0] * count, "gpu_total_ms": total},
        "passes_gpu_ms": [{"pass": p, "median": ms, "p95": ms, "frames": count} for p, ms in passes.items()],
    }  # fmt: skip
    path.write_text(json.dumps({"run": run, "perf": perf}), encoding="utf-8")
    return path


def test_a_cost_is_the_median_with_the_feature_minus_without_it_pass_by_pass(tmp_path: Path) -> None:
    opaque, shadow = "viewport 0/Render Opaque Pass", "viewport 0/Render Shadows"
    receipts = {
        "on": _receipt(tmp_path / "on.json", [4.0, 5.0, 90.0], {opaque: 3.0, shadow: 1.5}),
        "off": _receipt(tmp_path / "off.json", [3.0, 3.25, 3.5], {opaque: 2.75}, "shadows"),
    }
    for path in receipts.values():
        perf_gate.validate_receipt(path, [])
    timing = lighting_ab.pass_costs(receipts, "shadows")
    assert (timing["on_ms"], timing["off_ms"], timing["cost_ms"]) == (5.0, 3.25, 1.75)
    assert [(p["pass"], p["cost_ms"]) for p in timing["passes"]] == [(shadow, 1.5), (opaque, 0.25)]
    assert timing["passes"][0]["off_ms"] is None, "the pass did not run without shadows"
    assert "+1.750 ms" in lighting_ab.describe_timing(timing) and shadow in lighting_ab.describe_timing(timing)
    rows = [{"timing": timing}, {"timing": {**timing, "on_ms": 5.5}}, {"timing": {"status": "unavailable"}}]
    assert lighting_ab.on_spread(rows) == 0.5 and lighting_ab.on_spread(rows[:1]) is None


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("run.scene", "res://other.tscn"),
        ("run.run_id", "another"),
        ("run.revision", "d" * 12),
        ("run.engine_sha256", "d" * 64),
        ("run.quality", "low"),
        ("run.render_size", [640, 360]),
        ("run.hardware.gpu", "Another GPU"),
        ("perf.conditions.seconds", 2.0),
        ("perf.conditions.vsync", True),
        ("perf.conditions.lighting.camera.fov", 60),
        ("perf.conditions.lighting.paused", False),
        ("perf.conditions.lighting.exposure.tonemap", 2.0),
        ("perf.conditions.lighting.exposure.effects", [{"stops": 1.3, "hold": True}]),
        ("perf.conditions.lighting.off", []),
        ("perf.conditions.lighting.off", ["shadows", "ssao"]),
        ("perf.conditions.lighting", None),
    ],
)
def test_receipts_that_do_not_match_are_never_compared(tmp_path: Path, field: str, value: Any) -> None:
    receipts = {
        "on": _receipt(tmp_path / "on.json", [4.0], {"viewport 0/Tonemap": 1.0}),
        "off": _receipt(tmp_path / "off.json", [3.0], {"viewport 0/Tonemap": 1.0}, "shadows"),
    }
    assert lighting_ab.pass_costs(receipts, "shadows")["cost_ms"] == 1.0
    data = json.loads(receipts["off"].read_text(encoding="utf-8"))
    *parents, last = field.split(".")
    node = data
    for key in parents:
        node = node[key]
    node[last] = value
    receipts["off"].write_text(json.dumps(data), encoding="utf-8")
    perf_gate.validate_receipt(receipts["off"], [])  # good on its own: only the pair is wrong
    with pytest.raises(AaaError) as error:
        lighting_ab.pass_costs(receipts, "shadows")
    assert error.value.code == "ab_mismatch"


class _FakeRuns:
    """A live run that answers without a game: ``broken`` names the receipt that is not native evidence, ``drift``
    a node that does not come back."""

    def __init__(self, folder: Path, broken: str = "", drift: str = "") -> None:
        self.folder, self.broken, self.drift = folder, broken, drift
        self.recorded: list[str] = []
        self.off: list[str] = []
        self.spoil: dict[str, dict[str, Any]] = {}  # by file name: what that capture says instead
        self.restored = self.stopped = False

    def start(self, **_: Any) -> dict[str, Any]:
        keys = ("scene", "revision", "engine", "engine_hash", "renderer")
        return {
            "run_id": "ab",
            "status": dict.fromkeys(keys, "x") | {"run_id": "ab", "render_size": [32, 18], "hardware": {}},
        }

    def request(self, _: str, payload: dict[str, Any]) -> dict[str, Any]:
        path = self.folder / Path(payload.get("path") or payload.get("receipt") or "none").name
        if payload["op"] == "capture":
            Image.fromarray(np.zeros((18, 32, 3), np.uint8)).save(path)
        elif payload["op"] == "perf":
            self.recorded.append(path.name)
            _receipt(path, [1.0], {"viewport 0/Tonemap": 1.0}, *self.off)
            if path.name.startswith(self.broken or "\0"):
                path.write_text("{}")
        elif "toggle" in payload:
            self.off = [] if payload["on"] else [payload["toggle"]]
        elif payload.get("restore"):
            self.restored = True
        elif set(payload) == {"op"}:
            entries = [{**e, "feature": "R0", "count": 1, "settle_frames": 0} for e in MANIFEST]
            return {
                "toggles": entries,
                "state": {"/root/Sun": 1, self.drift or "x": int(self.restored)} if self.drift else {},
            }
        shot = {"run_id": "ab", "quality": "high", "view": "", "width": 32, "height": 18}
        return {"path": str(path), **shot, "lighting": _lighting(*self.off), **self.spoil.get(path.name, {})}

    def stop(self, _: str) -> dict[str, Any]:
        self.stopped = True
        return {"log": "godot.log"}


def _fake_sheet(runs: _FakeRuns, out: Path) -> dict[str, Any]:
    ab = lighting_ab.LightingAB(runs)  # type: ignore[arg-type]
    return ab.run(out, scene=None, view="", toggles=None, seconds=1, quality="high", resolution=(32, 18))


def test_a_recording_that_is_no_receipt_gives_a_reason_and_ends_the_timing(tmp_path: Path) -> None:
    (tmp_path / "run").mkdir()
    runs = _FakeRuns(tmp_path / "run", broken="shadows_off")
    report = _fake_sheet(runs, tmp_path / "out")
    assert [row["timing"]["status"] for row in report["toggles"]] == ["unavailable", "unavailable"]
    assert "must be a JSON object" in report["toggles"][0]["timing"]["reason"]
    assert runs.recorded == ["shadows_on_perf.json", "shadows_off_perf.json"], "no more recordings after that"
    assert report["ok"] and runs.stopped and (tmp_path / "out" / "sheet.png").is_file()

    good = _FakeRuns(tmp_path / "run")
    report = _fake_sheet(good, tmp_path / "good")
    assert report["coverage"]["timed"] == ["shadows", "ssao"] and report["on_spread_ms"] == 0.0


@pytest.mark.parametrize(
    ("frame", "spoiled", "why"),
    [
        ("shadows_off.png", {"quality": "low"}, "quality"),
        ("shadows_off.png", {"width": 64}, "width"),
        ("ssao_on.png", {"lighting": _lighting() | {"camera": {"fov": 60}}}, "camera.fov"),
        ("ssao_off.png", {"lighting": _lighting("shadows")}, "Switched off"),
        ("ssao_off.png", {"lighting": None}, "no record"),
        ("restored.png", {"lighting": _lighting("ssao")}, "Switched off"),
    ],
)
def test_frames_that_do_not_match_end_the_run_without_a_sheet(
    tmp_path: Path, frame: str, spoiled: dict[str, Any], why: str
) -> None:
    (tmp_path / "run").mkdir()
    runs = _FakeRuns(tmp_path / "run")
    runs.spoil[frame] = spoiled
    with pytest.raises(AaaError, match=why) as error:
        _fake_sheet(runs, tmp_path / "out")
    assert error.value.code == "ab_mismatch" and runs.stopped
    assert not (tmp_path / "out" / "sheet.png").exists() and not (tmp_path / "out" / "report.json").exists()


def test_a_scene_that_does_not_come_back_fails(tmp_path: Path) -> None:
    (tmp_path / "run").mkdir()
    report = _fake_sheet(_FakeRuns(tmp_path / "run", drift="/root/Lamp"), tmp_path / "out")
    assert not report["ok"] and report["restored"]["changed"] == ["/root/Lamp"]
