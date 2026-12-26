extends Node3D
# Skinned meshes streamed from a file of pages must look like those in memory: the same poses and views of both, drawn by
# VirtualMultiMeshInstance3D with culling on and off and by VirtualMeshInstance3D. Then once more after the memory was too
# small for all pages. Compare with `compare.py pages DIR`. User arguments: out=DIR influences=4|8 squeeze=MB FILE.glb
# Without a file it bends a made-up arm. With one it takes the largest skinned surface and four poses of its animations.
const POSES := 5
const VIEWS := {"near": 0.45, "mid": 1.3, "far": 5.0}
var out := "/tmp/skinned_pages"
var cam := Camera3D.new()
var skel: Skeleton3D
var skin: Skin
var player: AnimationPlayer

func _arg(key: String, fallback: String) -> String:
	for a in OS.get_cmdline_user_args():
		if a.begins_with(key + "="):
			return a.substr(key.length() + 1)
	return fallback

# A tube with bumps, 240,000 triangles, and bones along it that move every vertex together.
func _make_arm(influences: int) -> ArrayMesh:
	const RINGS := 400
	const SIDES := 300
	const HIGH := 6.0
	var noise := FastNoiseLite.new()
	noise.seed = 5
	noise.frequency = 1.5
	var points := PackedVector3Array()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	var indices := PackedInt32Array()
	skel = Skeleton3D.new()
	for b in influences:
		skel.add_bone("bone%d" % b)
		if b > 0:
			skel.set_bone_parent(b, b - 1)
			skel.set_bone_rest(b, Transform3D(Basis(), Vector3(0, HIGH / influences, 0)))
	skel.reset_bone_poses()
	for j in RINGS + 1:
		var at := float(j) / RINGS
		var weight := []
		var sum := 0.0
		for b in influences:
			weight.append(exp(-pow(at * influences - 0.5 - b, 2.0) * (1.5 if influences == 4 else 0.3)))
			sum += weight[b]
		for i in SIDES + 1:
			var n := Vector3.RIGHT.rotated(Vector3.UP, TAU * (i % SIDES) / SIDES)
			var p := n * lerpf(0.6, 0.25, at) + Vector3(0, at * HIGH, 0)
			points.append(p + n * 0.12 * noise.get_noise_3dv(p * 2.0))
			for b in influences:
				bones.append(b)
				weights.append(weight[b] / sum)
			if i < SIDES and j < RINGS:
				var a := j * (SIDES + 1) + i
				indices.append_array([a, a + 1, a + SIDES + 1, a + 1, a + SIDES + 2, a + SIDES + 1])
	var normals := PackedVector3Array()
	normals.resize(points.size())
	for i in range(0, indices.size(), 3):
		var normal := (points[indices[i + 2]] - points[indices[i]]).cross(points[indices[i + 1]] - points[indices[i]])
		for k in 3:
			normals[indices[i + k]] += normal
	for i in normals.size():
		normals[i] = normals[i].normalized()
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = points
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_INDEX] = indices
	arrays[Mesh.ARRAY_BONES] = bones
	arrays[Mesh.ARRAY_WEIGHTS] = weights
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {}, Mesh.ARRAY_FLAG_USE_8_BONE_WEIGHTS if influences == 8 else 0)
	return mesh

func _load(path: String) -> Array:
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	if doc.append_from_file(path, state) != OK:
		return []
	var root := doc.generate_scene(state)
	add_child(root)
	var best := []
	var most := 0
	for m: MeshInstance3D in root.find_children("*", "MeshInstance3D", true, false):
		m.hide()
		for s in m.mesh.get_surface_count():
			var count: int = m.mesh.surface_get_array_index_len(s)
			if m.skin and count > most:
				most = count
				best = [m.mesh, s]
				skel = m.get_node(m.skeleton)
				skin = m.skin
	player = root.find_children("*", "AnimationPlayer", true, false)[0]
	return best

func _pose(number: int) -> void:
	if player == null:
		for b in range(1, skel.get_bone_count()):
			skel.set_bone_pose_rotation(b, Quaternion(Vector3(1, 0, 0.4 * number).normalized(), [0.0, 0.15, -0.3, 0.45, 0.7][number] * 4 / skel.get_bone_count()))
		skel.set_bone_pose_scale(skel.get_bone_count() - 1, Vector3(1, 1 + 0.2 * number, 1))
	else:
		var names := Array(player.get_animation_list()).filter(func(a): return a != "RESET")
		var name_: String = names[number * names.size() / POSES]
		player.play(name_)
		player.seek(player.get_animation(name_).length * (0.15 + 0.17 * number), true)
		player.pause()
	skel.force_update_all_bone_transforms()

# Around the bones: the mesh can have another scale in its bind pose.
func _get_box() -> AABB:
	var box := AABB(skel.get_bone_global_pose(0).origin, Vector3.ZERO)
	for b in skel.get_bone_count():
		box = box.expand(skel.get_bone_global_pose(b).origin)
	return box.grow(box.size.length() * 0.05)

func _settle(node: Node) -> void:
	for i in 6:
		await RenderingServer.frame_post_draw
	for i in 2000:
		if not node is VirtualMultiMeshInstance3D or node.is_detail_loaded():
			break
		await RenderingServer.frame_post_draw
	for i in 4:
		await RenderingServer.frame_post_draw

func _shoot(node: Node3D, what: String) -> void:
	for p in POSES:
		_pose(p)
		if node is VirtualMultiMeshInstance3D:
			# Each copy in another pose.
			for i in 3:
				_pose((p + i) % POSES)
				node.set_instance_pose_from_skeleton(i, skel, skin)
		_pose((p + 1) % POSES if node is VirtualMultiMeshInstance3D else p) # The one in the middle.
		var box := _get_box()
		for view: String in VIEWS:
			var center := box.get_center()
			cam.look_at_from_position(center + Vector3(0.6, 0.3, 1).normalized() * box.size.length() * VIEWS[view], center)
			await _settle(node)
			get_viewport().get_texture().get_image().save_png("%s/%s_%d_%s.png" % [out, what, p, view])
			if node is VirtualMultiMeshInstance3D:
				print("PAGES %s %d %s: %d triangles, %.2f px, pages %d of %d" % [what, p, view, node.get_cut_triangle_count(), node.get_drawn_error_pixels(), node.get_loaded_page_count(), node.get_page_count()])
			else:
				print("PAGES %s %d %s: %d triangles" % [what, p, view, node.get_drawn_triangle_count()])

func _ready() -> void:
	out = _arg("out", out)
	DirAccess.make_dir_recursive_absolute(out)
	var env := WorldEnvironment.new()
	env.environment = Environment.new()
	env.environment.background_mode = Environment.BG_COLOR
	env.environment.background_color = Color(1, 0, 1)
	env.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.environment.ambient_light_color = Color(0.5, 0.52, 0.55)
	add_child(env)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-35, 30, 0)
	sun.shadow_enabled = true
	add_child(sun)
	cam.fov = 40
	add_child(cam)
	var files := Array(OS.get_cmdline_user_args()).filter(func(a): return a.ends_with(".glb"))
	var source := _load(files[0]) if files else [_make_arm(int(_arg("influences", "4"))), 0]
	if source.is_empty():
		printerr("PAGES FAIL: no skinned mesh")
		get_tree().quit(1)
		return
	if not files:
		add_child(skel)
	var whole := VirtualMesh.new()
	if whole.create_from_mesh(source[0], source[1]) != OK or whole.save_pages("user://skinned.vpages") != OK or ResourceSaver.save(whole, "user://skinned.res") != OK:
		printerr("PAGES FAIL: can't save the mesh")
		get_tree().quit(1)
		return
	var paged: VirtualMesh = ResourceLoader.load("user://skinned.res", "", ResourceLoader.CACHE_MODE_IGNORE)
	_pose(0)
	var box := _get_box()
	print("PAGES MESH %d triangles, %d bytes in pages" % [whole.source_triangle_count, FileAccess.get_file_as_bytes("user://skinned.vpages").size()])
	var transforms: Array[Transform3D] = []
	for i in 3:
		transforms.append(Transform3D(Basis(Vector3.UP, i * 0.8), Vector3(box.size.length() * 0.6 * (i - 1), 0, 0)))
	for mesh: VirtualMesh in [whole, paged]:
		var name_ := "whole" if mesh == whole else "paged"
		var node := VirtualMultiMeshInstance3D.new()
		node.stats_enabled = true
		node.instance_transforms = transforms
		node.virtual_mesh = mesh
		add_child(node)
		await _shoot(node, "copies_on_" + name_)
		node.frustum_culling = false
		node.occlusion_culling = false
		await _shoot(node, "copies_off_" + name_)
		node.frustum_culling = true
		node.occlusion_culling = true
		if mesh == paged:
			# Slots are taken away and given back, and a new cut takes over the pages of the one before.
			const BUDGET := "rendering/virtual_geometry/streaming/budget_mb"
			var budget: int = ProjectSettings.get_setting(BUDGET)
			ProjectSettings.set_setting(BUDGET, int(_arg("squeeze", "8")))
			await _shoot(node, "squeezed")
			ProjectSettings.set_setting(BUDGET, budget)
			node.triangle_budget -= 1
		await _shoot(node, "copies_again_" + name_)
		node.free()
		var single := VirtualMeshInstance3D.new()
		single.top_level = true # Where the copies are, whatever the skeleton is scaled by.
		single.skin = skin
		single.virtual_mesh = mesh
		skel.add_child(single)
		single.skeleton = NodePath("..")
		await _shoot(single, "single_" + name_)
		single.free()
	get_tree().quit()
