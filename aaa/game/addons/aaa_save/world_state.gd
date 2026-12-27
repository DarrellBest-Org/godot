class_name AaaWorldState
extends RefCounted
## Diff-based world persistence for nodes in a save group (`aaa_world_state` by default).
##
## Participating nodes implement `aaa_save_state() -> Dictionary` and `aaa_load_state(state: Dictionary) -> void`,
## keyed by a stable ID (`aaa_save_id()` method, `save_id` property, `aaa_save_id` meta, or relative NodePath).
## Only differences from the freshly authored scene baseline are stored (`changed` key patches, `removed` IDs, and
## `spawned` nodes whose scene path must appear on `allowed_scenes`). Spawned children track their parent spawn by
## `parent_id` so Godot sibling renames never break nested spawns. `apply_diff()` validates all removals, ID
## conflicts, parent paths, scene types and prefab methods before mutating `world_root`, leaving the world
## untouched on any error. Unknown IDs are kept and written back.

const DEFAULT_GROUP := &"aaa_world_state"
const SAVE_METHOD := &"aaa_save_state"
const LOAD_METHOD := &"aaa_load_state"
const ID_METHOD := &"aaa_save_id"
const ID_PROP := &"save_id"
const ID_META := &"aaa_save_id"
const SCENE_META := &"aaa_scene_path"
const DIFF_SCHEMA := 1

var group_name: StringName = DEFAULT_GROUP
var allowed_scenes: PackedStringArray = PackedStringArray()

var _baseline: Dictionary = {}  # id -> authored state Dictionary
var _preserved_changed: Dictionary = {}  # unknown id -> patch Dictionary
var _preserved_removed: Dictionary = {}  # unknown id -> true


## `scene_path` may be a res://, uid:// or system path, with either slash.
func allow_scene(scene_path: String) -> void:
	var path := _scene_name(scene_path)
	if not path.is_empty() and not allowed_scenes.has(path):
		allowed_scenes.append(path)


func is_scene_allowed(scene_path: String) -> bool:
	var path := _scene_name(scene_path)
	return not path.is_empty() and allowed_scenes.has(path)


## A scene's path as Godot gives it in `scene_file_path`, which is what a save names; "" for one with "..".
static func _scene_name(scene_path: String) -> String:
	if scene_path.is_empty() or scene_path.contains(".."):
		return ""
	return ProjectSettings.localize_path(ResourceUID.ensure_path(scene_path))


## Records the freshly authored scene's initial state as the diff baseline.
func capture_baseline(world_root: Node) -> Dictionary:
	var col := _collect_nodes(world_root)
	if not col["ok"]:
		return col
	var base := {}
	for id: String in col["nodes"]:
		var state: Variant = (col["nodes"][id] as Node).call(SAVE_METHOD)
		if state is not Dictionary:
			return _err("invalid_state", "node '%s' aaa_save_state() must return Dictionary" % id, id)
		base[id] = (state as Dictionary).duplicate(true)
	_baseline = base
	_preserved_changed.clear()
	_preserved_removed.clear()
	return {"ok": true, "count": _baseline.size()}


## Computes the minimal diff against the baseline, carrying forward any preserved unknown IDs.
func capture_diff(world_root: Node) -> Dictionary:
	var col := _collect_nodes(world_root)
	if not col["ok"]:
		return col
	var live: Dictionary = col["nodes"]
	var changed := {}
	var removed: Array[String] = []
	var spawned := {}
	var spawned_nodes := {}  # Node -> spawned id (for parent_id tracking)

	for id: String in _baseline:
		if not live.has(id):
			removed.append(id)
			continue
		var cur: Variant = (live[id] as Node).call(SAVE_METHOD)
		if cur is not Dictionary:
			return _err("invalid_state", "node '%s' aaa_save_state() must return Dictionary" % id, id)
		var patch := _diff_dict(_baseline[id] as Dictionary, cur as Dictionary)
		if not patch.is_empty():
			changed[id] = patch

	for id: String in live:
		if not _baseline.has(id):
			spawned_nodes[live[id]] = id

	for id: String in live:
		if _baseline.has(id):
			continue
		var node: Node = live[id]
		var scene_path := node.scene_file_path if not node.scene_file_path.is_empty() else String(node.get_meta(SCENE_META, ""))
		if not is_scene_allowed(scene_path):
			return _err("disallowed_scene", "scene '%s' is not on the allow list" % scene_path, id, scene_path)
		var parent := node.get_parent()
		if parent == null or (parent != world_root and not world_root.is_ancestor_of(parent)):
			return _err("invalid_parent", "spawned node '%s' is outside world_root" % id, id)
		var cur: Variant = node.call(SAVE_METHOD)
		if cur is not Dictionary:
			return _err("invalid_state", "spawned node '%s' aaa_save_state() must return Dictionary" % id, id)
		var entry := {"scene": scene_path, "name": String(node.name), "state": (cur as Dictionary).duplicate(true)}
		var anc := _nearest_spawned_ancestor(parent, world_root, spawned_nodes)
		if anc != null:
			entry["parent_id"] = String(spawned_nodes[anc])
			entry["parent"] = "." if parent == anc else String(anc.get_path_to(parent))
		else:
			entry["parent"] = "." if parent == world_root else String(world_root.get_path_to(parent))
		spawned[id] = entry

	for uid: String in _preserved_changed:
		if not _baseline.has(uid) and not live.has(uid):
			changed[uid] = (_preserved_changed[uid] as Dictionary).duplicate(true)
	for uid: String in _preserved_removed:
		if not _baseline.has(uid) and not live.has(uid):
			removed.append(uid)
	removed.sort()
	return {"ok": true, "diff": {"schema": DIFF_SCHEMA, "changed": changed, "removed": removed, "spawned": spawned}}


## Applies `diff` atomically to `world_root`: validates structure, removals, ID conflicts, parent hierarchy,
## scene resources and prefab methods before mutating any node. On error `world_root` is left untouched.
func apply_diff(world_root: Node, diff: Dictionary) -> Dictionary:
	var val := _validate_diff(diff)
	if not val["ok"]:
		return val
	var col := _collect_nodes(world_root)
	if not col["ok"]:
		return col
	var live: Dictionary = col["nodes"]
	var base: Dictionary = _baseline
	if base.is_empty():
		var snap := _snapshot_baseline_from_live(live)
		if not snap["ok"]:
			return snap
		base = snap["baseline"]

	# Plan removals as whole subtrees before mutating anything.
	var removed_id_set := {}
	var direct_removed_nodes := {}  # Node -> true
	for id_v: Variant in diff["removed"]:
		var id := String(id_v)
		removed_id_set[id] = true
		if live.has(id):
			var node: Node = live[id]
			if node == world_root:
				return _err("invalid_removed", "cannot remove world_root", id)
			direct_removed_nodes[node] = true

	var effectively_removed_ids := {}  # every live saved ID eliminated directly or via a removed ancestor
	for id: String in live:
		if _has_removed_ancestor(live[id] as Node, world_root, direct_removed_nodes):
			effectively_removed_ids[id] = true

	var top_removed_nodes: Array[Node] = []
	for node_v: Variant in direct_removed_nodes:
		var node := node_v as Node
		var parent := node.get_parent()
		if parent == null or not _has_removed_ancestor(parent, world_root, direct_removed_nodes):
			top_removed_nodes.append(node)

	# Reject spawned ID conflicts with existing scene nodes, changed entries, or removed entries.
	var changed_map: Dictionary = diff["changed"]
	var spawned_map: Dictionary = diff["spawned"]
	for id_v: Variant in spawned_map:
		var id := String(id_v)
		if changed_map.has(id) or removed_id_set.has(id):
			return _err("spawn_id_conflict", "spawned ID '%s' also appears in changed or removed" % id, id)
		if live.has(id) or base.has(id):
			return _err("spawn_id_conflict", "spawned ID '%s' already exists in the scene" % id, id)

	# Resolve spawn parent links, topological order, and pre-instantiate all spawned scenes before mutating.
	var plan := _plan_spawns(world_root, live, direct_removed_nodes, effectively_removed_ids, spawned_map)
	if not plan["ok"]:
		return plan

	# --- Commit phase (cannot fail) ------------------------------------------------------------------------
	if _baseline.is_empty():
		_baseline = base
	_preserved_changed.clear()
	_preserved_removed.clear()
	var unknown_ids: Array[String] = []

	var applied_removed := 0
	for id: String in removed_id_set:
		if effectively_removed_ids.has(id):
			applied_removed += 1
		else:
			_preserved_removed[id] = true
			if not unknown_ids.has(id):
				unknown_ids.append(id)

	for node in top_removed_nodes:
		if node.get_parent() != null:
			node.get_parent().remove_child(node)
		if world_root.is_inside_tree():
			node.queue_free()
		else:
			node.free()
	for id: String in effectively_removed_ids:
		live.erase(id)

	var applied_changed := 0
	for id_v: Variant in changed_map:
		var id := String(id_v)
		if effectively_removed_ids.has(id):
			continue  # node or an ancestor was removed in this diff; never touch freed node or preserve as unknown
		var patch: Dictionary = changed_map[id_v]
		if live.has(id) and _baseline.has(id):
			(live[id] as Node).call(LOAD_METHOD, _apply_patch(_baseline[id] as Dictionary, patch))
			applied_changed += 1
		else:
			_preserved_changed[id] = patch.duplicate(true)
			if not unknown_ids.has(id):
				unknown_ids.append(id)

	var spawn_order: Array[String] = plan["order"]
	var inst_by_id: Dictionary = plan["instances"]
	var parents_by_id: Dictionary = plan["parents"]
	for id in spawn_order:
		var entry: Dictionary = spawned_map[id]
		var inst: Node = inst_by_id[id]
		var parent: Node = parents_by_id[id]
		var n_name := String(entry.get("name", ""))
		if not n_name.is_empty():
			inst.name = n_name
		if ID_PROP in inst:
			inst.set(ID_PROP, id)
		inst.set_meta(ID_META, id)
		inst.set_meta(SCENE_META, String(entry["scene"]))
		parent.add_child(inst, true)
		if not inst.is_in_group(group_name):
			inst.add_to_group(group_name)
		inst.call(LOAD_METHOD, (entry["state"] as Dictionary).duplicate(true))

	unknown_ids.sort()
	return {"ok": true, "applied_changed": applied_changed, "applied_removed": applied_removed,
			"applied_spawned": spawn_order.size(), "unknown_ids": unknown_ids}


func _plan_spawns(
	world_root: Node, live: Dictionary, direct_removed: Dictionary, removed_ids: Dictionary, spawned_map: Dictionary
) -> Dictionary:
	var spawn_ids: Array[String] = []
	for id_v: Variant in spawned_map:
		spawn_ids.append(String(id_v))
	spawn_ids.sort()
	if spawn_ids.is_empty():
		return {"ok": true, "order": spawn_ids, "instances": {}, "parents": {}}

	# Step 1: resolve spawn dependencies (explicit parent_id, existing authored node, or legacy path-to-spawn).
	var dep_id: Dictionary = {}  # id -> parent spawn id (if parent is another spawn)
	var base_parent: Dictionary = {}  # id -> existing authored Node (if parent is an existing node)
	var sub_path: Dictionary = {}  # id -> relative NodePath under dep_id or base_parent
	var unresolved_paths: Array[String] = []

	for id in spawn_ids:
		var entry: Dictionary = spawned_map[id]
		var pid := String(entry.get("parent_id", ""))
		var ppath := String(entry.get("parent", "."))
		if not pid.is_empty():
			if pid == id:
				return _err("invalid_parent", "spawned node '%s' cannot parent itself" % id, id)
			if spawned_map.has(pid):
				dep_id[id] = pid
				sub_path[id] = ppath
			elif live.has(pid) and not removed_ids.has(pid):
				base_parent[id] = live[pid]
				sub_path[id] = ppath
			else:
				return _err("missing_parent", "parent_id '%s' for spawn '%s' does not exist" % [pid, id], id)
		else:
			var existing := world_root if ppath == "." or ppath.is_empty() else world_root.get_node_or_null(NodePath(ppath))
			if existing != null:
				if (existing != world_root and not world_root.is_ancestor_of(existing)) or _has_removed_ancestor(existing, world_root, direct_removed):
					return _err("missing_parent", "parent '%s' lies under a removed node" % ppath, id)
				base_parent[id] = existing
				sub_path[id] = "."
			else:
				unresolved_paths.append(id)

	# Resolve legacy path-only spawns whose parent is another spawn in the same diff, rejecting ambiguous clashes.
	if not unresolved_paths.is_empty():
		var path_to_id := {}  # planned full path -> id or "" if ambiguous name clash
		var known_path := {}  # spawn id -> planned full path from world_root
		var progress := true
		while progress:
			progress = false
			for id in spawn_ids:
				if known_path.has(id):
					continue
				var entry: Dictionary = spawned_map[id]
				var n_name := String(entry.get("name", ""))
				if n_name.is_empty():
					continue
				var parent_prefix := ""
				if base_parent.has(id) and sub_path[id] == ".":
					var bp: Node = base_parent[id]
					parent_prefix = "" if bp == world_root else String(world_root.get_path_to(bp))
				elif dep_id.has(id) and known_path.has(dep_id[id]) and sub_path[id] == ".":
					parent_prefix = String(known_path[dep_id[id]])
				else:
					continue
				var full := n_name if parent_prefix.is_empty() else "%s/%s" % [parent_prefix, n_name]
				known_path[id] = full
				path_to_id[full] = "" if path_to_id.has(full) else id
				progress = true

			for uid in unresolved_paths:
				if dep_id.has(uid):
					continue
				var ppath := String(spawned_map[uid].get("parent", "."))
				var matched := _match_planned_path(ppath, path_to_id)
				if matched["ambiguous"]:
					return _err("name_clash", "ambiguous parent path '%s' matches multiple spawns" % ppath, uid)
				if matched["found"]:
					dep_id[uid] = matched["id"]
					sub_path[uid] = matched["sub"]
					progress = true

		for uid in unresolved_paths:
			if not dep_id.has(uid):
				var ppath := String(spawned_map[uid].get("parent", "."))
				return _err("missing_parent", "parent '%s' for spawn '%s' does not exist" % [ppath, uid], uid)

	# Step 2: topological sort with cycle detection.
	var visit: Dictionary = {}
	var order: Array[String] = []
	for start_id in spawn_ids:
		if visit.has(start_id):
			continue
		var stack: Array[Array] = [[start_id, false]]
		while not stack.is_empty():
			var top: Array = stack.pop_back()
			var cid: String = top[0]
			if top[1]:
				visit[cid] = 2
				order.append(cid)
				continue
			var st: int = visit.get(cid, 0)
			if st == 2:
				continue
			if st == 1:
				return _err("invalid_parent", "cycle in spawned parent chain involving '%s'" % cid, cid)
			visit[cid] = 1
			stack.append([cid, true])
			var d: String = dep_id.get(cid, "")
			if not d.is_empty():
				stack.append([d, false])

	# Step 3: load scenes, instantiate all prefabs, check save/load methods, and resolve concrete parent nodes.
	var scene_cache: Dictionary[String, PackedScene] = {}
	var instances := {}
	var parents := {}
	for id in order:
		var scene_path := String(spawned_map[id]["scene"])
		var packed: PackedScene = scene_cache[scene_path] if scene_cache.has(scene_path) else null
		if packed == null:
			var loaded := ResourceLoader.load(scene_path)
			if loaded is not PackedScene:
				_free_instances(instances)
				return _err("invalid_scene", "'%s' is not a PackedScene" % scene_path, id, scene_path)
			packed = loaded as PackedScene
			scene_cache[scene_path] = packed
		var inst := packed.instantiate()
		if inst == null or not inst.has_method(LOAD_METHOD) or not inst.has_method(SAVE_METHOD):
			if inst != null:
				inst.free()
			_free_instances(instances)
			return _err("invalid_scene", "spawned scene '%s' lacks %s/%s" % [scene_path, SAVE_METHOD, LOAD_METHOD], id, scene_path)
		instances[id] = inst

		var anchor: Node = instances[dep_id[id]] if dep_id.has(id) else base_parent[id]
		var rel: String = sub_path[id]
		var target_parent := anchor if rel == "." or rel.is_empty() else anchor.get_node_or_null(NodePath(rel))
		if target_parent == null:
			_free_instances(instances)
			return _err("missing_parent", "sub-path '%s' not found on parent for spawn '%s'" % [rel, id], id)
		if not dep_id.has(id) and _has_removed_ancestor(target_parent, world_root, direct_removed):
			_free_instances(instances)
			return _err("missing_parent", "parent sub-path '%s' lies under a removed node" % rel, id)
		parents[id] = target_parent

	return {"ok": true, "order": order, "instances": instances, "parents": parents}


func _validate_diff(diff: Dictionary) -> Dictionary:
	if diff.get("changed") is not Dictionary or diff.get("removed") is not Array or diff.get("spawned") is not Dictionary:
		return _err("invalid_diff", "diff must have changed (Dictionary), removed (Array) and spawned (Dictionary)")
	for id_v: Variant in diff["removed"]:
		if typeof(id_v) != TYPE_STRING or String(id_v).is_empty():
			return _err("invalid_diff", "diff.removed entries must be non-empty Strings")
	for id_v: Variant in diff["changed"]:
		if typeof(id_v) != TYPE_STRING or String(id_v).is_empty() or diff["changed"][id_v] is not Dictionary:
			return _err("invalid_diff", "diff.changed entries must map non-empty String -> Dictionary")
		var p: Dictionary = diff["changed"][id_v]
		if (p.has("set") and p["set"] is not Dictionary) or (p.has("unset") and p["unset"] is not Array):
			return _err("invalid_diff", "invalid patch structure for '%s'" % String(id_v))
	for id_v: Variant in diff["spawned"]:
		if typeof(id_v) != TYPE_STRING or String(id_v).is_empty() or diff["spawned"][id_v] is not Dictionary:
			return _err("invalid_diff", "diff.spawned entries must map non-empty String -> Dictionary")
		var id := String(id_v)
		var entry: Dictionary = diff["spawned"][id_v]
		var scene_path := String(entry.get("scene", ""))
		if not is_scene_allowed(scene_path):
			return _err("disallowed_scene", "scene '%s' is not on the allow list" % scene_path, id, scene_path)
		if not FileAccess.file_exists(scene_path) and not ResourceLoader.exists(scene_path):
			return _err("missing_scene", "allowed scene '%s' does not exist" % scene_path, id, scene_path)
		if not ResourceLoader.exists(scene_path):
			return _err("invalid_scene", "'%s' is not a loadable scene resource" % scene_path, id, scene_path)
		if entry.has("parent") and typeof(entry["parent"]) != TYPE_STRING:
			return _err("invalid_parent", "parent must be a String", id)
		var parent_path := String(entry.get("parent", "."))
		if parent_path.begins_with("/") or parent_path.contains(".."):
			return _err("invalid_parent", "unsafe parent path '%s'" % parent_path, id)
		if entry.has("parent_id") and typeof(entry["parent_id"]) != TYPE_STRING:
			return _err("invalid_parent", "parent_id must be a String", id)
		if entry.has("name") and typeof(entry["name"]) != TYPE_STRING:
			return _err("invalid_diff", "spawned name must be a String", id)
		if entry.get("state") is not Dictionary:
			return _err("invalid_diff", "spawned state must be a Dictionary", id)
	return {"ok": true}


func _collect_nodes(world_root: Node) -> Dictionary:
	var candidates: Array[Node] = []
	if world_root.is_inside_tree():
		for node in world_root.get_tree().get_nodes_in_group(group_name):
			if node == world_root or node.get_parent() == world_root or world_root.is_ancestor_of(node):
				candidates.append(node)
	else:
		var stack: Array[Node] = [world_root]
		while not stack.is_empty():
			var cur: Node = stack.pop_back()
			if cur.is_in_group(group_name):
				candidates.append(cur)
			for child in cur.get_children():
				stack.append(child)
	var nodes := {}
	for node in candidates:
		if not node.has_method(SAVE_METHOD) or not node.has_method(LOAD_METHOD):
			continue
		var id := _node_id(world_root, node)
		if id.is_empty():
			return _err("invalid_id", "empty save ID on '%s'" % node.name)
		if nodes.has(id):
			return _err("duplicate_id", "duplicate save ID '%s'" % id, id)
		nodes[id] = node
	return {"ok": true, "nodes": nodes}


static func _snapshot_baseline_from_live(live: Dictionary) -> Dictionary:
	var base := {}
	for id: String in live:
		var state: Variant = (live[id] as Node).call(SAVE_METHOD)
		if state is not Dictionary:
			return _err("invalid_state", "node '%s' aaa_save_state() must return Dictionary" % id, id)
		base[id] = (state as Dictionary).duplicate(true)
	return {"ok": true, "baseline": base}


static func _has_removed_ancestor(node: Node, world_root: Node, removed_nodes: Dictionary) -> bool:
	var cur := node
	while cur != null:
		if removed_nodes.has(cur):
			return true
		if cur == world_root:
			break
		cur = cur.get_parent()
	return false


static func _nearest_spawned_ancestor(node: Node, world_root: Node, spawned_nodes: Dictionary) -> Node:
	var cur := node
	while cur != null and cur != world_root:
		if spawned_nodes.has(cur):
			return cur
		cur = cur.get_parent()
	return null


static func _match_planned_path(ppath: String, path_to_id: Dictionary) -> Dictionary:
	if path_to_id.has(ppath):
		var v: String = path_to_id[ppath]
		return {"found": not v.is_empty(), "ambiguous": v.is_empty(), "id": v, "sub": "."}
	var best_len := -1
	var best_id := ""
	var best_sub := ""
	for prefix: String in path_to_id:
		if ppath.begins_with(prefix + "/") and prefix.length() > best_len:
			var v: String = path_to_id[prefix]
			if v.is_empty():
				return {"found": false, "ambiguous": true, "id": "", "sub": ""}
			best_len = prefix.length()
			best_id = v
			best_sub = ppath.substr(prefix.length() + 1)
	return {"found": best_len >= 0, "ambiguous": false, "id": best_id, "sub": best_sub}


static func _free_instances(instances: Dictionary) -> void:
	for id: String in instances:
		var inst := instances[id] as Node
		if is_instance_valid(inst):
			inst.free()


static func _node_id(world_root: Node, node: Node) -> String:
	if node.has_method(ID_METHOD):
		var v := String(node.call(ID_METHOD))
		if not v.is_empty():
			return v
	if ID_PROP in node:
		var v := String(node.get(ID_PROP))
		if not v.is_empty():
			return v
	if node.has_meta(ID_META):
		var v := String(node.get_meta(ID_META))
		if not v.is_empty():
			return v
	return String(world_root.get_path_to(node))


static func _diff_dict(base: Dictionary, cur: Dictionary) -> Dictionary:
	var set_map := {}
	for k: Variant in cur:
		if not base.has(k) or not _variants_equal(base[k], cur[k]):
			set_map[k] = cur[k].duplicate(true) if cur[k] is Dictionary or cur[k] is Array else cur[k]
	var unset_list: Array = []
	for k: Variant in base:
		if not cur.has(k):
			unset_list.append(k)
	if set_map.is_empty() and unset_list.is_empty():
		return {}
	var patch := {}
	if not set_map.is_empty():
		patch["set"] = set_map
	if not unset_list.is_empty():
		unset_list.sort()
		patch["unset"] = unset_list
	return patch


static func _apply_patch(base: Dictionary, patch: Dictionary) -> Dictionary:
	var merged: Dictionary = base.duplicate(true)
	if patch.has("unset"):
		for k: Variant in patch["unset"]:
			merged.erase(k)
	if patch.has("set"):
		for k: Variant in patch["set"]:
			var v: Variant = patch["set"][k]
			merged[k] = v.duplicate(true) if v is Dictionary or v is Array else v
	return merged


static func _variants_equal(a: Variant, b: Variant) -> bool:
	if typeof(a) != typeof(b):
		return false
	match typeof(a):
		TYPE_FLOAT:
			return not is_nan(a) and not is_nan(b) and a == b
		TYPE_ARRAY:
			if a.size() != b.size():
				return false
			for i in a.size():
				if not _variants_equal(a[i], b[i]):
					return false
			return true
		TYPE_DICTIONARY:
			if a.size() != b.size():
				return false
			for k: Variant in a:
				if not b.has(k) or not _variants_equal(a[k], b[k]):
					return false
				if typeof(k) == TYPE_INT or typeof(k) == TYPE_FLOAT:
					var type_match := false
					for bk: Variant in b:
						if typeof(bk) == typeof(k) and bk == k:
							type_match = true
							break
					if not type_match:
						return false
			return true
	return a == b


static func _err(code: String, message: String, id: String = "", scene: String = "") -> Dictionary:
	var out := {"ok": false, "code": code, "error": message}
	if id != "":
		out["id"] = id
	if scene != "":
		out["scene"] = scene
	return out
