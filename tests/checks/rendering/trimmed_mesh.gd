extends Node
## A TrimmedMesh has to look like a mesh made anew without the hidden triangles, and keep doing so while its source is
## changed or gone. In Forward+ and Mobile it has to share the memory of its source.

const RINGS := 60
const SEGMENTS := 80
const SHAPES := 30
const SIZE := Vector2i(400, 400)

var failed := false
var compatibility := RenderingServer.get_current_rendering_method() == "gl_compatibility"


func _ready() -> void:
	for skinned: bool in [false, true]:
		await check_looks(skinned)
	await check_levels()
	await check_life()
	await check_memory()
	await check_copies()
	print("FAIL" if failed else "OK")
	get_tree().quit(1 if failed else 0)


func check_looks(skinned: bool) -> void:
	var label := "skinned, with blend shapes" if skinned else "still"
	var source := make_mesh(skinned)
	var hidden := hide_band(source)
	var trimmed := trim(source, hidden)
	# Let first-use shaders finish before comparing the source with itself pixel for pixel.
	await picture(source, skinned)
	var whole := await picture(source, skinned)
	var wanted := await picture(make_again(source, hidden), skinned)
	expect(different(whole, wanted) > 1000, "%s: hiding a band can be seen" % label)
	var got := await picture(trimmed, skinned)
	expect(different(got, wanted) == 0, "%s: looks like a mesh made anew, %d pixels differ" % [label, different(got, wanted)])
	expect(different(await picture(source, skinned), whole) == 0, "%s: the source looks as before" % label)


# The levels of detail are trimmed too: far away, the band is still open.
func check_levels() -> void:
	var importer := ImporterMesh.new()
	importer.add_surface(Mesh.PRIMITIVE_TRIANGLES, make_mesh(false).surface_get_arrays(0))
	importer.generate_lods(60.0, 60.0, [])
	var source := importer.get_mesh()
	var hidden := hide_band(source)
	var trimmed := trim(source, hidden)
	var levels: Array = RenderingServer.mesh_get_surface(source.get_rid(), 0)["lods"]
	var trimmed_levels: Array = RenderingServer.mesh_get_surface(trimmed.get_rid(), 0)["lods"]
	expect(levels.size() > 1 and levels.size() == trimmed_levels.size(), "levels: %d of %d kept" % [trimmed_levels.size(), levels.size()])
	var right := true
	var fewer := 0  # In the coarsest ones, all triangles may reach past the band.
	for i in levels.size():
		var kept := without(levels[i]["index_data"], hidden)
		right = right and kept == trimmed_levels[i]["index_data"]
		fewer += 1 if kept.size() < levels[i]["index_data"].size() else 0
	expect(right and fewer > 1, "levels: each has the triangles it should, %d have fewer" % fewer)
	get_viewport().mesh_lod_threshold = 1.0
	var far := await picture(trimmed, false, 14.0)
	expect(different(far, await picture(source, false, 14.0)) > 50, "levels: the band is open from afar")


# Changes while it is on screen, and a source that is freed first.
func check_life() -> void:
	var source := make_mesh(true)
	var hidden := hide_band(source)
	var trimmed := trim(source, hidden)
	var stage := set_stage(trimmed, true)
	await settle()
	var wanted := shot(stage)
	trimmed.hidden_vertices = []
	await settle()
	expect(different(shot(stage), wanted) > 1000, "life: shows all when nothing is hidden any more")
	trimmed.hidden_vertices = [hidden]
	await settle()
	expect(different(shot(stage), wanted) == 0, "life: hides again, in the same pose and shape")

	# Written to the source, seen in both. This also makes the renderer store the blend shapes anew.
	var vertices: PackedByteArray = RenderingServer.mesh_get_surface(source.get_rid(), 0)["vertex_data"]
	var moved := vertices.duplicate()
	for i in range(0, RINGS * SEGMENTS * 12, 12):
		moved.encode_float(i, moved.decode_float(i) + 0.3)
	var instance: MeshInstance3D = stage.get_meta("instance")
	if not compatibility:
		RenderingServer.mesh_surface_update_vertex_region(source.get_rid(), 0, 0, moved)
		instance.set_blend_shape_value(0, instance.get_blend_shape_value(0))
		await settle()
		expect(different(shot(stage), wanted) > 1000, "life: moves with the vertices of its source")
		RenderingServer.mesh_surface_update_vertex_region(source.get_rid(), 0, 0, vertices)
		instance.set_blend_shape_value(0, instance.get_blend_shape_value(0))
		await settle()
		expect(different(shot(stage), wanted) < 20, "life: and back, %d pixels differ" % different(shot(stage), wanted))
		wanted = shot(stage)

	# The renderer's own meshes, in the order that a scene never frees them in.
	var rid := RenderingServer.mesh_create()
	RenderingServer.mesh_add_trimmed_surface(rid, source.get_rid(), 0, hidden)
	var material := source.surface_get_material(0)
	instance.mesh = null
	trimmed.source = null
	source.clear_surfaces()
	source = null
	RenderingServer.instance_set_base(instance.get_instance(), rid)
	for i in SHAPES:
		RenderingServer.instance_set_blend_shape_weight(instance.get_instance(), i, weight(i))
	await settle()
	expect(different(shot(stage), wanted) == 0, "life: outlives its source, %d pixels differ" % different(shot(stage), wanted))
	expect(material != null, "life: the material was kept for it")
	RenderingServer.instance_set_base(instance.get_instance(), RID())
	RenderingServer.free_rid(rid)
	stage.queue_free()
	await settle()


func check_memory() -> void:
	var source := make_mesh(true)
	var hidden := hide_band(source)
	source.get_rid()
	var before := await memory()
	var many: Array[Mesh] = []
	for i in 10:
		many.append(trim(source, hidden))
		many[i].get_rid()
	var shared := (await memory()) - before
	many.clear()
	var after := await memory()
	for i in 10:
		many.append(make_again(source, hidden))
	var copied := (await memory()) - after
	print("  10 meshes: %d bytes, made anew %d" % [shared, copied])
	if not compatibility:
		expect(after == before, "memory: all of it is given back, %d bytes left" % (after - before))
		expect(shared > 0 and shared < copied / 10, "memory: less than a tenth of that of copies")


# With nothing hidden it is a copy for nothing, with materials of its own.
func check_copies() -> void:
	var importer := ImporterMesh.new()
	importer.add_surface(Mesh.PRIMITIVE_TRIANGLES, make_mesh(false).surface_get_arrays(0), [], {}, make_mesh(false).surface_get_material(0))
	importer.generate_lods(60.0, 60.0, [])
	var source := importer.get_mesh()
	source.shadow_mesh = make_shadow_mesh(importer)
	var near := await picture(source, false)
	var far := await picture(source, false, 14.0)
	var paint := StandardMaterial3D.new()
	paint.albedo_color = Color(0.2, 0.4, 0.9)
	paint.cull_mode = BaseMaterial3D.CULL_DISABLED
	var before := await memory()
	var waits := gpu_waits()
	var many: Array[TrimmedMesh] = []
	for i in 10:
		many.append(TrimmedMesh.new())
		many[i].source = source if i < 5 else many[i - 5] # Copies of copies too.
		many[i].get_rid()
	var used := (await memory()) - before
	waits = gpu_waits() - waits
	many[9].surface_set_material(0, paint)
	var duplicate_waits := gpu_waits()
	source.duplicate()
	duplicate_waits = gpu_waits() - duplicate_waits
	print("  10 copies: %d bytes, %d waits for the GPU, a duplicate %d" % [used, waits, duplicate_waits])
	if not compatibility:
		expect(used == 0, "copies: take no memory")
		expect(waits == 0 and duplicate_waits > 0, "copies: are made without waiting for the GPU")
	expect(different(await picture(many[8], false), near) == 0, "copies: look like the source")
	expect(different(await picture(many[8], false, 14.0), far) == 0, "copies: and from afar")
	expect(different(await picture(many[9], false), near) > 1000, "copies: one is painted")
	expect(different(await picture(source, false), near) == 0, "copies: and the source is not")
	many[8].hidden_vertices = [hide_band(source)]
	expect(different(await picture(many[8], false), near) > 1000, "copies: one is trimmed later")
	expect(different(await picture(many[3], false), near) == 0, "copies: and its source is not")
	var last := many[7]
	many.clear()
	source.clear_surfaces() # Its buffers are the copies' as well, until they hear of it.
	await settle()
	expect(last.get_surface_count() == 0, "copies: end with their source")
	expect((await memory()) < before, "copies: and give all of it back")


# Positions only, as the importer makes them for shadows and the depth pass.
func make_shadow_mesh(from: ImporterMesh) -> ArrayMesh:
	var full := from.get_surface_arrays(0)
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = full[Mesh.ARRAY_VERTEX]
	arrays[Mesh.ARRAY_INDEX] = full[Mesh.ARRAY_INDEX]
	var levels := {}
	for i in from.get_surface_lod_count(0):
		levels[from.get_surface_lod_size(0, i)] = from.get_surface_lod_indices(0, i)
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], levels)
	return mesh


func gpu_waits() -> int:
	var rd := RenderingServer.get_rendering_device()
	return rd.get_perf_report().get_slice("full waits:", 1).strip_edges().get_slice("\n", 0).to_int() if rd else 0


func expect(what: bool, text: String) -> void:
	print("  %s %s" % ["ok  " if what else "FAIL", text])
	failed = failed or not what


func settle() -> void:
	for frame in 5:
		await RenderingServer.frame_post_draw


func memory() -> int:
	await settle()
	return RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_BUFFER_MEM_USED)


func weight(shape: int) -> float:
	return 0.7 if shape in [2, 9, 20] else 0.0


func trim(source: Mesh, hidden: PackedByteArray) -> TrimmedMesh:
	var trimmed := TrimmedMesh.new()
	trimmed.source = source
	trimmed.hidden_vertices = [hidden]
	return trimmed


func hide_band(mesh: Mesh) -> PackedByteArray:
	var hidden := PackedByteArray()
	for v: Vector3 in mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]:
		hidden.append(1 if absf(v.y) < 0.35 else 0)
	return hidden


# What games do without TrimmedMesh, but bit for bit: passing arrays around rounds normals.
func make_again(source: Mesh, hidden: PackedByteArray) -> ArrayMesh:
	var surfaces: Array = source.get("_surfaces")
	surfaces[0]["index_data"] = without(surfaces[0]["index_data"], hidden)
	surfaces[0]["index_count"] = surfaces[0]["index_data"].size() / 2
	var mesh := ArrayMesh.new()
	mesh.blend_shape_mode = source.blend_shape_mode
	mesh.set("_blend_shape_names", source.get("_blend_shape_names"))
	mesh.set("_surfaces", surfaces)
	return mesh


# 16-bit indices.
func without(indices: PackedByteArray, hidden: PackedByteArray) -> PackedByteArray:
	var kept := PackedByteArray()
	for t in range(0, indices.size(), 6):
		if not (hidden[indices.decode_u16(t)] and hidden[indices.decode_u16(t + 2)] and hidden[indices.decode_u16(t + 4)]):
			kept.append_array(indices.slice(t, t + 6))
	return kept


func make_mesh(skinned: bool) -> ArrayMesh:
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	var points := PackedVector3Array()
	var normals := PackedVector3Array()
	var tangents := PackedFloat32Array()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	var indices := PackedInt32Array()
	for r in RINGS:
		for s in SEGMENTS:
			var y := 2.0 * r / (RINGS - 1) - 1.0
			var a := TAU * s / SEGMENTS
			points.append(Vector3(cos(a) * (0.5 + 0.1 * cos(5.0 * y)), y, sin(a) * 0.5))
			normals.append(Vector3(cos(a), 0, sin(a)))
			tangents.append_array([-sin(a), 0, cos(a), 1])
			bones.append_array([0, 1, 0, 0])
			weights.append_array([0.5 - 0.5 * y, 0.5 + 0.5 * y, 0, 0])
			if r > 0:
				var n := (s + 1) % SEGMENTS
				var row := r * SEGMENTS
				indices.append_array([row + s, row + s - SEGMENTS, row + n, row + n, row + s - SEGMENTS, row + n - SEGMENTS])
	arrays[Mesh.ARRAY_VERTEX] = points
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_TANGENT] = tangents
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_NORMALIZED
	var shapes: Array[Array] = []
	if skinned:
		arrays[Mesh.ARRAY_BONES] = bones
		arrays[Mesh.ARRAY_WEIGHTS] = weights
		for i in SHAPES:
			mesh.add_blend_shape("shape_%d" % i)
			var shape := []
			shape.resize(Mesh.ARRAY_MAX)
			var p := points.duplicate()
			for v in range(i * 150, i * 150 + 400):
				p[v % p.size()] += normals[v % p.size()] * 0.2
			shape[Mesh.ARRAY_VERTEX] = p
			shape[Mesh.ARRAY_NORMAL] = normals
			shape[Mesh.ARRAY_TANGENT] = tangents
			shapes.append(shape)
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, shapes)
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.9, 0.5, 0.3)
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	mesh.surface_set_material(0, material)
	return mesh


func set_stage(mesh: Mesh, skinned: bool, distance := 4.0) -> SubViewport:
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(viewport)
	var camera := Camera3D.new()
	camera.fov = 45
	camera.position = Vector3(0, 0, distance)
	viewport.add_child(camera)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, 30, 0)
	sun.shadow_enabled = true
	viewport.add_child(sun)
	var ground := MeshInstance3D.new()
	ground.mesh = PlaneMesh.new()
	ground.scale = Vector3.ONE * 4
	ground.position.y = -1.1
	viewport.add_child(ground)
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	if mesh.surface_get_material(0) == null:
		instance.material_override = StandardMaterial3D.new()
		instance.material_override.albedo_color = Color(0.9, 0.5, 0.3)
		instance.material_override.cull_mode = BaseMaterial3D.CULL_DISABLED
	if skinned:
		var skeleton := Skeleton3D.new()
		skeleton.add_bone("a")
		skeleton.add_bone("b")
		viewport.add_child(skeleton)
		skeleton.set_bone_pose_rotation(1, Quaternion(Vector3(0, 0, 1), 0.5))
		skeleton.add_child(instance)
		instance.skeleton = NodePath("..")
		instance.skin = skeleton.create_skin_from_rest_transforms()
		for i in SHAPES:
			instance.set_blend_shape_value(i, weight(i))
	else:
		viewport.add_child(instance)
	viewport.set_meta("instance", instance)
	return viewport


func shot(stage: SubViewport) -> Image:
	return stage.get_texture().get_image()


func picture(mesh: Mesh, skinned: bool, distance := 4.0) -> Image:
	var stage := set_stage(mesh, skinned, distance)
	await settle()
	var image := shot(stage)
	if OS.has_environment("SHOTS"):
		image.save_png(OS.get_environment("SHOTS").path_join("%s_%s_%d.png" % [mesh.get_class(), "skinned" if skinned else "still", get_tree().get_frame()]))
	stage.queue_free()
	return image


func different(a: Image, b: Image) -> int:
	var count := 0
	var x := a.get_data()
	var y := b.get_data()
	var step := x.size() / (SIZE.x * SIZE.y)
	for i in range(0, x.size(), step):
		if x[i] != y[i] or x[i + 1] != y[i + 1] or x[i + 2] != y[i + 2]:
			count += 1
	return count
