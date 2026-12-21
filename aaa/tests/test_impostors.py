"""Octahedral impostors (`aaa impostor`, impostors.py, impostor.gdshader): the baked quad must look like the
model it stands for, from directions between the baked frames."""

from __future__ import annotations

import json
import shutil
from pathlib import Path

import numpy as np
import pytest

from aaa_platform import impostors
from aaa_platform.config import Settings
from aaa_platform.service import Platform

FOLDER = "res://_impostor_test"


def test_bleed_fills_clear_pixels_from_the_nearest_covered_one() -> None:
    rgb = np.zeros((4, 4, 3), np.uint8)
    rgb[0, 0] = (200, 10, 10)
    rgb[3, 3] = (10, 10, 200)
    covered = np.zeros((4, 4), bool)
    covered[0, 0] = covered[3, 3] = True
    out = impostors.bleed(rgb, covered)
    assert tuple(out[0, 1]) == (200, 10, 10) and tuple(out[3, 2]) == (10, 10, 200)
    assert tuple(out[0, 0]) == (200, 10, 10), "covered pixels keep their colour"
    assert not impostors.bleed(rgb, np.zeros((4, 4), bool)).any()


@pytest.mark.godot
@pytest.mark.render
def test_an_impostor_looks_like_its_model_between_frames(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    folder = settings.inside_project(FOLDER)
    try:
        platform.build("res://addons/aaa_render/impostor_check.gd", ["model", f"{FOLDER}/model.tscn"])
        baked = platform.impostor(f"{FOLDER}/model.tscn", f"{FOLDER}/model_impostor", frames=12, frame_size=128)
        assert baked["frames"] == 12 and 0.05 < baked["coverage_min"] <= baked["coverage_max"] < 0.5
        assert (folder / "model_impostor.tscn").is_file() and (folder / "model_impostor_albedo.png.import").is_file()
        # Albedo VRAM-compressed, normal + depth lossless (impostors.IMPORT).
        assert "compress/mode=2" in (folder / "model_impostor_albedo.png.import").read_text(encoding="utf-8")
        assert "compress/mode=0" in (folder / "model_impostor_normal.png.import").read_text(encoding="utf-8")
        platform.import_assets()
        lines = platform.build(
            "res://addons/aaa_render/impostor_check.gd",
            ["compare", f"{FOLDER}/model.tscn", f"{FOLDER}/model_impostor.tscn", str(tmp_path / "views")],
            rendered=True,
        )["lines"]
        views = json.loads(next(line for line in lines if line.startswith("BUILD IMPOSTORCHECK "))[20:])["views"]
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    assert len(views) == 9 and sum(view["orthographic"] for view in views) == 2
    print("iou, colour:", [(round(view["iou"], 3), round(view["colour_difference"], 3)) for view in views])
    for view in views:
        # Measured on an RTX 3080 (2026-12-20), far views: IoU 0.96-0.98, colour 0.004-0.035. Without the depth
        # (parallax) step: IoU from 0.87. With a frame drawn upside down: IoU 0.39-0.50, colour 0.17-0.25. With
        # back-face normals flipped twice (the alpha card's back lit as its front): colour up to 0.074.
        # Orthographic, the model 20 radii off-centre (a directional shadow cascade), with the view direction taken
        # from the camera's position as first written: IoU 0.51-0.60; along the camera's axis: 0.97.
        # With the sun's shadows on (2026-12-21, PR 15 review): lit on the flat quad, colour up to 0.066 (straight
        # shadow wedges where the camera's quad and the shadow quad cross); lit at the frames' surface it passes.
        assert view["iou"] >= 0.92, view
        assert view["colour_difference"] <= 0.06, view


def test_the_pool_trees_are_impostors_outside_the_hall_and_the_lightmap() -> None:
    """pool.tscn is edited by hand (a rebuild churns hundreds of lines), so check it against build_pool.gd: every
    tree is an instance of the baked impostor, kept out of the lightmap bake (gi_mode 0), and stands north of the
    hall (the sun is south, so no tree shadow falls inside), 25 m or more from its north wall."""
    import math
    import re

    game = Path(__file__).resolve().parents[1] / "game"
    builder = (game / "slices/pool/build_pool.gd").read_text(encoding="utf-8")
    listed = re.search(r"const TREES := \[(.*?)\n\]", builder, re.S)
    assert listed, "build_pool.gd has no TREES list"
    wanted = [tuple(float(v) for v in row.split(",")) for row in re.findall(r"\[([-\d., ]+)\]", listed.group(1))]
    scene = (game / "slices/pool/pool.tscn").read_text(encoding="utf-8")
    resource = re.search(r'path="res://impostors/jacaranda_tree.tscn" id="([^"]+)"', scene)
    assert resource, "pool.tscn does not use the jacaranda impostor"
    nodes = re.findall(
        r'\[node name="jacaranda_\d+" parent="Trees"[^\n]*instance=ExtResource\("([^"]+)"\)\]\n'
        r"transform = Transform3D\(([^)]*)\)\ngi_mode = 0\n",
        scene,
    )
    assert len(nodes) == len(wanted) == 7
    for (resource_id, numbers), (x, z, yaw, scale) in zip(nodes, wanted, strict=True):
        assert resource_id == resource.group(1)
        m = [float(v) for v in numbers.split(",")]
        assert math.isclose(m[4], scale, abs_tol=1e-4) and math.isclose(m[9], x) and math.isclose(m[11], z)
        assert math.isclose(math.degrees(math.atan2(m[2], m[0])) % 360.0, yaw, abs_tol=1e-3)
        assert z <= -6.0 - 25.0, "north of the hall and 25 m or more from its north wall (z = -6)"
        assert math.isclose(m[0] ** 2 + m[2] ** 2, scale**2, rel_tol=1e-4), "uniform scale"
    assert (game / "impostors/jacaranda_tree_albedo.png").is_file()
    assert (game / "impostors/jacaranda_tree_normal.png").is_file()


@pytest.mark.godot
@pytest.mark.render
def test_a_shadermaterial_card_bakes_its_colour_and_cut_out(settings: Settings) -> None:
    """A model whose card is drawn by a ShaderMaterial (wind foliage) has no BaseMaterial3D fields to read. The baker
    takes the albedo and normal textures and the cut-off from the shader's parameters (usual names), so the normal
    and depth passes keep the card's cut-out. This model's colour and cut-out also survive the old plain draw; the
    test pins the new path (`shader_surfaces`) and that the result stays red and cut out."""
    from PIL import Image

    platform = Platform(settings)
    folder = settings.inside_project(FOLDER)
    try:
        platform.build("res://addons/aaa_render/impostor_check.gd", ["shader-model", f"{FOLDER}/card.tscn"])
        baked = platform.impostor(f"{FOLDER}/card.tscn", f"{FOLDER}/card_impostor", frames=4, frame_size=64)
        albedo = np.asarray(Image.open(folder / "card_impostor_albedo.png").convert("RGBA")).astype(float)
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    assert baked["shader_surfaces"] == 1
    covered = albedo[..., 3] > 127
    assert covered.any() and not covered.all(), "the clear corners of the card are cut out"
    r, g, b = (albedo[..., i][covered].mean() for i in range(3))
    assert r > 180 and g < 70 and b < 70, f"the disc is red, not white: {(r, g, b)}"


@pytest.mark.godot
@pytest.mark.render
def test_the_swap_to_the_impostor_pops_where_godot_swaps_and_stays_under_the_budget(settings: Settings) -> None:
    # The test model hands over to its impostor at 12 radii (the impostor's visibility range, 10 % margin, the
    # model's parts as its visibility children) while the camera dollies from 0.8 to 1.2 times that, the bounding
    # sphere filling the frame height at the swap (the worst case).
    platform = Platform(settings)
    folder = settings.inside_project(FOLDER)
    try:
        platform.build("res://addons/aaa_render/impostor_check.gd", ["model", f"{FOLDER}/model.tscn"])
        platform.impostor(f"{FOLDER}/model.tscn", f"{FOLDER}/model_impostor", frames=12, frame_size=128)
        platform.import_assets()
        runs = {
            fade: platform.impostor_swap(
                f"{FOLDER}/model.tscn", f"{FOLDER}/model_impostor.tscn", fade, out=f"{FOLDER}/swap_{fade}"
            )
            for fade in ("off", "self", "dependencies")
        }
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    for fade, run in runs.items():
        print("POP", fade, run["pop"], run["worst_pair"], run["swap_window"])
    hard = runs["off"]
    # The hard swap's worst pair is the swap itself: from the first frame at distance + margin (the margin is
    # hysteresis moving out) to the next, where the impostor shows (observed one frame after the crossing).
    swap = hard["swap_window"][0]
    assert hard["worst_pair"] == [swap, swap + 1], hard
    assert hard["pop"] <= 0.02, hard
    for fade in ("self", "dependencies"):  # crossfades: their worst pair falls inside their window
        first, last = runs[fade]["swap_window"]
        assert first - 1 <= runs[fade]["worst_pair"][0] <= last, runs[fade]
