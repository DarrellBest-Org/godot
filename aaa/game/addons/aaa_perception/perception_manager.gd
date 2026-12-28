class_name AaaPerceptionManager
extends Node
## Schedules `AaaPerceiver` sight looks and budgeted `AaaStimulus` noise events across frames within a hard per-frame
## ray budget (`max_rays_per_frame`), in deterministic node-path order, with reused event buffers. Reports how
## late the oldest enabled perceiver's last sight look is (`oldest_look_age_seconds`, `oldest_look_late_frames`).
## Signals (`noticed`, `lost`, `heard`) are buffered in pre-allocated arrays and flushed after each step finishes so
## callbacks may freely add or remove perceivers and targets without mutating active loops.

const Stimulus := preload("res://addons/aaa_perception/perception_stimulus.gd")
const Target := preload("res://addons/aaa_perception/perception_target.gd")
const Perceiver := preload("res://addons/aaa_perception/perceiver.gd")
const GROUP := &"aaa_perception_manager"
const LN10 := 2.302585092994046
const WALL_STEP_M := 0.01
const NAV_VERTICAL_TOLERANCE_M := 3.0
const _EV_NOTICED := 0
const _EV_LOST := 1
const _EV_HEARD := 2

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
## Count of hearing evaluations that fell back to straight-line because `navigation_map` was not yet synced (iter 0).
var nav_not_ready_fallbacks := 0

var _perceivers: Array[Perceiver] = []
var _targets: Array[Target] = []
var _order_dirty := false
var _warned_nav_not_ready := false
var _sight_cursor := 0
var _sight_target_cursor := 0
var _sight_sample_cursor := 0
var _sight_visible_samples := 0
var _look_started := false
var _stepping := false
var incomplete_hearing_checks := 0
var _sight_look_dt := 0.0
var _noise_pool: Array[Stimulus] = []
var _noise_head := 0
var _noise_count := 0
var _noise_perceiver_cursor := 0
var _ray_query := PhysicsRayQueryParameters3D.new()

# Pre-allocated deferred event buffer flushed after all step loops complete.
var _ev_kind := PackedByteArray()
var _ev_perceiver: Array[Perceiver] = []
var _ev_target: Array[Node3D] = []
var _ev_pos := PackedVector3Array()
var _ev_db := PackedFloat32Array()
var _ev_tag: Array[StringName] = []
var _ev_count := 0


func _init() -> void:
	_ray_query.hit_from_inside = false
	_ray_query.hit_back_faces = false
	_ensure_event_capacity(64)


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


func _exit_tree() -> void:
	_reset_look()
	for s in _noise_pool:
		if s != null:
			s.source = null
	_noise_count = 0
	_noise_head = 0
	_noise_perceiver_cursor = 0
	for i in _ev_count:
		_ev_perceiver[i] = null
		_ev_target[i] = null
	_ev_count = 0


func _physics_process(delta: float) -> void:
	if auto_step:
		step(delta)


func register_perceiver(p: Perceiver) -> void:
	if not is_instance_valid(p) or _perceivers.has(p):
		return
	p._manager = self
	p._last_look_time = sim_time
	p._last_look_tick = tick_count
	p._sweep_start_time = sim_time
	p._rebase_memory_times(sim_time)
	_perceivers.append(p)
	_order_dirty = true


func _reset_look() -> void:
	_sight_target_cursor = 0
	_sight_sample_cursor = 0
	_sight_visible_samples = 0
	_look_started = false


func unregister_perceiver(p: Perceiver) -> void:
	var idx := _perceivers.find(p)
	if idx < 0:
		return
	_perceivers.remove_at(idx)
	if _perceivers.is_empty():
		_sight_cursor = 0
		_reset_look()
		_noise_perceiver_cursor = 0
		return
	if idx == _sight_cursor:
		_reset_look()
	elif idx < _sight_cursor:
		_sight_cursor -= 1
	_sight_cursor = _sight_cursor % _perceivers.size()
	if idx < _noise_perceiver_cursor:
		_noise_perceiver_cursor -= 1
	_noise_perceiver_cursor = mini(_noise_perceiver_cursor, _perceivers.size())


func register_target(t: Target) -> void:
	if not is_instance_valid(t) or _targets.has(t):
		return
	t._manager = self
	_targets.append(t)
	_order_dirty = true


func unregister_target(t: Target) -> void:
	var idx := _targets.find(t)
	if idx < 0:
		return
	_targets.remove_at(idx)
	if idx == _sight_target_cursor:
		_sight_sample_cursor = 0
		_sight_visible_samples = 0
	if idx < _sight_target_cursor:
		_sight_target_cursor -= 1
	_sight_target_cursor = mini(_sight_target_cursor, _targets.size())


## Enqueues a budgeted noise event (dB at 1 m) into the pre-allocated ring buffer with zero allocations.
func emit_noise(position: Vector3, loudness_db: float, tag: StringName = &"noise", source: Node3D = null) -> bool:
	_ensure_noise_pool()
	var valid_src: Node3D = source if is_instance_valid(source) else null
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
		_noise_pool[worst].reset(Stimulus.Kind.SOUND, position, loudness_db, tag, valid_src, sim_time)
		return true
	_noise_pool[(_noise_head + _noise_count) % cap].reset(
			Stimulus.Kind.SOUND, position, loudness_db, tag, valid_src, sim_time)
	_noise_count += 1
	return true


## Advances perception by `delta` seconds while keeping total ray casts strictly within `max_rays_per_frame`.
func step(delta: float) -> void:
	# Callbacks may enqueue work but must not overwrite the current event buffer.
	if _stepping or delta <= 0.0 or not is_finite(delta):
		return
	_stepping = true
	var t0 := Time.get_ticks_usec()
	_ensure_noise_pool()
	sim_time += delta
	tick_count += 1
	last_rays_used = 0
	# Keep both traversal orders stable during a partially delivered event or look.
	if _order_dirty and not _look_started and _noise_perceiver_cursor == 0:
		_sort_registered()
	var space := _space_state()
	if space != null:
		_process_noises(space)
		_process_sight(space)
	var oldest_time := sim_time
	var oldest_tick := tick_count
	for i in _perceivers.size():
		var p := _perceivers[i]
		if not is_instance_valid(p) or not p.is_inside_tree():
			continue
		if not p.enabled:
			p._last_look_time = sim_time
			p._last_look_tick = tick_count
			continue
		if p._tick_memory(delta, sim_time):
			_collect_pending_lost(p)
		if p.debug_draw:
			p._refresh_debug()
		oldest_time = minf(oldest_time, p._last_look_time)
		oldest_tick = mini(oldest_tick, p._last_look_tick)
	oldest_look_age_seconds = maxf(0.0, sim_time - oldest_time)
	max_look_age_seconds = maxf(max_look_age_seconds, oldest_look_age_seconds)
	oldest_look_late_frames = maxi(0, tick_count - oldest_tick)
	peak_rays_used = maxi(peak_rays_used, last_rays_used)
	_flush_events()
	if is_instance_valid(self):
		_stepping = false
		last_step_usec = Time.get_ticks_usec() - t0


func reset_stats() -> void:
	incomplete_hearing_checks = 0
	peak_rays_used = 0
	max_look_age_seconds = 0.0
	dropped_noises = 0
	nav_not_ready_fallbacks = 0
	_warned_nav_not_ready = false


func aaa_get_state() -> Dictionary:
	return {
		"perception.perceivers": _perceivers.size(), "perception.targets": _targets.size(),
		"perception.rays": last_rays_used,
		"perception.incomplete_hearing_checks": incomplete_hearing_checks,
		"perception.oldest_look_age_s": snappedf(oldest_look_age_seconds, 0.0001),
		"perception.oldest_look_late_frames": oldest_look_late_frames,
		"perception.nav_not_ready_fallbacks": nav_not_ready_fallbacks,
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
		noise.source = null
		_noise_head = (_noise_head + 1) % cap
		_noise_count -= 1
		_noise_perceiver_cursor = 0
		done += 1


func _evaluate_hearing(space: PhysicsDirectSpaceState3D, p: Perceiver, noise: Stimulus) -> bool:
	if not is_instance_valid(p) or not p.enabled or not p.hearing_enabled or not p.is_inside_tree():
		return true
	var src: Node3D = noise.source if is_instance_valid(noise.source) else null
	if src != null and (src == p or p.is_ancestor_of(src) or src.is_ancestor_of(p)):
		return true
	var ear := p.eye_position()
	var d_straight := ear.distance_to(noise.position)
	var straight_open_db := noise.loudness_db - 20.0 * log(maxf(d_straight, 1.0)) / LN10
	if straight_open_db < p.hearing_threshold_db:
		return true
	var rays_at_start := last_rays_used
	var reserve := mini(p.max_wall_checks + 1, max_rays_per_frame)
	if rays_at_start > 0 and max_rays_per_frame - rays_at_start < reserve:
		return false

	var best_db := -INF
	var best_len := d_straight
	var best_walls := 0
	var nav_fallback := false
	var nav_map := p.navigation_map if p.navigation_map.is_valid() else navigation_map
	if nav_map.is_valid():
		if NavigationServer3D.map_get_iteration_id(nav_map) == 0:
			nav_fallback = true
			nav_not_ready_fallbacks += 1
			if not _warned_nav_not_ready:
				_warned_nav_not_ready = true
				push_warning("AaaPerceptionManager: navigation_map is not synchronized yet (iteration 0); falling back to straight-line hearing.")
		else:
			var path := NavigationServer3D.map_get_path(nav_map, noise.position, ear, true)
			if _path_connects(path, noise.position, ear, p.nav_connect_tolerance_m):
				var nav_len := _polyline_length(path)
				var nav_open_db := noise.loudness_db - 20.0 * log(maxf(nav_len, 1.0)) / LN10
				if nav_open_db >= p.hearing_threshold_db:
					var nav_walls := _count_walls_along_path(
							space, path, p.hearing_ray_height_m, p.hearing_mask, p.max_wall_checks, p._exclude_rids, src)
					if nav_walls < 0:
						if rays_at_start > 0:
							return false
					else:
						var nav_db := nav_open_db - float(nav_walls) * p.wall_loss_db
						if nav_db >= p.hearing_threshold_db:
							best_db = nav_db
							best_len = nav_len
							best_walls = nav_walls

	# Also check straight-through-wall transmission whenever it could be louder than the nav path.
	if straight_open_db > best_db:
		var straight_walls := _count_walls_segment(
				space, noise.position, ear, p.hearing_mask, p.max_wall_checks, p._exclude_rids, src)
		if straight_walls < 0:
			if rays_at_start > 0:
				return false
			# A whole frame was insufficient. Never infer clear sound through unknown walls.
			incomplete_hearing_checks += 1
		else:
			var straight_db := straight_open_db - float(straight_walls) * p.wall_loss_db
			if straight_db >= p.hearing_threshold_db and straight_db > best_db:
				best_db = straight_db
				best_len = d_straight
				best_walls = straight_walls

	if best_db >= p.hearing_threshold_db:
		noise.perceived_db = best_db
		noise.path_length_m = best_len
		noise.walls_crossed = best_walls
		noise.nav_fallback = nav_fallback
		p._on_heard(noise.position, best_db, src, sim_time)
		_queue_event(_EV_HEARD, p, src, noise.position, best_db, noise.tag)
	return true


func _process_sight(space: PhysicsDirectSpaceState3D) -> void:
	var n := _perceivers.size()
	if n == 0:
		return
	var checked := 0
	while checked < n:
		var p := _perceivers[_sight_cursor]
		if not is_instance_valid(p) or not p.enabled or not p.is_inside_tree():
			_reset_look()
			_sight_cursor = (_sight_cursor + 1) % n
			checked += 1
			continue
		if not _look_perceiver(space, p):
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

	if not _look_started:
		if last_rays_used >= max_rays_per_frame and not _targets.is_empty():
			return false
		_look_started = true
		_sight_look_dt = maxf(sim_time - p._last_look_time, 0.0)
		p._sweep_start_time = sim_time
		p._begin_sight_look()

	var inv_base := 1.0 / maxf(p.base_notice_seconds, 0.001)
	var dbg := p._debug
	for ti in range(_sight_target_cursor, _targets.size()):
		var t := _targets[ti]
		# Carry partial visibility forward. A budget smaller than a single target
		# must still reach its last sample before the look is marked complete.
		var first_sample := _sight_sample_cursor
		var vis := _sight_visible_samples
		_sight_sample_cursor = 0
		_sight_visible_samples = 0
		if not _target_visible_candidate(p, t, eye, range_m):
			continue
		var sc := t.sample_count()
		if first_sample >= sc:
			first_sample = 0
			vis = 0
		for si in range(first_sample, sc):
			var pt := t.sample_world_position(si)
			if not _in_sight(eye, fwd, pt, range2, near_r2, cos_half):
				continue
			if eye.distance_squared_to(pt) < 1e-8:
				vis += 1
				continue
			if last_rays_used >= max_rays_per_frame:
				_sight_target_cursor = ti
				_sight_sample_cursor = si
				_sight_visible_samples = vis
				return false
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
		var denom := float(maxi(sc, 1))
		var rate := inv_base * (float(vis) / denom) * dist_f * ang_f * t.get_illumination()
		if rate > 0.0 and p._record_sight(t, center, rate, _sight_look_dt, sim_time):
			_queue_event(_EV_NOTICED, p, t, center, 0.0, &"sight")

	p._finish_sight_look()
	p._last_look_time = p._sweep_start_time
	p._last_look_tick = tick_count
	_reset_look()
	return true


static func _target_visible_candidate(p: Perceiver, t: Target, eye: Vector3, range_m: float) -> bool:
	if (not is_instance_valid(t) or not t.enabled or not t.is_inside_tree()
			or t == p or p.is_ancestor_of(t) or t.is_ancestor_of(p) or t.get_illumination() <= 0.0):
		return false
	var bound := range_m + t.bounding_radius_m()
	return eye.distance_squared_to(t.global_position) <= bound * bound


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


## Returns wall count along `from -> to`, or -1 if `max_rays_per_frame` was exhausted before finishing.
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
	var valid_src := is_instance_valid(src)
	while walls < max_checks and steps < maxi(max_checks * 2, 2):
		if (to - cur).dot(dir) <= WALL_STEP_M:
			break
		if last_rays_used >= max_rays_per_frame:
			return -1
		steps += 1
		var hit := _cast_ray(space, cur, to, mask, exclude)
		if hit.is_empty():
			break
		var col: Object = hit["collider"]
		var owned := valid_src and ((src is Target and (src as Target).owns_collider(col))
				or col == src or (col is Node and src.is_ancestor_of(col as Node)))
		if not owned:
			walls += 1
		cur = (hit["position"] as Vector3) + dir * WALL_STEP_M
	return walls


## Returns wall count along `path`, or -1 if `max_rays_per_frame` was exhausted before finishing.
func _count_walls_along_path(
		space: PhysicsDirectSpaceState3D, path: PackedVector3Array, lift_y: float, mask: int,
		max_checks: int, exclude: Array[RID], src: Node3D) -> int:
	var walls := 0
	var lift := Vector3(0.0, lift_y, 0.0)
	for i in path.size() - 1:
		if walls >= max_checks:
			break
		var seg_walls := _count_walls_segment(
				space, path[i] + lift, path[i + 1] + lift, mask, max_checks - walls, exclude, src)
		if seg_walls < 0:
			return -1
		walls += seg_walls
	return walls


func _collect_pending_lost(p: Perceiver) -> void:
	for i in p._mem_flags.size():
		if (p._mem_flags[i] & Perceiver._F_PENDING_LOST) == 0:
			continue
		p._mem_flags[i] &= ~Perceiver._F_PENDING_LOST
		var tgt := p._mem_targets[i]
		var pos := p._mem_pos[i]
		if p._mem_certainty[i] <= 0.0 and p._mem_awareness[i] <= 0.0:
			p._clear_slot(i)
		if is_instance_valid(tgt):
			_queue_event(_EV_LOST, p, tgt, pos, 0.0, &"sight")


func _queue_event(kind: int, p: Perceiver, target: Node3D, pos: Vector3, db: float, tag: StringName) -> void:
	if _ev_count >= _ev_kind.size():
		_ensure_event_capacity(maxi(_ev_kind.size() * 2, 64))
	_ev_kind[_ev_count] = kind
	_ev_perceiver[_ev_count] = p
	_ev_target[_ev_count] = target
	_ev_pos[_ev_count] = pos
	_ev_db[_ev_count] = db
	_ev_tag[_ev_count] = tag
	_ev_count += 1


func _flush_events() -> void:
	var count := _ev_count
	_ev_count = 0
	for i in count:
		var p := _ev_perceiver[i]
		var tgt := _ev_target[i]
		_ev_perceiver[i] = null
		_ev_target[i] = null
		if not is_instance_valid(p) or not p.is_inside_tree() or p._manager != self or p.is_queued_for_deletion():
			continue
		var valid_tgt: Node3D = tgt if is_instance_valid(tgt) and tgt.is_inside_tree() and not tgt.is_queued_for_deletion() else null
		var pos := _ev_pos[i]
		# Observers can remove the sender or target. Do not access either after emission.
		match _ev_kind[i]:
			_EV_NOTICED:
				if valid_tgt != null:
					p._record_harness_event("perception_noticed", valid_tgt, pos, 0.0, &"sight")
					p.noticed.emit(valid_tgt, pos)
			_EV_LOST:
				if valid_tgt != null:
					p._record_harness_event("perception_lost", valid_tgt, pos, 0.0, &"sight")
					p.lost.emit(valid_tgt, pos)
			_EV_HEARD:
				p._record_harness_event("perception_heard", valid_tgt, pos, _ev_db[i], _ev_tag[i])
				p.heard.emit(pos, _ev_db[i], _ev_tag[i], valid_tgt)
		if not is_instance_valid(self) or not is_inside_tree():
			return


func _ensure_event_capacity(cap: int) -> void:
	if _ev_kind.size() >= cap:
		return
	var old := _ev_kind.size()
	_ev_kind.resize(cap)
	_ev_perceiver.resize(cap)
	_ev_target.resize(cap)
	_ev_pos.resize(cap)
	_ev_db.resize(cap)
	_ev_tag.resize(cap)
	for i in range(old, cap):
		_ev_perceiver[i] = null
		_ev_target[i] = null
		_ev_tag[i] = &""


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
		if is_instance_valid(p) and p.is_inside_tree() and p.get_world_3d() != null:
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
	for i in range(_perceivers.size() - 1, -1, -1):
		if not is_instance_valid(_perceivers[i]):
			_perceivers.remove_at(i)
	for i in range(_targets.size() - 1, -1, -1):
		if not is_instance_valid(_targets[i]):
			_targets.remove_at(i)
	_perceivers.sort_custom(func(a: Perceiver, b: Perceiver) -> bool:
		return String(a.get_path()) < String(b.get_path()))
	_targets.sort_custom(func(a: Target, b: Target) -> bool:
		return String(a.get_path()) < String(b.get_path()))
	if not _perceivers.is_empty():
		_sight_cursor = _sight_cursor % _perceivers.size()
		_noise_perceiver_cursor = mini(_noise_perceiver_cursor, _perceivers.size())
	else:
		_sight_cursor = 0
		_noise_perceiver_cursor = 0
