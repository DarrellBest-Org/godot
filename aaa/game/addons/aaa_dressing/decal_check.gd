extends SceneTree
## Checks how the decals of a scene sit on its surfaces and writes where they are (`aaa decal-gate`):
##
##     godot --headless --path game --script res://addons/aaa_dressing/decal_check.gd -- <request.json>
##
## The request: `out` (folder), `scene` (res:// path, or "" for the level of named seams, AaaDecalSeams),
## `scatter_seed` and `avoid_seams` (that level only). It writes
## - `placements.json`: every decal's node path, transform, size and texture, in full precision. The same scene
##   and seed give the same bytes in every run;
## - `audit.json`: how each decal fits (AaaDecalFit) and the `aaa_seam` marker nearest to it.
## Read: visible MeshInstance3D meshes on the decal's cull mask. Not read: MultiMesh, skinning, CSG, vertex shaders.


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var request: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0])) if args.size() == 1 else null
	if not request is Dictionary:
		push_error("usage: decal_check.gd -- <request.json>")
		quit(1)
		return
	var level: Node
	if String(request["scene"]).is_empty():
		var texture := PlaceholderTexture2D.new()
		texture.size = Vector2(64, 96)
		level = AaaDecalSeams.build(request["avoid_seams"], int(request["scatter_seed"]), [texture] as Array[Texture2D])
	else:
		var packed := load(request["scene"]) as PackedScene
		if packed == null:
			push_error("cannot load %s" % request["scene"])
			quit(1)
			return
		level = packed.instantiate()
	root.add_child(level)
	for frame in 3:  # generators build a frame after _ready
		await process_frame
	var decals: Array[Decal] = []
	# owned = false: generated nodes; get_children(true) also finds internal ones.
	_find(level, decals)
	var placements := []
	for decal in decals:
		placements.append({
			"node": String(level.get_path_to(decal)), "transform": _numbers(decal.global_transform),
			"size": [decal.size.x, decal.size.y, decal.size.z],
			"texture": decal.texture_albedo.resource_path if decal.texture_albedo else "",
		})
	_write(String(request["out"]).path_join("placements.json"), placements)
	_write(String(request["out"]).path_join("audit.json"), {
		"scene": request["scene"], "engine": Engine.get_version_info()["string"], "seams": _seams(level),
		"decals": _audit(level, decals),
	})
	print("BUILD DECALS %d" % decals.size())
	level.free()
	AaaDecalScatter.clear_cache()
	quit(0)


func _find(node: Node, out: Array[Decal]) -> void:
	var decal := node as Decal
	if decal and decal.is_visible_in_tree() and (decal.texture_albedo or decal.texture_normal or decal.texture_orm or decal.texture_emission):
		out.append(decal)
	for child in node.get_children(true):
		_find(child, out)


func _seams(level: Node) -> Array:
	var out := []
	for marker in get_nodes_in_group(&"aaa_seam"):
		if marker is Node3D and level.is_ancestor_of(marker):
			var at := (marker as Node3D).global_position
			out.append({"name": String(marker.name), "position": [at.x, at.y, at.z]})
	return out


func _audit(level: Node, decals: Array[Decal]) -> Array:
	var reader := AaaDecalScatter.new()  # for its cached triangle grids
	var meshes: Array[MeshInstance3D] = []
	for node in level.find_children("*", "MeshInstance3D", true, false):
		if (node as MeshInstance3D).mesh and (node as MeshInstance3D).is_visible_in_tree():
			meshes.append(node)
	var out := []
	for decal in decals:
		var at := decal.global_transform
		var size := decal.size * at.basis.get_scale().abs()
		var to_decal := at.orthonormalized().affine_inverse()
		var box := AABB(-size / 2.0, size)
		var corners := PackedVector3Array()
		for instance in meshes:
			var into := to_decal * instance.global_transform
			if not (instance.layers & decal.cull_mask) or not (into * instance.get_aabb()).intersects(box):
				continue
			for grid: AaaDecalScatter.Grid in reader._grids(instance.mesh):
				if grid == null:
					continue
				var patch := AaaDecalScatter.Patch.new()
				patch.into = into
				patch.mirrored = into.basis.determinant() < 0.0
				patch.grid = grid
				patch.slots = grid.cells(into, box)
				patch.collect(Transform3D.IDENTITY, box, corners)
		var fit := AaaDecalFit.measure(corners, size, decal.normal_fade)
		fit["node"] = String(level.get_path_to(decal))
		fit["stretched"] = AaaDecalFit.is_stretched(fit)
		fit["cut"] = AaaDecalFit.is_cut(fit)
		var nearest := INF
		for marker in get_nodes_in_group(&"aaa_seam"):
			if not marker is Node3D or not level.is_ancestor_of(marker):
				continue
			var distance := (marker as Node3D).global_position.distance_to(at.origin)
			if distance < nearest:
				nearest = distance
				fit["seam"] = String(marker.name)
				fit["seam_distance"] = distance
		out.append(fit)
	reader.free()
	return out


func _numbers(at: Transform3D) -> Array:
	var out := []
	for column: Vector3 in [at.basis.x, at.basis.y, at.basis.z, at.origin]:
		out.append_array([column.x, column.y, column.z])
	return out


func _write(path: String, data: Variant) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		push_error("cannot write %s" % path)
		return
	file.store_string(JSON.stringify(data, "\t", true, true) + "\n")
