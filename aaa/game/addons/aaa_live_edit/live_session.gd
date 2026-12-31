@tool
extends RefCounted
## The operations of live edit on the one scene its session was opened for.
##
## `create` and `move` are transactions on one object: validate, apply, let the scene react for some frames, compare what
## it would now save with what it would have saved before, and only then enter the editor's undo history. Whatever else
## changed (a tool script that moved the node back, or touched another node) means undo could not restore the scene, so
## the edit is taken back and the history never sees it.
##
## A script may react later than that. So the session also remembers the scene it last verified for the place the undo
## history is at: when the scene differs and the history has not moved, something changed it unrecorded, and nothing is
## edited, undone or saved from then on. Undo and redo go through the editor's own menu, as a person's Ctrl+Z does, and only for
## an action of this session that is next in line, so an agent never undoes someone else's work.

const Snapshot := preload("res://addons/aaa_live_edit/scene_snapshot.gd")
## Every operation with the fields it takes; true marks a required one. Anything else is refused.
const OPS := {
	"state": {"node": false},
	"create": {"transaction": true, "parent": true, "type": true, "name": true, "revision": false, "position": false,
			"rotation_degrees": false, "scale": false},
	"move": {"transaction": true, "node": true, "revision": false, "position": false, "rotation_degrees": false,
			"scale": false},
	"undo": {"transaction": false},
	"redo": {"transaction": false},
	"save": {},
	"quit": {"discard": false},
}
const VECTORS: PackedStringArray = ["position", "rotation_degrees", "scale"]
## Engine classes that hold no script and load no file.
const TYPES: PackedStringArray = [
	"Node3D", "Marker3D", "MeshInstance3D", "Camera3D", "OmniLight3D", "SpotLight3D", "DirectionalLight3D",
	"StaticBody3D", "Area3D", "CollisionShape3D", "ReflectionProbe", "Decal", "Path3D",
]
const GLOBAL_HISTORY := EditorUndoRedoManager.GLOBAL_HISTORY
## How long the scene gets to react to an edit before it is checked: deferred calls, and scripts that wait a frame or two.
const SETTLE_FRAMES := 5
const MAX_CHILDREN := 200
const MAX_NAME := 128

var _scene_path: String
var _undo_redo: EditorUndoRedoManager
var _verified := {}  # "place": _place_in_history(), "revision": what the scene was there
var _transactions := {}  # id -> {"action": name in the history, "before": revision, "after": revision, "global": version}


func _init(scene_path: String) -> void:
	_scene_path = scene_path
	_undo_redo = EditorInterface.get_editor_undo_redo()


## {"error": {...}} or the operation's result.
func handle(request: Dictionary) -> Dictionary:
	var problem := _check_fields(request)
	if not problem.is_empty():
		return _error("bad_request", problem)
	if request["op"] == "quit":
		var unsaved := Array(EditorInterface.get_unsaved_scenes())
		if not unsaved.is_empty() and not request.get("discard", false):
			return _error("unsaved_changes", "unsaved edits in %s: save them, or stop with discard" % ", ".join(unsaved))
		(Engine.get_main_loop() as SceneTree).quit.call_deferred()
		return {"quitting": true, "unsaved": unsaved}
	var root := EditorInterface.get_edited_scene_root()
	if root == null or root.scene_file_path != _scene_path:
		return _error("wrong_scene", "the editor shows another scene now: switch back to %s" % _scene_path)
	var current := Snapshot.take(root)
	if _verified.get("place") != _place_in_history(root):  # the start, or a person edited, undid or reloaded
		_verify(root, current.revision)
	if request["op"] == "state":
		return _state(root, request, current)
	if _is_unrecorded(current):
		return _error("unrecorded_change", "something (a tool script?) changed the scene outside its undo history: "
				+ "reload the scene in the editor, or stop with discard")
	match request["op"]:
		"create": return await _create(root, request, current)
		"move": return await _move(root, request, current)
		"undo": return await _step(root, request, true)
		"redo": return await _step(root, request, false)
		"save": return _save(root, current)
	return _error("bad_request", "no such op")


# --- operations ----------------------------------------------------------------------------------------

func _state(root: Node, request: Dictionary, current: Snapshot) -> Dictionary:
	var state := _summary(current)
	state["unrecorded_change"] = _is_unrecorded(current)
	var selected: Array[Dictionary] = []
	for node in EditorInterface.get_selection().get_selected_nodes():
		if node == root or root.is_ancestor_of(node):
			selected.append(_describe(root, node))
	state["selected"] = selected
	state["node_types"] = Array(TYPES)
	if request.has("node"):
		var node := _find(root, request["node"])
		if node == null:
			return _no_node("node")
		state["node"] = _describe(root, node)
	return state


func _create(root: Node, request: Dictionary, before: Snapshot) -> Dictionary:
	var parent := _find(root, request["parent"])
	var node_name: String = request["name"]
	if parent == null:
		return _no_node("parent")
	if not _is_editable(root, parent):
		return _error("not_editable", "the parent is inside an instanced scene: edit that scene instead")
	if not TYPES.has(request["type"]):
		return _error("bad_type", "type must be one of %s" % ", ".join(TYPES))
	if node_name.is_empty() or node_name.length() > MAX_NAME or node_name.validate_node_name() != node_name:
		return _error("bad_name", "name must be 1 to %d characters without any of . : @ / \" %%" % MAX_NAME)
	if parent.has_node(NodePath(node_name)):
		return _error("name_taken", "the parent already has a child of that name")
	var refused := _refuse(before, request)
	if not refused.is_empty():
		return refused

	var node: Node3D = ClassDB.instantiate(request["type"])
	node.name = node_name
	_place(node, request)
	var wanted := node.transform
	parent.add_child(node)
	if is_instance_valid(node) and node.get_parent() == parent:
		node.owner = root
	var path := node_name if parent == root else "%s/%s" % [root.get_path_to(parent), node_name]
	await _settle()
	if not is_instance_valid(root):
		return _scene_closed()
	var after := Snapshot.take(root)
	if not _is_edited(root) or not is_instance_valid(node) or not _changed_only(before, after, path) \
			or node.transform != wanted:
		if is_instance_valid(node):
			if node.get_parent() != null:
				node.get_parent().remove_child(node)
			node.free()
		return await _rolled_back(root, before)

	var action := "Agent: create %s [%s]" % [node_name, request["transaction"]]
	_undo_redo.create_action(action, UndoRedo.MERGE_DISABLE, root)
	_undo_redo.add_do_method(parent, &"add_child", node)
	_undo_redo.add_do_property(node, &"owner", root)
	_undo_redo.add_do_reference(node)
	_undo_redo.add_undo_method(parent, &"remove_child", node)
	return _commit(root, request, action, before, after, null, _describe(root, node))


func _move(root: Node, request: Dictionary, before: Snapshot) -> Dictionary:
	var found := _find(root, request["node"])
	if found == null:
		return _no_node("node")
	var node := found as Node3D
	if node == null:
		return _error("not_movable", "that node is a %s, not a Node3D" % found.get_class())
	if not _is_editable(root, node):
		return _error("not_editable", "the node is inside an instanced scene: edit that scene instead")
	if node.has_meta(&"_edit_lock_"):
		return _error("locked", "someone locked that node in the editor")
	var refused := _refuse(before, request)
	if not refused.is_empty():
		return refused

	var described := _describe(root, node)
	var old := node.transform
	# Worked out on a node outside the scene, so the scene gets the new transform in one step.
	var ghost := Node3D.new()
	ghost.rotation_order = node.rotation_order
	ghost.transform = old
	_place(ghost, request)
	var wanted := ghost.transform
	ghost.free()
	if wanted == old:
		return _error("no_change", "the node is already there")
	node.transform = wanted
	await _settle()
	if not is_instance_valid(root):
		return _scene_closed()
	var after := Snapshot.take(root)
	if not _is_edited(root) or not is_instance_valid(node) or node.transform != wanted \
			or not _changed_only(before, after, described["path"]):
		if is_instance_valid(node):
			node.transform = old
		return await _rolled_back(root, before)

	var action := "Agent: move %s [%s]" % [node.name, request["transaction"]]
	_undo_redo.create_action(action, UndoRedo.MERGE_DISABLE, root)
	_undo_redo.add_do_property(node, &"transform", wanted)
	_undo_redo.add_undo_property(node, &"transform", old)
	return _commit(root, request, action, before, after, described, _describe(root, node))


func _step(root: Node, request: Dictionary, back: bool) -> Dictionary:
	var verb := "undo" if back else "redo"
	var history := _history(root)
	var index := history.get_current_action() + (0 if back else 1)
	var next := "" if index < 0 or index >= history.get_history_count() else history.get_action_name(index)
	var id := ""
	for candidate: String in _transactions:
		if _transactions[candidate]["action"] == next:
			id = candidate
	if id.is_empty() or (request.has("transaction") and request["transaction"] != id):
		return _error("not_next", "the next action to %s in this scene is not that transaction" % verb)
	var transaction: Dictionary = _transactions[id]
	# The editor's undo takes the newest action of the scene and of the project-wide history.
	if _undo_redo.get_history_undo_redo(GLOBAL_HISTORY).get_version() != transaction["global"]:
		return _error("not_next", "something project-wide was edited since: %s it in the editor first" % verb)
	var expected: String = transaction["before" if back else "after"]
	var version := history.get_version()
	if not _press("ui_undo" if back else "ui_redo") or history.get_version() == version:
		return _error("editor_busy", "the editor did not %s: is a mouse button held or a dialog open?" % verb)
	_verify(root, expected)  # what has to be there now: if it is not, nothing more is done with this scene
	await _settle()
	if not is_instance_valid(root):
		return _scene_closed()
	var now := Snapshot.take(root)
	if now.revision != expected:
		return _error("%s_mismatch" % verb, "the editor's %s did not give the recorded scene back" % verb)
	var result := _summary(now)
	result["transaction"] = id
	return result


func _save(root: Node, before: Snapshot) -> Dictionary:
	var error := EditorInterface.save_scene()
	if error != OK or _is_dirty():
		return _error("save_failed", "the editor did not save the scene: %s" % error_string(error))
	var saved := Snapshot.take(root)
	if saved.revision != before.revision:
		return _error("save_failed", "the scene changed while it was saved: read the state and compare the file")
	return _summary(saved)


# --- transactions --------------------------------------------------------------------------------------

## Why a transaction may not start, or {}.
func _refuse(before: Snapshot, request: Dictionary) -> Dictionary:
	if _transactions.has(request["transaction"]):
		return _error("duplicate_transaction", "that transaction id was used already")
	if request.has("revision") and request["revision"] != before.revision:
		return _error("stale_revision", "the scene changed since that revision: read the state again")
	return {}


func _changed_only(before: Snapshot, after: Snapshot, path: String) -> bool:
	return after.changed_since(before) == PackedStringArray([path]) and after.keeps_order_of(before)


func _settle() -> void:
	for _i in SETTLE_FRAMES:
		await (Engine.get_main_loop() as SceneTree).process_frame


## Remembers what the scene is at this place in its history.
func _verify(root: Node, revision: String) -> void:
	_verified = {"place": _place_in_history(root), "revision": revision}


func _is_unrecorded(current: Snapshot) -> bool:
	return current.revision != _verified["revision"]


## Different after every action, undo, redo and reload of the scene.
func _place_in_history(root: Node) -> Array:
	var history := _history(root)
	return [root.get_instance_id(), history.get_version(), history.get_current_action_name()]


## Enters what was already applied into the scene's history, without applying it again.
func _commit(root: Node, request: Dictionary, action: String, before: Snapshot, after: Snapshot, was: Variant,
		now: Dictionary) -> Dictionary:
	_undo_redo.commit_action(false)
	_transactions[request["transaction"]] = {"action": action, "before": before.revision, "after": after.revision,
			"global": _undo_redo.get_history_undo_redo(GLOBAL_HISTORY).get_version()}
	_verify(root, after.revision)
	var result := _summary(after)
	result.merge({"transaction": request["transaction"], "previous_revision": before.revision, "before": was, "after": now})
	return result


func _rolled_back(root: Node, before: Snapshot) -> Dictionary:
	await _settle()  # what reacted to the edit may react to taking it back
	if not is_instance_valid(root):
		return _scene_closed()
	var restored: bool = Snapshot.take(root).revision == before.revision
	var failure := _error("edit_not_isolated", "the scene did not take the edit as asked, or something else changed "
			+ "with it (a tool script?), so undo could not have restored it. "
			+ ("It was taken back." if restored else "Taking it back did NOT restore the scene: reload it."))
	failure["error"]["rollback"] = "restored" if restored else "failed"
	return failure


# --- the editor ----------------------------------------------------------------------------------------

func _history(root: Node) -> UndoRedo:
	EditorInterface.get_unsaved_scenes()  # makes the history of a scene nobody has edited yet
	return _undo_redo.get_history_undo_redo(_undo_redo.get_object_history_id(root))


## False once another scene's tab was chosen: histories and undo are about the edited scene only.
static func _is_edited(root: Node) -> bool:
	return EditorInterface.get_edited_scene_root() == root


func _is_dirty() -> bool:
	return EditorInterface.get_unsaved_scenes().has(_scene_path)


## Chooses the editor's menu item with this shortcut. EditorUndoRedoManager.undo() is not exposed to scripts, and
## UndoRedo.undo() on the scene's history leaves the manager's own stacks, and with them the unsaved mark, wrong.
func _press(shortcut_path: String) -> bool:
	var shortcut := EditorInterface.get_editor_settings().get_shortcut(shortcut_path)
	for menu: PopupMenu in EditorInterface.get_base_control().find_children("*", "PopupMenu", true, false):
		for i in menu.item_count:
			if shortcut != null and menu.get_item_shortcut(i) == shortcut and not menu.is_item_disabled(i):
				menu.id_pressed.emit(menu.get_item_id(i))
				return true
	return false


# --- reading -------------------------------------------------------------------------------------------

func _summary(snapshot: Snapshot) -> Dictionary:
	return {"scene": _scene_path, "revision": snapshot.revision, "dirty": _is_dirty()}


static func _describe(root: Node, node: Node) -> Dictionary:
	var entry := {"path": str(root.get_path_to(node)), "type": node.get_class(), "child_count": node.get_child_count(),
			"children": node.get_children().slice(0, MAX_CHILDREN).map(func(child: Node) -> String: return child.name)}
	var spatial := node as Node3D
	if spatial != null:
		for key in VECTORS:
			var value: Vector3 = spatial.get(key)
			entry[key] = [value.x, value.y, value.z]
	return entry


## The node at a path below the root, never one of the editor's own.
static func _find(root: Node, path: String) -> Node:
	if path.is_empty() or path.begins_with("/"):
		return null
	var node := root.get_node_or_null(NodePath(path))
	return node if node == root or (node != null and root.is_ancestor_of(node)) else null


## The scene file keeps changes to its own nodes, not to the insides of an instance.
static func _is_editable(root: Node, node: Node) -> bool:
	return node == root or node.owner == root


static func _place(node: Node3D, request: Dictionary) -> void:
	for key in VECTORS:
		if request.has(key):
			var numbers: Array = request[key]
			node.set(key, Vector3(numbers[0], numbers[1], numbers[2]))


# --- requests ------------------------------------------------------------------------------------------

## What is wrong with a request's fields, or "". Never repeats a value or an unknown field's name.
static func _check_fields(request: Dictionary) -> String:
	if not request.get("op") is String or not OPS.has(request["op"]):
		return "op must be one of %s" % ", ".join(OPS.keys())
	var fields: Dictionary = OPS[request["op"]]
	for field: Variant in request:
		if not field in fields and str(field) != "op":
			return "%s takes only %s" % [request["op"], ", ".join(fields.keys()) if not fields.is_empty() else "no fields"]
	for field: String in fields:
		if not request.has(field):
			if fields[field]:
				return "%s needs %s" % [request["op"], field]
		elif field in VECTORS:
			if not _is_vector(request[field]):
				return "%s must be three finite numbers" % field
			if field == "scale" and (request[field] as Array).any(func(n: float) -> bool: return is_zero_approx(n)):
				return "scale must not be zero on any axis"
		elif field == "discard":
			if not request[field] is bool:
				return "discard must be true or false"
		elif not request[field] is String:
			return "%s must be a string" % field
	if fields.has("transaction") and request.has("transaction") and not _is_id(request["transaction"]):
		return "transaction must be 1 to 64 of a-z, 0-9 and -"
	if request["op"] == "move" and not Array(VECTORS).any(func(key: String) -> bool: return request.has(key)):
		return "move needs position, rotation_degrees or scale"
	return ""


static func _is_vector(value: Variant) -> bool:
	return value is Array and (value as Array).size() == 3 and (value as Array).all(
			func(n: Variant) -> bool: return (n is float or n is int) and is_finite(n))


## Letters a receipt, a history entry and a log line can all hold as they are.
static func _is_id(text: String) -> bool:
	return RegEx.create_from_string("^[a-z0-9-]{1,64}\\z").search(text) != null


static func _no_node(field: String) -> Dictionary:
	return _error("no_node", "%s names no node of this scene: it may have been renamed, moved or deleted" % field)


static func _scene_closed() -> Dictionary:
	return _error("wrong_scene", "the scene was closed or reloaded during the operation")


static func _error(code: String, message: String) -> Dictionary:
	return {"error": {"code": code, "message": message}}
