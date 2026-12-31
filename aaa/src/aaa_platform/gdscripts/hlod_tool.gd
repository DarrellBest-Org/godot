extends SceneTree
## Godot's half of the HLOD proxy build (`aaa hlod`, hlod.py), headless: it reads the cell, simplifies and unwraps with the
## engine's own meshoptimizer and xatlas, and saves the mesh. Python does the rest (merging, measuring, baking).
##
##     godot --headless --path <project> --script hlod_tool.gd -- collect <res:// cell> <work dir>
##         writes each unique mesh surface once (local space) and each texture (RGBA8), and <work dir>/cell.json:
##         surfaces, materials, textures, instances (a surface, its material, its transform in the cell root's space),
##         what was left out and why, and every file the cell depends on
##     godot --headless --path <project> --script hlod_tool.gd -- simplify <work dir>
##         Godot's automatic LODs of each piece in <work dir>/pieces.json ([vertices, indices] of pieces_*.bin):
##         <work dir>/levels.json has the index counts of each piece's levels, levels_index.bin the indices
##     godot --headless --path <project> --script hlod_tool.gd -- pack <work dir> <res:// mesh.res> <texel m> <max px>
##         unwraps <work dir>/proxy_*.bin into one atlas (a coarser texel when it would not fit), draws the double-sided
##         triangles from behind too, saves the mesh, and writes it back as <work dir>/packed_*.bin for the texture bake
##
## Each prints "BUILD HLOD {json}". Raw files are little-endian float32 or int32.

const MaterialReader := preload("material_reader.gd")
const ResourcePaths := preload("resource_paths.gd")

## A node in this group, and all below it, stays out of the proxy: trees that have impostors, things that move.
const LEFT_OUT := &"aaa_no_hlod"
## Vertices of one surface at the same place are one to the simplifier when their normals are this close (degrees).
const MERGE_ANGLE := 25.0
const SPLIT_ANGLE := 60.0
## The unwrap's packing is only known after the fact: how often to try again with a coarser texel.
const PACK_TRIES := 8
## The unwrap keeps one texel between charts and starts each on a 4 x 4 block. Made at this fraction of the atlas's size,
## that is this many texels and blocks, so that neither texture compression nor the first mipmaps mix two charts.
## The first that fits at the texel asked for; the last may take a coarser texel.
const PACK_SCALES := [4, 2]

var _dir := ""
var _surfaces: Array[Dictionary] = []
var _surface_ids := {}
var _materials: Array[Dictionary] = []
var _material_ids := {}
var _textures: Array[Dictionary] = []
var _texture_ids := {}
var _instances: Array[Dictionary] = []
var _skipped: Array[Dictionary] = []
var _warnings: Array[String] = []
## Shader includes the materials use, also those of shaders inside a scene. Godot does not report them as dependencies.
var _includes := {}


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() == 3 and args[0] == "collect":
		_dir = args[2]
		quit(await _collect(args[1]))
	elif args.size() == 2 and args[0] == "simplify":
		_dir = args[1]
		quit(_simplify())
	elif args.size() == 5 and args[0] == "pack":
		_dir = args[1]
		quit(_pack(args[2], float(args[3]), int(args[4])))
	else:
		push_error("usage: hlod_tool.gd -- collect <cell> <dir> | simplify <dir> | pack <dir> <mesh> <texel> <max px>")
		quit(1)


# --- collect ------------------------------------------------------------------------------------------------------


func _collect(path: String) -> int:
	var scene := load(path) as PackedScene if ResourceLoader.exists(path) else null
	var cell := scene.instantiate() as Node3D if scene != null else null
	if cell == null:
		push_error("%s is not a scene with a Node3D root." % path)
		return 1
	root.add_child(cell)
	await process_frame  # generated dressing builds in _ready
	var to_cell := cell.global_transform.affine_inverse()
	var nodes: Array[Node] = [cell]
	nodes.append_array(cell.find_children("*", "Node3D", true, false))
	for node: Node3D in nodes:
		if not node.is_visible_in_tree():
			continue
		if node is GeometryInstance3D:
			_collect_node(cell, node as GeometryInstance3D, to_cell)
		elif node.is_class("GridMap") or node is Decal:  # they draw, but not as a GeometryInstance3D
			_skipped.append({
				"part": String(cell.get_path_to(node)),
				"reason": "in the group %s" % LEFT_OUT if _left_out(node) else "%s is not baked" % node.get_class(),
			})
		elif node is LightmapGI and (node as LightmapGI).light_data != null:
			_warnings.append("%s: its lightmap is not baked" % cell.get_path_to(node))
	var at := cell.transform
	var report := {
		"cell": path,
		"name": String(cell.name),
		"root_transform": _numbers(at) if at != Transform3D.IDENTITY else [],
		"surfaces": _surfaces, "materials": _materials, "textures": _textures, "instances": _instances,
		"skipped": _skipped, "warnings": _warnings,
		"dependencies": _dependencies(path),
		"engine": Engine.get_version_info()["string"],
	}
	return _finish(report, "cell.json", {"instances": _instances.size()})


func _collect_node(cell: Node, node: GeometryInstance3D, to_cell: Transform3D) -> void:
	var part := String(cell.get_path_to(node))
	var mesh: Mesh = null
	var placed: Array[Transform3D] = []
	var reason := ""
	if _left_out(node):
		reason = "in the group %s" % LEFT_OUT
	elif node.visibility_range_begin > 0.0:
		reason = "a stand-in for the distance (visibility_range_begin)"
	elif node.cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY:
		reason = "draws only a shadow"
	elif node is MeshInstance3D:
		var instance := node as MeshInstance3D
		mesh = instance.mesh
		placed.append(to_cell * instance.global_transform)
		if instance.skin != null:
			reason = "skinned"
	elif node is MultiMeshInstance3D:
		var many := (node as MultiMeshInstance3D).multimesh
		if many != null:
			mesh = many.mesh
			for local in _placements(many, part):
				placed.append(to_cell * node.global_transform * local)
			if many.use_colors:
				_warnings.append("%s: the colours of its MultiMesh's copies are not baked" % part)
	else:
		reason = "%s is not a mesh" % node.get_class()
	if reason.is_empty() and (mesh == null or placed.is_empty()):
		reason = "nothing to draw"
	if not reason.is_empty():
		_skipped.append({"part": part, "reason": reason})
		return
	for index in mesh.get_surface_count():
		var surface := _surface_id(mesh, index)
		if surface < 0:
			_skipped.append({"part": part, "reason": "surface %d is not made of triangles" % index})
			continue
		var material: Material = node.material_override
		if material == null and node is MeshInstance3D:
			material = (node as MeshInstance3D).get_active_material(index)
		elif material == null:
			material = mesh.surface_get_material(index)
		var id := _material_id(material)
		for i in placed.size():
			_instances.append({
				"part": part if placed.size() == 1 else "%s[%d]" % [part, i],
				"surface": surface, "material": id, "transform": _numbers(placed[i]),
			})


func _left_out(node: Node) -> bool:
	var at := node
	while at != null:
		if at.is_in_group(LEFT_OUT):
			return true
		at = at.get_parent()
	return false


## Where a MultiMesh's copies stand, read from its buffer: without a renderer get_instance_transform gives the identity.
func _placements(many: MultiMesh, part: String) -> Array[Transform3D]:
	var found: Array[Transform3D] = []
	var count := many.instance_count if many.visible_instance_count < 0 else many.visible_instance_count
	var buffer := many.buffer
	var stride := 12 + (4 if many.use_colors else 0) + (4 if many.use_custom_data else 0)
	if many.transform_format != MultiMesh.TRANSFORM_3D or buffer.size() < count * stride:
		_warnings.append("%s: its MultiMesh has no 3D transforms that can be read headless" % part)
		return found
	for i in count:
		var b := buffer.slice(i * stride, i * stride + 12)  # three rows of four
		found.append(Transform3D(
			Vector3(b[0], b[4], b[8]), Vector3(b[1], b[5], b[9]), Vector3(b[2], b[6], b[10]), Vector3(b[3], b[7], b[11])))
	return found


func _surface_id(mesh: Mesh, index: int) -> int:
	var key := "%d:%d" % [mesh.get_instance_id(), index]
	if _surface_ids.has(key):
		return _surface_ids[key]
	var id := -1
	if not mesh is ArrayMesh or (mesh as ArrayMesh).surface_get_primitive_type(index) == Mesh.PRIMITIVE_TRIANGLES:
		id = _surfaces.size()
		var arrays := mesh.surface_get_arrays(index)
		var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var written := {"mesh": mesh.resource_path, "vertices": vertices.size()}
		_store("surface_%d_position" % id, vertices.to_byte_array())
		for pair: Array in [["normal", Mesh.ARRAY_NORMAL], ["uv", Mesh.ARRAY_TEX_UV], ["index", Mesh.ARRAY_INDEX], ["colour", Mesh.ARRAY_COLOR]]:
			var values: Variant = arrays[pair[1]]
			written[pair[0]] = values != null and values.size() > 0
			if written[pair[0]]:
				_store("surface_%d_%s" % [id, pair[0]], values.to_byte_array())
		_surfaces.append(written)
	_surface_ids[key] = id
	return id


func _material_id(material: Material) -> int:
	var key := material.get_instance_id() if material != null else 0
	if not _material_ids.has(key):
		_material_ids[key] = _materials.size()
		_materials.append(_read_material(material))
	return _material_ids[key]


## `alpha`: "opaque", "cut" (alpha scissor or hash) or "blend"; a texture is its number in `textures`, or -1.
func _read_material(material: Material) -> Dictionary:
	var read := {
		"name": "(none)", "alpha": "opaque", "cutoff": 0.5, "double_sided": false,
		"colour": [1.0, 1.0, 1.0, 1.0], "albedo": -1, "vertex_colour": false, "vertex_srgb": false,
		"uv_scale": [1.0, 1.0, 1.0], "uv_offset": [0.0, 0.0, 0.0], "repeat": true, "triplanar": "",
		"roughness": 1.0, "roughness_texture": -1, "roughness_channel": [0, 1, 0, 0],
		"metallic": 0.0, "metallic_texture": -1, "metallic_channel": [0, 0, 1, 0],
		"emission": [0.0, 0.0, 0.0], "emission_energy": 0.0, "emission_texture": -1, "emission_multiply": false,
	}
	if material == null:
		return read
	read["name"] = material.resource_path if not material.resource_path.is_empty() else "(unnamed)"
	if material is BaseMaterial3D:
		_read_base(material as BaseMaterial3D, read)
	elif material is ShaderMaterial:
		_read_shader(material as ShaderMaterial, read)
	else:
		_warnings.append("%s: a %s bakes white" % [read["name"], material.get_class()])
	return read


func _read_base(base: BaseMaterial3D, read: Dictionary) -> void:
	match base.transparency:
		BaseMaterial3D.TRANSPARENCY_DISABLED:
			read["alpha"] = "opaque"
		BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR, BaseMaterial3D.TRANSPARENCY_ALPHA_HASH:
			read["alpha"] = "cut"
			read["cutoff"] = base.alpha_scissor_threshold if base.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR else 0.5
		_:
			read["alpha"] = "blend"
	read["double_sided"] = base.cull_mode == BaseMaterial3D.CULL_DISABLED
	if base.cull_mode == BaseMaterial3D.CULL_FRONT:
		_warnings.append("%s: draws back faces only, which the proxy draws as front faces" % read["name"])
	read["colour"] = _colour(base.albedo_color)
	read["albedo"] = _texture_id(base.albedo_texture, read["name"])
	read["vertex_colour"] = base.vertex_color_use_as_albedo
	read["vertex_srgb"] = base.vertex_color_is_srgb
	read["uv_scale"] = [base.uv1_scale.x, base.uv1_scale.y, base.uv1_scale.z]
	read["uv_offset"] = [base.uv1_offset.x, base.uv1_offset.y, base.uv1_offset.z]
	read["repeat"] = base.texture_repeat
	if base.uv1_triplanar:
		read["triplanar"] = "world" if base.uv1_world_triplanar else "local"
	if base is ORMMaterial3D:  # occlusion, roughness, metallic in one texture, with no factors
		if base.orm_texture != null:
			var packed := _texture_id(base.orm_texture, read["name"])
			read["roughness_texture"] = packed
			read["metallic_texture"] = packed
			read["metallic"] = 1.0
	else:
		read["roughness"] = base.roughness
		read["roughness_texture"] = _texture_id(base.roughness_texture, read["name"])
		read["roughness_channel"] = _channel(base.roughness_texture_channel)
		read["metallic"] = base.metallic
		read["metallic_texture"] = _texture_id(base.metallic_texture, read["name"])
		read["metallic_channel"] = _channel(base.metallic_texture_channel)
	if base.emission_enabled:
		read["emission"] = _colour(base.emission).slice(0, 3)
		read["emission_energy"] = base.emission_energy_multiplier
		read["emission_texture"] = _texture_id(base.emission_texture, read["name"])
		read["emission_multiply"] = base.emission_operator == BaseMaterial3D.EMISSION_OP_MULTIPLY
	if base.normal_enabled and base.normal_texture != null:
		_warnings.append("%s: its normal map is not baked" % read["name"])
	if base.detail_enabled:
		_warnings.append("%s: its detail layer is not baked" % read["name"])


func _read_shader(source: ShaderMaterial, read: Dictionary) -> void:
	var texture: Texture2D = MaterialReader.first_param(source, MaterialReader.ALBEDO_TEXTURES, "texture")
	var colour: Variant = MaterialReader.first_param(source, MaterialReader.COLOURS, "colour")
	var cutoff: Variant = MaterialReader.first_param(source, MaterialReader.CUTOFFS, "number")
	if colour != null:
		read["colour"] = _colour(colour)
	read["albedo"] = _texture_id(texture, read["name"])
	if source.shader != null:
		for file: String in MaterialReader.includes(source.shader):
			_includes[file] = true
		read["double_sided"] = source.shader.code.contains("cull_disabled")
	if MaterialReader.cuts_out(source.shader) and (cutoff != null or texture != null):
		read["alpha"] = "cut"
		read["cutoff"] = float(cutoff) if cutoff != null else 0.5
	_warnings.append("%s: a ShaderMaterial, only its albedo%s is read%s" % [
		read["name"], " and cut-out" if read["alpha"] == "cut" else "",
		"" if texture != null or colour != null else ", and it sets none under a usual name: it bakes white"])


static func _colour(colour: Color) -> Array:
	return [colour.r, colour.g, colour.b, colour.a]


static func _channel(channel: BaseMaterial3D.TextureChannel) -> Array:
	match channel:
		BaseMaterial3D.TEXTURE_CHANNEL_RED:
			return [1, 0, 0, 0]
		BaseMaterial3D.TEXTURE_CHANNEL_GREEN:
			return [0, 1, 0, 0]
		BaseMaterial3D.TEXTURE_CHANNEL_BLUE:
			return [0, 0, 1, 0]
		BaseMaterial3D.TEXTURE_CHANNEL_ALPHA:
			return [0, 0, 0, 1]
	return [1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0, 0]


func _texture_id(texture: Texture2D, user: String) -> int:
	if texture == null:
		return -1
	var key := texture.get_instance_id()
	if _texture_ids.has(key):
		return _texture_ids[key]
	var picture := texture.get_image()
	var id := -1
	if picture == null or picture.is_empty() or (picture.is_compressed() and picture.decompress() != OK):
		_warnings.append("%s: the %s it uses cannot be read, so it is ignored" % [user, texture.get_class()])
	else:
		id = _textures.size()
		picture.clear_mipmaps()
		picture.convert(Image.FORMAT_RGBA8)
		_store("texture_%d" % id, picture.get_data())
		_textures.append({"path": texture.resource_path, "width": picture.get_width(), "height": picture.get_height()})
	_texture_ids[key] = id
	return id


## The cell's own file and every file it needs, to the end: changing any of them may change what the cell looks like.
func _dependencies(path: String) -> Array:
	var found := {path: true}
	var queue: Array[String] = [path]
	for file: String in _includes:
		found[file] = true
	while not queue.is_empty():
		var file: String = queue.pop_back()
		if file.get_extension() == "gdshader":
			for include: String in MaterialReader.includes(load(file) as Shader):
				found[include] = true
		for dependency in ResourceLoader.get_dependencies(file):
			var target: String = ResourcePaths.of_dependency(dependency)
			if not target.is_empty() and not found.has(target):
				found[target] = true
				queue.append(target)
	var paths := found.keys()
	paths.sort()
	return paths


# --- simplify -----------------------------------------------------------------------------------------------------


func _simplify() -> int:
	var pieces: Array = JSON.parse_string(FileAccess.get_file_as_string(_dir.path_join("pieces.json")))
	var positions := _vectors("pieces_position")
	# One normal for all: the shape alone counts. With their own, each window's edges are creases that may not collapse.
	var normals := PackedVector3Array()
	normals.resize(positions.size())
	normals.fill(Vector3.UP)
	var indices := FileAccess.get_file_as_bytes(_file("pieces_index")).to_int32_array()
	var mesh := ImporterMesh.new()
	var vertex := 0
	var index := 0
	for piece: Array in pieces:
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = positions.slice(vertex, vertex + int(piece[0]))
		arrays[Mesh.ARRAY_NORMAL] = normals.slice(vertex, vertex + int(piece[0]))
		arrays[Mesh.ARRAY_INDEX] = indices.slice(index, index + int(piece[1]))
		mesh.add_surface(Mesh.PRIMITIVE_TRIANGLES, arrays)
		vertex += int(piece[0])
		index += int(piece[1])
	mesh.generate_lods(MERGE_ANGLE, SPLIT_ANGLE, [])
	var found := PackedInt32Array()
	var counts := []
	for surface in mesh.get_surface_count():
		var levels := []
		for level in mesh.get_surface_lod_count(surface):
			var lod := mesh.get_surface_lod_indices(surface, level)
			found.append_array(lod)
			levels.append(lod.size())
		counts.append(levels)
	_store("levels_index", found.to_byte_array())
	var file := FileAccess.open(_dir.path_join("levels.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify(counts))
	file.close()
	print("BUILD HLOD " + JSON.stringify({"pieces": pieces.size()}))
	return 0


# --- pack ---------------------------------------------------------------------------------------------------------


func _pack(path: String, texel: float, max_size: int) -> int:
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = _vectors("proxy_position")
	arrays[Mesh.ARRAY_NORMAL] = _vectors("proxy_normal")
	# Each vertex's group rides in UV.x through the unwrap, which reorders the vertices; the atlas's UV replaces it below.
	arrays[Mesh.ARRAY_TEX_UV] = FileAccess.get_file_as_bytes(_file("proxy_tag")).to_vector2_array()
	arrays[Mesh.ARRAY_INDEX] = FileAccess.get_file_as_bytes(_file("proxy_index")).to_int32_array()
	var unwrapped: ArrayMesh = null
	var size := Vector2i.ZERO
	var scales := PACK_SCALES.duplicate()
	for _try in PACK_TRIES:
		var scale: int = scales[0]
		unwrapped = ArrayMesh.new()
		unwrapped.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		if unwrapped.lightmap_unwrap(Transform3D.IDENTITY, texel * scale) != OK:
			push_error("The proxy could not be unwrapped.")
			return 1
		size = unwrapped.lightmap_size_hint * scale
		if maxi(size.x, size.y) <= max_size:
			break
		if scales.size() > 1:
			scales.pop_front()
		else:
			texel *= maxf(1.1, float(maxi(size.x, size.y)) / max_size)
	if maxi(size.x, size.y) > max_size:
		push_error(("The atlas does not fit %d px (it is %s at %.2f m a texel): the proxy still has %d triangles. Put plants and "
				+ "clutter in the group %s, or raise max_error.") % [max_size, size, texel, arrays[Mesh.ARRAY_INDEX].size() / 3, LEFT_OUT])
		return 1

	var made := unwrapped.surface_get_arrays(0)
	var positions: PackedVector3Array = made[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = made[Mesh.ARRAY_NORMAL]
	var tags: PackedVector2Array = made[Mesh.ARRAY_TEX_UV]
	var uvs: PackedVector2Array = made[Mesh.ARRAY_TEX_UV2]
	var indices: PackedInt32Array = made[Mesh.ARRAY_INDEX]
	_store("packed_position", positions.to_byte_array())
	_store("packed_uv", uvs.to_byte_array())
	_store("packed_tag", tags.to_byte_array())
	_store("packed_index", indices.to_byte_array())

	# The back of a double-sided triangle: the same texels, the corners the other way round.
	var backs := {}
	for i in range(0, indices.size(), 3):
		if tags[indices[i]].y < 0.5:
			continue
		for k: int in [0, 2, 1]:
			var front := indices[i + k]
			if not backs.has(front):
				backs[front] = positions.size()
				positions.append(positions[front])
				normals.append(-normals[front])
				uvs.append(uvs[front])
			indices.append(backs[front])
	var final := []
	final.resize(Mesh.ARRAY_MAX)
	final[Mesh.ARRAY_VERTEX] = positions
	final[Mesh.ARRAY_NORMAL] = normals
	final[Mesh.ARRAY_TEX_UV] = uvs
	final[Mesh.ARRAY_INDEX] = indices
	var proxy := ArrayMesh.new()
	proxy.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, final)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(path.get_base_dir()))
	var error := ResourceSaver.save(proxy, path)
	if error != OK:
		push_error("could not save %s (%s)" % [path, error_string(error)])
		return 1
	var box := proxy.get_aabb()
	return _finish({
		"width": size.x, "height": size.y, "texel": texel, "surfaces": proxy.get_surface_count(),
		"vertices": positions.size(), "triangles": indices.size() / 3,
		"bounds": [box.position.x, box.position.y, box.position.z, box.end.x, box.end.y, box.end.z],
	}, "packed.json", {})


# --- files --------------------------------------------------------------------------------------------------------


func _file(name: String) -> String:
	return _dir.path_join(name + ".bin")


func _vectors(name: String) -> PackedVector3Array:
	return FileAccess.get_file_as_bytes(_file(name)).to_vector3_array()


func _store(name: String, bytes: PackedByteArray) -> void:
	var file := FileAccess.open(_file(name), FileAccess.WRITE)
	if file == null:
		push_error("could not write %s (%s)" % [_file(name), error_string(FileAccess.get_open_error())])
		return
	file.store_buffer(bytes)
	file.close()


func _finish(report: Dictionary, name: String, summary: Dictionary) -> int:
	var file := FileAccess.open(_dir.path_join(name), FileAccess.WRITE)
	if file == null:
		push_error("could not write %s in %s" % [name, _dir])
		return 1
	file.store_string(JSON.stringify(report, "", true, true))
	file.close()
	print("BUILD HLOD " + JSON.stringify(summary))
	return 0


## Column by column: x, y and z axes, then the origin.
static func _numbers(at: Transform3D) -> Array:
	var b := at.basis
	return [b.x.x, b.x.y, b.x.z, b.y.x, b.y.y, b.y.z, b.z.x, b.z.y, b.z.z, at.origin.x, at.origin.y, at.origin.z]
