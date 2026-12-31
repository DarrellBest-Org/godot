"""Live edit (addons/aaa_live_edit, live_edit.py): real headless editors on a tiny project of the test's own.

The project has a second plugin that plays the person at the same editor: it does what ``person.json`` says, through
the editor's own selection and undo history."""

from __future__ import annotations

import json
import shutil
import socket
import time
from collections.abc import Iterator
from pathlib import Path
from typing import Any

import pytest
from mcp import Client

from aaa_platform import cli, mcp_server
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.live_edit import RECEIPT_SCHEMA, LiveEditor, read_receipt
from aaa_platform.service import Platform

ADDON = Path(__file__).resolve().parents[1] / "game" / "addons" / "aaa_live_edit"
LEVEL = "res://level.tscn"

PROJECT = """config_version=5

[application]
config/name="live edit"

[editor_plugins]
enabled=PackedStringArray("res://addons/aaa_live_edit/plugin.cfg", "res://addons/person/plugin.cfg")
"""

PERSON = """@tool
extends EditorPlugin

const ORDERS := "res://person.json"

func _process(_delta: float) -> void:
	if not FileAccess.file_exists(ORDERS):
		return
	var order: Variant = JSON.parse_string(FileAccess.get_file_as_string(ORDERS))
	if order == null:
		return
	var root := EditorInterface.get_edited_scene_root()
	var node := root.get_node_or_null(str(order["node"]))
	match order["do"]:
		"select":
			EditorInterface.get_selection().clear()
			EditorInterface.get_selection().add_node(node)
		"rename", "silent_rename":
			if order["do"] == "rename":
				var history := get_undo_redo()
				history.create_action("Person renames", UndoRedo.MERGE_DISABLE, root)
				history.add_do_property(node, "name", order["to"])
				history.add_undo_property(node, "name", node.name)
				history.commit_action()
			else:
				node.name = order["to"]
		"project_setting":
			var history := get_undo_redo()
			history.create_action("Person edits the project")
			history.add_do_method(ProjectSettings, "set_setting", "person/x", 1)
			history.add_undo_method(ProjectSettings, "set_setting", "person/x", null)
			history.commit_action()
		"reload":
			EditorInterface.reload_scene_from_path(root.scene_file_path)
		"other_scene":
			EditorInterface.open_scene_from_path(order["node"])
	DirAccess.remove_absolute(ProjectSettings.globalize_path(ORDERS))
"""

# Tool scripts that do not let an edit stand: one holds its own node back, one its children, one touches a neighbour.
SNAPPER = """@tool
extends Node3D

func _init() -> void:
	set_notify_local_transform(true)

func _notification(what: int) -> void:
	if what == NOTIFICATION_LOCAL_TRANSFORM_CHANGED and position.x > 1.0:
		position.x = 1.0
"""
PICKY = """@tool
extends Node3D

func _enter_tree() -> void:
	child_entered_tree.connect(func(child: Node) -> void: (child as Node3D).position = Vector3.ZERO)
"""
MEDDLER = """@tool
extends Node3D

func _init() -> void:
	set_notify_local_transform(true)

func _notification(what: int) -> void:
	if what == NOTIFICATION_LOCAL_TRANSFORM_CHANGED and is_inside_tree():
		get_node("../Crate").position = position
"""
# These react later: at the end of the frame, two frames on, or long after the edit was answered. `meddles` picks the
# neighbour over the node itself; each reaction moves it further, so nothing puts it back.
LATE = """@tool
extends Node3D

@export var frames := 0
@export var seconds := 0.0
@export var meddles := false

func _init() -> void:
	set_notify_local_transform(true)

func _notification(what: int) -> void:
	if what == NOTIFICATION_LOCAL_TRANSFORM_CHANGED and is_inside_tree() and position.x > 1.0:
		_react.call_deferred()

func _react() -> void:
	for _i in frames:
		await get_tree().process_frame
	if seconds > 0.0:
		await get_tree().create_timer(seconds).timeout
	if meddles:
		get_node("../Crate").position.y += 1.0
	elif position.x > 1.0:
		position.x = 1.0
"""

SCENE = """[gd_scene format=3]

[ext_resource type="PackedScene" path="res://prop.tscn" id="1"]
[ext_resource type="Script" path="res://snapper.gd" id="2"]
[ext_resource type="Script" path="res://picky.gd" id="3"]
[ext_resource type="Script" path="res://meddler.gd" id="5"]
[ext_resource type="Script" path="res://late.gd" id="6"]

[sub_resource type="BoxMesh" id="box"]
size = Vector3(1, 2, 3)

[node name="Level" type="Node3D"]

[node name="Crate" type="MeshInstance3D" parent="." groups=["props"]]
transform = Transform3D(0.8, 0, 0.6, 0, 1, 0, -0.6, 0, 0.8, 1.1, 2.2, 3.3)
mesh = SubResource("box")

[node name="Shelf" type="Node3D" parent="."]

[node name="Prop" parent="." instance=ExtResource("1")]

[node name="Logic" type="Node" parent="."]

[node name="Locked" type="Node3D" parent="."]
metadata/_edit_lock_ = true

[node name="Snapper" type="Node3D" parent="."]
script = ExtResource("2")

[node name="Picky" type="Node3D" parent="."]
script = ExtResource("3")

[node name="Meddler" type="Node3D" parent="."]
script = ExtResource("5")

[node name="SnapsDeferred" type="Node3D" parent="."]
script = ExtResource("6")

[node name="SnapsAfterFrames" type="Node3D" parent="."]
script = ExtResource("6")
frames = 2

[node name="MeddlesDeferred" type="Node3D" parent="."]
script = ExtResource("6")
meddles = true

[node name="MeddlesMuchLater" type="Node3D" parent="."]
script = ExtResource("6")
seconds = 1.0
meddles = true
"""
PROP = """[gd_scene format=3]

[node name="Prop" type="Node3D"]

[node name="Inside" type="Node3D" parent="."]
"""


class Desk:
    """An open editor, the person at it, and shorthand for the requests."""

    def __init__(self, editor: LiveEditor, project: Path) -> None:
        self.editor, self.project = editor, project
        self.started = editor.start(LEVEL, headless=True)
        self.session: str = self.started["session"]

    def ask(self, op: str, **fields: Any) -> dict[str, Any]:
        return self.editor.request(self.session, {"op": op, **fields})

    def refused(self, op: str, **fields: Any) -> AaaError:
        with pytest.raises(AaaError) as error:
            self.ask(op, **fields)
        return error.value

    def person(self, do: str, node: str = ".", to: str = "") -> None:
        orders = self.project / "person.json"
        orders.with_suffix(".tmp").write_text(json.dumps({"do": do, "node": node, "to": to}), encoding="utf-8")
        orders.with_suffix(".tmp").replace(orders)
        deadline = time.monotonic() + 20
        while orders.exists():
            assert time.monotonic() < deadline, "the person never acted"
            time.sleep(0.05)

    def mark(self) -> tuple[str, bool]:
        state = self.ask("state")
        return state["revision"], state["dirty"]

    def receipt(self) -> dict[str, Any]:
        return read_receipt(Path(self.started["receipt"]))

    def raw(self, data: bytes) -> dict[str, Any]:
        """What the port answers to bytes from another local program."""
        with socket.create_connection(("127.0.0.1", self.port), timeout=20) as connection:
            connection.sendall(data)
            reply: dict[str, Any] = json.loads(connection.makefile().readline())
            return reply

    @property
    def port(self) -> int:
        return self.editor._get(self.session).run.port


@pytest.fixture(scope="module")
def imported(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """The project, imported once and copied for each test."""
    project = tmp_path_factory.mktemp("live_edit") / "project"
    shutil.copytree(ADDON, project / "addons" / "aaa_live_edit")
    person = project / "addons" / "person"
    person.mkdir()
    (person / "plugin.cfg").write_text(
        '[plugin]\nname="Person"\ndescription=""\nauthor=""\nversion="1"\nscript="plugin.gd"\n', encoding="utf-8"
    )
    files = {
        "addons/person/plugin.gd": PERSON,
        "project.godot": PROJECT,
        "level.tscn": SCENE,
        "prop.tscn": PROP,
        "snapper.gd": SNAPPER,
        "picky.gd": PICKY,
        "meddler.gd": MEDDLER,
        "late.gd": LATE,
    }
    for name, text in files.items():
        (project / name).write_text(text, encoding="utf-8")
    return project


@pytest.fixture
def project(imported: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    copy = tmp_path / "project"
    shutil.copytree(imported, copy)
    monkeypatch.setenv("AAA_PROJECT", str(copy))
    monkeypatch.setenv("AAA_ARTIFACTS", str(tmp_path / "artifacts"))
    return copy


@pytest.fixture
def desk(project: Path) -> Iterator[Desk]:
    editor = LiveEditor(Settings.load())
    try:
        yield Desk(editor, project)
    finally:
        editor.stop_all()


# --- transactions ------------------------------------------------------------------------------------------------


@pytest.mark.godot
def test_undo_and_redo_restore_the_scene_and_its_unsaved_mark(desk: Desk) -> None:
    file = desk.project / "level.tscn"
    desk.ask("save")  # as this editor writes it, so the bytes can be compared below
    saved, saved_bytes = desk.mark(), file.read_bytes()
    assert saved[1] is False

    moved = desk.ask("move", node="Crate", position=[4, 5, 6], rotation_degrees=[0, 90, 0], revision=saved[0])
    assert moved["before"]["position"] == pytest.approx([1.1, 2.2, 3.3])
    assert moved["after"]["position"] == [4, 5, 6]
    assert moved["after"]["rotation_degrees"] == pytest.approx([0, 90, 0], abs=1e-4)
    created = desk.ask("create", parent="Shelf", type="OmniLight3D", name="Lamp", position=[0, 3, 0])
    assert created["before"] is None and created["after"]["path"] == "Shelf/Lamp"
    edited = desk.mark()
    assert edited == (created["revision"], True)

    assert desk.ask("undo", transaction=created["transaction"])["revision"] == moved["revision"]
    assert desk.refused("state", node="Shelf/Lamp").code == "no_node"
    desk.ask("undo")
    assert desk.mark() == saved, "the scene and its unsaved mark are as they were"
    desk.ask("redo")
    desk.ask("redo")
    assert desk.mark() == edited
    assert desk.ask("state", node="Shelf/Lamp")["node"]["position"] == [0, 3, 0]
    assert desk.refused("redo").code == "not_next"

    desk.ask("save")
    assert desk.mark() == (edited[0], False) and b'name="Lamp"' in file.read_bytes()
    desk.ask("undo")
    desk.ask("undo")
    assert desk.mark() == (saved[0], True), "the file now has the edits, the scene does not"
    desk.ask("save")
    assert file.read_bytes() == saved_bytes


@pytest.mark.godot
def test_an_edit_a_tool_script_interferes_with_is_taken_back(desk: Desk) -> None:
    before = desk.mark()
    for op, fields in (
        ("move", {"node": "Snapper", "position": [3, 0, 0]}),
        ("create", {"parent": "Picky", "type": "Node3D", "name": "Child", "position": [1, 0, 0]}),
    ):
        error = desk.refused(op, **fields)
        assert (error.code, error.details["rollback"]) == ("edit_not_isolated", "restored"), op
        assert desk.mark() == before, op
    assert desk.refused("undo").code == "not_next", "a failed edit never enters the history"
    assert [a["rollback"] for a in desk.receipt()["actions"][:2]] == ["restored", "restored"]
    # What it cannot put back it says so: the neighbour that this node's script moved, and moves again on the way back.
    error = desk.refused("move", node="Meddler", position=[7, 0, 0])
    assert error.details["rollback"] == "failed"


@pytest.mark.godot
def test_a_reaction_a_moment_later_is_caught_and_taken_back(desk: Desk) -> None:
    file = desk.project / "level.tscn"
    desk.ask("save")
    before, saved_bytes = desk.mark(), file.read_bytes()
    for node in ("SnapsDeferred", "SnapsAfterFrames"):
        error = desk.refused("move", node=node, position=[3, 0, 0])
        assert (error.code, error.details["rollback"]) == ("edit_not_isolated", "restored"), node
        assert desk.mark() == before, node
    assert desk.refused("undo").code == "not_next"
    desk.ask("save")
    assert file.read_bytes() == saved_bytes, "a rolled back edit leaves nothing to save"


@pytest.mark.godot
def test_what_could_not_be_rolled_back_is_never_built_on_or_saved(desk: Desk) -> None:
    error = desk.refused("move", node="MeddlesDeferred", position=[3, 0, 0])
    assert (error.code, error.details["rollback"]) == ("edit_not_isolated", "failed")
    assert desk.ask("state")["unrecorded_change"] is True
    assert desk.refused("move", node="Shelf", position=[1, 0, 0]).code == "unrecorded_change"
    assert desk.refused("save").code == "unrecorded_change"
    assert (desk.project / "level.tscn").read_text(encoding="utf-8") == SCENE
    desk.person("reload")
    assert desk.mark() == (desk.started["state"]["revision"], False)
    assert desk.ask("move", node="Shelf", position=[1, 0, 0])["dirty"] is True


@pytest.mark.godot
def test_a_reaction_long_after_the_edit_blocks_the_session(desk: Desk) -> None:
    moved = desk.ask("move", node="MeddlesMuchLater", position=[3, 0, 0])
    deadline = time.monotonic() + 20
    while desk.ask("state")["revision"] == moved["revision"]:
        assert time.monotonic() < deadline, "the script never reacted"
        time.sleep(0.1)
    assert desk.ask("state")["unrecorded_change"] is True
    for op, fields in (
        ("move", {"node": "Shelf", "position": [1, 0, 0]}),
        ("create", {"parent": ".", "type": "Node3D", "name": "New"}),
        ("undo", {}),
        ("save", {}),
    ):
        assert desk.refused(op, **fields).code == "unrecorded_change", op
    assert (desk.project / "level.tscn").read_text(encoding="utf-8") == SCENE
    assert desk.editor.stop(desk.session, discard=True)["discarded"] == [LEVEL]


@pytest.mark.godot
def test_stale_and_wrong_targets_change_nothing(desk: Desk) -> None:
    first = desk.ask("state")["revision"]
    desk.person("rename", "Crate", "Box")
    before = desk.mark()
    crate = {"position": [0, 0, 0]}
    child = {"type": "Node3D", "name": "New"}
    for op, fields, code in (
        ("move", {"node": "Crate", **crate}, "no_node"),
        ("move", {"node": "Box", "revision": first, **crate}, "stale_revision"),
        ("move", {"node": "/root", **crate}, "no_node"),
        ("move", {"node": "..", **crate}, "no_node"),
        ("move", {"node": "Logic", **crate}, "not_movable"),
        ("move", {"node": "Locked", "position": [1, 0, 0]}, "locked"),
        ("move", {"node": "Prop/Inside", "position": [1, 0, 0]}, "not_editable"),
        ("move", {"node": "Shelf", **crate}, "no_change"),
        ("create", {"parent": "Gone", **child}, "no_node"),
        ("create", {"parent": "Prop/Inside", **child}, "not_editable"),
        ("create", {"parent": ".", **child, "name": "Box"}, "name_taken"),
        ("create", {"parent": ".", **child, "name": "a/b"}, "bad_name"),
        ("create", {"parent": ".", **child, "type": "HTTPRequest"}, "bad_type"),
    ):
        assert desk.refused(op, **fields).code == code, (op, fields)
        assert desk.mark() == before, (op, fields)


@pytest.mark.godot
def test_someone_elses_work_is_never_undone(desk: Desk) -> None:
    desk.person("select", "Crate")
    assert [node["path"] for node in desk.ask("state")["selected"]] == ["Crate"]
    assert desk.refused("undo").code == "not_next"
    moved = desk.ask("move", node="Crate", position=[0, 1, 0])
    desk.person("rename", "Shelf", "Rack")
    assert desk.refused("undo").code == "not_next"
    assert desk.ask("state", node="Rack")["node"]["path"] == "Rack"

    second = desk.ask("move", node="Crate", position=[0, 2, 0])
    assert desk.refused("undo", transaction=moved["transaction"]).code == "not_next"
    desk.person("project_setting")
    assert desk.refused("undo", transaction=second["transaction"]).code == "not_next"
    third = desk.ask("move", node="Crate", position=[0, 3, 0])
    desk.person("silent_rename", "Rack", "Shelf")
    assert desk.refused("undo", transaction=third["transaction"]).code == "unrecorded_change"

    desk.person("other_scene", "res://prop.tscn")
    assert desk.refused("move", node="Inside", position=[1, 1, 1]).code == "wrong_scene"


# --- access ------------------------------------------------------------------------------------------------------


@pytest.mark.godot
def test_only_well_formed_requests_with_the_token_are_served(desk: Desk) -> None:
    before = desk.mark()
    token = desk.editor._get(desk.session).run.token
    move = {"op": "move", "transaction": "x", "node": "Crate", "position": [9, 9, 9]}

    def send(request: dict[str, Any]) -> str:
        reply = desk.raw((json.dumps(request) + "\n").encode())
        assert reply["ok"] is False
        assert "s3cret" not in json.dumps(reply)
        return str(reply["error"]["code"])

    assert send(move) == "bad_token"
    assert send({**move, "token": "s3cret"}) == "bad_token"
    assert send({**move, "token": [token]}) == "bad_token"
    assert desk.raw(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")["error"]["code"] == "bad_request"
    assert desk.raw(b"[1, 2]\n")["error"]["code"] == "bad_request"
    assert desk.raw(b"x" * 70000)["error"]["code"] == "too_long"
    for request in (
        {"op": "eval", "code": "OS.execute('s3cret')"},
        {"op": "attach_script", "node": "Crate", "script": "res://snapper.gd"},
        {**move, "script": "s3cret"},
        {**move, "position": [1, 2]},
        {**move, "position": [1, 2, "3"]},
        {**move, "position": [1, 2, None]},
        {**move, "scale": [1, 0, 1]},
        {**move, "transaction": "s3cret\n"},
        {"op": "move", "transaction": "y", "node": "Crate"},
        {"op": "move", "node": "Crate", "position": [1, 2, 3]},
        {"op": ["move"]},
        {},
    ):
        assert send({**request, "token": token}) == "bad_request", request
    huge = json.dumps({**move, "token": token}).replace("[9, 9, 9]", "[1e999, 0, 0]")
    assert desk.raw((huge + "\n").encode())["error"]["code"] == "bad_request"
    with socket.create_connection(("127.0.0.1", desk.port)):  # one that says nothing does not hold up the others
        assert desk.mark() == before
    log = (Path(desk.started["artifacts"]) / "godot.log").read_text(encoding="utf-8")
    assert token not in log and "SCRIPT ERROR" not in log


@pytest.mark.godot
def test_the_port_is_on_loopback_only(desk: Desk) -> None:
    tables = [table for table in (Path("/proc/net/tcp"), Path("/proc/net/tcp6")) if table.is_file()]
    if not tables:
        pytest.skip("reads /proc/net")
    rows = [line.split() for table in tables for line in table.read_text(encoding="utf-8").splitlines()[1:]]
    listening = [row[1] for row in rows if row[3] == "0A" and row[1].endswith(f":{desk.port:04X}")]
    assert listening == [f"0100007F:{desk.port:04X}"]


@pytest.mark.godot
def test_a_session_guards_the_project_and_unsaved_work(desk: Desk) -> None:
    with pytest.raises(AaaError) as error:
        desk.editor.start(LEVEL, headless=True)
    assert error.value.code == "editor_running"
    desk.ask("move", node="Crate", position=[0, 0, 0], transaction="mine")
    assert desk.refused("move", node="Crate", position=[1, 0, 0], transaction="mine").code == "duplicate_transaction"
    with pytest.raises(AaaError) as error:
        desk.editor.stop(desk.session)
    assert error.value.code == "unsaved_changes"
    stopped = desk.editor.stop(desk.session, discard=True)
    assert stopped["discarded"] == [LEVEL] and stopped["processes_left"] is False
    assert (desk.project / "level.tscn").read_text(encoding="utf-8") == SCENE
    assert desk.refused("state").code == "no_session"


@pytest.mark.parametrize(
    ("scene", "code"),
    [("res://../level.tscn", "bad_path"), ("/etc/passwd", "bad_path"), ("res://gone.tscn", "no_scene")],
)
def test_a_scene_outside_the_project_is_refused(project: Path, scene: str, code: str) -> None:
    with pytest.raises(AaaError) as error:
        LiveEditor(Settings.load()).start(scene)
    assert error.value.code == code


def test_a_project_without_the_plugin_is_told_so(project: Path) -> None:
    (project / "project.godot").write_text("config_version=5\n", encoding="utf-8")
    with pytest.raises(AaaError) as error:
        LiveEditor(Settings.load()).start(LEVEL)
    assert error.value.code == "live_edit_not_enabled"


# --- receipts ----------------------------------------------------------------------------------------------------


@pytest.mark.godot
def test_a_receipt_is_redacted_and_replays(desk: Desk) -> None:
    token = desk.editor._get(desk.session).run.token
    desk.ask("move", node="Crate", position=[4, 5, 6])
    desk.ask("create", parent="Shelf", type="Marker3D", name="Spot")
    desk.ask("undo")
    desk.ask("redo")
    desk.refused("move", node=str(desk.project / "x"), position=[0, 0, 0])
    desk.refused("move", node="Crate", position="s3cret", password="s3cret")
    desk.refused("move", node="Snapper", position=[3, 0, 0])
    path = Path(desk.started["receipt"])
    text = path.read_text(encoding="utf-8")
    assert not any(secret in text for secret in (token, "s3cret", "password", str(desk.project), str(Path.home())))
    receipt = desk.receipt()
    assert receipt["schema"] == RECEIPT_SCHEMA and receipt["engine"]
    assert [(a["action"], a["ok"]) for a in receipt["actions"]] == [
        (1, True), (2, True), (3, True), (4, True), (5, False), (6, False), (7, False)
    ]  # fmt: skip
    desk.editor.stop(desk.session, discard=True)

    # The refused request lost its secret, so it is refused again for the same reason.
    replayed = desk.editor.replay(path, headless=True)
    assert replayed["ok"], replayed["steps"]
    assert len(replayed["steps"]) == 7
    assert (desk.project / "level.tscn").read_text(encoding="utf-8") == SCENE

    receipt["actions"][1]["input"]["name"] = "Other"
    path.write_text(json.dumps(receipt), encoding="utf-8")
    replayed = desk.editor.replay(path, headless=True)
    assert replayed["ok"] is False and [step["same"] for step in replayed["steps"]] == [True, False]

    (desk.project / "level.tscn").write_text(SCENE.replace("1.1, 2.2", "1.1, 2.3"), encoding="utf-8")
    with pytest.raises(AaaError) as error:
        desk.editor.replay(path, headless=True)
    assert error.value.code == "replay_mismatch"


@pytest.mark.parametrize("text", ["", "[]", '{"schema": "other"}', f'{{"schema": "{RECEIPT_SCHEMA}", "actions": [1]}}'])
def test_what_is_not_a_receipt_is_refused(tmp_path: Path, text: str) -> None:
    (tmp_path / "receipt.json").write_text(text, encoding="utf-8")
    with pytest.raises(AaaError) as error:
        read_receipt(tmp_path / "receipt.json")
    assert error.value.code == "bad_receipt"


# --- interfaces --------------------------------------------------------------------------------------------------


@pytest.mark.godot
def test_the_command_line_edits_saves_and_replays(
    project: Path, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    original = (project / "level.tscn").read_text(encoding="utf-8")
    requests = tmp_path / "requests.json"
    requests.write_text(
        json.dumps([{"op": "move", "node": "Crate", "position": [1, 1, 1]}, {"op": "save"}]), encoding="utf-8"
    )
    assert cli.main(["live-edit", "run", LEVEL, str(requests), "--headless"]) == 0
    ran = json.loads(capsys.readouterr().out)
    assert ran["replies"][0]["result"]["after"]["position"] == [1, 1, 1]
    assert ran["stopped"]["discarded"] == [] and ran["stopped"]["processes_left"] is False
    assert "1, 1, 1)" in (project / "level.tscn").read_text(encoding="utf-8")

    (project / "before.tscn").write_text(original, encoding="utf-8")
    replay = ["live-edit", "replay", ran["stopped"]["receipt"], "--scene", "res://before.tscn", "--headless"]
    assert cli.main(replay) == 0
    assert json.loads(capsys.readouterr().out)["steps"][0]["same"] is True


@pytest.mark.godot
@pytest.mark.anyio
@pytest.mark.parametrize("anyio_backend", ["asyncio"])
async def test_an_mcp_client_edits_undoes_and_saves(
    project: Path, anyio_backend: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(mcp_server, "_platform", Platform())

    async def call(tool: str, **arguments: Any) -> dict[str, Any]:
        result = await client.call_tool(tool, arguments)
        assert not result.is_error, result.content[0].text
        data: dict[str, Any] = result.structured_content or json.loads(result.content[0].text)
        return data

    async with Client(mcp_server.server) as client:
        started = await call("editor_start", scene=LEVEL, headless=True)
        session = {"session": started["session"]}
        made = await call("editor_create", **session, parent=".", type="Marker3D", name="Spawn", position=[1, 0, 2])
        await call("editor_undo", **session, transaction=made["transaction"])
        await call("editor_redo", **session)
        moved = await call("editor_move", **session, node="Spawn", scale=[2, 2, 2], revision=made["revision"])
        assert moved["before"]["scale"] == [1, 1, 1] and moved["after"]["scale"] == [2, 2, 2]
        state = await call("editor_state", **session, node="Spawn")
        assert state["node"]["position"] == [1, 0, 2] and state["dirty"] is True
        refused = await client.call_tool("editor_stop", session)
        assert refused.is_error and "unsaved_changes" in refused.content[0].text
        assert (await call("editor_save", **session))["dirty"] is False
        stopped = await call("editor_stop", **session)
        assert 'name="Spawn"' in (project / "level.tscn").read_text(encoding="utf-8")
        receipt = json.loads(Path(stopped["receipt"]).read_text(encoding="utf-8"))
        assert [a["input"]["op"] for a in receipt["actions"]] == ["create", "undo", "redo", "move", "save"]
        (project / "level.tscn").write_text(SCENE, encoding="utf-8")
        replayed = await call("editor_replay", receipt=stopped["receipt"], headless=True)
        assert replayed["ok"], replayed["steps"]
