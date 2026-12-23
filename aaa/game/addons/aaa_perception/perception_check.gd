extends SceneTree
## Headless verification for `aaa_perception` (G15 step 1): cone edges, near radius, set distances, illumination,
## partial pillar cover, hearing round a corner (nav path vs wall-crossing straight line), memory fading, 100-perceiver
## ray budget + lateness + CPU timing + zero allocations, determinism, debug-draw lifecycle, and example scene.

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


func _sync_nav(nav_map: RID, before_iter: int) -> void:
	NavigationServer3D.map_set_active(nav_map, true)
	NavigationServer3D.map_set_use_async_iterations(nav_map, false)
	for _i in 6:
		await physics_frame
		if NavigationServer3D.map_get_iteration_id(nav_map) > before_iter:
			return
	if NavigationServer3D.has_method(&"map_force_update"):
		NavigationServer3D.call(&"map_force_update", nav_map)


func _hear_case(db: float, use_nav: bool, two_walls: bool) -> Dictionary:
	var am := _arena()
	var a: Node3D = am[0]
	var m: Manager = am[1]
	_box(a, "Wall1", Vector3(0.0, 1.5, -1.0), Vector3(0.4, 3.0, 10.0))
	if two_walls:
		_box(a, "Wall2", Vector3(1.0, 1.5, -1.0), Vector3(0.4, 3.0, 10.0))
	var nav_map := RID()
	var before_iter := 0
	if use_nav:
		nav_map = a.get_world_3d().navigation_map
		NavigationServer3D.map_set_active(nav_map, true)
		NavigationServer3D.map_set_use_async_iterations(nav_map, false)
		before_iter = NavigationServer3D.map_get_iteration_id(nav_map)
		var nav := NavigationMesh.new()
		nav.set_vertices(PackedVector3Array([
			Vector3(-3.0, 0.0, -5.0), Vector3(-0.5, 0.0, -5.0), Vector3(-0.5, 0.0, 4.5), Vector3(-3.0, 0.0, 4.5),
			Vector3(-3.0, 0.0, 5.5), Vector3(-0.5, 0.0, 5.5), Vector3(0.5, 0.0, 5.5), Vector3(0.5, 0.0, 4.5),
			Vector3(3.0, 0.0, 4.5), Vector3(3.0, 0.0, 5.5), Vector3(0.5, 0.0, -5.0), Vector3(3.0, 0.0, -5.0),
		]))
		nav.add_polygon(PackedInt32Array([0, 1, 2, 3]))
		nav.add_polygon(PackedInt32Array([3, 2, 5, 4]))
		nav.add_polygon(PackedInt32Array([2, 7, 6, 5]))
		nav.add_polygon(PackedInt32Array([7, 8, 9, 6]))
		nav.add_polygon(PackedInt32Array([10, 11, 8, 7]))
		var reg := NavigationRegion3D.new()
		reg.navigation_mesh = nav
		a.add_child(reg)
	var p := _perceiver(a, "Listener", Vector3(2.0, 1.0, 0.0))
	p.wall_loss_db = 18.0
	p.hearing_threshold_db = 20.0
	p.navigation_map = nav_map
	if use_nav:
		await _sync_nav(nav_map, before_iter)
	else:
		await physics_frame
		await physics_frame
	var events: Array = []
	p.heard.connect(func(at: Vector3, lvl: float, tag: StringName, _s: Node3D) -> void:
		events.append({"pos": [at.x, at.y, at.z], "db": lvl, "tag": String(tag)}))
	m.emit_noise(Vector3(-2.0, 1.0, 0.0), db, &"step")
	m.step(0.05)
	var nav_path := NavigationServer3D.map_get_path(nav_map, Vector3(-2.0, 1.0, 0.0), Vector3(2.0, 1.0, 0.0), true) if use_nav else PackedVector3Array()
	var out := {
		"heard": not events.is_empty(), "events": events, "nav_pts": nav_path.size(),
		"nav_iter": NavigationServer3D.map_get_iteration_id(nav_map) if use_nav else 0,
		"nav_regions": NavigationServer3D.map_get_regions(nav_map).size() if use_nav else 0,
	}
	await _drop(a)
	return out


func _check_hearing() -> Dictionary:
	return {
		"straight_1wall_70db": await _hear_case(70.0, false, false),
		"straight_2walls_70db": await _hear_case(70.0, false, true),
		"straight_2walls_65db": await _hear_case(65.0, false, true),
		"nav_corner_70db": await _hear_case(70.0, true, false),
		"nav_corner_46db": await _hear_case(46.0, true, false),
		"straight_1wall_46db": await _hear_case(46.0, false, false),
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
	var t := _target(a, "Target", Vector3(0.0, 0.0, -10.0), PackedVector3Array())
	for i in 100:
		var p := _perceiver(a, "P%03d" % i, Vector3((i % 10 - 4.5) * 0.6, 1.0, floorf(float(i) / 10.0) * 0.4))
		p.sight_range_m = 25.0
	await physics_frame
	await physics_frame
	var dt := 1.0 / 60.0
	for _i in 20:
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
	var out := {
		"perceivers": 100, "budget": 50, "min_rays": min_r, "max_rays": max_r, "peak_rays": m.peak_rays_used,
		"late_frames": late, "oldest_age_s": age, "obj_delta": obj_after - obj_before,
		"cpu_ms_mean": sum / float(times.size()), "cpu_ms_p95": times[int(times.size() * 0.95)],
		"cpu_ms_max": times[times.size() - 1], "target_noticed_by_p0": (a.get_node(^"P000") as Perceiver).is_noticed(t),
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
	var before_ex := NavigationServer3D.map_get_iteration_id(root.get_world_3d().navigation_map)
	root.add_child(scene)
	var em := scene.get_node(^"PerceptionManager") as Manager
	em.auto_step = false
	var g1 := scene.get_node(^"GuardCorridor") as Perceiver
	var g2 := scene.get_node(^"GuardCorner") as Perceiver
	var intr := scene.get_node(^"Intruder") as Target
	await _sync_nav(root.get_world_3d().navigation_map, before_ex)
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
		"corr_debug_on": g1.debug_draw,
	}
	await _drop(scene)
	return {
		"default_off": def_off, "children_off": ch_off, "children_on": ch_on,
		"mesh_surfaces": surf, "label_text": lbl, "children_after_off": ch_after, "example": ex,
	}
