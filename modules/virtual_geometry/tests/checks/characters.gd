extends Node3D
# Every skinned mesh of an animated .glb drawn as it is and as a VirtualMeshInstance3D, in poses of its own animations.
# Compare with `compare.py characters DIR`. User arguments: out=DIR FILE.glb [FILE.glb ...]
var out := "/tmp/characters"
var vp := SubViewport.new()
var cam := Camera3D.new()
func frames(k: int) -> void:
	for i in k: await RenderingServer.frame_post_draw
func shot(name_: String) -> void:
	vp.get_texture().get_image().save_png("%s/%s.png" % [out, name_])
func _ready() -> void:
	var files := []
	for a in OS.get_cmdline_user_args():
		if a.begins_with("out="):
			out = a.substr(4)
		else:
			files.append(a)
	if files.is_empty():
		printerr("CHARACTERS FAIL: name an animated .glb")
		get_tree().quit(1)
		return
	DirAccess.make_dir_recursive_absolute(out)
	vp.size = Vector2i(960, 720); vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS; add_child(vp)
	var env := WorldEnvironment.new(); env.environment = Environment.new()
	env.environment.background_mode = Environment.BG_COLOR; env.environment.background_color = Color(1, 0, 1)
	env.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR; env.environment.ambient_light_color = Color(0.6, 0.62, 0.65)
	vp.add_child(env)
	var sun := DirectionalLight3D.new(); sun.rotation_degrees = Vector3(-35, 30, 0); sun.light_energy = 1.5; vp.add_child(sun)
	cam.fov = 40; vp.add_child(cam)
	for file: String in files:
		var who := file.get_file().get_basename()
		var doc := GLTFDocument.new(); var state := GLTFState.new()
		if doc.append_from_file(file, state) != OK:
			printerr("CHARACTERS FAIL: cannot read ", file)
			get_tree().quit(1)
			return
		var root: Node3D = doc.generate_scene(state); vp.add_child(root)
		var plain: Array = root.find_children("*", "MeshInstance3D", true, false)
		var virt := []; var skel: Skeleton3D
		for m: MeshInstance3D in plain:
			if not m.skin: print("SKIP %s has no skin" % m.name); continue
			skel = m.get_node(m.skeleton)
			var inf := {}; var tris := 0
			for s in m.mesh.get_surface_count():
				var a := m.mesh.surface_get_arrays(s); var w: PackedFloat32Array = a[Mesh.ARRAY_WEIGHTS]
				var per := w.size() / (a[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
				tris += (a[Mesh.ARRAY_INDEX] as PackedInt32Array).size() / 3
				for v in range(0, w.size(), per):
					var c := 0
					for k in per: c += int(w[v + k] > 0.01)
					inf[c] = inf.get(c, 0) + 1
			if String(m.name).ends_with("Far"): m.free(); continue # The stand-in for the distance, hidden up close.
			var t := Time.get_ticks_msec(); var clusters := 0; var roots := 0; var err := 0
			for s in m.mesh.get_surface_count():
				var vm := VirtualMesh.new(); err |= vm.create_from_mesh(m.mesh, s); clusters += vm.get_cluster_count(); roots += vm.root_triangle_count
				var n := VirtualMeshInstance3D.new(); n.virtual_mesh = vm; n.skin = m.skin
				m.get_parent().add_child(n); n.transform = m.transform; n.skeleton = n.get_path_to(skel); virt.append(n)
			for s in m.mesh.get_surface_count():
				if m.get_surface_override_material(s): print("NOTE override material")
			inf.sort()
			print("MESH %s/%s err %d, %d tris, %d surfaces, %d binds, bones per vertex %s, %d clusters, %d roots, %d ms" % [who, m.name, err, tris, m.mesh.get_surface_count(), m.skin.get_bind_count(), inf, clusters, roots, Time.get_ticks_msec() - t])
		var ap: AnimationPlayer = root.find_children("*", "AnimationPlayer", true, false)[0]
		plain = plain.filter(func(m): return is_instance_valid(m))
		var names := Array(ap.get_animation_list()).filter(func(a): return a != "RESET")
		var show := func(v: bool) -> void:
			for m in plain: m.visible = not v
			for m in virt: m.visible = v
		for i in mini(4, names.size()):
			var an: String = names[i * names.size() / mini(4, names.size())]
			ap.play(an); ap.seek(ap.get_animation(an).length * 0.4, true); ap.pause(); await frames(2)
			var lo := Vector3.INF; var hi := -Vector3.INF
			for b in skel.get_bone_count():
				var p: Vector3 = skel.global_transform * skel.get_bone_global_pose(b).origin
				lo = lo.min(p); hi = hi.max(p)
			var c := (lo + hi) / 2; var size := (hi - lo).length()
			for vw in {"near": 0.55, "mid": 1.7, "far": 6.0}:
				var d: float = {"near": 0.55, "mid": 1.7, "far": 6.0}[vw]
				var at := c + (Vector3(0, (hi.y - lo.y) * 0.2, 0) if vw == "near" else Vector3.ZERO)
				cam.look_at_from_position(at + Vector3(0.5, 0.25, 1).normalized() * size * d, at)
				show.call(false); await frames(3); shot("%s_%d_%s_full" % [who, i, vw])
				show.call(true); await frames(3); shot("%s_%d_%s_virt" % [who, i, vw])
				print("CUT %s %d %s %d %s" % [who, i, vw, virt.reduce(func(a, n): return a + n.get_drawn_triangle_count(), 0), an])
		# Playing: the cut is picked for the last pose, so look for holes there too.
		var walk: String = names[mini(1, names.size() - 1)]; ap.play(walk); ap.pause()
		for f in 12:
			ap.seek(ap.get_animation(walk).length * f / 12.0, true)
			show.call(true); await frames(1); shot("%s_move%02d_x_virt" % [who, f])
			show.call(false); await frames(1); shot("%s_move%02d_x_full" % [who, f])
		root.free()
	get_tree().quit()
