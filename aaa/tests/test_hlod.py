"""HLOD proxies (`aaa hlod`, hlod.py, hlod_bake.py): one mesh and one material that stand in for a world cell, the same
every time, with nothing missing, and known to be stale when a source changes."""

from __future__ import annotations

import json
import shutil
from collections.abc import Iterator
from dataclasses import replace
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import hlod, hlod_bake
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

CHECK = "res://addons/aaa_world/hlod_check.gd"
CELL = "res://cell/cell.tscn"
PROXY = "res://hlod/cell"
PROJECT = """config_version=5

[application]

config/name="hlod test"
config/features=PackedStringArray("4.7", "Forward Plus")
"""


def square(z: float = 0.0, size: float = 4.0) -> np.ndarray:
    """Two triangles facing +Z, clockwise from the front as Godot has them."""
    a, b, c, d = (0, 0, z), (size, 0, z), (size, size, z), (0, size, z)
    return np.array([[a, c, b], [a, d, c]], np.float32)


# --- the numbers, without Godot -----------------------------------------------------------------------------------


def test_normals_point_out_of_the_front() -> None:
    area, normal = hlod_bake.areas_and_normals(square())
    assert area.tolist() == [8.0, 8.0]
    assert normal.tolist() == [[0, 0, 1], [0, 0, 1]]


def test_distances_are_to_the_surface_not_to_its_corners() -> None:
    points = np.array([[1.3, 2.1, 0.5], [5.0, 2.0, 0.0], [2.0, 2.0, 0.0]], np.float32)
    assert hlod_bake.Surface(square(), 1000).distances(points) == pytest.approx([0.5, 1.0, 0.0], abs=1e-5)


def test_how_the_work_is_split_over_threads_changes_nothing(monkeypatch: pytest.MonkeyPatch) -> None:
    noise = np.random.default_rng(459)
    surface = hlod_bake.Surface(noise.random((500, 3, 3)).astype(np.float32), 2000)
    points = noise.random((5000, 3)).astype(np.float32)
    results = []
    for rows in (10**6, 100):
        monkeypatch.setattr(hlod_bake, "ROWS", rows)
        results.append(surface.distances(points))
    assert results[0].tobytes() == results[1].tobytes()

    def fail(rows: slice) -> None:
        if rows.start == 20:
            raise ValueError("in a thread")

    with pytest.raises(ValueError, match="in a thread"):
        hlod_bake.in_threads(fail, 50, 10)


def test_threads_keep_to_the_cores_and_the_time_allowed(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    limits = tmp_path / "cpu.max"
    monkeypatch.setattr(hlod_bake.os, "cpu_count", lambda: 64)
    monkeypatch.setattr(hlod_bake.os, "sched_getaffinity", lambda _: set(range(6)), raising=False)
    assert hlod_bake.workers(limits) == 6, "no container"
    for text, expected in (
        ("max 100000", 6),
        ("200000 100000", 2),
        ("50000 100000", 1),
        ("900000 100000", 6),
        ("?", 6),
    ):
        limits.write_text(text, encoding="ascii")
        assert hlod_bake.workers(limits) == expected, text
    monkeypatch.setattr(hlod_bake.os, "sched_getaffinity", lambda _: set(range(64)), raising=False)
    assert hlod_bake.workers(tmp_path / "none") == hlod_bake.MAX_WORKERS


def test_welding_keeps_places_in_the_same_order_however_large_the_cell() -> None:
    corners = np.random.default_rng(459).integers(-50, 50, (300, 3, 3)).astype(np.float32)
    position, index = hlod._weld(corners)
    assert np.array_equal(position[index], corners) and np.array_equal(
        position, np.unique(corners.reshape(-1, 3), axis=0)
    )
    corners[0, 0] = 40_000.0  # too wide for one number a place
    position, index = hlod._weld(corners)
    assert np.allclose(position[index], corners) and len(position) == len(np.unique(corners.reshape(-1, 3), axis=0))


def test_a_mipmap_level_is_the_average_of_what_it_covers() -> None:
    checks = (np.indices((8, 8)).sum(axis=0) % 2).astype(np.float32)[..., None]
    levels = hlod_bake.mipmaps(checks)
    assert [level.shape[0] for level in levels] == [8, 4, 2, 1]
    assert np.allclose(levels[1], 0.5)


def bake(source: np.ndarray, material: list[int], looks: list[hlod_bake.Look], proxy: np.ndarray) -> hlod_bake.Atlas:
    count = len(source)
    zeros = np.zeros(count, np.int64)
    soup = hlod_bake.Soup(
        source, source[..., :2] / 4.0, np.ones_like(source), np.array(material, np.int64), zeros, zeros
    )
    return hlod_bake.bake(soup, looks, proxy, proxy[..., :2] / 4.0, np.zeros(len(proxy), np.int64), 16, 16, 0.25)


def test_a_marking_just_above_the_road_does_not_mix_with_it() -> None:
    road, paint = square(), square(0.01)
    looks = [hlod_bake.Look(colour=(0.1, 0.1, 0.1)), hlod_bake.Look(colour=(0.9, 0.9, 0.9))]
    source = np.concatenate([road, paint])
    for proxy, expected in ((road, 0.1), (paint, 0.9)):
        assert np.allclose(bake(source, [0, 0, 1, 1], looks, proxy).albedo, expected, atol=0.01)


def test_a_wall_does_not_take_the_look_of_its_back() -> None:
    front = square()
    back = square(-0.05)[:, ::-1]
    looks = [hlod_bake.Look(colour=(1.0, 0.0, 0.0)), hlod_bake.Look(colour=(0.0, 0.0, 1.0))]
    atlas = bake(np.concatenate([front, back]), [0, 0, 1, 1], looks, square(-0.04))
    assert np.allclose(atlas.albedo, (1.0, 0.0, 0.0), atol=1e-3)


def test_a_triangle_thinner_than_a_texel_still_gets_texels() -> None:
    sliver = np.array([[[0.5, 0.501], [0.9, 0.501], [0.9, 0.5015]]], np.float32)
    covered, owner, weights = hlod_bake.texels(sliver, 16, 16)
    assert len(covered) > 5 and not owner.any()
    assert np.allclose(weights.sum(axis=1), 1.0) and (weights >= -1e-6).all()


def test_the_cut_off_keeps_the_leaves_cover() -> None:
    alpha = np.linspace(0.0, 0.6, 1000, dtype=np.float32)  # no texel is a whole leaf: 30 % cover in all
    assert (alpha >= hlod_bake.keep_coverage(alpha)).mean() == pytest.approx(0.3, abs=0.01)
    assert (alpha >= 0.5).mean() < 0.2, "a plain half would lose leaves"


@pytest.mark.parametrize(
    "options", [hlod.Options(max_error=0.0), hlod.Options(texel=0.0), hlod.Options(max_atlas=8192)]
)
def test_options_out_of_range_are_refused(options: hlod.Options) -> None:
    with pytest.raises(AaaError):
        options.check()


def test_an_import_file_counts_by_its_settings_only(tmp_path: Path) -> None:
    path = tmp_path / "a.png.import"
    digests = []
    for uid, mode in (("a", 0), ("b", 0), ("a", 2)):
        path.write_text(f'[remap]\n\nuid="uid://{uid}"\n\n[params]\n\ncompress/mode={mode}\n', encoding="utf-8")
        digests.append(hlod._digest(path))
    assert digests[0] == digests[1] != digests[2]


def signs_among(dense: int) -> tuple[hlod_bake.Soup, list[str]]:
    """A dense mesh, a ground and 100 signs of two triangles: by area and by corner count the signs hardly show."""
    noise = np.random.default_rng(459)
    crumbs = noise.random((dense, 1, 3)) * 4.0 + noise.random((dense, 3, 3)) * 0.02 + [20.0, 0.0, 20.0]
    ground = square(-9.0, 200.0)
    signs = np.concatenate([square(3.0, 0.1) + np.array([6 * (i % 10), 6 * (i // 10), 0]) for i in range(100)])
    position = np.concatenate([crumbs, ground, signs]).astype(np.float32)
    part = np.concatenate([np.zeros(dense, np.int64), [1, 1], 2 + np.arange(200) // 2])
    zeros = np.zeros(len(position), np.int64)
    return hlod_bake.Soup(position, position[..., :2], position, zeros, zeros, part), [str(i) for i in range(102)]


def test_every_part_is_measured_however_small() -> None:
    soup, parts = signs_among(400_000)
    points = hlod._points(soup.position, (soup.part, 16))
    counts = np.bincount(soup.part[points.triangle], minlength=len(parts))
    assert counts.min() >= 6, "all corners of a sign"
    assert hlod._fit(soup, points, soup.position, parts, 0.25)["parts_checked"] == len(parts)
    with pytest.raises(AaaError) as raised:
        hlod._fit(soup, points, soup.position[soup.part != 57], parts, 0.25)
    assert [entry["part"] for entry in raised.value.details["parts"]] == ["57"]


def test_a_part_with_no_point_is_an_error_not_a_pass() -> None:
    soup, parts = signs_among(1000)
    points = hlod._points(soup.position, (soup.part, 16))
    seen = soup.part[points.triangle] != 57
    with pytest.raises(AaaError) as raised:
        hlod._fit(soup, hlod.Points(points.where[seen], points.triangle[seen]), soup.position, parts, 0.25)
    assert raised.value.code == "hlod_unmeasured" and raised.value.details["parts"] == ["57"]


# --- where a proxy may go -----------------------------------------------------------------------------------------


def empty_project(folder: Path) -> Settings:
    project = folder / "project"
    project.mkdir()
    (project / "project.godot").write_text(PROJECT, encoding="utf-8")
    return replace(Settings.load(), project=project, artifacts=folder / "artifacts")


@pytest.mark.parametrize(
    "prefix", ["", "res://", "res://hlod/", "res://.", "res://a/..", "res://../x", "/tmp/x", 'res://a"b', "res://a\nb"]
)
def test_a_prefix_that_names_no_file_in_the_project_is_refused(tmp_path: Path, prefix: str) -> None:
    settings = empty_project(tmp_path)
    (settings.project / "a.tscn").write_text("[gd_scene format=3]\n", encoding="utf-8")
    before = sorted(tmp_path.rglob("*"))
    with pytest.raises(AaaError) as raised:
        Platform(settings).hlod("res://a.tscn", prefix)
    assert raised.value.code == "bad_path"
    with pytest.raises(AaaError):
        Platform(settings).hlod_check(prefix)
    assert sorted(tmp_path.rglob("*")) == before


def test_only_the_files_of_the_same_cells_proxy_are_replaced(tmp_path: Path) -> None:
    settings = empty_project(tmp_path)
    target = settings.project / "far"

    def refused() -> bool:
        try:
            hlod._refuse_strangers(settings, target, "res://far", "res://a.tscn")
        except AaaError as error:
            assert error.code == "bad_path"
            return True
        return False

    assert not refused()
    (settings.project / "far_orm.png").write_bytes(b"mine")
    assert refused(), "a picture no build made"
    (settings.project / "far_orm.png").unlink()
    (settings.project / "far.json").write_text('{"mine": 1}', encoding="utf-8")
    assert refused(), "some other json"
    hlod._begin(target, "res://far", "res://a.tscn")
    (settings.project / "far.res").write_bytes(b"half")
    assert not refused(), "a build that stopped half way can be run again"
    assert hlod.check(settings, "res://far")["reasons"] == ["the last build did not finish"]
    hlod._begin(target, "res://far", "res://b/a.tscn")
    assert refused(), "another cell of the same name"


# --- a whole cell -------------------------------------------------------------------------------------------------


def make_project(folder: Path) -> Settings:
    """A project with the generic cell of hlod_check.gd and nothing else."""
    base = Settings.load()
    project = folder / "project"
    shutil.copytree(base.project / "addons" / "aaa_world", project / "addons" / "aaa_world")
    (project / "project.godot").write_text(PROJECT, encoding="utf-8")
    settings = replace(base, project=project, artifacts=folder / "artifacts")
    platform = Platform(settings)
    platform.build(CHECK, ["textures", "res://cell"])
    platform.build(CHECK, ["cell", "res://cell"])
    return settings


@pytest.fixture(scope="module")
def built(tmp_path_factory: pytest.TempPathFactory) -> Iterator[tuple[Settings, dict[str, Any]]]:
    if Settings.load().godot is None:
        pytest.skip("needs godot (see docs/SETUP.md)")
    settings = make_project(tmp_path_factory.mktemp("hlod"))
    yield settings, Platform(settings).hlod(CELL, PROXY)


def files(settings: Settings) -> dict[str, bytes]:
    folder = settings.project / "hlod"
    return {path.name: path.read_bytes() for path in sorted(folder.iterdir()) if path.suffix != ".import"}


@pytest.mark.godot
def test_the_proxy_is_one_small_draw_with_nothing_missing(built: tuple[Settings, dict[str, Any]]) -> None:
    _, report = built
    print({key: report[key] for key in ("seconds", "source", "proxy", "fit", "atlas")})
    assert report["built"] and report["seconds"] <= 60.0
    assert report["proxy"]["surfaces"] == 1
    # Measured 2026-12-31: 85,650 triangles to 2,904.
    assert report["proxy"]["triangles"] < 0.05 * report["source"]["triangles"]
    assert report["proxy"]["bounds"] == pytest.approx(report["source"]["bounds"], abs=0.25)
    assert report["fit"]["cell_to_proxy_max"] <= 0.252 and report["fit"]["proxy_to_cell_max"] <= 0.25
    assert report["fit"]["parts_checked"] == report["parts"], "each part was measured, the lone hydrant too"
    assert report["skipped"] == [{"part": "Bird", "reason": "in the group aaa_no_hlod"}]
    assert report["warnings"] == []


@pytest.mark.godot
def test_every_material_is_in_its_group_and_in_the_atlas(built: tuple[Settings, dict[str, Any]]) -> None:
    settings, report = built
    groups = {Path(entry["name"]).stem: entry["group"] for entry in report["materials"]}
    assert groups == {
        **dict.fromkeys(("asphalt", "paint", "brick", "glass", "roofing", "metal", "lamp", "red"), "solid"),
        "cloth": "solid_double_sided",
        "leaf": "cut_out_double_sided",
    }
    assert sum(entry["source_triangles"] for entry in report["materials"]) == report["source"]["triangles"]
    assert sum(group["source_triangles"] for group in report["groups"].values()) == report["source"]["triangles"]
    assert all(group["proxy_triangles"] > 0 for group in report["groups"].values())
    folder = settings.project / "hlod"
    albedo = np.asarray(Image.open(folder / "cell_albedo.png").convert("RGBA")).astype(int)
    for name, colour in {
        "paint": (230, 230, 219),
        "glass": (20, 28, 36),
        "roofing": (128, 125, 117),
        "cloth": (26, 64, 166),
        "red": (204, 15, 13),
        "leaf": (77, 117, 38),
    }.items():
        assert (np.abs(albedo[..., :3] - colour).max(axis=2) <= 4).sum() >= 10, f"no texel shows {name}"
    orm = np.asarray(Image.open(folder / "cell_orm.png").convert("RGB")).astype(int)
    assert ((orm[..., 2] > 250) & (np.abs(orm[..., 1] - 102) < 4)).any(), "the lamp posts are metal"
    glow = np.asarray(Image.open(folder / "cell_emission.png").convert("RGB"))
    assert glow.max() == 255 and (glow.max(axis=2) > 0).mean() < 0.1, "only the lamps glow"
    assert (albedo[..., 3] < 128).any(), "the leaves are cut out"


@pytest.mark.godot
def test_the_manifest_names_every_source_and_output(built: tuple[Settings, dict[str, Any]]) -> None:
    settings, report = built
    manifest = json.loads((settings.project / "hlod" / "cell.json").read_text(encoding="utf-8"))
    paths = {entry["path"] for entry in manifest["sources"]}
    # Straight from the cell, through an instanced scene, its mesh, that mesh's material and the material's texture.
    assert {CELL, "res://cell/panel.tscn", "res://cell/panel.res", "res://cell/brick.tres"} <= paths
    assert {"res://cell/brick.png", "res://cell/brick.png.import"} <= paths
    for entry in [*manifest["sources"], *manifest["outputs"]]:
        assert entry["sha256"] == hlod._digest(settings.inside_project(entry["path"]))
    assert "seconds" not in manifest and str(settings.project) not in json.dumps(manifest)
    assert report["source_sha256"] == manifest["source_sha256"]


@pytest.mark.godot
def test_the_same_cell_gives_the_same_bytes(built: tuple[Settings, dict[str, Any]], tmp_path: Path) -> None:
    settings, _ = built
    project = tmp_path / "project"  # its own import, and no proxy yet
    shutil.copytree(settings.project, project, ignore=shutil.ignore_patterns(".godot", "hlod"))
    other = replace(settings, project=project, artifacts=tmp_path / "artifacts")
    assert Platform(other).hlod(CELL, PROXY)["built"]
    first, second = files(settings), files(other)
    assert list(first) == list(second) and len(first) == 6
    assert [name for name in first if first[name] != second[name]] == []


@pytest.mark.godot
def test_a_changed_source_makes_the_proxy_stale(built: tuple[Settings, dict[str, Any]], tmp_path: Path) -> None:
    project = tmp_path / "project"
    shutil.copytree(built[0].project, project)
    settings = replace(built[0], project=project, artifacts=tmp_path / "artifacts")
    platform = Platform(settings)
    before = files(settings)
    assert platform.hlod_check(PROXY)["ok"]
    again = platform.hlod(CELL, PROXY)
    assert not again["built"] and again["ok"], "nothing changed, nothing to do"

    brick = project / "cell" / "brick.png"
    Image.new("RGB", (256, 256), (30, 160, 60)).save(brick)
    stale = platform.hlod_check(PROXY)
    assert not stale["ok"] and stale["reasons"] == ["source changed: res://cell/brick.png"]
    platform.import_assets()  # Godot fills in the .import files of the proxy's own pictures, which stay replaceable
    assert "uid=" in (project / "hlod" / "cell_albedo.png.import").read_text(encoding="utf-8")
    rebuilt = platform.hlod(CELL, PROXY)
    assert rebuilt["built"] and platform.hlod_check(PROXY)["ok"]
    after = files(settings)
    assert after["cell_albedo.png"] != before["cell_albedo.png"] and after["cell.res"] == before["cell.res"]

    (project / "hlod" / "cell_orm.png").unlink()
    assert platform.hlod_check(PROXY)["reasons"] == ["output missing: res://hlod/cell_orm.png"]
    (project / "cell" / "red.tres").unlink()
    assert "source missing: res://cell/red.tres" in platform.hlod_check(PROXY)["reasons"]
    (project / "hlod" / "cell.json").unlink()
    assert not platform.hlod_check(PROXY)["ok"], "a build that did not finish"


@pytest.mark.godot
def test_a_proxy_with_a_part_missing_is_refused(built: tuple[Settings, dict[str, Any]]) -> None:
    """The check itself: hold the cell against a proxy without its hydrant."""
    work = Path(built[1]["work"])
    dump = json.loads((work / "cell.json").read_text(encoding="utf-8"))
    _, kinds = hlod._looks(work, dump)
    soup, _, parts = hlod._soup(work, dump, kinds)
    hydrant = soup.part == parts.index("Hydrant")
    with pytest.raises(AaaError) as raised:
        hlod._fit(soup, hlod._points(soup.position, (soup.part, 16)), soup.position[~hydrant], parts, 0.25)
    assert raised.value.code == "hlod_incomplete"
    assert [entry["part"] for entry in raised.value.details["parts"]] == ["Hydrant"]


def snapshot(folder: Path) -> dict[str, bytes]:
    return {str(path): path.read_bytes() for path in folder.rglob("*") if path.is_file() and ".godot" not in path.parts}


@pytest.mark.parametrize("ending", hlod.TOUCHED)
@pytest.mark.parametrize("kind", ["orphan", "link inside", "link outside", "dangling link", "read-only", "folder"])
def test_a_file_that_may_not_be_replaced_stops_the_build_first(tmp_path: Path, ending: str, kind: str) -> None:
    """Through the whole of `aaa hlod`, for every file a build writes or removes."""
    settings = empty_project(tmp_path)
    project = settings.project
    (project / "a.tscn").write_text("[gd_scene format=3]\n", encoding="utf-8")
    hlod._begin(project / "far", "res://far", "res://a.tscn")  # this cell's own, but for what is put there now
    if kind == "orphan":
        (project / "far.json").unlink()
    victim, other = project / f"far{ending}", (tmp_path if kind == "link outside" else project) / "precious.json"
    other.write_text((project / "far.json").read_text() if kind != "orphan" else "mine", encoding="utf-8")
    if "link" in kind:
        if kind == "dangling link":
            other.unlink()
        victim.unlink(missing_ok=True)
        try:
            victim.symlink_to(other)
        except OSError:
            pytest.skip("no symbolic links here")
    elif kind == "folder":
        victim.unlink(missing_ok=True)
        victim.mkdir()
    elif kind == "read-only":
        if ending != ".json":
            victim.write_bytes(b"ours")
        victim.chmod(0o444)
    else:
        victim.write_bytes(b"mine")
    before = snapshot(tmp_path)
    with pytest.raises(AaaError) as raised:
        Platform(settings).hlod("res://a.tscn", "res://far", force=True)
    assert raised.value.code == "bad_path"
    assert snapshot(tmp_path) == before and (victim.exists() or victim.is_symlink())


def test_a_source_picture_keeps_its_import_settings(tmp_path: Path) -> None:
    settings = empty_project(tmp_path)
    with pytest.raises(AaaError):
        hlod._refuse_sources(settings, settings.project / "far", ["res://a.tscn", "res://far_orm.png.import"])


BOX = """[sub_resource type="BoxMesh" id="box"]
size = Vector3(4, 4, 4)

"""


def small_cell(settings: Settings, name: str, resources: str, nodes: str) -> str:
    text = f'[gd_scene format=3]\n\n{resources}{BOX}[node name="Cell" type="Node3D"]\n{nodes}'
    (settings.project / f"{name}.tscn").write_text(text, encoding="utf-8")
    return f"res://{name}.tscn"


@pytest.mark.godot
def test_a_build_never_overwrites_what_the_cell_is_made_from(tmp_path: Path) -> None:
    settings = empty_project(tmp_path)
    platform = Platform(settings)
    small_cell(settings, "panel", "", '[node name="Box" type="MeshInstance3D" parent="."]\nmesh = SubResource("box")\n')
    panel = settings.project / "panel.tscn"
    before = panel.read_bytes()
    cell = small_cell(
        settings,
        "uses",
        '[ext_resource type="PackedScene" path="res://panel.tscn" id="1"]\n',
        '[node name="Panel" parent="." instance=ExtResource("1")]\n',
    )
    for prefix in ("res://panel", "res://uses", "res://./panel"):
        with pytest.raises(AaaError) as raised:
            platform.hlod(cell, prefix, force=True)
        assert raised.value.code == "bad_path"
    with pytest.raises(AaaError):  # the check on every source, not only the one on files of unknown origin
        hlod._refuse_sources(settings, settings.project / "PANEL", ["res://panel.tscn"])
    assert panel.read_bytes() == before
    assert platform.hlod(cell)["built"]


@pytest.mark.godot
@pytest.mark.parametrize("inside", [False, True], ids=["shader file", "shader in the scene"])
def test_a_changed_shader_include_makes_the_proxy_stale(tmp_path: Path, inside: bool) -> None:
    settings = empty_project(tmp_path)
    platform = Platform(settings)
    code = (
        'shader_type spatial;\n#include "one.gdshaderinc"\nuniform sampler2D albedo_texture;\n'
        "void fragment() { vec4 t = texture(albedo_texture, UV); ALBEDO = t.rgb; cut(t.a); }\n"
    )
    (settings.project / "one.gdshaderinc").write_text('#include "res://two.gdshaderinc"\n', encoding="utf-8")
    two = settings.project / "two.gdshaderinc"
    two.write_text("void cut(float a) { }\n", encoding="utf-8")
    picture = Image.new("RGBA", (8, 8), (255, 255, 255, 255))
    picture.paste((255, 255, 255, 0), (0, 0, 4, 8))
    picture.save(settings.project / "leaf.png")
    (settings.project / "leaf.gdshader").write_text(code, encoding="utf-8")
    shader = "SubResource" if inside else "ExtResource"
    quoted = code.replace('"', '\\"')
    cell = small_cell(
        settings,
        "cell",
        ("" if inside else '[ext_resource type="Shader" path="res://leaf.gdshader" id="shader"]\n')
        + '[ext_resource type="Texture2D" path="res://leaf.png" id="leaf"]\n'
        + (f'[sub_resource type="Shader" id="shader"]\ncode = "{quoted}"\n' if inside else "")
        + f'[sub_resource type="ShaderMaterial" id="look"]\nshader = {shader}("shader")\n'
        + 'shader_parameter/albedo_texture = ExtResource("leaf")\n',
        '[node name="Box" type="MeshInstance3D" parent="."]\nmesh = SubResource("box")\n'
        'material_override = SubResource("look")\n',
    )
    platform.import_assets()
    report = platform.hlod(cell)
    assert {"res://one.gdshaderinc", "res://two.gdshaderinc"} <= {entry["path"] for entry in report["sources"]}
    assert list(report["groups"]) == ["solid"] and platform.hlod_check("res://hlod/cell")["ok"]
    two.write_text("void cut(float a) { if (a < 0.5) discard; }\n", encoding="utf-8")
    assert platform.hlod_check("res://hlod/cell")["reasons"] == ["source changed: res://two.gdshaderinc"]
    again = platform.hlod(cell)
    assert again["built"] and list(again["groups"]) == ["cut_out"]


@pytest.mark.godot
def test_what_is_not_baked_is_named(tmp_path: Path) -> None:
    settings = empty_project(tmp_path)
    copies = "1, 0, 0, 9, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 0, 1"
    cell = small_cell(
        settings,
        "cell",
        '[sub_resource type="Gradient" id="g"]\n[sub_resource type="GradientTexture2D" id="bumps"]\n'
        'gradient = SubResource("g")\n[sub_resource type="StandardMaterial3D" id="rough"]\n'
        'normal_enabled = true\nnormal_texture = SubResource("bumps")\n[sub_resource type="BoxMesh" id="tile"]\n'
        '[sub_resource type="MultiMesh" id="many"]\ntransform_format = 1\nuse_colors = true\ninstance_count = 1\n'
        f'mesh = SubResource("tile")\nbuffer = PackedFloat32Array({copies})\n'
        '[sub_resource type="MeshLibrary" id="tiles"]\nitem/0/mesh = SubResource("tile")\n',
        '[node name="Box" type="MeshInstance3D" parent="."]\nmesh = SubResource("box")\n'
        'material_override = SubResource("rough")\n'
        '[node name="Flat" type="MeshInstance3D" parent="."]\ntransform = Transform3D(0,0,0,0,0,0,0,0,0,0,0,0)\n'
        'mesh = SubResource("box")\n'
        '[node name="Many" type="MultiMeshInstance3D" parent="."]\nmultimesh = SubResource("many")\n'
        '[node name="Tiles" type="GridMap" parent="."]\nmesh_library = SubResource("tiles")\n'
        '[node name="Stain" type="Decal" parent="."]\n',
    )
    report = Platform(settings).hlod(cell)
    assert {entry["part"]: entry["reason"] for entry in report["skipped"]} == {
        "Tiles": "GridMap is not baked",
        "Stain": "Decal is not baked",
        "Flat": "its triangles have no area",
    }
    assert report["parts"] == report["fit"]["parts_checked"] == 2
    assert len(report["warnings"]) == 2
    assert any("normal map is not baked" in line for line in report["warnings"])
    assert any("Many" in line and "colours" in line for line in report["warnings"])


@pytest.mark.godot
@pytest.mark.render
def test_the_proxy_looks_like_the_cell_from_500_metres(built: tuple[Settings, dict[str, Any]], tmp_path: Path) -> None:
    settings, _ = built
    platform = Platform(settings)
    lines = platform.build(CHECK, ["compare", CELL, f"{PROXY}.tscn", str(tmp_path / "views")], rendered=True)["lines"]
    views = json.loads(next(line for line in lines if line.startswith("BUILD HLODCHECK "))[16:])["views"]
    assert len(views) == 5
    for view in views:
        print(view)
        # Measured on llvmpipe, 2026-12-31: overlap 0.998 to 1.000, light -0.02 to +0.09 stops, 123 to 219 draws to 1.
        assert view["iou"] >= 0.98, view
        assert abs(view["stops"]) <= 0.25, view
        assert view["proxy"]["visible_draws"] == 1 < 50 < view["cell"]["visible_draws"], view
