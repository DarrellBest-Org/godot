class_name AaaPerceptionManager
extends Node
## Schedules `AaaPerceiver` sight looks and budgeted `AaaStimulus` noise events across frames within a hard per-frame
## ray budget (`max_rays_per_frame`), in deterministic node-path order, with zero per-frame allocations. Reports how
## late the oldest enabled perceiver's last sight look is (`oldest_look_age_seconds`, `oldest_look_late_frames`).

const Stimulus := preload("res://addons/aaa_perception/perception_stimulus.gd")
const Target := preload("res://addons/aaa_perception/perception_target.gd")
const Perceiver := preload("res://addons/aaa_perception/perceiver.gd")
const GROUP := &"aaa_perception_manager"
const LN10 := 2.302585092994046
const WALL_STEP_M := 0.01
const NAV_VERTICAL_TOLERANCE_M := 3.0

## Hard ceiling on physics ray casts (sight + hearing wall checks) per `step()`.
@export_range(1, 4096) var max_rays_per_frame := 64
@export_range(1, 256) var max_noise_events_per_frame := 16
@export_range(8, 256) var noise_queue_capacity := 64
## Advance automatically in `_physics_process`; set false to drive deterministically via `step(delta)`.
@export var auto_step := true

## Optional default navigation map RID used by perceivers without their own `navigation_map`.
var navigation_map := RID()

var sim_time := 0.0
var tick_count := 0
var last_rays_used := 0
var peak_rays_used := 0
var last_step_usec := 0
## Age in seconds and ticks of the oldest enabled perceiver's last completed sight look.
var oldest_look_age_seconds := 0.0
var max_look_age_seconds := 0.0
var oldest_look_late_frames := 0
var dropped_noises := 0

var _perceivers: Array[Perceiver] = []
var _targets: Array[Target] = []
var _order_dirty := false
var _sight_cursor := 0
var _noise_pool: Array[Stimulus] = []
var _noise_head := 0
var _noise_count := 0
var _noise_perceiver_cursor := 0
var _ray_query := PhysicsRayQueryParameters3D.new()
var _scratch_targets := PackedInt32Array()


func _init() -> void:
	_ray_query.hit_from_inside = false
	_ray_query.hit_back_faces = false


func _enter_tree() -> void:
	add_to_group(GROUP)
	add_to_group(&"aaa_state")
	_ensure_noise_pool()
	for node in get_tree().get_nodes_in_group(Perceiver.GROUP):
		if node is Perceiver:
			register_perceiver(node as Perceiver)
	for node in get_tree().get_nodes_in_group(Target.GROUP):
		if node is Target:
			register_target(node as Target)


func _physics_process(delta: float) -> void:
	if auto_step:
		step(delta)


func register_perceiver(p: Perceiver) -> void:
	if p == null or _perceivers.has(p):
		return
	p._manager = self
	p._last_look_time = sim_time
	p._last_look_tick = tick_count
	_perceivers.append(p)
	_order_dirty = true


func unregister_perceiver(p: Perceiver) -> void:
	var idx := _perceivers.find(p)
	if idx < 0:
		return
	_perceivers.remove_at(idx)
	_sight_cursor = 0 if _perceivers.is_empty() else _sight_cursor % _perceivers.size()
	_noise_perceiver_cursor = mini(_noise_perceiver_cursor, _perceivers.size())


func register_target(t: Target) -> void:
	if t == null or _targets.has(t):
		return
	t._manager = self
	_targets.append(t)
	_order_dirty = true


func unregister_target(t: Target) -> void:
	var idx := _targets.find(t)
	if idx >= 0:
		_targets.remove_at(idx)


## Enqueues a budgeted noise event (dB at 1 m) into the pre-allocated ring buffer with zero allocations.
func emit_noise(position: Vector3, loudness_db: float, tag: StringName = &"noise", source: Node3D = null) -> bool:
	_ensure_noise_pool()
	var cap := _noise_pool.size()
	if _noise_count >= cap:
		var worst := -1
		var worst_db := loudness_db
		for k in range(1 if _noise_perceiver_cursor > 0 else 0, _noise_count):
			var slot := (_noise_head + k) % cap
			if _noise_pool[slot].loudness_db < worst_db:
				worst_db = _noise_pool[slot].loudness_db
				worst = slot
		dropped_noises += 1
		if worst < 0:
			return false
		_noise_pool[worst].reset(Stimulus.Kind.SOUND, position, loudness_db, tag, source, sim_time)
		return true
	_noise_pool[(_noise_head + _noise_count) % cap].reset(
			Stimulus.Kind.SOUND, position, loudness_db, tag, source, sim_time)
	_noise_count += 1
	return true


## Advances perception by `delta` seconds while keeping total ray casts strictly within `max_rays_per_frame`.
func step(delta: float) -> void:
	if delta <= 0.0:
		return
	var t0 := Time.get_ticks_usec()
	_ensure_noise_pool()
	sim_time += delta
	tick_count += 1
	last_rays_used = 0
	if _order_dirty:
		_sort_registered()
	var space := _space_state()
	if space != null:
		_process_noises(space)
		_process_sight(space)
	var oldest_time := sim_time
	var oldest_tick := tick_count
	for i in _perceivers.size():
		var p := _perceivers[i]
		if not p.enabled or not p.is_inside_tree():
			continue
		p._tick_memory(delta, sim_time)
		if p.debug_draw:
			p._refresh_debug()
		oldest_time = minf(oldest_time, p._last_look_time)
		oldest_tick = mini(oldest_tick, p._last_look_tick)
	oldest_look_age_seconds = maxf(0.0, sim_time - oldest_time)
	max_look_age_seconds = maxf(max_look_age_seconds, oldest_look_age_seconds)
	oldest_look_late_frames = maxi(0, tick_count - oldest_tick)
	peak_rays_used = maxi(peak_rays_used, last_rays_used)
	last_step_usec = Time.get_ticks_usec() - t0


func reset_stats() -> void:
	peak_rays_used = 0
	max_look_age_seconds = 0.0
	dropped_noises = 0


func aaa_get_state() -> Dictionary:
	return {
		"perception.perceivers": _perceivers.size(), "perception.targets": _targets.size(),
		"perception.rays": last_rays_used,
		"perception.oldest_look_age_s": snappedf(oldest_look_age_seconds, 0.0001),
		"perception.oldest_look_late_frames": oldest_look_late_frames,
	}


func _process_noises(space: PhysicsDirectSpaceState3D) -> void:
	var cap := _noise_pool.size()
	var done := 0
	while _noise_count > 0 and done < max_noise_events_per_frame:
		var noise := _noise_pool[_noise_head]
		var finished := true
		while _noise_perceiver_cursor < _perceivers.size():
			if not _evaluate_hearing(space, _perceivers[_noise_perceiver_cursor], noise):
				finished = false
				break
			_noise_perceiver_cursor += 1
		if not finished:
			break
		_noise_head = (_noise_head + 1) % cap
		_noise_count -= 1
		_noise_perceiver_cursor = 0
		done += 1


func _evaluate_hearing(space: PhysicsDirectSpaceState3D, p: Perceiver, noise: Stimulus) -> bool:
	if not p.enabled or not p.hearing_enabled or not p.is_inside_tree():
		return true
	var src := noise.source
	if src != null and (src == p or p.is_ancestor_of(src) or src.is_ancestor_of(p)):
		return true
	var ear := p.eye_position()
	var d_straight := ear.distance_to(noise.position)
	if noise.loudness_db - 20.0 * log(maxf(d_straight, 1.0)) / LN10 < p.hearing_threshold_db:
		return true
	if last_rays_used > 0 and max_rays_per_frame - last_rays_used < mini(p.max_wall_checks, max_rays_per_frame):
		return false
	var nav_map := p.navigation_map if p.navigation_map.is_valid() else navigation_map
	var path_len := d_straight
	var walls := 0
	var used_nav := false
	if nav_map.is_valid():
		var path := NavigationServer3D.map_get_path(nav_map, noise.position, ear, true)
		if _path_connects(path, noise.position, ear, p.nav_connect_tolerance_m):
			used_nav = true
			path_len = _polyline_length(path)
			if noise.loudness_db - 20.0 * log(maxf(path_len, 1.0)) / LN10 < p.hearing_threshold_db:
				return true
			walls = _count_walls_along_path(
					space, path, p.hearing_ray_height_m, p.hearing_mask, p.max_wall_checks, p._exclude_rids, src)
	if not used_nav:
		walls = _count_walls_segment(
				space, noise.position, ear, p.hearing_mask, p.max_wall_checks, p._exclude_rids, src)
	var db := noise.loudness_db - 20.0 * log(maxf(path_len, 1.0)) / LN10 - float(walls) * p.wall_loss_db
	if db >= p.hearing_threshold_db:
		noise.perceived_db = db
		noise.path_length_m = path_len
		noise.walls_crossed = walls
		p._on_heard(noise.position, db, noise.tag, src, sim_time)
	return true


func _process_sight(space: PhysicsDirectSpaceState3D) -> void:
	var n := _perceivers.size()
	if n == 0:
		return
	if _scratch_targets.size() < _targets.size():
		_scratch_targets.resize(_targets.size())
	var checked := 0
	while checked < n:
		var p := _perceivers[_sight_cursor]
		if p.enabled and p.is_inside_tree() and not _look_perceiver(space, p):
			break
		_sight_cursor = (_sight_cursor + 1) % n
		checked += 1


func _look_perceiver(space: PhysicsDirectSpaceState3D, p: Perceiver) -> bool:
	var eye := p.eye_position()
	var fwd := p.forward_direction()
	var range_m := p.sight_range_m
	var near_r := p.near_radius_m
	var range2 := range_m * range_m
	var near_r2 := near_r * near_r
	var half_fov := deg_to_rad(clampf(p.fov_degrees * 0.5, 0.5, 180.0))
	var cos_half := cos(half_fov)
	var cand_count := 0
	var needed := 0
	for ti in _targets.size():
		var t := _targets[ti]
		if (not t.enabled or not t.is_inside_tree() or t == p or p.is_ancestor_of(t) or t.is_ancestor_of(p)
				or t.get_illumination() <= 0.0):
			continue
		var bound := range_m + t.bounding_radius_m()
		if eye.distance_squared_to(t.global_position) > bound * bound:
			continue
		var in_cone := 0
		for si in t.sample_count():
			if _in_sight(eye, fwd, t.sample_world_position(si), range2, near_r2, cos_half):
				in_cone += 1
		if in_cone > 0:
			_scratch_targets[cand_count] = ti
			cand_count += 1
			needed += in_cone
	if needed > max_rays_per_frame - last_rays_used and last_rays_used > 0:
		return false
	var look_dt := maxf(sim_time - p._last_look_time, 0.0)
	var inv_base := 1.0 / maxf(p.base_notice_seconds, 0.001)
	var dbg := p._debug
	p._begin_sight_look()
	for ci in cand_count:
		var t := _targets[_scratch_targets[ci]]
		var sc := t.sample_count()
		var vis := 0
		for si in sc:
			var pt := t.sample_world_position(si)
			if not _in_sight(eye, fwd, pt, range2, near_r2, cos_half):
				continue
			if eye.distance_squared_to(pt) < 1e-8:
				vis += 1
				continue
			if last_rays_used >= max_rays_per_frame:
				break
			var hit := _cast_ray(space, eye, pt, p.sight_mask, p._exclude_rids)
			var clear := hit.is_empty() or t.owns_collider(hit["collider"])
			if clear:
				vis += 1
			if dbg != null:
				dbg.record_ray(eye, pt if clear else (hit["position"] as Vector3), clear)
		if vis == 0:
			continue
		var center := t.sample_center_world()
		var to_c := center - eye
		var dist := to_c.length()
		var dn := clampf(1.0 - dist / range_m, 0.0, 1.0)
		var dist_f := dn if p.distance_falloff_power == 1.0 else pow(dn, p.distance_falloff_power)
		var ang_f := 1.0
		if dist > near_r and dist > 1e-5:
			var ang := acos(clampf(fwd.dot(to_c / dist), -1.0, 1.0))
			ang_f = lerpf(1.0, p.peripheral_factor, clampf(ang / half_fov, 0.0, 1.0))
		var rate := inv_base * (float(vis) / float(sc)) * dist_f * ang_f * t.get_illumination()
		if rate > 0.0:
			p._record_sight(t, center, rate, look_dt, sim_time)
	p._finish_sight_look()
	p._last_look_time = sim_time
	p._last_look_tick = tick_count
	return true


static func _in_sight(eye: Vector3, fwd: Vector3, pt: Vector3, range2: float, near_r2: float, cos_half: float) -> bool:
	var dv := pt - eye
	var d2 := dv.length_squared()
	return d2 <= range2 and (d2 <= near_r2 or d2 < 1e-8 or fwd.dot(dv / sqrt(d2)) >= cos_half)


func _cast_ray(space: PhysicsDirectSpaceState3D, from: Vector3, to: Vector3, mask: int, exclude: Array[RID]) -> Dictionary:
	if from.distance_squared_to(to) < 1e-8:
		return {}
	last_rays_used += 1
	_ray_query.from = from
	_ray_query.to = to
	_ray_query.collision_mask = mask
	_ray_query.exclude = exclude
	return space.intersect_ray(_ray_query)


func _count_walls_segment(
		space: PhysicsDirectSpaceState3D, from: Vector3, to: Vector3, mask: int,
		max_checks: int, exclude: Array[RID], src: Node3D) -> int:
	var seg := to - from
	var total := seg.length()
	if total < 1e-4:
		return 0
	var dir := seg / total
	var cur := from
	var walls := 0
	var steps := 0
	while walls < max_checks and steps < maxi(max_checks * 2, 2) and last_rays_used < max_rays_per_frame:
		if (to - cur).dot(dir) <= WALL_STEP_M:
			break
		steps += 1
		var hit := _cast_ray(space, cur, to, mask, exclude)
		if hit.is_empty():
			break
		var col: Object = hit["collider"]
		var owned := src != null and ((src is Target and (src as Target).owns_collider(col))
				or col == src or (col is Node and src.is_ancestor_of(col as Node)))
		if not owned:
			walls += 1
		cur = (hit["position"] as Vector3) + dir * WALL_STEP_M
	return walls


func _count_walls_along_path(
		space: PhysicsDirectSpaceState3D, path: PackedVector3Array, lift_y: float, mask: int,
		max_checks: int, exclude: Array[RID], src: Node3D) -> int:
	var walls := 0
	var lift := Vector3(0.0, lift_y, 0.0)
	for i in path.size() - 1:
		if walls >= max_checks or last_rays_used >= max_rays_per_frame:
			break
		walls += _count_walls_segment(space, path[i] + lift, path[i + 1] + lift, mask, max_checks - walls, exclude, src)
	return walls


static func _path_connects(path: PackedVector3Array, a_pos: Vector3, b_pos: Vector3, tol_m: float) -> bool:
	if path.size() < 2:
		return false
	var a := path[0]
	var b := path[path.size() - 1]
	return (Vector2(a.x - a_pos.x, a.z - a_pos.z).length() <= tol_m
			and Vector2(b.x - b_pos.x, b.z - b_pos.z).length() <= tol_m
			and absf(a.y - a_pos.y) <= NAV_VERTICAL_TOLERANCE_M
			and absf(b.y - b_pos.y) <= NAV_VERTICAL_TOLERANCE_M)


static func _polyline_length(path: PackedVector3Array) -> float:
	var length := 0.0
	for i in path.size() - 1:
		length += path[i].distance_to(path[i + 1])
	return length


func _space_state() -> PhysicsDirectSpaceState3D:
	for p in _perceivers:
		if p.is_inside_tree() and p.get_world_3d() != null:
			return p.get_world_3d().direct_space_state
	return null


func _ensure_noise_pool() -> void:
	var cap := maxi(noise_queue_capacity, 1)
	if _noise_pool.size() == cap:
		return
	_noise_pool.resize(cap)
	for i in cap:
		if _noise_pool[i] == null:
			_noise_pool[i] = Stimulus.new()
	_noise_head = 0
	_noise_count = 0
	_noise_perceiver_cursor = 0


func _sort_registered() -> void:
	_order_dirty = false
	_perceivers.sort_custom(func(a: Perceiver, b: Perceiver) -> bool:
		return String(a.get_path()) < String(b.get_path()))
	_targets.sort_custom(func(a: Target, b: Target) -> bool:
		return String(a.get_path()) < String(b.get_path()))
	if not _perceivers.is_empty():
		_sight_cursor = _sight_cursor % _perceivers.size()
		_noise_perceiver_cursor = mini(_noise_perceiver_cursor, _perceivers.size())
