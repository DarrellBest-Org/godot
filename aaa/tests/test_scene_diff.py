"""Semantic diff and three-way merge for Godot text scenes (T15: scene_diff.py)."""

from __future__ import annotations

import dataclasses
import difflib
import json
import math
import re
import time
import tracemalloc
from pathlib import Path

import pytest

from aaa_platform import cli, scene_diff
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

GAME_DIR = Path(__file__).resolve().parents[1] / "game"

BASE_SCENE = """[gd_scene load_steps=5 format=3]

[ext_resource type="Script" path="res://player.gd" id="1_a"]
[ext_resource type="Material" path="res://mat_wood.tres" id="2_b"]

[sub_resource type="CapsuleShape3D" id="capsule"]
radius = 0.3
height = 1.8

[sub_resource type="StandardMaterial3D" id="mat_paint"]
roughness = 0.5
metallic = 0.0

[node name="Root" type="Node3D" unique_id=10]
script = ExtResource("1_a")

[node name="Shape" type="CollisionShape3D" parent="." unique_id=11]
shape = SubResource("capsule")

[node name="Crate" type="MeshInstance3D" parent="." unique_id=12]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0)
material_override = ExtResource("2_b")

[node name="Lamp" type="OmniLight3D" parent="." unique_id=13]
light_energy = 2.0
omni_range = 8.0

[node name="Head" type="Node3D" parent="." unique_id=14]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 1.65, 0)

[node name="Camera" type="Camera3D" parent="Head" unique_id=15 groups=["aaa_view"]]
fov = 72.0
near = 0.05

[node name="Flashlight" type="SpotLight3D" parent="Head" unique_id=16]
light_energy = 6.0
spot_range = 18.0

[node name="Rig" type="Node3D" parent="." unique_id=17]

[node name="Panel" type="MeshInstance3D" parent="." unique_id=18]
material_override = SubResource("mat_paint")

[connection signal="tree_entered" from="Head" to="." method="_on_head_entered"]
"""

# GDScript checked in the @pytest.mark.godot test: loads and instantiates every merged scene in Godot headless.
OPEN_CHECK_GD = """extends SceneTree


func _initialize() -> void:
\tvar args: PackedStringArray = OS.get_cmdline_user_args()
\tvar results: Array[Dictionary] = []
\tfor raw_path in args:
\t\tvar scene_path: String = String(raw_path)
\t\tvar res: Resource = ResourceLoader.load(scene_path, "", ResourceLoader.CACHE_MODE_IGNORE)
\t\tif res == null or not (res is PackedScene):
\t\t\tpush_error("Failed to load PackedScene: %s" % scene_path)
\t\t\tquit(1)
\t\t\treturn
\t\tvar packed: PackedScene = res as PackedScene
\t\tif not packed.can_instantiate():
\t\t\tpush_error("Cannot instantiate PackedScene: %s" % scene_path)
\t\t\tquit(1)
\t\t\treturn
\t\tvar root: Node = packed.instantiate()
\t\tif root == null:
\t\t\tpush_error("instantiate() returned null: %s" % scene_path)
\t\t\tquit(1)
\t\t\treturn
\t\tvar paths: Array[String] = []
\t\t_collect_paths(root, ".", paths)
\t\tvar head: Node = root.get_node_or_null(NodePath("Head"))
\t\tif head == null:
\t\t\thead = root.get_node_or_null(NodePath("RigHead"))
\t\tvar cam: Node = head.get_node_or_null(NodePath("Camera")) if head != null else null
\t\tvar cam_fov: float = (cam as Camera3D).fov if cam is Camera3D else -1.0
\t\tvar head_connected: bool = (
\t\t\thead != null and head.is_connected(&"tree_entered", Callable(root, &"_on_head_entered"))
\t\t)
\t\tvar remote_node: Node = root.get_node_or_null(NodePath("Remote"))
\t\tvar remote_path_str: String = ""
\t\tif remote_node is RemoteTransform3D:
\t\t\tremote_path_str = String((remote_node as RemoteTransform3D).remote_path)
\t\tvar holder_node: Node = root.get_node_or_null(NodePath("Holder"))
\t\tvar holder_targets: Array[String] = []
\t\tif holder_node != null:
\t\t\tvar raw_targets: Variant = holder_node.get("targets")
\t\t\tif raw_targets is Array:
\t\t\t\tfor item in raw_targets:
\t\t\t\t\tif item is Node:
\t\t\t\t\t\tholder_targets.append(String((item as Node).name))
\t\tresults.append({
\t\t\t"scene": scene_path,
\t\t\t"root_name": String(root.name),
\t\t\t"node_count": paths.size(),
\t\t\t"paths": paths,
\t\t\t"camera_fov": cam_fov,
\t\t\t"head_connected": head_connected,
\t\t\t"remote_path": remote_path_str,
\t\t\t"holder_targets": holder_targets,
\t\t})
\t\troot.free()
\tprint("BUILD SCENE_DIFF %s" % JSON.stringify({"ok": true, "scenes": results}))
\tquit(0)


func _collect_paths(node: Node, prefix: String, out: Array[String]) -> void:
\tout.append(prefix)
\tfor child in node.get_children():
\t\tvar child_node: Node = child as Node
\t\tvar child_name: String = String(child_node.name)
\t\tvar child_path: String = child_name if prefix == "." else "%s/%s" % [prefix, child_name]
\t\t_collect_paths(child_node, child_path, out)
"""


def _make_large_scene(
    node_count: int,
    *,
    id_prefix: str = "a",
    move_idx: int | None = None,
    rename_idx: int | None = None,
    reparent_idx: int | None = None,
    add_extra: str | None = None,
    edit_energy_idx: int | None = None,
    reverse_ext: bool = False,
) -> str:
    """Generates a deterministic ``node_count``-node ``.tscn`` with ext/sub resources and nested groups."""
    exts = [
        f'[ext_resource type="Script" path="res://a.gd" id="1_{id_prefix}"]',
        f'[ext_resource type="Material" path="res://b.tres" id="2_{id_prefix}"]',
        f'[ext_resource type="PackedScene" path="res://c.glb" id="3_{id_prefix}"]',
    ]
    if reverse_ext:
        exts.reverse()
    lines: list[str] = [
        "[gd_scene format=3]",
        "",
        *exts,
        "",
        f'[sub_resource type="BoxMesh" id="BoxMesh_{id_prefix}1"]',
        "size = Vector3(1, 1, 1)",
        "",
        f'[sub_resource type="StandardMaterial3D" id="Mat_{id_prefix}1"]',
        "roughness = 0.6",
        "",
        '[node name="World" type="Node3D"]',
        f'script = ExtResource("1_{id_prefix}")',
        "",
    ]
    # 10 group containers (indices 1..10) + remaining leaf nodes distributed across them.
    groups = 10
    for g in range(groups):
        lines.append(f'[node name="Zone_{g}" type="Node3D" parent="."]')
        lines.append("")
    leaves = node_count - 1 - groups
    for i in range(leaves):
        g = i % groups
        parent = f"Zone_{g}"
        name = f"Item_{i:05d}"
        if reparent_idx == i:
            parent = f"Zone_{(g + 1) % groups}"
        if rename_idx == i:
            name = f"RenamedItem_{i:05d}"
        x = float(i % 100)
        z = float(i // 100)
        if move_idx == i:
            x += 5.0
            z -= 12.0
        lines.append(f'[node name="{name}" type="MeshInstance3D" parent="{parent}"]')
        lines.append(f"transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, {x:g}, 0, {z:g})")
        lines.append(f'mesh = SubResource("BoxMesh_{id_prefix}1")')
        if edit_energy_idx == i:
            lines.append("transparency = 0.25")
        lines.append("")
    if add_extra is not None:
        lines.append(f'[node name="{add_extra}" type="Node3D" parent="Zone_0"]')
        lines.append("transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 1, 2, 3)")
        lines.append("")
    return "\n".join(lines)


def _merge_scenarios() -> dict[str, tuple[str, str, str]]:
    """Named clean-merge scenarios shared between pure-Python tests and the Godot open test."""
    # 1. Two edits to different nodes (plus independent property edits on one shared node and one sub-resource).
    ours_1 = (
        BASE_SCENE.replace("0, 0, 0)", "4, 0, -3)")
        .replace("fov = 72.0", "fov = 60.0")
        .replace("roughness = 0.5", "roughness = 0.8")
    )
    theirs_1 = (
        BASE_SCENE.replace("light_energy = 2.0", "light_energy = 5.0")
        .replace("near = 0.05", "near = 0.1")
        .replace("metallic = 0.0", "metallic = 0.3")
        + '\n[node name="Barrel" type="Node3D" parent="." unique_id=99]\n'
        "transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, -2, 0, 1)\n"
    )

    # 2. Colliding ExtResource and SubResource IDs + renumbered base IDs + nested SubResources.
    ours_2 = (
        BASE_SCENE.replace('id="1_a"', 'id="10_x"')
        .replace('ExtResource("1_a")', 'ExtResource("10_x")')
        .replace(
            '[ext_resource type="Material" path="res://mat_wood.tres" id="2_b"]',
            '[ext_resource type="Material" path="res://mat_wood.tres" id="20_x"]\n'
            '[ext_resource type="Script" path="res://extra_a.gd" id="99_clash"]',
        )
        .replace('ExtResource("2_b")', 'ExtResource("20_x")')
        .replace(
            '[sub_resource type="StandardMaterial3D" id="mat_paint"]',
            '[sub_resource type="BoxMesh" id="Mesh_clash"]\nsize = Vector3(2, 2, 2)\n\n'
            '[sub_resource type="StandardMaterial3D" id="mat_paint"]',
        )
        + '\n[node name="AddedOurs" type="MeshInstance3D" parent="." unique_id=500]\n'
        'script = ExtResource("99_clash")\n'
        'mesh = SubResource("Mesh_clash")\n'
    )
    theirs_2 = (
        BASE_SCENE.replace(
            '[ext_resource type="Material" path="res://mat_wood.tres" id="2_b"]',
            '[ext_resource type="Material" path="res://mat_wood.tres" id="2_b"]\n'
            '[ext_resource type="Script" path="res://extra_b.gd" id="99_clash"]',
        ).replace(
            '[sub_resource type="StandardMaterial3D" id="mat_paint"]',
            '[sub_resource type="StandardMaterial3D" id="Inner_clash"]\nalbedo_color = Color(0.8, 0.2, 0.2, 1)\n\n'
            '[sub_resource type="SphereMesh" id="Mesh_clash"]\nmaterial = SubResource("Inner_clash")\n\n'
            '[sub_resource type="StandardMaterial3D" id="mat_paint"]',
        )
        + '\n[node name="AddedTheirs" type="MeshInstance3D" parent="." unique_id=500]\n'
        'script = ExtResource("99_clash")\n'
        'mesh = SubResource("Mesh_clash")\n'
    )

    # 3. Structural merge: ours renames Head -> RigHead; theirs edits Head/Camera.fov and adds Head/Sensor.
    ours_3 = (
        BASE_SCENE.replace('[node name="Head"', '[node name="RigHead"')
        .replace('parent="Head"', 'parent="RigHead"')
        .replace('from="Head"', 'from="RigHead"')
    )
    theirs_3 = (
        BASE_SCENE.replace("fov = 72.0", "fov = 55.0")
        + '\n[node name="Sensor" type="Node3D" parent="Head" unique_id=77]\n'
    )

    # 4. NodePath + node_paths + identical add-add container with distinct children.
    np_base = """[gd_scene format=3]

[ext_resource type="Script" path="res://holder.gd" id="1_h"]

[node name="Root" type="Node3D" unique_id=1]

[node name="Target" type="Node3D" parent="." unique_id=2]

[node name="Remote" type="RemoteTransform3D" parent="." unique_id=3]
remote_path = NodePath("../Target")

[node name="Holder" type="Node3D" parent="." unique_id=4 node_paths=PackedStringArray("targets")]
script = ExtResource("1_h")
targets = [NodePath("../Target")]
"""
    np_ours = (
        np_base.replace('[node name="Target"', '[node name="NewTarget"')
        + '\n[node name="Props" type="Node3D" parent="." unique_id=50]\n'
        + '\n[node name="Chair" type="Node3D" parent="Props" unique_id=51]\n'
    )
    np_theirs = (
        np_base
        + '\n[node name="Props" type="Node3D" parent="." unique_id=50]\n'
        + '\n[node name="Table" type="Node3D" parent="Props" unique_id=52]\n'
    )

    return {
        "parallel_edits": (BASE_SCENE, ours_1, theirs_1),
        "colliding_ids": (BASE_SCENE, ours_2, theirs_2),
        "structural_rename": (BASE_SCENE, ours_3, theirs_3),
        "node_paths_and_containers": (np_base, np_ours, np_theirs),
    }


# --- 1. Diff accuracy: moved, renamed, added, reparented, changed resource ---------------------------------


def test_diff_reports_move_rename_add_reparent_and_resource_each_once() -> None:
    edited = (
        BASE_SCENE.replace("0, 0, 0)", "3, 0, -4)")  # move Crate by exactly 5.0 m
        .replace('[node name="Lamp"', '[node name="Lantern"')  # rename Lamp -> Lantern
        .replace(
            '[node name="Flashlight" type="SpotLight3D" parent="Head" unique_id=16]',
            '[node name="Flashlight" type="SpotLight3D" parent="Rig" unique_id=16]',
        )  # reparent Head/Flashlight -> Rig/Flashlight
        .replace("radius = 0.3", "radius = 0.5")  # change CapsuleShape3D resource
        + '\n[node name="Barrel" type="MeshInstance3D" parent="." unique_id=99]\n'  # add node
    )
    report = scene_diff.diff_scenes(BASE_SCENE, edited)
    assert report["ok"] is True and report["changed"] is True
    assert report["change_count"] == 5, report["summary"]

    by_kind = {c["kind"]: c for c in report["changes"]}
    assert set(by_kind) == {"node_moved", "node_renamed", "node_added", "node_reparented", "resource_changed"}

    moved = by_kind["node_moved"]
    assert moved["path"] == "Crate"
    assert moved["from"] == [0.0, 0.0, 0.0] and moved["to"] == [3.0, 0.0, -4.0]
    assert math.isclose(moved["distance"], 5.0, abs_tol=1e-4)
    assert "Moved node Crate" in moved["summary"] and "(5.00 m)" in moved["summary"]

    renamed = by_kind["node_renamed"]
    assert renamed["old_path"] == "Lamp" and renamed["path"] == "Lantern"
    assert "Renamed node Lamp to Lantern" in renamed["summary"]

    added = by_kind["node_added"]
    assert added["path"] == "Barrel" and "Added node Barrel" in added["summary"]

    reparented = by_kind["node_reparented"]
    assert reparented["old_path"] == "Head/Flashlight" and reparented["path"] == "Rig/Flashlight"
    assert "Reparented node Head/Flashlight to Rig/Flashlight" in reparented["summary"]

    res = by_kind["resource_changed"]
    assert res["resource_type"] == "CapsuleShape3D" and res["used_by"] == ["Shape.shape"]
    assert res["changes"] == {"radius": {"before": "0.3", "after": "0.5"}}
    assert res["summary"] == "Changed resource CapsuleShape3D (Shape.shape): radius 0.3 -> 0.5"


def test_diff_without_unique_ids_and_subtree_rename_or_reparent_reports_once() -> None:
    # Strip unique_ids completely (hand-authored .tscn like player.tscn) and rename parent Head -> UpperBody.
    no_uid_base = re.sub(r" unique_id=\d+", "", BASE_SCENE)
    parent_renamed = (
        no_uid_base.replace('[node name="Head"', '[node name="UpperBody"')
        .replace('parent="Head"', 'parent="UpperBody"')
        .replace('from="Head"', 'from="UpperBody"')
    )
    r1 = scene_diff.diff_scenes(no_uid_base, parent_renamed)
    assert r1["change_count"] == 1, r1["summary"]
    assert r1["changes"][0]["kind"] == "node_renamed"
    assert r1["changes"][0]["old_path"] == "Head" and r1["changes"][0]["path"] == "UpperBody"

    # Reparent Head subtree under Rig without unique_ids: children must NOT be reported separately.
    subtree_reparented = (
        no_uid_base.replace(
            '[node name="Head" type="Node3D" parent="."]', '[node name="Head" type="Node3D" parent="Rig"]'
        )
        .replace('parent="Head"', 'parent="Rig/Head"')
        .replace('from="Head"', 'from="Rig/Head"')
    )
    r2 = scene_diff.diff_scenes(no_uid_base, subtree_reparented)
    assert r2["change_count"] == 1, r2["summary"]
    assert r2["changes"][0]["kind"] == "node_reparented"
    assert r2["changes"][0]["old_path"] == "Head" and r2["changes"][0]["path"] == "Rig/Head"


def test_reordered_and_renumbered_ids_are_no_change() -> None:
    # Reorder ext_resources and sub_resources, rename every ID, randomize every unique_id, drop load_steps.
    reordered = """[gd_scene format=3]

[ext_resource type="Material" path="res://mat_wood.tres" id="99_wood"]
[ext_resource type="Script" path="res://player.gd" id="77_script"]

[sub_resource type="StandardMaterial3D" id="StandardMaterial3D_zz9"]
metallic = 0.0
roughness = 0.5

[sub_resource type="CapsuleShape3D" id="CapsuleShape3D_aa1"]
height = 1.8
radius = 0.3

[node name="Root" type="Node3D" unique_id=910]
script = ExtResource("77_script")

[node name="Shape" type="CollisionShape3D" parent="." unique_id=911]
shape = SubResource("CapsuleShape3D_aa1")

[node name="Crate" type="MeshInstance3D" parent="." unique_id=912]
material_override = ExtResource("99_wood")

[node name="Lamp" type="OmniLight3D" parent="." unique_id=913]
omni_range = 8.0
light_energy = 2.0

[node name="Head" type="Node3D" parent="." unique_id=914]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 1.65, 0)

[node name="Camera" type="Camera3D" parent="Head" unique_id=915 groups=["aaa_view"]]
near = 0.05
fov = 72.0

[node name="Flashlight" type="SpotLight3D" parent="Head" unique_id=916]
spot_range = 18.0
light_energy = 6.0

[node name="Rig" type="Node3D" parent="." unique_id=917]

[node name="Panel" type="MeshInstance3D" parent="." unique_id=918]
material_override = SubResource("StandardMaterial3D_zz9")

[connection signal="tree_entered" from="Head" to="." method="_on_head_entered"]
"""
    report = scene_diff.diff_scenes(BASE_SCENE, reordered)
    assert report["ok"] is True and report["changed"] is False and report["change_count"] == 0, report["summary"]
    assert report["summary"] == "No changes."


# --- 2. Three-way merge: clean merges and named conflicts --------------------------------------------------


def test_clean_three_way_merges_and_determinism() -> None:
    scenarios = _merge_scenarios()
    for name, (base, ours, theirs) in scenarios.items():
        first = scene_diff.merge_scenes(base, ours, theirs)
        second = scene_diff.merge_scenes(base, ours, theirs)
        assert first["ok"] is True and first["conflicts"] == [], (name, first)
        assert first["merged"] == second["merged"], f"{name} merge must be deterministic"
        parsed = scene_diff.parse_scene(first["merged"], source=name)
        assert len(parsed.nodes) >= 4

    # Verify parallel_edits kept BOTH sides' changes and zero extra changes.
    m1 = scene_diff.merge_scenes(*scenarios["parallel_edits"])
    d1 = scene_diff.diff_scenes(BASE_SCENE, m1["merged"])
    kinds = sorted(c["kind"] for c in d1["changes"])
    assert kinds == [
        "node_added",
        "node_moved",
        "node_property_changed",
        "node_property_changed",
        "node_property_changed",
        "resource_changed",
    ], d1["summary"]
    res_change = next(c for c in d1["changes"] if c["kind"] == "resource_changed")
    assert res_change["changes"] == {
        "roughness": {"before": "0.5", "after": "0.8"},
        "metallic": {"before": "0.0", "after": "0.3"},
    }

    # Verify colliding_ids kept both AddedOurs and AddedTheirs with distinct scripts, meshes, and unique_ids.
    m2 = scene_diff.merge_scenes(*scenarios["colliding_ids"])
    s2 = scene_diff.parse_scene(m2["merged"])
    ext_by_id = {e.id: e.path for e in s2.ext_resources}
    sub_by_id = {s.id: s for s in s2.sub_resources}
    node_by_name = {n.name: n for n in s2.nodes}
    assert len({n.unique_id for n in s2.nodes if n.unique_id is not None}) == len(s2.nodes)
    ours_script_id = re.search(r'ExtResource\("([^"]+)"\)', node_by_name["AddedOurs"].properties["script"])
    theirs_script_id = re.search(r'ExtResource\("([^"]+)"\)', node_by_name["AddedTheirs"].properties["script"])
    assert ours_script_id and theirs_script_id
    assert ext_by_id[ours_script_id.group(1)] == "res://extra_a.gd"
    assert ext_by_id[theirs_script_id.group(1)] == "res://extra_b.gd"
    # Topological check: SphereMesh's material SubResource must be declared BEFORE SphereMesh.
    sub_order = [s.id for s in s2.sub_resources]
    sphere = next(s for s in s2.sub_resources if s.type == "SphereMesh")
    mat_ref = re.search(r'SubResource\("([^"]+)"\)', sphere.properties["material"])
    assert mat_ref and sub_order.index(mat_ref.group(1)) < sub_order.index(sphere.id)
    assert sub_by_id[mat_ref.group(1)].type == "StandardMaterial3D"

    # Verify structural_rename placed Sensor under RigHead, updated Camera.fov and remapped connection.
    m3 = scene_diff.merge_scenes(*scenarios["structural_rename"])
    s3 = scene_diff.parse_scene(m3["merged"])
    paths3 = {n.path: n for n in s3.nodes}
    assert "RigHead/Camera" in paths3 and paths3["RigHead/Camera"].properties["fov"] == "55.0"
    assert "RigHead/Sensor" in paths3 and "Head" not in paths3
    assert s3.connections[0].from_path == "RigHead"

    # Identical edit on both sides is NOT a conflict.
    same = BASE_SCENE.replace("fov = 72.0", "fov = 64.0")
    m_same = scene_diff.merge_scenes(BASE_SCENE, same, same)
    assert m_same["ok"] is True and m_same["conflicts"] == []


def test_conflicting_edits_produce_named_conflicts() -> None:
    # 1. Same node property edited differently.
    ours = BASE_SCENE.replace("fov = 72.0", "fov = 60.0")
    theirs = BASE_SCENE.replace("fov = 72.0", "fov = 90.0")
    res = scene_diff.merge_scenes(BASE_SCENE, ours, theirs)
    assert res["ok"] is False and res["conflict_count"] == 1
    c = res["conflicts"][0]
    assert c["kind"] == "property_conflict" and c["property"] == "fov" and "Head/Camera" in c["path"]
    assert (c["base"], c["ours"], c["theirs"]) == ("72.0", "60.0", "90.0")

    # 2. Same sub-resource property edited differently.
    ours_r = BASE_SCENE.replace("radius = 0.3", "radius = 0.4")
    theirs_r = BASE_SCENE.replace("radius = 0.3", "radius = 0.6")
    res_r = scene_diff.merge_scenes(BASE_SCENE, ours_r, theirs_r)
    assert res_r["ok"] is False and res_r["conflict_count"] == 1
    cr = res_r["conflicts"][0]
    assert cr["kind"] == "resource_property_conflict" and cr["property"] == "radius"
    assert cr["resource_type"] == "CapsuleShape3D" and "Shape.shape" in cr["used_by"]

    # 3. Delete vs modify conflict.
    ours_del = BASE_SCENE.replace(
        '[node name="Lamp" type="OmniLight3D" parent="." unique_id=13]\nlight_energy = 2.0\nomni_range = 8.0\n\n', ""
    )
    theirs_mod = BASE_SCENE.replace("light_energy = 2.0", "light_energy = 9.0")
    res_dm = scene_diff.merge_scenes(BASE_SCENE, ours_del, theirs_mod)
    assert res_dm["ok"] is False and res_dm["conflicts"][0]["kind"] == "delete_modify_conflict"
    assert res_dm["conflicts"][0]["path"] == "Lamp"

    # 4. Both sides rename the same node differently.
    res_rn = scene_diff.merge_scenes(
        BASE_SCENE,
        BASE_SCENE.replace('[node name="Lamp"', '[node name="Torch"'),
        BASE_SCENE.replace('[node name="Lamp"', '[node name="Lantern"'),
    )
    assert res_rn["ok"] is False and res_rn["conflicts"][0]["kind"] == "rename_conflict"


# --- 3. Real scene proof & 10,000-node performance/memory limit --------------------------------------------


def test_real_scenes_round_trip_and_beat_raw_git_diff() -> None:
    # Real pool.tscn (5,281 lines, format=4, multiline _surfaces PackedByteArray, 130 editables, shared override UIDs).
    pool_text = (GAME_DIR / "slices/pool/pool.tscn").read_text(encoding="utf-8")
    pool_parsed = scene_diff.parse_scene(pool_text, source="pool.tscn")
    assert pool_parsed.format == 4 and len(pool_parsed.nodes) > 400 and len(pool_parsed.editables) > 50
    assert scene_diff.diff_scenes(pool_text, scene_diff.serialize_scene(pool_parsed))["change_count"] == 0

    # Fault 1: no-op and parallel merge on real pool.tscn must succeed with 0 conflicts, preserving nested
    # override parent paths, shared internal unique_ids, and parent_id_path attributes intact.
    pool_noop = scene_diff.merge_scenes(pool_text, pool_text, pool_text)
    assert pool_noop["ok"] is True and pool_noop["conflict_count"] == 0, pool_noop.get("summary")
    assert scene_diff.diff_scenes(pool_text, pool_noop["merged"])["change_count"] == 0
    pool_merged_parsed = scene_diff.parse_scene(pool_noop["merged"], source="pool_merged.tscn")
    col_overrides = [n for n in pool_merged_parsed.nodes if n.name == "CollisionShape3D" and n.is_override]
    assert len(col_overrides) >= 20
    assert all(n.parent is not None and "/" in n.parent for n in col_overrides)
    wall_cols = [n for n in col_overrides if n.parent and "wall_solid_2x4_" in n.parent]
    assert len(wall_cols) >= 5 and all(n.unique_id == 102201997 for n in wall_cols)
    assert all("parent_id_path" in n.header_attrs for n in wall_cols)

    # Parallel edits on two distinct nodes in real pool.tscn merge cleanly.
    pool_ours = pool_text.replace("wetness = 0.5", "wetness = 0.7", 1)
    pool_theirs = pool_text.replace("fog_density = ", "fog_density = ", 1).replace(
        "volumetric_fog_length = 40.0", "volumetric_fog_length = 50.0", 1
    )
    pool_par = scene_diff.merge_scenes(pool_text, pool_ours, pool_theirs)
    assert pool_par["ok"] is True and pool_par["conflict_count"] == 0, pool_par.get("summary")
    assert "wetness = 0.7" in pool_par["merged"] and "volumetric_fog_length = 50.0" in pool_par["merged"]

    # Real grove.tscn with every ext_resource/sub_resource ID and node unique_id regenerated (as Godot does on
    # rebuild), plus one real edit: move CoastLiveOak 2 m and add a camera view.
    grove_a = (GAME_DIR / "slices/grove/grove.tscn").read_text(encoding="utf-8")
    grove_parsed = scene_diff.parse_scene(grove_a, source="grove.tscn")
    id_map_ext = {e.id: f"{i + 1}_newid" for i, e in enumerate(reversed(grove_parsed.ext_resources))}
    id_map_sub = {s.id: f"{s.type}_new{i}" for i, s in enumerate(grove_parsed.sub_resources)}
    grove_b = grove_a
    for old_id, new_id in id_map_ext.items():
        grove_b = grove_b.replace(f'"{old_id}"', f'"{new_id}"')
    for old_id, new_id in id_map_sub.items():
        grove_b = grove_b.replace(f'"{old_id}"', f'"{new_id}"')
    grove_b = re.sub(r"unique_id=(\d+)", lambda m: f"unique_id={int(m.group(1)) + 77}", grove_b)
    grove_b = grove_b.replace("-16, 0, 1)", "-14, 0, 1)")
    grove_b += '\n[node name="view_extra" type="Camera3D" parent="." unique_id=9999 groups=["aaa_view"]]\nfov = 50.0\n'

    raw_diff_lines = [
        line
        for line in difflib.unified_diff(grove_a.splitlines(), grove_b.splitlines(), lineterm="")
        if (line.startswith("+") or line.startswith("-")) and not line.startswith(("+++", "---"))
    ]
    semantic = scene_diff.diff_scenes(grove_a, grove_b)
    assert semantic["change_count"] == 2, semantic["summary"]
    assert len(raw_diff_lines) >= 150, f"expected noisy raw diff, got {len(raw_diff_lines)} lines"
    print(f"PROOF GROVE raw_diff_lines={len(raw_diff_lines)} semantic_changes={semantic['change_count']}")
    print(semantic["summary"])


def test_ten_thousand_node_scene_within_time_and_memory_budget() -> None:
    """Cost limit: 10,000-node scene diff in <= 2.0 s (test allows 2x = 4.0 s on slow CI hardware)."""
    base_10k = _make_large_scene(10_000, id_prefix="base")
    ours_10k = _make_large_scene(
        10_000, id_prefix="ours", move_idx=42, rename_idx=100, reparent_idx=500, add_extra="NewBanner", reverse_ext=True
    )
    theirs_10k = _make_large_scene(10_000, id_prefix="theirs", edit_energy_idx=777, add_extra="NewPost")

    # Measure wall time without tracemalloc overhead, then measure peak allocation separately.
    t0 = time.perf_counter()
    diff_res = scene_diff.diff_scenes(base_10k, ours_10k)
    diff_s = time.perf_counter() - t0

    t1 = time.perf_counter()
    merge_res = scene_diff.merge_scenes(base_10k, ours_10k, theirs_10k)
    merge_s = time.perf_counter() - t1

    tracemalloc.start()
    scene_diff.diff_scenes(base_10k, ours_10k)
    _, diff_peak = tracemalloc.get_traced_memory()
    tracemalloc.reset_peak()
    scene_diff.merge_scenes(base_10k, ours_10k, theirs_10k)
    _, merge_peak = tracemalloc.get_traced_memory()
    tracemalloc.stop()

    assert diff_res["change_count"] == 4, diff_res["summary"]
    assert {c["kind"] for c in diff_res["changes"]} == {"node_moved", "node_renamed", "node_reparented", "node_added"}
    assert merge_res["ok"] is True and merge_res["stats"]["nodes"] == 10_002
    assert diff_s < 4.0, f"10,000-node diff took {diff_s:.3f} s (limit 2.0 s, 2x allowance 4.0 s)"
    assert merge_s < 6.0, f"10,000-node merge took {merge_s:.3f} s"
    metrics = {
        "nodes": 10_000,
        "diff_ms": round(diff_s * 1000.0, 1),
        "diff_peak_mb": round(diff_peak / (1024 * 1024), 1),
        "merge_ms": round(merge_s * 1000.0, 1),
        "merge_peak_mb": round(merge_peak / (1024 * 1024), 1),
    }
    print("PERF SCENE_DIFF " + json.dumps(metrics))


# --- 3b. Regression tests for review faults 1-8 ------------------------------------------------------------


def test_editable_override_ancestor_rename_and_node_paths_remapping() -> None:
    # Fault 1 (single-instance editable override): renaming instanced ancestor updates override's parent prefix.
    inst_base = """[gd_scene format=4]

[ext_resource type="PackedScene" path="res://wall.glb" id="1_w"]

[node name="Root" type="Node3D" unique_id=1]

[node name="WallA" parent="." unique_id=10 instance=ExtResource("1_w")]

[node name="CollisionShape3D" parent="WallA/WallA_col0" parent_id_path=PackedInt32Array(10, 99) index="0" unique_id=200]
disabled = false
"""
    inst_ours = inst_base.replace('[node name="WallA"', '[node name="WallNorth"').replace(
        'parent="WallA/WallA_col0"', 'parent="WallNorth/WallA_col0"'
    )
    inst_theirs = inst_base.replace("disabled = false", "disabled = true")
    inst_m = scene_diff.merge_scenes(inst_base, inst_ours, inst_theirs)
    assert inst_m["ok"] is True, inst_m
    inst_p = scene_diff.parse_scene(inst_m["merged"])
    col = next(n for n in inst_p.nodes if n.name == "CollisionShape3D")
    assert col.parent == "WallNorth/WallA_col0" and col.unique_id == 200 and col.properties["disabled"] == "true"

    # Fault 2: plain NodePath stays out of node_paths; Array[Node] stays in node_paths; both remap on rename.
    np_base, np_ours, np_theirs = _merge_scenarios()["node_paths_and_containers"]
    np_m = scene_diff.merge_scenes(np_base, np_ours, np_theirs)
    assert np_m["ok"] is True, np_m
    np_p = scene_diff.parse_scene(np_m["merged"])
    by_path = {n.path: n for n in np_p.nodes}
    assert by_path["Remote"].node_paths == []
    assert by_path["Remote"].properties["remote_path"] == 'NodePath("../NewTarget")'
    assert by_path["Holder"].node_paths == ["targets"]
    assert by_path["Holder"].properties["targets"] == '[NodePath("../NewTarget")]'
    # Fault 4: identical add-add container keeps BOTH ours' and theirs' children.
    assert "Props/Chair" in by_path and "Props/Table" in by_path
    assert sum(1 for n in np_p.nodes if n.name == "Props") == 1

    # Fault 2 conflict: deleting a NodePath target on ours while theirs adds a node pointing to it conflicts.
    del_target = (
        np_base.replace('[node name="Target" type="Node3D" parent="." unique_id=2]\n\n', "")
        .replace('remote_path = NodePath("../Target")\n', "")
        .replace('targets = [NodePath("../Target")]\n', "")
    )
    add_ref = (
        np_base
        + '\n[node name="Watcher" type="RemoteTransform3D" parent="." unique_id=9]\n'
        + 'remote_path = NodePath("../Target")\n'
    )
    np_conf = scene_diff.merge_scenes(np_base, del_target, add_ref)
    assert np_conf["ok"] is False and any(c["kind"] == "node_path_conflict" for c in np_conf["conflicts"])


def test_reparent_under_deleted_parent_shared_subresource_connections_order_and_header() -> None:
    # Fault 3: reparenting a surviving node under a parent deleted by the other side MUST conflict.
    ours_del_head = (
        BASE_SCENE.replace(
            '[node name="Head" type="Node3D" parent="." unique_id=14]\n'
            "transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 1.65, 0)\n\n",
            "",
        )
        .replace(
            '[node name="Camera" type="Camera3D" parent="Head" unique_id=15 groups=["aaa_view"]]\n'
            "fov = 72.0\nnear = 0.05\n\n",
            "",
        )
        .replace(
            '[node name="Flashlight" type="SpotLight3D" parent="Head" unique_id=16]\n'
            "light_energy = 6.0\nspot_range = 18.0\n\n",
            "",
        )
        .replace('[connection signal="tree_entered" from="Head" to="." method="_on_head_entered"]\n', "")
    )
    theirs_reparent_lamp = BASE_SCENE.replace(
        '[node name="Lamp" type="OmniLight3D" parent="." unique_id=13]',
        '[node name="Lamp" type="OmniLight3D" parent="Head" unique_id=13]',
    )
    res_f3 = scene_diff.merge_scenes(BASE_SCENE, ours_del_head, theirs_reparent_lamp)
    assert res_f3["ok"] is False and any(c["kind"] == "reparent_conflict" for c in res_f3["conflicts"]), res_f3

    # Fault 5: one side deletes Panel + unused mat_paint; other side adds Door referencing mat_paint -> revived!
    ours_drop_mat = BASE_SCENE.replace(
        '[sub_resource type="StandardMaterial3D" id="mat_paint"]\nroughness = 0.5\nmetallic = 0.0\n\n', ""
    ).replace(
        '[node name="Panel" type="MeshInstance3D" parent="." unique_id=18]\n'
        'material_override = SubResource("mat_paint")\n\n',
        "",
    )
    theirs_use_mat = (
        BASE_SCENE
        + '\n[node name="Door" type="MeshInstance3D" parent="." unique_id=88]\n'
        + 'material_override = SubResource("mat_paint")\n'
    )
    res_f5 = scene_diff.merge_scenes(BASE_SCENE, ours_drop_mat, theirs_use_mat)
    assert res_f5["ok"] is True and 'SubResource("sb:' not in res_f5["merged"], res_f5
    p5 = scene_diff.parse_scene(res_f5["merged"])
    door = next(n for n in p5.nodes if n.name == "Door")
    mat_id_m = re.search(r'SubResource\("([^"]+)"\)', door.properties["material_override"])
    assert mat_id_m and any(s.id == mat_id_m.group(1) and s.type == "StandardMaterial3D" for s in p5.sub_resources)

    # Fault 5b: sub-resource extra header attr changed by theirs is preserved.
    theirs_sr_extra = BASE_SCENE.replace(
        '[sub_resource type="StandardMaterial3D" id="mat_paint"]',
        '[sub_resource type="StandardMaterial3D" id="mat_paint" resource_local_to_scene=true]',
    )
    res_f5b = scene_diff.merge_scenes(BASE_SCENE, BASE_SCENE, theirs_sr_extra)
    assert res_f5b["ok"] is True and "resource_local_to_scene=true" in res_f5b["merged"]

    # Fault 6: multi-bind connections preserved; delete-vs-modify and dangling connection/editable conflict.
    mb_base = (
        BASE_SCENE
        + '[connection signal="pressed" from="Rig" to="." method="_on_btn" binds=[0]]\n'
        + '[connection signal="pressed" from="Rig" to="." method="_on_btn" binds=[1]]\n'
    )
    mb_m = scene_diff.merge_scenes(mb_base, mb_base, mb_base)
    assert mb_m["ok"] is True and len(scene_diff.parse_scene(mb_m["merged"]).connections) == 3

    conn_del = BASE_SCENE.replace(
        '[connection signal="tree_entered" from="Head" to="." method="_on_head_entered"]\n', ""
    )
    conn_mod = BASE_SCENE.replace('method="_on_head_entered"]', 'method="_on_head_entered" flags=3]')
    res_c_dm = scene_diff.merge_scenes(BASE_SCENE, conn_del, conn_mod)
    assert res_c_dm["ok"] is False and res_c_dm["conflicts"][0]["kind"] == "connection_conflict"

    del_lamp = BASE_SCENE.replace(
        '[node name="Lamp" type="OmniLight3D" parent="." unique_id=13]\nlight_energy = 2.0\nomni_range = 8.0\n\n', ""
    )
    add_lamp_conn = BASE_SCENE + '[connection signal="tree_entered" from="Lamp" to="." method="_on_head_entered"]\n'
    res_c_dang = scene_diff.merge_scenes(BASE_SCENE, del_lamp, add_lamp_conn)
    assert res_c_dang["ok"] is False and res_c_dang["conflicts"][0]["kind"] == "connection_conflict"

    add_lamp_edit = BASE_SCENE + '[editable path="Lamp"]\n'
    res_e_dang = scene_diff.merge_scenes(BASE_SCENE, del_lamp, add_lamp_edit)
    assert res_e_dang["ok"] is False and res_e_dang["conflicts"][0]["kind"] == "editable_conflict"

    # Fault 7: sibling child reordering preserved/conflicted on merge; gd_scene header_extra merged.
    ui_base = """[gd_scene format=3]

[node name="Box" type="VBoxContainer" unique_id=1]

[node name="First" type="Label" parent="." unique_id=2]
text = "1"

[node name="Second" type="Label" parent="." unique_id=3]
text = "2"

[node name="Third" type="Label" parent="." unique_id=4]
text = "3"
"""
    ui_ours = """[gd_scene format=3]

[node name="Box" type="VBoxContainer" unique_id=1]

[node name="Third" type="Label" parent="." unique_id=4]
text = "3"

[node name="First" type="Label" parent="." unique_id=2]
text = "1"

[node name="Second" type="Label" parent="." unique_id=3]
text = "2"
"""
    ui_theirs = ui_base.replace("[gd_scene format=3]", '[gd_scene format=3 custom_meta="ok"]').replace(
        'text = "1"', 'text = "one"'
    )
    assert any(c["kind"] == "children_reordered" for c in scene_diff.diff_scenes(ui_base, ui_ours)["changes"])
    ui_m = scene_diff.merge_scenes(ui_base, ui_ours, ui_theirs)
    assert ui_m["ok"] is True, ui_m
    ui_p = scene_diff.parse_scene(ui_m["merged"])
    assert [n.name for n in ui_p.nodes] == ["Box", "Third", "First", "Second"]
    assert ui_p.nodes[2].properties["text"] == '"one"'
    assert ui_p.header_extra.get("custom_meta") == '"ok"'

    ui_theirs_ord = """[gd_scene format=3]

[node name="Box" type="VBoxContainer" unique_id=1]

[node name="Second" type="Label" parent="." unique_id=3]
text = "2"

[node name="Third" type="Label" parent="." unique_id=4]
text = "3"

[node name="First" type="Label" parent="." unique_id=2]
text = "1"
"""
    ui_ord_conf = scene_diff.merge_scenes(ui_base, ui_ours, ui_theirs_ord)
    assert ui_ord_conf["ok"] is False and ui_ord_conf["conflicts"][0]["kind"] == "child_order_conflict"

    # Fault 8: malformed garbage token in section header must raise bad_scene.
    with pytest.raises(AaaError) as herr:
        scene_diff.parse_scene('[gd_scene format=3]\n\n[node name="A" GARBAGE type="Node3D"]\n')
    assert herr.value.code == "bad_scene"


# --- 4. CLI, service scope and error handling --------------------------------------------------------------


def test_cli_diff_merge_conflicts_and_errors(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    base_p, ours_p, theirs_p = tmp_path / "base.tscn", tmp_path / "ours.tscn", tmp_path / "theirs.tscn"
    base_t, ours_t, theirs_t = _merge_scenarios()["parallel_edits"]
    base_p.write_text(base_t, encoding="utf-8")
    ours_p.write_text(ours_t, encoding="utf-8")
    theirs_p.write_text(theirs_t, encoding="utf-8")

    # CLI diff
    assert cli.main(["scene", "diff", str(base_p), str(ours_p)]) == 0
    diff_out = json.loads(capsys.readouterr().out)
    assert diff_out["ok"] is True and diff_out["change_count"] == 3

    # CLI clean merge with --out
    merged_p = tmp_path / "merged.tscn"
    assert cli.main(["scene", "merge", str(base_p), str(ours_p), str(theirs_p), "--out", str(merged_p)]) == 0
    merge_out = json.loads(capsys.readouterr().out)
    assert merge_out["ok"] is True and merge_out["out"] == str(merged_p) and merged_p.is_file()
    assert "merged" not in merge_out

    # CLI conflict merge exits 1 and does not write --out
    conflict_theirs = tmp_path / "conflict.tscn"
    conflict_theirs.write_text(BASE_SCENE.replace("fov = 72.0", "fov = 90.0"), encoding="utf-8")
    not_written = tmp_path / "should_not_exist.tscn"
    assert cli.main(["scene", "merge", str(base_p), str(ours_p), str(conflict_theirs), "--out", str(not_written)]) == 1
    conflict_out = json.loads(capsys.readouterr().out)
    assert conflict_out["ok"] is False and conflict_out["conflict_count"] == 1 and not not_written.exists()

    # Atomic in-place --out overwrite (out == ours) leaves no stray temp files.
    assert cli.main(["scene", "merge", str(base_p), str(ours_p), str(theirs_p), "--out", str(ours_p)]) == 0
    capsys.readouterr()
    assert not list(tmp_path.glob("*.tmp"))
    assert "Barrel" in ours_p.read_text(encoding="utf-8")

    # Usage errors exit 2: missing scene, malformed scene, out-of-scope path.
    assert cli.main(["scene", "diff", str(tmp_path / "missing.tscn"), str(base_p)]) == 2
    assert json.loads(capsys.readouterr().out)["error"]["code"] == "no_scene"

    bad = tmp_path / "bad.tscn"
    bad.write_text("not a scene at all\n", encoding="utf-8")
    assert cli.main(["scene", "diff", str(bad), str(base_p)]) == 2
    assert json.loads(capsys.readouterr().out)["error"]["code"] == "bad_scene"

    with pytest.raises(AaaError) as err:
        Platform().scene_diff("/etc/hostname", str(base_p))
    assert err.value.code == "bad_path"


def _menu(order: str) -> str:
    root = '[gd_scene format=3]\n\n[node name="Menu" type="VBoxContainer"]\n'
    return root + "".join(f'\n[node name="{name}" type="Button" parent="."]\n' for name in order)


@pytest.mark.parametrize(
    ("base", "ours", "theirs", "expected"),
    [("AB", "AXB", "AB", "AXB"), ("AB", "XAB", "AB", "XAB"), ("A", "XA", "AY", "XAY"), ("AB", "AXYB", "ZAB", "ZAXYB")],
)
def test_child_insertions_keep_their_anchors(base: str, ours: str, theirs: str, expected: str) -> None:
    for left, right in ((ours, theirs), (theirs, ours)):
        result = scene_diff.merge_scenes(_menu(base), _menu(left), _menu(right))
        assert result["ok"], result
        nodes = scene_diff.parse_scene(result["merged"]).nodes
        assert [n.name for n in nodes[1:]] == list(expected)


def test_child_insertions_conflict_when_the_anchors_are_reversed() -> None:
    result = scene_diff.merge_scenes(_menu("AB"), _menu("AXB"), _menu("BA"))
    assert not result["ok"] and result["conflicts"][0]["kind"] == "child_order_conflict"


def test_connection_additions_with_different_flags_conflict() -> None:
    base = _menu("A")
    edge = '\n[connection signal="pressed" from="A" to="." method="_pressed" flags={}]\n'
    for left, right in ((3, 5), (5, 3)):
        result = scene_diff.merge_scenes(base, base + edge.format(left), base + edge.format(right))
        assert not result["ok"] and result["conflicts"][0]["kind"] == "connection_conflict"
    both = base + edge.format(3)
    assert scene_diff.merge_scenes(base, both, both)["ok"]


def test_connection_binds_remap_colliding_subresources() -> None:
    base = _menu("AB")

    def bind(button: str, value: int) -> str:
        resource = f'[sub_resource type="Resource" id="shared"]\nmetadata/value = {value}\n'
        scene = base.replace('[node name="Menu"', resource + '\n[node name="Menu"')
        return scene + (
            f'\n[connection signal="pressed" from="{button}" to="." method="_pressed" binds=[SubResource("shared")]]\n'
        )

    result = scene_diff.merge_scenes(base, bind("A", 1), bind("B", 2))
    assert result["ok"], result
    scene = scene_diff.parse_scene(result["merged"])
    ids = {resource.properties["metadata/value"]: resource.id for resource in scene.sub_resources}
    assert len(ids) == len(scene.connections) == 2
    for edge in scene.connections:
        rid = ids["1" if edge.from_path == "A" else "2"]
        assert edge.extra["binds"] == f'[SubResource("{rid}")]'


def test_connection_binds_keep_and_remap_resource_ids() -> None:
    def with_bind(button: str, rid: str) -> str:
        resource = f'[ext_resource type="Texture2D" path="res://{button}.png" id="{rid}"]\n'
        scene = _menu("AB").replace('[node name="Menu"', resource + '\n[node name="Menu"')
        return scene + (
            f'\n[connection signal="pressed" from="{button}" to="." method="_pressed" binds=[ExtResource("{rid}")]]\n'
        )

    a, b = with_bind("A", "1_tex"), with_bind("B", "1_tex")
    assert scene_diff.diff_scenes(a, with_bind("A", "new_id"))["change_count"] == 0
    replacement = scene_diff.diff_scenes(a, a.replace("res://A.png", "res://replacement.png"))
    assert {change["kind"] for change in replacement["changes"]} == {"connection_added", "connection_removed"}
    for base, ours, theirs, count in [(a, a, a, 1), (a, with_bind("A", "new_id"), a, 1), (_menu("AB"), a, b, 2)]:
        result = scene_diff.merge_scenes(base, ours, theirs)
        assert result["ok"], result
        scene = scene_diff.parse_scene(result["merged"])
        ids = {resource.path: resource.id for resource in scene.ext_resources}
        assert len(ids) == len(scene.connections) == count
        for edge in scene.connections:
            rid = ids[f"res://{edge.from_path}.png"]
            assert edge.extra["binds"] == f'[ExtResource("{rid}")]'


# --- 5. Godot verification: every merged scene opens cleanly in Godot --------------------------------------


@pytest.mark.godot
def test_every_merged_scene_opens_in_godot(tmp_path: Path) -> None:
    project = tmp_path / "merged_proj"
    project.mkdir()
    (project / "project.godot").write_text(
        'config_version=5\n\n[application]\n\nconfig/name="scene_diff_check"\n', encoding="utf-8"
    )
    # Minimal resources referenced by BASE_SCENE and the merge scenarios so Godot resolves every ExtResource.
    (project / "player.gd").write_text("extends Node3D\n\nfunc _on_head_entered() -> void:\n\tpass\n", encoding="utf-8")
    (project / "holder.gd").write_text("extends Node3D\n\n@export var targets: Array[Node] = []\n", encoding="utf-8")
    (project / "extra_a.gd").write_text("extends MeshInstance3D\n", encoding="utf-8")
    (project / "extra_b.gd").write_text("extends MeshInstance3D\n", encoding="utf-8")
    (project / "mat_wood.tres").write_text(
        '[gd_resource type="StandardMaterial3D" format=3]\n\n[resource]\n', encoding="utf-8"
    )
    (project / "open_check.gd").write_text(OPEN_CHECK_GD, encoding="utf-8")

    scene_args: list[str] = []
    expected_nodes: dict[str, int] = {}
    for name, (base, ours, theirs) in _merge_scenarios().items():
        merged = scene_diff.merge_scenes(base, ours, theirs)
        assert merged["ok"] is True, (name, merged)
        rel = f"res://merged_{name}.tscn"
        (project / f"merged_{name}.tscn").write_text(merged["merged"], encoding="utf-8")
        scene_args.append(rel)
        expected_nodes[rel] = merged["stats"]["nodes"]

    settings = dataclasses.replace(Settings.load(), project=project, artifacts=tmp_path / "artifacts")
    lines = Platform(settings).build("res://open_check.gd", scene_args)["lines"]
    prefix = "BUILD SCENE_DIFF "
    report = json.loads(next(line for line in lines if line.startswith(prefix)).removeprefix(prefix))
    assert report["ok"] is True and len(report["scenes"]) == len(scene_args)
    by_scene = {entry["scene"]: entry for entry in report["scenes"]}
    for rel, count in expected_nodes.items():
        assert by_scene[rel]["node_count"] == count, by_scene[rel]
    assert "Barrel" in by_scene["res://merged_parallel_edits.tscn"]["paths"]
    assert math.isclose(by_scene["res://merged_parallel_edits.tscn"]["camera_fov"], 60.0, abs_tol=1e-4)
    assert "AddedOurs" in by_scene["res://merged_colliding_ids.tscn"]["paths"]
    assert "AddedTheirs" in by_scene["res://merged_colliding_ids.tscn"]["paths"]
    assert "RigHead/Sensor" in by_scene["res://merged_structural_rename.tscn"]["paths"]
    assert math.isclose(by_scene["res://merged_structural_rename.tscn"]["camera_fov"], 55.0, abs_tol=1e-4)
    assert by_scene["res://merged_structural_rename.tscn"]["head_connected"] is True
    np_scene = by_scene["res://merged_node_paths_and_containers.tscn"]
    assert "Props/Chair" in np_scene["paths"] and "Props/Table" in np_scene["paths"]
    assert np_scene["remote_path"] == "../NewTarget" and np_scene["holder_targets"] == ["NewTarget"]
