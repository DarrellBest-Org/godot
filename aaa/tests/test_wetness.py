"""Standing water (wetness.py): puddles sit in the floor's low spots, on synthetic floors with no Godot; then the
whole `aaa wetness` command and the AaaWetnessMap node on a tiny project."""

from __future__ import annotations

import json
import shutil
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform import cli, wear, wetness
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.wetness import FLOOR, VOID, WALL, Area

ADDON = Path(__file__).resolve().parents[1] / "game" / "addons" / "aaa_water"


def bowl(rim_open: bool = True) -> tuple[np.ndarray, np.ndarray]:
    """A 60 x 80 flat floor at 0 with a round hollow 10 deep and 16 cells wide; void or wall all around."""
    z, x = np.mgrid[0:62, 0:82]
    height = np.minimum(0.0, ((x - 40) ** 2 + (z - 30) ** 2) / 64.0 * 10.0 - 10.0)
    state = np.full(height.shape, VOID if rim_open else WALL, dtype=np.uint8)
    state[1:-1, 1:-1] = FLOOR
    return height, state


def rough(seed: int = 0, shape: tuple[int, int] = (70, 90)) -> tuple[np.ndarray, np.ndarray]:
    """A rough floor with one open side, a wall on the other three and a wall with a gap across it."""
    area = Area((0, 0, 0), (1, 1), cell=0.02, settlement_scale_m=0.6, seed=seed)
    z, x = np.mgrid[0 : shape[0], 0 : shape[1]] * 0.02
    height = wetness.settlement(x, z, area)
    state = np.full(shape, WALL, dtype=np.uint8)
    state[1:-1, 1:-1] = FLOOR
    state[1:-1, -1] = VOID
    state[1:40, 45] = WALL
    return height, state


def quad(a: tuple[float, ...], b: tuple[float, ...], c: tuple[float, ...], d: tuple[float, ...]) -> np.ndarray:
    return np.array([[a, b, c], [a, c, d]], dtype=np.float32)


def box(x0: float, x1: float, y0: float, y1: float, z0: float, z1: float) -> np.ndarray:
    """A closed box, faces clockwise seen from outside, as Godot's are."""
    p = [(x, y, z) for x in (x0, x1) for y in (y0, y1) for z in (z0, z1)]
    faces = [(0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)]
    tris = np.concatenate([quad(*(p[i] for i in reversed(face))) for face in faces])
    middle = np.array([(x0 + x1) / 2, (y0 + y1) / 2, (z0 + z1) / 2])
    inward = np.cross(tris[:, 1] - tris[:, 0], tris[:, 2] - tris[:, 0])
    assert (np.einsum("ij,ij->i", inward, middle - tris[:, 0]) > 0).all(), "the test's own box must be clockwise"
    return tris


def hall(roof: bool = False) -> np.ndarray:
    """A 4 x 3 m floor: walls on three sides, open at +X, a 0.4 m column; optionally roofed over x < 0."""
    parts = [
        quad((-2, 0, -1.5), (2, 0, -1.5), (2, 0, 1.5), (-2, 0, 1.5)),
        box(-2.2, -2.0, -0.2, 2.5, -1.7, 1.7),
        box(-2.2, 2.0, -0.2, 2.5, -1.7, -1.5),
        box(-2.2, 2.0, -0.2, 2.5, 1.5, 1.7),
        box(-0.2, 0.2, 0.0, 2.5, -0.2, 0.2),
    ]
    if roof:
        parts.append(box(-2.2, 0.0, 2.5, 2.7, -1.7, 1.7))
    return np.concatenate(parts)


HALL = Area((0.0, 0.0, 0.0), (4.0, 3.0), settlement_scale_m=1.0, rainfall=1.0, seed=3)


def solved(area: Area = HALL, roof: bool = False) -> np.ndarray:
    triangles = hall(roof)
    image, _ = wetness.compute(triangles, np.zeros(len(triangles), np.uint8), area)
    return image


def test_a_bowl_fills_to_its_spill_level_and_no_higher() -> None:
    height, state = bowl()
    water = wetness.solve(height, state, np.ones_like(height), 1.5)
    under = height < 0.0
    assert np.allclose(water.level[under], 0.0, atol=1e-9)
    assert not np.isfinite(water.level[~under]).any()
    assert water.drained > 0.0
    assert water.standing == pytest.approx(-height[under].sum())
    half = wetness.solve(height, state, np.ones_like(height), 0.5)
    level = np.unique(half.level[half.puddle > 0])
    assert len(level) == 1 and -10.0 < level[0] < 0.0
    assert half.standing == pytest.approx(0.5 * -height[under].sum())


def test_a_closed_floor_keeps_its_water_and_does_not_flood() -> None:
    height, state = bowl(rim_open=False)
    water = wetness.solve(height, state, np.ones_like(height), 1.5)
    assert water.level.max() == pytest.approx(0.0)  # its outlet: the flat floor around the hollow


def test_a_shelf_sloping_to_an_open_edge_stays_dry() -> None:
    height = np.tile(np.linspace(5.0, 0.0, 40), (30, 1))
    state = np.full(height.shape, FLOOR, dtype=np.uint8)
    state[[0, -1]], state[:, 0], state[:, -1] = WALL, WALL, VOID
    water = wetness.solve(height, state, np.ones_like(height), 1.5)
    assert not (water.puddle > 0).any()
    flat = wetness.solve(np.zeros_like(height), state, np.ones_like(height), 1.5)
    assert not (flat.puddle > 0).any()


def test_water_spills_into_the_next_hollow_down() -> None:
    """Rain falls on the upper hollow only; the lower one gets what runs over."""
    row = np.array([0, 9, 5, 4, 5, 7, 3, 1, 3, 6, 0], dtype=float)
    height = np.tile(row, (3, 1))
    state = np.full(height.shape, WALL, dtype=np.uint8)
    state[1, 1:-1], state[1, -1] = FLOOR, VOID
    rain = np.zeros_like(height)
    rain[1, 3] = 1.0
    water = wetness.solve(height, state, rain, 0.9)
    assert water.level[1, 3] == pytest.approx(7.0)  # full: 7 at the saddle
    assert water.level[1, 7] == pytest.approx(6.0 - 0.1 * (7 + 11) / 3)
    assert wetness.solve(height, state, rain, 0.3).level[1, 7] == -np.inf


@pytest.mark.parametrize("seed", range(4))
def test_volume_is_conserved_and_water_never_stands_above_an_open_edge(seed: int) -> None:
    height, state = rough(seed)
    rain = np.random.default_rng(seed).random(height.shape)
    for rainfall in (0.0, 0.3, 0.8, 1.5):
        water = wetness.solve(height, state, rain, rainfall)
        assert water.standing + water.drained == pytest.approx(water.rained, abs=1e-9)
        wet = water.puddle > 0
        assert wet.any() == (rainfall > 0.0)
        assert (state[wet] == FLOOR).all()
        assert not wet[:, -2].any(), "the cells at the open edge drain"
        # A puddle's dry neighbours on the floor are no lower than its surface.
        for a, b in (((slice(None, -1),), (slice(1, None),)), ((..., slice(None, -1)), (..., slice(1, None)))):
            for here, there in ((a, b), (b, a)):
                shore = wet[here] & ~wet[there] & (state[there] == FLOOR)
                assert (height[there][shore] >= water.level[here][shore] - 1e-9).all()
                touching = wet[here] & wet[there]
                assert np.allclose(water.level[here][touching], water.level[there][touching], atol=1e-9)


@pytest.mark.parametrize("seed", range(4))
def test_more_rain_never_shrinks_a_puddle(seed: int) -> None:
    height, state = rough(seed)
    rain = np.random.default_rng(seed).random(height.shape)
    before = np.full(height.shape, -np.inf)
    for rainfall in np.linspace(0.0, 1.5, 16):
        level = wetness.solve(height, state, rain, float(rainfall)).level
        assert (level >= before - 1e-9).all()
        before = level


def test_a_wall_holds_the_water_an_open_edge_lets_go() -> None:
    height = np.tile(np.linspace(5.0, 0.0, 40), (30, 1))  # downhill to the last column
    state = np.full(height.shape, FLOOR, dtype=np.uint8)
    state[[0, -1]], state[:, 0], state[:, -1] = WALL, WALL, WALL
    walled = wetness.solve(height, state, np.ones_like(height), 1.0)
    assert (walled.puddle[1:-1, -2] > 0).all()
    assert walled.drained == pytest.approx(0.0, abs=1e-9)


def test_the_floor_is_read_from_the_scene() -> None:
    height, state = wetness.floor_of(hall(), HALL, np.zeros(len(hall()), dtype=bool))
    pad = (state.shape[0] - HALL.shape[0]) // 2

    def at(x: float, z: float) -> int:
        return int(state[pad + int((z + 1.5) / 0.02), pad + int((x + 2.0) / 0.02)])

    assert at(1.0, 1.0) == at(1.97, 0.0) == at(-1.95, 1.45) == FLOOR
    assert at(0.0, 0.0) == at(0.15, -0.15) == WALL, "the inside of a column is solid"
    assert at(-2.1, 0.0) == at(1.0, 1.6) == WALL
    assert at(2.1, 0.0) == VOID, "past the open edge there is no floor"
    assert np.abs(height).max() < 1e-6


def test_a_mirrored_column_is_solid_too() -> None:
    column = box(-0.2, 0.2, 0.0, 2.5, -0.2, 0.2)[:, ::-1]  # as a mirrored node leaves it: counter-clockwise
    floor = quad((-2, 0, -1.5), (2, 0, -1.5), (2, 0, 1.5), (-2, 0, 1.5))
    triangles = np.concatenate([floor, column])
    mirrored = np.array([False] * len(floor) + [True] * len(column))
    _, state = wetness.floor_of(triangles, HALL, mirrored)
    assert state[state.shape[0] // 2, state.shape[1] // 2] == WALL


def test_seams_between_floor_modules_and_at_walls_do_not_drain() -> None:
    parts = [
        quad((-2, 0, -1.5), (-0.013, 0, -1.5), (-0.013, 0, 1.5), (-2, 0, 1.5)),  # a 26 mm gap in the middle
        quad((0.013, 0, -1.5), (1.97, 0, -1.5), (1.97, 0, 1.5), (0.013, 0, 1.5)),  # ends 30 mm short of a wall
        box(2.0, 2.2, -0.2, 2.5, -1.7, 1.7),
    ]
    triangles = np.concatenate(parts)
    _, state = wetness.floor_of(triangles, HALL, np.zeros(len(triangles), dtype=bool))
    pad = (state.shape[0] - HALL.shape[0]) // 2
    middle = state[state.shape[0] // 2, pad:-pad]
    assert not (middle == VOID).any()


def test_clearance_is_continuous_across_the_shoreline() -> None:
    height, state = rough(1, (140, 180))
    water = wetness.solve(height, state, np.ones_like(height), 0.7)
    clearance = wetness.clearance_of(height, state, water, 0.02)
    floor = state == FLOOR
    wet = clearance > 0.0
    assert 0.05 < wet[floor].mean() < 0.95
    for here, there in (
        ((slice(None, -1), slice(None)), (slice(1, None), slice(None))),
        ((slice(None), slice(None, -1)), (slice(None), slice(1, None))),
    ):
        both = floor[here] & floor[there]
        step = np.abs(clearance[here] - clearance[there])[both]
        ground = np.abs(height[here] - height[there])[both]
        # Beside a very small puddle the level runs steeply to the large one's next to it: that may add to the floor's
        # own step, but never more than the floor steps elsewhere, so no seam shows.
        assert (step - ground).max() < ground.max()
    assert (clearance[floor & (water.puddle == 0)] <= 0.0).all(), "no dry floor reads as under water"


def test_puddles_keep_to_the_floor_and_rain_to_the_opening() -> None:
    image = solved(roof=True)
    clearance = wetness.decode_clearance(image)
    assert image.shape == (150, 200, 4)
    assert (clearance > 0.0).mean() > 0.02
    soak = image[..., 2] / 255.0
    assert soak[75, 170] > 0.6 > 0.35 > soak[75, 20], "it rains in where the roof ends"
    silt = image[..., 3] / 255.0
    assert silt[1, 150] > silt[20, 150] or clearance[20, 150] > 0.002, "mud gathers along the wall"


def test_two_bakes_give_identical_bytes_and_the_seed_moves_the_puddles(tmp_path: Path) -> None:
    files = []
    for name in ("first", "second"):
        wetness.write(solved(), tmp_path / f"{name}.png")
        files.append((tmp_path / f"{name}.png").read_bytes())
    assert files[0] == files[1]
    other = Area(HALL.centre, HALL.size, settlement_scale_m=1.0, rainfall=1.0, seed=4)
    assert not np.array_equal(solved(other), solved())


def test_settlement_does_not_depend_on_the_grid() -> None:
    fine = wetness.settlement(np.array([0.5]), np.array([-0.3]), Area((0, 0, 0), (4, 3), cell=0.01))
    coarse = wetness.settlement(np.array([0.5]), np.array([-0.3]), Area((0, 0, 0), (9, 9), cell=0.1))
    assert fine[0] == coarse[0]
    z, x = np.mgrid[-10:10:0.1, -10:10:0.1]
    spread = np.ptp(np.percentile(wetness.settlement(x, z, Area((0, 0, 0), (4, 3), settlement_mm=9.0)), [2, 98]))
    assert 0.007 < spread < 0.011


def test_encoding_round_trips_and_write_keeps_an_existing_import(tmp_path: Path) -> None:
    values = np.linspace(-0.05, 0.13, 4001)
    image = np.zeros((1, len(values), 4), dtype=np.uint8)
    image[..., 0] = wetness._byte(values, *wetness.FINE_RANGE_M)
    image[..., 1] = wetness._byte(values, *wetness.COARSE_RANGE_M)
    png = tmp_path / "map.png"
    wetness.write(image, png)
    assert np.array_equal(np.asarray(Image.open(png)), image), "colour survives under zero alpha"
    error = np.abs(wetness.decode_clearance(image)[0] - np.clip(values, -0.04, 0.12))
    near = np.abs(values) < 0.0079
    assert error[near].max() <= 0.016 / 255 / 2 + 1e-9
    assert error.max() <= 0.16 / 255 / 2 + 1e-9
    settings = png.with_name("map.png.import")
    text = settings.read_text()
    assert "compress/mode=0" in text and "mipmaps/generate=true" in text and "fix_alpha_border=false" in text
    settings.write_text(text + "# kept")
    wetness.write(image, png)
    assert settings.read_text().endswith("# kept")


@pytest.mark.parametrize(
    "change",
    [
        {"cell": 0.0},
        {"cell": -1.0},
        {"cell": 0.0001},
        {"size": (0.0, 3.0)},
        {"size": (float("nan"), 3.0)},
        {"settlement_scale_m": 0.0},
        {"settlement_mm": -1.0},
        {"rainfall": 1.6},
        {"rainfall": -0.1},
        {"seed": -1},
        {"centre": (0.0, 9.0, 0.0)},  # no floor there
    ],
)
def test_bad_arguments_are_refused(change: dict[str, object]) -> None:
    settings = {"centre": (0.0, 0.0, 0.0), "size": (4.0, 3.0), **change}
    with pytest.raises(AaaError):
        solved(Area(**settings))  # type: ignore[arg-type]


def test_see_through_surfaces_neither_carry_nor_shelter() -> None:
    glass = box(-2.2, 2.0, 2.5, 2.7, -1.7, 1.7)
    triangles = np.concatenate([hall(), glass])
    classes = np.array([wear.SOLID] * len(hall()) + [wear.SEE_THROUGH] * len(glass), dtype=np.uint8)
    image, _ = wetness.compute(triangles, classes, HALL)
    assert np.array_equal(image, solved())


def test_names_become_snake_case() -> None:
    names = ["DeckWetness", "Basin floor", "HDMap2", "wet"]
    assert [wetness.snake_case(n) for n in names] == ["deck_wetness", "basin_floor", "hd_map2", "wet"]


PROJECT = """config_version=5

[application]
config/name="wetness test"
config/features=PackedStringArray("4.7")
"""
SHADER = """shader_type spatial;
uniform sampler2D wetness_map;
uniform vec3 wetness_origin;
uniform vec2 wetness_extent;
uniform float wetness_strength;
"""
SCENE = """[gd_scene format=3]

[ext_resource type="Script" path="res://addons/aaa_water/wetness_map.gd" id="1"]
[ext_resource type="Shader" path="res://wet.gdshader" id="2"]
{map}
[sub_resource type="ShaderMaterial" id="wet"]
shader = ExtResource("2")

[sub_resource type="PlaneMesh" id="floor"]
size = Vector2(4, 3)

[sub_resource type="BoxMesh" id="column"]
size = Vector3(0.4, 2, 0.4)

[node name="Level" type="Node3D"]

[node name="Floor" type="MeshInstance3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 1, 0.5, 2)
mesh = SubResource("floor")

[node name="Column" type="MeshInstance3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 1, 1.4, 2)
mesh = SubResource("column")

[node name="MirroredColumn" type="MeshInstance3D" parent="."]
transform = Transform3D(-1, 0, 0, 0, 1, 0, 0, 0, 1, 2, 1.4, 2)
mesh = SubResource("column")

[node name="MainFloor" type="Node3D" parent="." node_paths=PackedStringArray()]
transform = Transform3D({basis}, 1, 0.5, 2)
script = ExtResource("1")
size = Vector2(4, 3)
settlement_scale_m = 1.0
rainfall = 1.0
seed = 3
materials = Array[ShaderMaterial]([SubResource("wet")])
{use}"""
CHECK = """extends SceneTree


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var level := (load("res://level.tscn") as PackedScene).instantiate()
	root.add_child(level)
	var map: Node3D = level.get_node("MainFloor")
	var material: ShaderMaterial = map.get(&"materials")[0]
	var values := []
	for z in 15:
		for x in 20:
			values.append(map.call(&"clearance_at", Vector3(-1.0 + 0.2 * x + 0.11, 7.0, 0.5 + 0.2 * z + 0.11)))
	var origin: Vector3 = material.get_shader_parameter(&"wetness_origin")
	var extent: Vector2 = material.get_shader_parameter(&"wetness_extent")
	var strength: float = material.get_shader_parameter(&"wetness_strength")
	var second: Node3D = (map.get_script() as GDScript).new()
	second.set(&"materials", map.get(&"materials"))
	level.add_child(second)
	var second_holds: int = second.call(&"apply")
	level.remove_child(map)
	print("BUILD CHECK " + JSON.stringify({
		"clearance": values, "origin": [origin.x, origin.y, origin.z], "extent": [extent.x, extent.y],
		"strength": strength, "outside": map.get(&"OUTSIDE"),
		"state": second.call(&"aaa_get_state")["wetness"].size(), "second_holds": second_holds,
		"released_strength": material.get_shader_parameter(&"wetness_strength"),
		"second_holds_after_release": second.call(&"apply"),
	}))
	second.free()
	map.free()
	quit()
"""
STILL = "1, 0, 0, 0, 1, 0, 0, 0, 1"
TURNED = "0, 0, 1, 0, 1, 0, -1, 0, 0"


@pytest.mark.godot
def test_the_command_bakes_a_scene_and_the_node_reads_it_back(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    from aaa_platform import process
    from aaa_platform.godot import Godot

    project = tmp_path / "project"
    shutil.copytree(ADDON, project / "addons" / "aaa_water", ignore=shutil.ignore_patterns("shaders"))
    (project / "project.godot").write_text(PROJECT, encoding="utf-8")
    (project / "wet.gdshader").write_text(SHADER, encoding="utf-8")
    scene = project / "level.tscn"
    scene.write_text(SCENE.format(map="", use="", basis=TURNED), encoding="utf-8")
    monkeypatch.setenv("AAA_PROJECT", str(project))
    with pytest.raises(AaaError, match="rotated"):
        wetness.bake(Godot(Settings.load()), "res://level.tscn")
    scene.write_text(SCENE.format(map="", use="", basis=STILL), encoding="utf-8")
    assert cli.main(["wetness", "res://level.tscn"]) == 0, capsys.readouterr()
    capsys.readouterr()

    sidecar = json.loads((project / "level_wetness.json").read_text(encoding="utf-8"))
    stats = sidecar["maps"]["main_floor"]
    assert stats["texture"] == "res://level_wetness_main_floor.png" and stats["shape_xz"] == [200, 150]
    assert stats["puddles"] > 0
    image = np.asarray(Image.open(project / "level_wetness_main_floor.png"))
    # Both columns are solid (0.4 m squares and their outlines), so Godot's winding and the mirror flag are read right.
    assert stats["floor_share"] == pytest.approx(1.0 - 2 * 0.4**2 / 12.0, abs=0.005)

    scene.write_text(
        SCENE.format(
            map='[ext_resource type="Texture2D" path="res://level_wetness_main_floor.png" id="3"]\n',
            use='map = ExtResource("3")\n',
            basis=STILL,
        ),
        encoding="utf-8",
    )
    check = project / "check.gd"
    check.write_text(CHECK, encoding="utf-8")
    settings = Settings.load()
    Godot(settings).import_assets()
    run = process.run(
        [str(settings.require_godot()), "--headless", "--path", str(project), "--script", "res://check.gd"], timeout=120
    )
    lines = run.lines_with("BUILD CHECK ")
    assert lines, run.output[-3000:]
    got = json.loads(lines[0].split("BUILD CHECK ", 1)[1])
    assert got["origin"] == [-1.0, 0.5, 0.5] and got["extent"] == pytest.approx([4.0, 3.0])
    assert got["strength"] == 1.0
    # Every sample point is a texel centre: the node reads exactly the bytes that were baked.
    expected = wetness.decode_clearance(image)[5::10, 5::10]
    assert np.allclose(np.array(got["clearance"]).reshape(15, 20), expected, atol=2e-6)
    assert got["second_holds"] == 0 and "already belongs to map" in run.output
    assert got["released_strength"] == 0.0 and got["second_holds_after_release"] == 1
