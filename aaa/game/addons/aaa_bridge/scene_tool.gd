extends SceneTree
## Editor-less scene inspection and editing for agents and scripts.
##
##     godot --headless --path game --script res://addons/aaa_bridge/scene_tool.gd -- \
##         --request=/abs/request.json --response=/abs/response.json
##
## The request is {"scene": "res://...tscn", "ops": [{"op": "set", ...}, ...], "save": true}. Ops run in
## order against the scene opened the way the editor opens it (instances stay instances). The first
## failing op stops the batch and nothing is saved, so a batch is all-or-nothing. The response is
## {"ok": true, "results": [...], "saved": "res://..."} or {"ok": false, "error": {"code", "message", "op_index"}}.
##
## Values: `value` is plain JSON (number, bool, string, array); `value_text` is a Godot literal such as
## "Vector3(1, 2, 3)" or "Color(1, 0, 0, 1)" and wins when both are given. Paths are relative to the scene
## root ("." is the root). Only res:// paths are read or written.

const Values := preload("res://addons/aaa_core/values.gd")  # not the global class: see harness.gd
const OPS: PackedStringArray = [
	"tree", "get", "set", "add_node", "instance_scene", "delete_node", "rename_node", "reparent_node",
	"duplicate_node", "attach_script", "connect_signal", "add_to_group", "list_properties",
]

var _root: Node


func _initialize() -> void:
	var arguments := {}
	for raw in OS.get_cmdline_user_args():
		var pair := raw.trim_prefix("--").split("=", true, 1)
		arguments[pair[0]] = pair[1] if pair.size() > 1 else ""
	var response := _run(arguments.get("request", ""))
	var file := FileAccess.open(arguments.get("response", ""), FileAccess.WRITE)
	if file == null:
		printerr("scene_tool: cannot write the response file")
		quit(2)
		return
	file.store_string(JSON.stringify(response, "  "))
	file.close()
	if _root != null:
		_root.free()
	quit(0 if response["ok"] else 1)


func _run(request_path: String) -> Dictionary:
	var request: Variant = JSON.parse_string(FileAccess.get_file_as_string(request_path))
	if not request is Dictionary:
		return _fail("bad_request", "the request file is not a JSON object", -1)
	var scene_path := str(request.get("scene", ""))
	if not scene_path.begins_with("res://") or scene_path.contains(".."):
		return _fail("bad_path", "scene must be a res:// path", -1)
	if request.get("create", false) and not ResourceLoader.exists(scene_path):
		var root_type := str(request.get("root_type", "Node3D"))
		if not ClassDB.can_instantiate(root_type) or not ClassDB.is_parent_class(root_type, &"Node"):
			return _fail("bad_root_type", "%s is not a Node type that can be created" % root_type, -1)
		_root = ClassDB.instantiate(root_type)
		_root.name = scene_path.get_file().get_basename().to_pascal_case()
	else:
		if not ResourceLoader.exists(scene_path):
			return _fail("no_scene", "no scene at %s" % scene_path, -1)
		var packed := load(scene_path) as PackedScene
		if packed == null:
			return _fail("no_scene", "%s is not a scene" % scene_path, -1)
		_root = packed.instantiate(PackedScene.GEN_EDIT_STATE_MAIN)

	var results: Array[Dictionary] = []
	var ops: Array = request.get("ops", [])
	for index in ops.size():
		var op: Variant = ops[index]
		if not op is Dictionary or not OPS.has(str(op.get("op", ""))):
			return _fail("unknown_op", "ops: %s" % ", ".join(OPS), index)
		var result: Dictionary = call("_op_" + op["op"], op)
		if result.has("error"):
			return _fail(str(op["op"]) + "_failed", result["error"], index)
		results.append(result)

	var response := {"ok": true, "scene": scene_path, "results": results}
	if request.get("save", false):
		var target := str(request.get("save_as", scene_path))
		if not target.begins_with("res://") or target.contains(".."):
			return _fail("bad_path", "save_as must be a res:// path", -1)
		var packed := PackedScene.new()
		var error := packed.pack(_root)
		if error == OK:
			error = DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(target.get_base_dir()))
		if error == OK:
			error = ResourceSaver.save(packed, target)
		if error != OK:
			return _fail("save_failed", error_string(error), -1)
		response["saved"] = target
	return response


# --- ops -----------------------------------------------------------------------------------------------

func _op_tree(op: Dictionary) -> Dictionary:
	var node := _node(op)
	if node == null:
		return _missing(op)
	return {"tree": _describe(node, clampi(int(op.get("depth", 2)), 0, 8))}


func _op_list_properties(op: Dictionary) -> Dictionary:
	var node := _node(op)
	if node == null:
		return _missing(op)
	var properties: Array[Dictionary] = []
	for property in node.get_property_list():
		if property["usage"] & PROPERTY_USAGE_EDITOR:
			properties.append({"name": property["name"], "type": type_string(property["type"]),
					"value": var_to_str(node.get(property["name"]))})
	return {"properties": properties}


func _op_get(op: Dictionary) -> Dictionary:
	var node := _node(op)
	var property := str(op.get("property", ""))
	if node == null:
		return _missing(op)
	if not property.get_slice(":", 0) in node:
		return {"error": "%s has no property %s" % [node.name, property]}
	return {"value": var_to_str(node.get_indexed(property))}


func _op_set(op: Dictionary) -> Dictionary:
	var node := _node(op)
	var property := str(op.get("property", ""))
	if node == null:
		return _missing(op)
	if not property.get_slice(":", 0) in node:
		return {"error": "%s has no property %s" % [node.name, property]}
	var converted := Values.coerce(_value(op), node.get_indexed(property))
	if converted.has("error"):
		return {"error": "%s.%s: %s" % [node.name, property, converted["error"]]}
	node.set_indexed(property, converted["value"])
	return {"node": str(_root.get_path_to(node)), "property": property, "value": var_to_str(node.get_indexed(property))}


func _op_add_node(op: Dictionary) -> Dictionary:
	var parent := _node(op, "parent")
	var type := str(op.get("type", ""))
	if parent == null:
		return _missing(op, "parent")
	if not ClassDB.can_instantiate(type) or not ClassDB.is_parent_class(type, "Node"):
		return {"error": "%s is not a node type" % type}
	var node: Node = ClassDB.instantiate(type)
	return _adopt(parent, node, str(op.get("name", type)))


func _op_instance_scene(op: Dictionary) -> Dictionary:
	var parent := _node(op, "parent")
	var path := str(op.get("scene", ""))
	if parent == null:
		return _missing(op, "parent")
	if not path.begins_with("res://") or not ResourceLoader.exists(path):
		return {"error": "no scene at %s" % path}
	var packed := load(path) as PackedScene
	if packed == null:
		return {"error": "%s is not a scene" % path}
	return _adopt(parent, packed.instantiate(PackedScene.GEN_EDIT_STATE_INSTANCE), str(op.get("name", path.get_file().get_basename())))


func _op_delete_node(op: Dictionary) -> Dictionary:
	var node := _node(op)
	if node == null:
		return _missing(op)
	if node == _root:
		return {"error": "cannot delete the scene root"}
	if not op.get("confirm", false):
		return {"error": "delete_node is destructive: pass confirm true"}
	var path := str(_root.get_path_to(node))
	node.get_parent().remove_child(node)
	node.free()
	return {"deleted": path}


func _op_rename_node(op: Dictionary) -> Dictionary:
	var node := _node(op)
	if node == null:
		return _missing(op)
	node.name = str(op.get("name", node.name))
	return {"node": str(_root.get_path_to(node))}


func _op_reparent_node(op: Dictionary) -> Dictionary:
	var node := _node(op)
	var parent := _node(op, "parent")
	if node == null or parent == null or node == _root or parent == node or node.is_ancestor_of(parent):
		return {"error": "reparent needs a node and a parent that is not inside it"}
	var keep := bool(op.get("keep_global_transform", true))
	var spatial := node as Node3D
	if spatial != null and keep:
		# reparent() reads global transforms, which a Node3D only has inside the tree: this scene is not in it, and
		# the node came out at the identity.
		var world := _world_transform(spatial)
		node.reparent(parent, false)
		var above := parent as Node3D
		spatial.transform = world if above == null or spatial.top_level else _world_transform(above).affine_inverse() * world
	else:
		node.reparent(parent, keep)
	_own(node)
	return {"node": str(_root.get_path_to(node))}


func _op_duplicate_node(op: Dictionary) -> Dictionary:
	var node := _node(op)
	if node == null or node == _root:
		return {"error": "duplicate needs a node other than the root"}
	var copy := node.duplicate()
	return _adopt(node.get_parent(), copy, str(op.get("name", String(node.name) + "Copy")))


func _op_attach_script(op: Dictionary) -> Dictionary:
	var node := _node(op)
	var path := str(op.get("script", ""))
	if node == null:
		return _missing(op)
	if not path.begins_with("res://") or not ResourceLoader.exists(path):
		return {"error": "no script at %s" % path}
	node.set_script(load(path))
	return {"node": str(_root.get_path_to(node)), "script": path}


func _op_connect_signal(op: Dictionary) -> Dictionary:
	var source := _node(op, "from")
	var target := _node(op, "to")
	var signal_name := StringName(str(op.get("signal", "")))
	var method := StringName(str(op.get("method", "")))
	if source == null or target == null or not source.has_signal(signal_name):
		return {"error": "connect_signal needs from, to and a signal the source has"}
	source.connect(signal_name, Callable(target, method), CONNECT_PERSIST)
	return {"connected": "%s.%s -> %s.%s" % [source.name, signal_name, target.name, method]}


func _op_add_to_group(op: Dictionary) -> Dictionary:
	var node := _node(op)
	if node == null:
		return _missing(op)
	node.add_to_group(StringName(str(op.get("group", ""))), true)
	return {"node": str(_root.get_path_to(node)), "groups": node.get_groups()}


# --- helpers -------------------------------------------------------------------------------------------

func _node(op: Dictionary, key: String = "node") -> Node:
	return _root.get_node_or_null(str(op.get(key, ".")))


## Where `node` is from the scene root down, without needing it in the tree.
func _world_transform(node: Node3D) -> Transform3D:
	var above := node.get_parent() as Node3D
	return node.transform if above == null or node.top_level else _world_transform(above) * node.transform


func _missing(op: Dictionary, key: String = "node") -> Dictionary:
	return {"error": "no node at '%s'" % op.get(key, ".")}


func _value(op: Dictionary) -> Variant:
	if op.has("value_text"):
		return str_to_var(str(op["value_text"]))
	return op.get("value")


func _adopt(parent: Node, node: Node, node_name: String) -> Dictionary:
	node.name = node_name
	parent.add_child(node, true)
	_own(node)
	return {"node": str(_root.get_path_to(node)), "type": node.get_class()}


## Makes `node` (and what it brought along, unless it is a scene instance) part of the saved scene.
func _own(node: Node) -> void:
	node.owner = _root
	if node.scene_file_path.is_empty():
		for child in node.get_children():
			_own(child)


func _describe(node: Node, depth: int) -> Dictionary:
	var entry := {"name": String(node.name), "type": node.get_class(), "path": str(_root.get_path_to(node))}
	if not node.scene_file_path.is_empty() and node != _root:
		entry["instance_of"] = node.scene_file_path
	var script := node.get_script() as Script
	if script != null:
		entry["script"] = script.resource_path
	if not node.get_groups().is_empty():
		entry["groups"] = node.get_groups()
	if depth > 0:
		var children: Array[Dictionary] = []
		for child in node.get_children():
			children.append(_describe(child, depth - 1))
		if not children.is_empty():
			entry["children"] = children
	elif node.get_child_count() > 0:
		entry["child_count"] = node.get_child_count()
	return entry


func _fail(code: String, message: String, op_index: int) -> Dictionary:
	return {"ok": false, "error": {"code": code, "message": message, "op_index": op_index}}
