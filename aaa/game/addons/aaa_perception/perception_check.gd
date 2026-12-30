extends SceneTree
## Headless verification for `aaa_perception` (G15 step 1): cone edges, near radius, set distances, illumination,
## partial pillar cover, hearing round a corner (nav path vs wall-crossing straight line & long detour), memory
## fading, 100-perceiver multi-target ray budget + lateness + CPU timing + zero allocations, determinism,
## debug-draw lifecycle, example scene, and edge-case regressions (freed noise sources, cursor/re-entrancy safety,
## disabled->enabled recovery, lower-clock manager rebase, and mid-check ray-budget exhaustion).

const Manager := preload("res://addons/aaa_perception/perception_manager.gd")
const Perceiver := preload("res://addons/aaa_perception/perceiver.gd")
const Target := preload("res://addons/aaa_perception/perception_target.gd")
var _pt1 := PackedVector3Array([Vector3.ZERO])
var _pt5 := PackedVector3Array([
	Vector3(-0.8, 0.0, 0.0), Vector3(-0.4, 0.0, 0.0), Vector3.ZERO,
	Vector3(0.4, 0.0, 0.0), Vector3(0.8, 0.0, 0.0),
])


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await physics_frame
	var report := {
		"cone_edges": await _check_cone_edges(),
		"distances_and_light": await _check_distances_and_light(),
		"pillar_cover": await _check_pillar_cover(),
		"hearing": await _check_hearing(),
		"memory_fade": await _check_memory_fade(),
		"budget_100": await _check_budget_100(),
		"determinism": [await _run_determinism(), await _run_determinism()],
		"debug_and_example": await _check_debug_and_example(),
		"regressions": await _check_regressions(),
		"fairness": await _check_fairness(),
	}
	await process_frame
	print("BUILD PERCEPTION " + JSON.stringify(report))
	quit(0)


func _arena(max_rays := 64) -> Array:
	var a := Node3D.new()
	var m := Manager.new()
	m.name = "Manager"
	m.auto_step = false
	m.max_rays_per_frame = max_rays
	a.add_child(m)
	root.add_child(a)
	return [a, m]


func _drop(a: Node3D) -> void:
	a.queue_free()
	await physics_frame
	await physics_frame


func _perceiver(a: Node3D, n: String, pos: Vector3) -> Perceiver:
	var p := Perceiver.new()
	p.name = n
	p.position = pos
	p.sight_range_m = 20.0
	p.fov_degrees = 90.0
	p.near_radius_m = 2.5
	p.base_notice_seconds = 0.5
	p.peripheral_factor = 0.25
	a.add_child(p)
	return p


func _target(a: Node3D, n: String, pos: Vector3, pts: PackedVector3Array, lit := 1.0) -> Target:
	var t := Target.new()
	t.name = n
	t.position = pos
	if not pts.is_empty():
		t.sample_offsets = pts
	t.illumination = lit
	a.add_child(t)
	return t


func _box(a: Node3D, n: String, pos: Vector3, sz: Vector3) -> StaticBody3D:
	var b := StaticBody3D.new()
	b.name = n
	b.position = pos
	var c := CollisionShape3D.new()
	var s := BoxShape3D.new()
	s.size = sz
	c.shape = s
	b.add_child(c)
	a.add_child(b)
	return b


func _notice(pos: Vector3, pts: PackedVector3Array, lit := 1.0, pillar_w := 0.0, dt := 0.025, max_s := 6.0) -> Dictionary:
	var am := _arena()
	var a: Node3D = am[0]
	var m: Manager = am[1]
	var p := _perceiver(a, "P", Vector3(0.0, 1.0, 0.0))
	var t := _target(a, "T", pos, pts, lit)
	if pillar_w > 0.0:
		_box(a, "Pillar", Vector3(0.0, 1.5, -5.0), Vector3(pillar_w, 3.0, 0.6))
	await physics_frame
	await physics_frame
	var hit_times: Array[float] = []
	var max_rays := 0
	p.noticed.connect(func(_tg: Node3D, _at: Vector3) -> void:
		hit_times.append(m.sim_time))
	for _i in int(roundf(max_s / dt)):
		m.step(dt)
		max_rays = maxi(max_rays, m.last_rays_used)
		if not hit_times.is_empty():
			break
	var aw := p.awareness_of(t)
	await _drop(a)
	return {"noticed": not hit_times.is_empty(), "time": -1.0 if hit_times.is_empty() else hit_times[0],
			"awareness": aw, "max_rays": max_rays}


func _check_cone_edges() -> Dictionary:
	var a44 := deg_to_rad(44.0)
	var a46 := deg_to_rad(46.0)
	return {
		"inside_44": await _notice(Vector3(10.0 * sin(a44), 1.0, -10.0 * cos(a44)), _pt1),
		"outside_46": await _notice(Vector3(10.0 * sin(a46), 1.0, -10.0 * cos(a46)), _pt1, 1.0, 0.0, 0.05, 2.0),
		"beyond_range": await _notice(Vector3(0.0, 1.0, -20.5), _pt1, 1.0, 0.0, 0.05, 2.0),
		"near_behind_2m": await _notice(Vector3(0.0, 1.0, 2.0), _pt1),
		"outside_behind_3m": await _notice(Vector3(0.0, 1.0, 3.0), _pt1, 1.0, 0.0, 0.05, 2.0),
	}


func _check_distances_and_light() -> Dictionary:
	return {
		"d4": await _notice(Vector3(0.0, 1.0, -4.0), _pt1),
		"d10": await _notice(Vector3(0.0, 1.0, -10.0), _pt1),
		"d15": await _notice(Vector3(0.0, 1.0, -15.0), _pt1),
		"d10_dark_025": await _notice(Vector3(0.0, 1.0, -10.0), _pt1, 0.25),
		"d10_pitch_0": await _notice(Vector3(0.0, 1.0, -10.0), _pt1, 0.0, 0.0, 0.05, 2.0),
	}


func _check_pillar_cover() -> Dictionary:
	var pos := Vector3(0.0, 1.0, -10.0)
	return {
		"open": await _notice(pos, _pt5, 1.0, 0.0),
		"partial_06m": await _notice(pos, _pt5, 1.0, 0.6),
		"blocked_12m": await _notice(pos, _pt5, 1.0, 1.2, 0.05, 2.0),
	}


func _make_u_nav(a: Node3D, tip_z: float) -> RID:
	var nav_map := NavigationServer3D.map_create()
	NavigationServer3D.map_set_cell_size(nav_map, 0.25)
	NavigationServer3D.map_set_cell_height(nav_map, 0.25)
	NavigationServer3D.map_set_active(nav_map, true)
	NavigationServer3D.map_set_use_async_iterations(nav_map, false)
	var nav := NavigationMesh.new()
	nav.cell_size = 0.25
	nav.cell_height = 0.25
	nav.set_vertices(PackedVector3Array([
		Vector3(-3.0, 0.0, -5.0), Vector3(-0.5, 0.0, -5.0), Vector3(-0.5, 0.0, tip_z), Vector3(-3.0, 0.0, tip_z),
		Vector3(-3.0, 0.0, tip_z + 1.0), Vector3(-0.5, 0.0, tip_z + 1.0), Vector3(0.5, 0.0, tip_z + 1.0),
		Vector3(0.5, 0.0, tip_z), Vector3(3.0, 0.0, tip_z), Vector3(3.0, 0.0, tip_z + 1.0),
		Vector3(0.5, 0.0, -5.0), Vector3(3.0, 0.0, -5.0),
	]))
	nav.add_polygon(PackedInt32Array([0, 1, 2, 3]))
	nav.add_polygon(PackedInt32Array([3, 2, 5, 4]))
	nav.add_polygon(PackedInt32Array([2, 7, 6, 5]))
	nav.add_polygon(PackedInt32Array([7, 8, 9, 6]))
	nav.add_polygon(PackedInt32Array([10, 11, 8, 7]))
	var reg := NavigationRegion3D.new()
	reg.navigation_mesh = nav
	reg.set_navigation_map(nav_map)
	NavigationServer3D.region_set_use_async_iterations(reg.get_rid(), false)
	a.add_child(reg)
	NavigationServer3D.map_force_update(nav_map)
	return nav_map


func _hear_case(
		db: float, use_nav: bool, two_walls: bool, src_x := -2.0, ear_x := 2.0,
		tip_z := 4.5, sync_nav := true) -> Dictionary:
	var am := _arena()
	var a: Node3D = am[0]
	var m: Manager = am[1]
	var wall_len := (tip_z - 0.5) + 6.0
	var wall_cz := (-6.0 + (tip_z - 0.5)) * 0.5
	_box(a, "Wall1", Vector3(0.0, 1.5, wall_cz), Vector3(0.4, 3.0, wall_len))
	if two_walls:
		_box(a, "Wall2", Vector3(1.0, 1.5, wall_cz), Vector3(0.4, 3.0, wall_len))
	var nav_map := RID()
	if use_nav:
		if sync_nav:
			nav_map = _make_u_nav(a, tip_z)
		else:
			# Deliberately unsynced (inactive, iteration 0) map to verify straight-line fallback.
			nav_map = NavigationServer3D.map_create()
	var p := _perceiver(a, "Listener", Vector3(ear_x, 1.0, 0.0))
	p.wall_loss_db = 18.0
	p.hearing_threshold_db = 20.0
	p.navigation_map = nav_map
	await physics_frame
	await physics_frame
	var events: Array = []
	p.heard.connect(func(at: Vector3, lvl: float, tag: StringName, _s: Node3D) -> void:
		events.append({"pos": [at.x, at.y, at.z], "db": lvl, "tag": String(tag)}))
	m.emit_noise(Vector3(src_x, 1.0, 0.0), db, &"step")
	m.step(0.05)
	var nav_pts := NavigationServer3D.map_get_path(
			nav_map, Vector3(src_x, 1.0, 0.0), Vector3(ear_x, 1.0, 0.0), true).size() if (use_nav and sync_nav) else 0
	var nav_iter := NavigationServer3D.map_get_iteration_id(nav_map) if use_nav else 0
	var out := {
		"heard": not events.is_empty(), "events": events, "nav_pts": nav_pts,
		"nav_iter": nav_iter, "nav_fallbacks": m.nav_not_ready_fallbacks,
	}
	await _drop(a)
	if nav_map.is_valid():
		NavigationServer3D.free_rid(nav_map)
	return out


func _check_hearing() -> Dictionary:
	return {
		"straight_1wall_70db": await _hear_case(70.0, false, false),
		"straight_2walls_70db": await _hear_case(70.0, false, true),
		"straight_2walls_65db": await _hear_case(65.0, false, true),
		"nav_corner_70db": await _hear_case(70.0, true, false),
		"nav_corner_46db": await _hear_case(46.0, true, false),
		"straight_1wall_46db": await _hear_case(46.0, false, false),
		"long_nav_detour_55db": await _hear_case(55.0, true, false, -1.0, 1.0, 50.0),
		"unready_nav_70db": await _hear_case(70.0, true, false, -2.0, 2.0, 4.5, false),
	}


func _check_memory_fade() -> Dictionary:
	var am := _arena()
	var a: Node3D = am[0]
	var m: Manager = am[1]
	var p := _perceiver(a, "P", Vector3(0.0, 1.0, 0.0))
	p.memory_duration_seconds = 4.0
	var t := _target(a, "T", Vector3(0.0, 1.0, -10.0), _pt1, 1.0)
	await physics_frame
	await physics_frame
	var noticed_ev: Array[float] = []
	var lost_ev: Array = []
	p.noticed.connect(func(_tg: Node3D, _at: Vector3) -> void:
		noticed_ev.append(m.sim_time))
	p.lost.connect(func(_tg: Node3D, at: Vector3) -> void:
		lost_ev.append({"time": m.sim_time, "pos": [at.x, at.y, at.z]}))
	for _i in 20:
		m.step(0.05)
	var seen_time := p.memory_time(t)
	var seen_cert := p.memory_certainty(t)
	t.position = Vector3(0.0, 1.0, 10.0)
	var fade := {}
	for sec in [1, 2, 3, 4]:
		for _i in 20:
			m.step(0.05)
		fade["after_%ds" % sec] = {
			"certainty": p.memory_certainty(t),
			"has_memory": p.has_memory(t),
			"last_time": p.memory_time(t),
		}
	await _drop(a)
	return {"noticed": noticed_ev.size(), "lost": lost_ev, "seen_time": seen_time, "seen_cert": seen_cert, "fade": fade}


func _check_budget_100() -> Dictionary:
	var am := _arena(50)
	var a: Node3D = am[0]
	var m: Manager = am[1]
	var t0 := _target(a, "Target0", Vector3(-1.0, 0.0, -10.0), PackedVector3Array())
	var t1 := _target(a, "Target1", Vector3(1.0, 0.0, -10.0), PackedVector3Array())
	for i in 100:
		var p := _perceiver(a, "P%03d" % i, Vector3((i % 10 - 4.5) * 0.6, 1.0, floorf(float(i) / 10.0) * 0.4))
		p.sight_range_m = 25.0
	await physics_frame
	await physics_frame
	var dt := 1.0 / 60.0
	for _i in 40:  # 2 full 20-frame sweeps warmup (100 perceivers x 10 rays / 50 budget)
		m.step(dt)
	m.reset_stats()
	var obj_before := int(Performance.get_monitor(Performance.OBJECT_COUNT))
	var times: Array[float] = []
	var min_r := 999999
	var max_r := 0
	var late := 0
	var age := 0.0
	for _i in 100:
		m.step(dt)
		times.append(m.last_step_usec / 1000.0)
		min_r = mini(min_r, m.last_rays_used)
		max_r = maxi(max_r, m.last_rays_used)
		late = m.oldest_look_late_frames
		age = m.oldest_look_age_seconds
	var obj_after := int(Performance.get_monitor(Performance.OBJECT_COUNT))
	times.sort()
	var sum := 0.0
	for v in times:
		sum += v
	var p0 := a.get_node(^"P000") as Perceiver
	var out := {
		"perceivers": 100, "targets": 2, "budget": 50, "min_rays": min_r, "max_rays": max_r,
		"peak_rays": m.peak_rays_used, "late_frames": late, "oldest_age_s": age,
		"obj_delta": obj_after - obj_before,
		"cpu_ms_mean": sum / float(times.size()), "cpu_ms_p95": times[int(times.size() * 0.95)],
		"cpu_ms_max": times[times.size() - 1],
		"both_noticed_by_p0": p0.is_noticed(t0) and p0.is_noticed(t1),
	}
	await _drop(a)
	return out


func _run_determinism() -> Array:
	var am := _arena(10)
	var a: Node3D = am[0]
	var m: Manager = am[1]
	_box(a, "Pillar", Vector3(0.0, 1.5, -5.0), Vector3(0.8, 3.0, 0.8))
	var p1 := _perceiver(a, "G1", Vector3(-1.0, 1.0, 0.0))
	var p2 := _perceiver(a, "G2", Vector3(1.5, 1.0, -1.0))
	var t := _target(a, "T", Vector3(-2.5, 0.0, -8.0), PackedVector3Array())
	await physics_frame
	await physics_frame
	var log: Array = []
	for p in [p1, p2]:
		var pn := String(p.name)
		p.noticed.connect(func(tg: Node3D, at: Vector3) -> void:
			log.append(["noticed", snappedf(m.sim_time, 0.0001), pn, String(tg.name),
					snappedf(at.x, 0.001), snappedf(at.z, 0.001)]))
		p.lost.connect(func(tg: Node3D, at: Vector3) -> void:
			log.append(["lost", snappedf(m.sim_time, 0.0001), pn, String(tg.name),
					snappedf(at.x, 0.001), snappedf(at.z, 0.001)]))
		p.heard.connect(func(at: Vector3, db: float, tag: StringName, _s: Node3D) -> void:
			log.append(["heard", snappedf(m.sim_time, 0.0001), pn, String(tag),
					snappedf(db, 0.01), snappedf(at.x, 0.001), snappedf(at.z, 0.001)]))
	for i in 120:
		t.position.x = -2.5 + 5.0 * (float(i) / 119.0)
		t.illumination = 0.3 if t.position.x > 1.0 else 1.0
		if i == 25:
			t.emit_noise(65.0, &"footstep")
		elif i == 80:
			m.emit_noise(Vector3(0.5, 1.0, -6.0), 72.0, &"clang")
		m.step(0.05)
	await _drop(a)
	return log


func _check_debug_and_example() -> Dictionary:
	var am := _arena()
	var a: Node3D = am[0]
	var m: Manager = am[1]
	var p := _perceiver(a, "DbgP", Vector3(0.0, 1.0, 0.0))
	var def_off := not p.debug_draw
	var ch_off := p.get_child_count(true)
	p.debug_draw = true
	m.step(0.05)
	var ch_on := p.get_child_count(true)
	var dn := p.get_child(0, true)
	var surf := (dn.get_node(^"Lines") as MeshInstance3D).mesh.get_surface_count()
	var lbl := (dn.get_node(^"StateLabel") as Label3D).text
	p.debug_draw = false
	var ch_after := p.get_child_count(true)
	await _drop(a)

	var scene := (load("res://examples/perception/perception_example.tscn") as PackedScene).instantiate() as Node3D
	root.add_child(scene)
	var em := scene.get_node(^"PerceptionManager") as Manager
	em.auto_step = false
	var g1 := scene.get_node(^"GuardCorridor") as Perceiver
	var g2 := scene.get_node(^"GuardCorner") as Perceiver
	var intr := scene.get_node(^"Intruder") as Target
	await physics_frame
	await physics_frame
	var lit_corr := intr.get_illumination()
	intr.position = Vector3(6.0, 0.0, -8.5)
	scene.call(&"_update_intruder_light")
	var lit_dark := intr.get_illumination()
	var heard_ev := []
	g2.heard.connect(func(_at: Vector3, db: float, tag: StringName, _s: Node3D) -> void:
		heard_ev.append({"db": db, "tag": String(tag)}))
	intr.emit_noise(65.0, &"step")
	em.step(0.05)
	var ex := {
		"has_two_perceivers": g1 != null and g2 != null,
		"has_pillar": scene.get_node_or_null(^"Geometry/Pillar") != null,
		"lit_corridor": lit_corr, "lit_dark_corner": lit_dark,
		"corner_guard_heard": heard_ev, "corner_guard_remembers": g2.has_memory(intr),
		"corr_debug_on": g1.debug_draw, "nav_fallbacks": em.nav_not_ready_fallbacks,
	}
	await _drop(scene)
	return {
		"default_off": def_off, "children_off": ch_off, "children_on": ch_on,
		"mesh_surfaces": surf, "label_text": lbl, "children_after_off": ch_after, "example": ex,
	}


func _check_regressions() -> Dictionary:
	return {
		"freed_source": await _reg_freed_noise_source(),
		"cursor_and_reentrancy": await _reg_cursor_and_reentrancy(),
		"reenable_and_rebase": await _reg_reenable_and_rebase(),
		"budget_exhaustion": await _reg_budget_exhaustion(),
	}


func _reg_freed_noise_source() -> Dictionary:
	var am := _arena(2)
	var a: Node3D = am[0]
	var m: Manager = am[1]
	_box(a, "Wall", Vector3(0.0, 1.5, -1.0), Vector3(0.4, 3.0, 10.0))
	var p0 := _perceiver(a, "P0", Vector3(2.0, 1.0, 0.0))
	var p1 := _perceiver(a, "P1", Vector3(2.2, 1.0, 0.0))
	var p2 := _perceiver(a, "P2", Vector3(2.4, 1.0, 0.0))
	for p in [p0, p1, p2]:
		p.max_wall_checks = 2
		p.wall_loss_db = 18.0
		p.hearing_threshold_db = 20.0
	var src := _target(a, "Src", Vector3(-2.0, 1.0, 0.0), _pt1)
	await physics_frame
	await physics_frame
	var heard_by: Array = []
	for p in [p0, p1, p2]:
		var pn := String(p.name)
		p.heard.connect(func(_at: Vector3, _db: float, tag: StringName, s: Node3D) -> void:
			heard_by.append([pn, String(tag), s != null]))
	src.emit_noise(70.0, &"bang")
	m.step(0.05)  # delivers to P0 (2 rays), defers P1 and P2
	src.free()  # source freed while noise is still queued for P1 and P2
	m.step(0.05)
	m.step(0.05)
	var slot_cleared := m._noise_pool[0].source == null
	await _drop(a)
	return {"heard": heard_by, "slot_cleared": slot_cleared}


func _reg_cursor_and_reentrancy() -> Dictionary:
	# 1. Removing a perceiver before _sight_cursor must not skip the perceiver at _sight_cursor.
	var am := _arena(5)
	var a: Node3D = am[0]
	var m: Manager = am[1]
	var p0 := _perceiver(a, "P0", Vector3(-1.0, 1.0, 0.0))
	var p1 := _perceiver(a, "P1", Vector3(0.0, 1.0, 0.0))
	var p2 := _perceiver(a, "P2", Vector3(1.0, 1.0, 0.0))
	var t := _target(a, "T", Vector3(0.0, 0.0, -10.0), PackedVector3Array())
	await physics_frame
	await physics_frame
	m.step(0.05)  # looks at P0, cursor -> 1 (P1)
	p0.free()
	m.step(0.05)  # must look at P1, not skip to P2
	var p1_aw := p1.awareness_of(t)
	var p2_aw := p2.awareness_of(t)
	await _drop(a)

	# 2. Signal callbacks removing perceivers and targets mid-step must not crash.
	var am2 := _arena(64)
	var a2: Node3D = am2[0]
	var m2: Manager = am2[1]
	var pa := _perceiver(a2, "PA", Vector3(0.0, 1.0, 0.0))
	var pb := _perceiver(a2, "PB", Vector3(1.0, 1.0, 0.0))
	var pc := _perceiver(a2, "PC", Vector3(2.0, 1.0, 0.0))
	pa.base_notice_seconds = 0.02
	var t1 := _target(a2, "T1", Vector3(0.0, 1.0, -10.0), _pt1)
	var t2 := _target(a2, "T2", Vector3(0.5, 1.0, -10.0), _pt1)
	await physics_frame
	await physics_frame
	var fired: Array = []
	pa.heard.connect(func(_at: Vector3, _db: float, _tag: StringName, _s: Node3D) -> void:
		fired.append("heard")
		if is_instance_valid(pc):
			pc.free())
	pa.noticed.connect(func(_tg: Node3D, _at: Vector3) -> void:
		fired.append("noticed")
		if is_instance_valid(t2):
			t2.free())
	pa.lost.connect(func(_tg: Node3D, _at: Vector3) -> void:
		fired.append("lost")
		if is_instance_valid(pb):
			pb.free())
	m2.emit_noise(Vector3(0.0, 1.0, -4.0), 70.0, &"ping")
	m2.step(0.05)
	t1.position = Vector3(0.0, 1.0, 10.0)
	m2.step(0.05)
	var out := {
		"p1_aw": p1_aw, "p2_aw": p2_aw, "fired": fired,
		"all_freed": not is_instance_valid(t2) and not is_instance_valid(pb) and not is_instance_valid(pc),
	}
	await _drop(a2)
	return out


func _reg_reenable_and_rebase() -> Dictionary:
	# 1. Disabled perceiver re-enabled after 10 s must not spike look_dt or lateness.
	var am := _arena()
	var a: Node3D = am[0]
	var m: Manager = am[1]
	var p := _perceiver(a, "P", Vector3(0.0, 1.0, 0.0))
	var t := _target(a, "T", Vector3(0.0, 1.0, -10.0), _pt1)
	await physics_frame
	await physics_frame
	p.enabled = false
	for _i in 200:
		m.step(0.05)  # 10 s disabled
	p.enabled = true
	m.step(0.05)
	var aw_after_1 := p.awareness_of(t)
	var noticed_after_1 := p.is_noticed(t)
	var age_after_1 := m.oldest_look_age_seconds
	await _drop(a)

	# 2. Moving a perceiver from a high-sim_time manager (101 s) to a fresh manager (0 s) must still decay memory.
	var holder := Node3D.new()
	root.add_child(holder)
	var tm := _target(holder, "TM", Vector3(0.0, 1.0, -10.0), _pt1)
	var am_a := _arena()
	var a_a: Node3D = am_a[0]
	var m_a: Manager = am_a[1]
	var pm := _perceiver(a_a, "Mover", Vector3(0.0, 1.0, 0.0))
	pm.memory_duration_seconds = 4.0
	await physics_frame
	await physics_frame
	for _i in 10:
		m_a.step(10.0)
	m_a.step(1.0)  # sim_time = 101 s, Mover notices TM (certainty = 1.0)
	a_a.remove_child(pm)
	await _drop(a_a)
	tm.position = Vector3(0.0, 1.0, 10.0)  # out of sight
	var am_b := _arena()
	var a_b: Node3D = am_b[0]
	var m_b: Manager = am_b[1]
	a_b.add_child(pm)
	await physics_frame
	for _i in 40:  # 2.0 s on Manager B (sim_time 0 -> 2 s)
		m_b.step(0.05)
	var cert_after_2s := pm.memory_certainty(tm)
	await _drop(a_b)
	await _drop(holder)
	return {
		"aw_after_1": aw_after_1, "noticed_after_1": noticed_after_1,
		"age_after_1": age_after_1, "rebased_cert_2s": cert_after_2s,
	}


func _reg_budget_exhaustion() -> Dictionary:
	# 1. Hearing wall count under tight ray budget (4 rays/frame) with a collider-owning source and 2 walls:
	# P0 behind 1 wall uses 2 rays, leaving 2 rays < 4 needed by P1 (source + 2 walls + miss). Must defer, never undercount.
	var am := _arena(4)
	var a: Node3D = am[0]
	var m: Manager = am[1]
	_box(a, "W1", Vector3(0.0, 1.5, -1.0), Vector3(0.4, 3.0, 10.0))
	_box(a, "W2", Vector3(1.0, 1.5, -1.0), Vector3(0.4, 3.0, 10.0))
	var src_body := _box(a, "SrcBody", Vector3(-1.8, 1.0, 0.0), Vector3(0.3, 1.5, 0.3))
	var src_tgt := _target(src_body, "SrcTgt", Vector3.ZERO, _pt1)
	var p0 := _perceiver(a, "P0", Vector3(0.5, 1.0, -2.5))  # behind W1: 2 rays
	var p1 := _perceiver(a, "P1", Vector3(2.0, 1.0, 0.0))  # behind W1 + W2 + SrcBody: 4 rays
	for p in [p0, p1]:
		p.max_wall_checks = 2
		p.wall_loss_db = 18.0
		p.hearing_threshold_db = 20.0
	await physics_frame
	await physics_frame
	var p1_heard: Array = []
	p1.heard.connect(func(_at: Vector3, db: float, _tag: StringName, _s: Node3D) -> void:
		p1_heard.append(db))
	src_tgt.emit_noise(65.0, &"step", Vector3(-2.5, 1.0, 0.0))  # 65 - 20*log10(4.5) - 36 = 15.94 < 20 dB
	for _i in 4:
		m.step(0.05)
	var hear_peak := m.peak_rays_used
	await _drop(a)

	# 2. Sight split across 3 targets (15 rays > budget 10) must notice all 3 with zero false `lost` signals.
	var am2 := _arena(10)
	var a2: Node3D = am2[0]
	var m2: Manager = am2[1]
	var ps := _perceiver(a2, "PS", Vector3(0.0, 1.0, 0.0))
	var ts: Array[Target] = [
		_target(a2, "T0", Vector3(-1.5, 0.0, -10.0), PackedVector3Array()),
		_target(a2, "T1", Vector3(0.0, 0.0, -10.0), PackedVector3Array()),
		_target(a2, "T2", Vector3(1.5, 0.0, -10.0), PackedVector3Array()),
	]
	await physics_frame
	await physics_frame
	var lost_count: Array[int] = [0]
	ps.lost.connect(func(_tg: Node3D, _at: Vector3) -> void:
		lost_count[0] += 1)
	for _i in 60:
		m2.step(0.05)
	var all_noticed := ps.is_noticed(ts[0]) and ps.is_noticed(ts[1]) and ps.is_noticed(ts[2])
	var sight_peak := m2.peak_rays_used
	await _drop(a2)
	return {
		"p1_heard_through_2walls": not p1_heard.is_empty(), "hear_peak_rays": hear_peak,
		"all_3_noticed": all_noticed, "false_lost": lost_count[0], "sight_peak_rays": sight_peak,
	}


func _check_fairness() -> Dictionary:
	var am := _arena(1)
	var arena: Node3D = am[0]
	var m: Manager = am[1]
	var p := _perceiver(arena, "P", Vector3(0.0, 1.0, 0.0))
	var t := _target(arena, "Target", Vector3(0.0, 1.0, -8.0), PackedVector3Array([Vector3.ZERO, Vector3.UP * 2.0]))
	_box(arena, "Cover", Vector3(0.0, 0.75, -4.0), Vector3(2.0, 1.5, 0.2))
	await physics_frame
	await physics_frame
	m.step(0.05)
	var age := m.oldest_look_late_frames
	for _i in 80:
		m.step(0.05)
	var seen := p.is_noticed(t)
	var peak := m.peak_rays_used
	await _drop(arena)

	var pair := _arena(1)
	var room: Node3D = pair[0]
	var manager: Manager = pair[1]
	var b := _perceiver(room, "B", Vector3.ZERO)
	var c := _perceiver(room, "C", Vector3.RIGHT)
	var hits := [0, 0]
	b.heard.connect(func(_pos: Vector3, _db: float, _tag: StringName, _src: Node3D) -> void:
		hits[0] += 1
		if hits[0] == 1:
			_perceiver(room, "A", Vector3.LEFT)
			manager.step(0.01))
	c.heard.connect(func(_pos: Vector3, _db: float, _tag: StringName, _src: Node3D) -> void:
		hits[1] += 1)
	await physics_frame
	await physics_frame
	manager.emit_noise(Vector3(0.0, 0.0, -3.0), 100.0)
	for _i in 5:
		manager.step(0.05)
	var ticks := manager.tick_count
	await _drop(room)

	var mixed := _arena(6)
	var field: Node3D = mixed[0]
	var both: Manager = mixed[1]
	var guard := _perceiver(field, "Guard", Vector3(0.0, 1.0, 0.0))
	var left := _target(field, "L", Vector3(-1.0, 1.0, -8.0), _pt5)
	var right := _target(field, "R", Vector3(1.0, 1.0, -8.0), _pt5)
	await physics_frame
	await physics_frame
	for _i in 60:
		both.emit_noise(Vector3(0.0, 1.0, -2.0), 100.0)
		both.step(0.05)
	var progress := guard.is_noticed(left) and guard.is_noticed(right)
	var mixed_peak := both.peak_rays_used
	await _drop(field)
	return {"seen": seen, "peak": peak, "age": age, "hits": hits, "ticks": ticks,
			"progress": progress, "mixed_peak": mixed_peak}
