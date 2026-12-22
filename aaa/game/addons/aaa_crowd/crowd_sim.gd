class_name AaaCrowdSim
extends RefCounted
## Data-oriented crowd simulation in packed arrays (G20), with no scene node per agent.
##
## Agents move on the XZ plane (Vector2(x, z) metres; Y elevation in `heights`) toward `goals` at
## `preferred_speeds` (m/s). Neighbour avoidance uses a flat, zero-allocation uniform spatial hash (never all
## pairs) with predictive time-to-collision steering, a right-hand passing bias for opposing streams and two
## Jacobi separation passes. Static obstacles are circles and segments (capsules) with tangential glide steering
## and exact post-step projection.
##
## Narrow doorways (gaps up to 2.3 m with walls on both sides, detected automatically from segment obstacles or
## registered explicitly via `add_door(a, b)`) coordinate one-side-at-a-time turn-taking, bilateral side waiting
## outside the exit lane, and single-file funneling down to 0.9 m openings, all in packed arrays and order-
## independent within each step.
##
## Threading and synchronization policy:
## - `start_step_async()` executes the entire step on a WorkerThreadPool task through an independent `_StepRunner`
##   object (holding no reference back to `AaaCrowdSim`, so dropping the sim while a step is queued cancels and
##   waits cleanly without null-instance errors or leaks). The worker reads only the current finished arrays and
##   writes exclusively into runner-private `_w_*` buffers while the main thread blends `prev_*` and current
##   arrays with zero data races.
## - When `finish_step_async()` runs on the main thread after `WorkerThreadPool.wait_for_task_completion`, the
##   position/heading/door buffers rotate in O(1).
## - External mutations (`add_agent`, `set_goal`, `set_preferred_speed`, `add_circle_obstacle`,
##   `add_segment_obstacle`, `add_door`, `set_handed_over`, `configure_clips`, `reset`, and synchronous `step`)
##   **wait** for any running worker step via `wait_for_step()` before mutating arrays, guaranteeing bit-identical
##   `state_hash()` between synchronous and threaded stepping.

## A walker slower than this (m/s) away from its goal for STALL_STEPS steps is stuck, as two queues pressing on
## each other round a corner in perfect balance are: it walks off to one side for DETOUR_STEPS, then turns back.
const STALL_SPEED := 0.15
const STALL_STEPS := 45
const DETOUR_STEPS := 45
const FLAG_ACTIVE := 1
const FLAG_HANDED_OVER := 2

## Doorway detection and turn-taking thresholds (metres, steps at 30 Hz, walkers).
const DOOR_MIN_WIDTH := 0.70
const DOOR_MAX_WIDTH := 2.30
const DOOR_MIN_CLEAR := 0.55
const DOOR_DEMAND_DIST := 10.0
const DOOR_THROAT_IN := 0.50
const DOOR_THROAT_OUT := 0.90
const DOOR_EXIT_DIST := 1.35
const DOOR_MAX_BATCH := 5
const DOOR_MAX_HOLD_STEPS := 240
const DOOR_IDLE_STEPS := 12
const DOOR_DRAIN_MAX_STEPS := 75

const ROLE_NONE := 0
const ROLE_CROSSING := 1
const ROLE_QUEUING := 2
const ROLE_WAITING := 3
const ROLE_EXITING := 4

## Simulation parameters (metres, seconds, rad/s).
var fixed_dt := 1.0 / 30.0
var cell_size := 2.0
var neighbor_radius := 2.0
var ttc_horizon := 2.2
var max_accel := 6.5
var max_speed := 2.4
var arrival_radius := 0.25
var turn_rate := 10.0
var crossfade_duration := 0.2
var idle_clip := 0
var walk_clip := 0

# Main-thread readable previous finished state (step N - 1) for smooth render interpolation.
var prev_positions := PackedVector2Array()
var prev_heights := PackedFloat32Array()
var prev_headings := PackedFloat32Array()

# Main-thread readable current finished state (step N) — read-only to the worker while a task runs.
var count := 0
var positions := PackedVector2Array()
var heights := PackedFloat32Array()
var velocities := PackedVector2Array()
var headings := PackedFloat32Array()
var goals := PackedVector2Array()
var preferred_speeds := PackedFloat32Array()
var radii := PackedFloat32Array()
var body_types := PackedInt32Array()
var scales := PackedFloat32Array()
var tints := PackedColorArray()
var clips := PackedInt32Array()
var next_clips := PackedInt32Array()
## Per walker: steps left of a detour (above 0), or minus the steps it has been getting nowhere.
var detours := PackedInt32Array()
var blends := PackedFloat32Array()
var phases := PackedFloat32Array()
var anim_speeds := PackedFloat32Array()
var flags := PackedInt32Array()
var agent_seeds := PackedInt32Array()

# Static obstacles (XZ plane, metres) and per-clip timing metadata (s, m/s, loop).
var circle_centers := PackedVector2Array()
var circle_radii := PackedFloat32Array()
var segment_starts := PackedVector2Array()
var segment_ends := PackedVector2Array()
var segment_radii := PackedFloat32Array()
var clip_durations := PackedFloat32Array([1.0])
var clip_stride_speeds := PackedFloat32Array([1.4])
var clip_loops := PackedByteArray([1])

# Doorways (static geometry + dynamic turn-taking state in packed arrays).
var door_count := 0
var door_a := PackedVector2Array()
var door_b := PackedVector2Array()
var door_centers := PackedVector2Array()
var door_tangents := PackedVector2Array()
var door_normals := PackedVector2Array()
var door_widths := PackedFloat32Array()
var door_clear_widths := PackedFloat32Array()
var door_seg_a := PackedInt32Array()
var door_seg_b := PackedInt32Array()
var door_wall_min_t := PackedFloat32Array()
var door_wall_max_t := PackedFloat32Array()
var door_side_neg_t := PackedFloat32Array()
var door_side_pos_t := PackedFloat32Array()
var door_side_dep := PackedFloat32Array()
var door_explicit := PackedByteArray()
var door_holder := PackedInt32Array()
var door_hold_steps := PackedInt32Array()
var door_passed := PackedInt32Array()
var door_idle := PackedInt32Array()
var door_last_holder := PackedInt32Array()
var door_draining := PackedInt32Array()
var door_drain_steps := PackedInt32Array()

var step_index := 0
var _rng := RandomNumberGenerator.new()
var _max_agent_radius := 0.3
var _task_id := -1
var _obs_bounds := Rect2()
var _has_obstacles := false
var _explicit_doors_a := PackedVector2Array()
var _explicit_doors_b := PackedVector2Array()
var _runner := _StepRunner.new()


func _init(seed_value: int = 1) -> void:
	reset(seed_value)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _task_id != -1:
		_runner.cancelled = true
		WorkerThreadPool.wait_for_task_completion(_task_id)
		_task_id = -1


## Clears agents, obstacles, doors and step counter, waiting for any running worker step first.
func reset(seed_value: int = 1) -> void:
	wait_for_step()
	_rng.seed = seed_value
	step_index = 0
	count = 0
	_max_agent_radius = 0.3
	_has_obstacles = false
	prev_positions = PackedVector2Array()
	prev_heights = PackedFloat32Array()
	prev_headings = PackedFloat32Array()
	positions = PackedVector2Array()
	heights = PackedFloat32Array()
	velocities = PackedVector2Array()
	headings = PackedFloat32Array()
	goals = PackedVector2Array()
	preferred_speeds = PackedFloat32Array()
	radii = PackedFloat32Array()
	body_types = PackedInt32Array()
	scales = PackedFloat32Array()
	tints = PackedColorArray()
	clips = PackedInt32Array()
	next_clips = PackedInt32Array()
	detours = PackedInt32Array()
	blends = PackedFloat32Array()
	phases = PackedFloat32Array()
	anim_speeds = PackedFloat32Array()
	flags = PackedInt32Array()
	agent_seeds = PackedInt32Array()
	circle_centers = PackedVector2Array()
	circle_radii = PackedFloat32Array()
	segment_starts = PackedVector2Array()
	segment_ends = PackedVector2Array()
	segment_radii = PackedFloat32Array()
	_explicit_doors_a = PackedVector2Array()
	_explicit_doors_b = PackedVector2Array()
	_clear_doors()


## Copies clip durations (s), loop flags and nominal stride speeds (m/s) from a baked VAT clip table.
func configure_clips(vat_clips: Array[Dictionary]) -> void:
	wait_for_step()
	clip_durations.resize(vat_clips.size())
	clip_stride_speeds.resize(vat_clips.size())
	clip_loops.resize(vat_clips.size())
	for i in vat_clips.size():
		clip_durations[i] = maxf(float(vat_clips[i].get("duration", 1.0)), 1e-4)
		clip_stride_speeds[i] = maxf(float(vat_clips[i].get("stride_speed", 0.0)), 0.0)
		clip_loops[i] = 1 if bool(vat_clips[i].get("loop", true)) else 0


## Appends one agent (waiting for any running worker step) and returns its stable integer index.
func add_agent(position_xz: Vector2, goal_xz: Vector2, pref_speed: float = 1.4, radius: float = 0.3,
		body_type: int = 0, height_scale: float = 1.0, tint: Color = Color.WHITE, height_y: float = 0.0,
		clip: int = -1, initial_phase: float = -1.0) -> int:
	wait_for_step()
	var id := count
	count += 1
	var to_goal := goal_xz - position_xz
	var heading := atan2(to_goal.x, to_goal.y) if to_goal.length_squared() > 1e-8 else 0.0
	var start_clip := walk_clip if clip < 0 else clip
	prev_positions.append(position_xz)
	prev_heights.append(height_y)
	prev_headings.append(heading)
	positions.append(position_xz)
	heights.append(height_y)
	velocities.append(Vector2.ZERO)
	headings.append(heading)
	goals.append(goal_xz)
	preferred_speeds.append(maxf(pref_speed, 0.0))
	radii.append(maxf(radius, 0.05))
	body_types.append(maxi(body_type, 0))
	scales.append(maxf(height_scale, 0.1))
	tints.append(tint)
	clips.append(start_clip)
	next_clips.append(start_clip)
	detours.append(0)
	blends.append(0.0)
	phases.append(_rng.randf() if initial_phase < 0.0 else fposmod(initial_phase, 1.0))
	anim_speeds.append(0.0)
	flags.append(FLAG_ACTIVE)
	agent_seeds.append(int(_rng.randi()))
	_max_agent_radius = maxf(_max_agent_radius, radius)
	return id


func set_goal(agent_id: int, goal_xz: Vector2) -> void:
	wait_for_step()
	goals[agent_id] = goal_xz


func set_preferred_speed(agent_id: int, pref_speed: float) -> void:
	wait_for_step()
	preferred_speeds[agent_id] = maxf(pref_speed, 0.0)


func add_circle_obstacle(center_xz: Vector2, radius: float) -> void:
	wait_for_step()
	var r := maxf(radius, 0.0)
	circle_centers.append(center_xz)
	circle_radii.append(r)
	_expand_obstacle_bounds(Rect2(center_xz - Vector2(r, r), Vector2(2.0 * r, 2.0 * r)))
	if door_count > 0:
		_rebuild_doors()


func add_segment_obstacle(start_xz: Vector2, end_xz: Vector2, radius: float = 0.0) -> void:
	wait_for_step()
	var r := maxf(radius, 0.0)
	segment_starts.append(start_xz)
	segment_ends.append(end_xz)
	segment_radii.append(r)
	var lo := Vector2(minf(start_xz.x, end_xz.x) - r, minf(start_xz.y, end_xz.y) - r)
	var hi := Vector2(maxf(start_xz.x, end_xz.x) + r, maxf(start_xz.y, end_xz.y) + r)
	_expand_obstacle_bounds(Rect2(lo, hi - lo))
	_rebuild_doors()


## Registers an explicit doorway between jambs `a_xz` and `b_xz` (XZ metres) and returns its door index.
func add_door(a_xz: Vector2, b_xz: Vector2) -> int:
	wait_for_step()
	if a_xz.distance_to(b_xz) < 0.1:
		push_error("AaaCrowdSim.add_door: jambs are too close together.")
		return -1
	_explicit_doors_a.append(a_xz)
	_explicit_doors_b.append(b_xz)
	_rebuild_doors()
	var mid := 0.5 * (a_xz + b_xz)
	for d in door_count:
		if door_centers[d].distance_to(mid) < 0.25:
			return d
	return door_count - 1


func set_handed_over(agent_id: int, handed: bool) -> void:
	wait_for_step()
	flags[agent_id] = (flags[agent_id] | FLAG_HANDED_OVER) if handed else (flags[agent_id] & ~FLAG_HANDED_OVER)


func is_handed_over(agent_id: int) -> bool:
	return (flags[agent_id] & FLAG_HANDED_OVER) != 0


func is_step_running() -> bool:
	return _task_id != -1


func is_step_done() -> bool:
	return _task_id != -1 and WorkerThreadPool.is_task_completed(_task_id)


## Launches one simulation step on WorkerThreadPool. Returns false if a step is already running.
func start_step_async() -> bool:
	if _task_id != -1:
		return false
	if count == 0:
		step_index += 1
		return true
	_prepare_runner()
	_runner.cancelled = false
	_task_id = WorkerThreadPool.add_task(_StepRunner.execute.bind(_runner))
	return true


## Commits a finished WorkerThreadPool step (non-blocking). Returns true when a step was committed.
func finish_step_async() -> bool:
	if _task_id == -1 or not WorkerThreadPool.is_task_completed(_task_id):
		return false
	WorkerThreadPool.wait_for_task_completion(_task_id)
	_task_id = -1
	_commit_step()
	return true


## Blocks until any running WorkerThreadPool step completes and commits its output buffers.
func wait_for_step() -> void:
	if _task_id == -1:
		return
	WorkerThreadPool.wait_for_task_completion(_task_id)
	_task_id = -1
	_commit_step()


## Advances the crowd synchronously on the calling thread; produces identical state to async stepping.
func step() -> void:
	wait_for_step()
	if count == 0:
		step_index += 1
		return
	_prepare_runner()
	_runner.cancelled = false
	_runner.run()
	_commit_step()


## SHA-256 hex digest of positions, velocities, headings, phases, detours and door turn-taking state.
func state_hash() -> String:
	wait_for_step()
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(positions.to_byte_array())
	ctx.update(velocities.to_byte_array())
	ctx.update(headings.to_byte_array())
	ctx.update(phases.to_byte_array())
	if count > 0:
		ctx.update(detours.to_byte_array())
	if door_count > 0:
		ctx.update(door_holder.to_byte_array())
		ctx.update(door_hold_steps.to_byte_array())
		ctx.update(door_passed.to_byte_array())
		ctx.update(door_idle.to_byte_array())
		ctx.update(door_last_holder.to_byte_array())
		ctx.update(door_draining.to_byte_array())
		ctx.update(door_drain_steps.to_byte_array())
	return ctx.finish().hex_encode()


func _expand_obstacle_bounds(rect: Rect2) -> void:
	_obs_bounds = _obs_bounds.merge(rect) if _has_obstacles else rect
	_has_obstacles = true


func _clear_doors() -> void:
	door_count = 0
	door_a = PackedVector2Array()
	door_b = PackedVector2Array()
	door_centers = PackedVector2Array()
	door_tangents = PackedVector2Array()
	door_normals = PackedVector2Array()
	door_widths = PackedFloat32Array()
	door_clear_widths = PackedFloat32Array()
	door_seg_a = PackedInt32Array()
	door_seg_b = PackedInt32Array()
	door_wall_min_t = PackedFloat32Array()
	door_wall_max_t = PackedFloat32Array()
	door_side_neg_t = PackedFloat32Array()
	door_side_pos_t = PackedFloat32Array()
	door_side_dep = PackedFloat32Array()
	door_explicit = PackedByteArray()
	door_holder = PackedInt32Array()
	door_hold_steps = PackedInt32Array()
	door_passed = PackedInt32Array()
	door_idle = PackedInt32Array()
	door_last_holder = PackedInt32Array()
	door_draining = PackedInt32Array()
	door_drain_steps = PackedInt32Array()


func _append_door(pa: Vector2, pb: Vector2, seg_a: int, seg_b: int, is_explicit: bool) -> void:
	if pa.x > pb.x or (absf(pa.x - pb.x) < 1e-5 and pa.y > pb.y):
		var tmp_p := pa
		pa = pb
		pb = tmp_p
		var tmp_s := seg_a
		seg_a = seg_b
		seg_b = tmp_s
	var mid := 0.5 * (pa + pb)
	for existing in door_count:
		if door_centers[existing].distance_to(mid) < 0.5:
			return
	var w := pa.distance_to(pb)
	if w < 1e-4:
		return
	var ra := segment_radii[seg_a] if seg_a >= 0 else 0.0
	var rb := segment_radii[seg_b] if seg_b >= 0 else 0.0
	var tang := (pb - pa) / w
	var norm := Vector2(-tang.y, tang.x)
	door_a.append(pa)
	door_b.append(pb)
	door_centers.append(mid)
	door_tangents.append(tang)
	door_normals.append(norm)
	door_widths.append(w)
	door_clear_widths.append(maxf(w - ra - rb, 0.1))
	door_seg_a.append(seg_a)
	door_seg_b.append(seg_b)
	door_wall_min_t.append(-w * 0.5)
	door_wall_max_t.append(w * 0.5)
	door_side_neg_t.append(0.0)
	door_side_neg_t.append(0.0)
	door_side_pos_t.append(0.0)
	door_side_pos_t.append(0.0)
	door_side_dep.append(0.0)
	door_side_dep.append(0.0)
	door_explicit.append(1 if is_explicit else 0)
	door_holder.append(0)
	door_hold_steps.append(0)
	door_passed.append(0)
	door_idle.append(0)
	door_last_holder.append(0)
	door_draining.append(0)
	door_drain_steps.append(0)
	door_count += 1


func _find_jamb_segment(pt: Vector2) -> int:
	var best := -1
	var best_d := 0.35
	for s in segment_starts.size():
		var d := minf(pt.distance_to(segment_starts[s]), pt.distance_to(segment_ends[s]))
		if d < best_d:
			best_d = d
			best = s
	return best


func _rebuild_doors() -> void:
	_clear_doors()
	for e in _explicit_doors_a.size():
		var ea := _explicit_doors_a[e]
		var eb := _explicit_doors_b[e]
		_append_door(ea, eb, _find_jamb_segment(ea), _find_jamb_segment(eb), true)

	var n_seg := segment_starts.size()
	for sa in n_seg:
		var a0 := segment_starts[sa]
		var a1 := segment_ends[sa]
		if a0.distance_squared_to(a1) < 0.04:
			continue
		for sb in range(sa + 1, n_seg):
			var b0 := segment_starts[sb]
			var b1 := segment_ends[sb]
			if b0.distance_squared_to(b1) < 0.04:
				continue
			for ea_idx in 2:
				var pa := a0 if ea_idx == 0 else a1
				var oa := a1 if ea_idx == 0 else a0
				for eb_idx in 2:
					var pb := b0 if eb_idx == 0 else b1
					var ob := b1 if eb_idx == 0 else b0
					var w := pa.distance_to(pb)
					if w < DOOR_MIN_WIDTH or w > DOOR_MAX_WIDTH:
						continue
					var clear_w := w - segment_radii[sa] - segment_radii[sb]
					if clear_w < DOOR_MIN_CLEAR:
						continue
					var gap_dir := (pb - pa) / w
					var out_a := (oa - pa).normalized()
					var out_b := (ob - pb).normalized()
					if out_a.dot(gap_dir) >= -0.5 or out_b.dot(gap_dir) <= 0.5:
						continue
					var mid := 0.5 * (pa + pb)
					var blocked := false
					for sc in n_seg:
						if sc == sa or sc == sb:
							continue
						if mid.distance_to(_closest_on_segment(mid, segment_starts[sc], segment_ends[sc])) < segment_radii[sc] + 0.35:
							blocked = true
							break
					if not blocked:
						_append_door(pa, pb, sa, sb, false)

	# Compute collinear wall span and clear waiting-box extents on both sides of each door.
	for d in door_count:
		var c := door_centers[d]
		var t := door_tangents[d]
		var n := door_normals[d]
		var min_t := -door_widths[d] * 0.5
		var max_t := door_widths[d] * 0.5
		for _iter in n_seg + 1:
			var grew := false
			for s in n_seg:
				var sa := segment_starts[s]
				var sb := segment_ends[s]
				if absf((sa - c).dot(n)) > 0.35 or absf((sb - c).dot(n)) > 0.35:
					continue
				if absf((sb - sa).normalized().dot(t)) < 0.85:
					continue
				var ta := (sa - c).dot(t)
				var tb := (sb - c).dot(t)
				var lo := minf(ta, tb)
				var hi := maxf(ta, tb)
				if hi >= min_t - (DOOR_MAX_WIDTH + 0.5) and lo <= max_t + (DOOR_MAX_WIDTH + 0.5):
					if lo < min_t - 1e-4:
						min_t = lo
						grew = true
					if hi > max_t + 1e-4:
						max_t = hi
						grew = true
			if not grew:
				break
		door_wall_min_t[d] = min_t
		door_wall_max_t[d] = max_t

		for s_idx in 2:
			var side := -1.0 if s_idx == 0 else 1.0
			var ns := n * side
			var slot := d * 2 + s_idx
			door_side_dep[slot] = _free_ray_dist(c + ns * 0.5, ns, 5.5, 0.55)
			var probe_dep := minf(2.0, maxf(door_side_dep[slot] - 0.5, 1.0))
			var base_p := c + ns * probe_dep
			door_side_pos_t[slot] = _free_ray_dist(base_p, t, 4.5, 0.55)
			door_side_neg_t[slot] = _free_ray_dist(base_p, -t, 4.5, 0.55)


func _free_ray_dist(origin: Vector2, dir: Vector2, max_dist: float, margin: float) -> float:
	var best := max_dist
	const STEPS := 18
	for k in range(1, STEPS + 1):
		var dist := max_dist * float(k) / float(STEPS)
		var p := origin + dir * dist
		var hit := false
		for s in segment_starts.size():
			var a := segment_starts[s]
			var b := segment_ends[s]
			if Geometry2D.segment_intersects_segment(origin, p, a, b) != null:
				hit = true
				break
			if p.distance_to(_closest_on_segment(p, a, b)) < segment_radii[s] + margin:
				hit = true
				break
		if not hit:
			for c_idx in circle_centers.size():
				if p.distance_to(circle_centers[c_idx]) < circle_radii[c_idx] + margin:
					hit = true
					break
		if hit:
			best = max_dist * float(k - 1) / float(STEPS)
			break
	return best


func _prepare_runner() -> void:
	var r := _runner
	r.fixed_dt = fixed_dt
	r.cell_size = cell_size
	r.neighbor_radius = neighbor_radius
	r.ttc_horizon = ttc_horizon
	r.max_accel = max_accel
	r.max_speed = max_speed
	r.arrival_radius = arrival_radius
	r.turn_rate = turn_rate
	r.crossfade_duration = crossfade_duration
	r.idle_clip = idle_clip
	r.walk_clip = walk_clip
	r.step_index = step_index
	r.count = count
	r.max_agent_radius = _max_agent_radius
	r.obs_bounds = _obs_bounds
	r.has_obstacles = _has_obstacles

	r.prev_positions = prev_positions
	r.positions = positions
	r.velocities = velocities
	r.headings = headings
	r.goals = goals
	r.preferred_speeds = preferred_speeds
	r.radii = radii
	r.clips = clips
	r.next_clips = next_clips
	r.detours = detours
	r.blends = blends
	r.phases = phases
	r.anim_speeds = anim_speeds
	r.flags = flags
	r.agent_seeds = agent_seeds
	r.circle_centers = circle_centers
	r.circle_radii = circle_radii
	r.segment_starts = segment_starts
	r.segment_ends = segment_ends
	r.segment_radii = segment_radii
	r.clip_durations = clip_durations
	r.clip_stride_speeds = clip_stride_speeds
	r.clip_loops = clip_loops

	r.door_count = door_count
	r.door_a = door_a
	r.door_b = door_b
	r.door_centers = door_centers
	r.door_tangents = door_tangents
	r.door_normals = door_normals
	r.door_widths = door_widths
	r.door_clear_widths = door_clear_widths
	r.door_seg_a = door_seg_a
	r.door_seg_b = door_seg_b
	r.door_wall_min_t = door_wall_min_t
	r.door_wall_max_t = door_wall_max_t
	r.door_side_neg_t = door_side_neg_t
	r.door_side_pos_t = door_side_pos_t
	r.door_side_dep = door_side_dep
	r.door_holder = door_holder
	r.door_hold_steps = door_hold_steps
	r.door_passed = door_passed
	r.door_idle = door_idle
	r.door_last_holder = door_last_holder
	r.door_draining = door_draining
	r.door_drain_steps = door_drain_steps
	r.ensure_buffers()


## O(1) triple-buffer rotation on the main thread after the worker finishes.
func _commit_step() -> void:
	var r := _runner
	var recycled_p := prev_positions
	prev_positions = positions
	positions = r.w_out_positions
	r.w_out_positions = recycled_p

	var recycled_h := prev_headings
	prev_headings = headings
	headings = r.w_out_headings
	r.w_out_headings = recycled_h

	prev_heights = heights

	var tv := velocities
	velocities = r.w_out_velocities
	r.w_out_velocities = tv
	var tf := phases
	phases = r.w_out_phases
	r.w_out_phases = tf
	tf = anim_speeds
	anim_speeds = r.w_out_anim_speeds
	r.w_out_anim_speeds = tf
	tf = blends
	blends = r.w_out_blends
	r.w_out_blends = tf
	var ti := clips
	clips = r.w_out_clips
	r.w_out_clips = ti
	ti = next_clips
	next_clips = r.w_out_next_clips
	r.w_out_next_clips = ti
	ti = detours
	detours = r.w_out_detours
	r.w_out_detours = ti
	if door_count > 0:
		ti = door_holder
		door_holder = r.w_out_door_holder
		r.w_out_door_holder = ti
		ti = door_hold_steps
		door_hold_steps = r.w_out_door_hold_steps
		r.w_out_door_hold_steps = ti
		ti = door_passed
		door_passed = r.w_out_door_passed
		r.w_out_door_passed = ti
		ti = door_idle
		door_idle = r.w_out_door_idle
		r.w_out_door_idle = ti
		ti = door_last_holder
		door_last_holder = r.w_out_door_last_holder
		r.w_out_door_last_holder = ti
		ti = door_draining
		door_draining = r.w_out_door_draining
		r.w_out_door_draining = ti
		ti = door_drain_steps
		door_drain_steps = r.w_out_door_drain_steps
		r.w_out_door_drain_steps = ti

	# Release read-only input aliases on the runner so main-thread mutations never trigger COW copies.
	r.release_inputs()
	step_index += 1


static func _closest_on_segment(p: Vector2, a: Vector2, b: Vector2) -> Vector2:
	var ab := b - a
	var len_sq := ab.length_squared()
	return a if len_sq <= 1e-10 else a + ab * clampf((p - a).dot(ab) / len_sq, 0.0, 1.0)


## Self-contained worker object for WorkerThreadPool; holds no back-reference to AaaCrowdSim so dropping the
## simulation while a task is queued never calls a method on a freed instance or leaks memory.
class _StepRunner extends RefCounted:
	var cancelled := false
	var fixed_dt := 1.0 / 30.0
	var cell_size := 2.0
	var neighbor_radius := 2.0
	var ttc_horizon := 2.2
	var max_accel := 6.5
	var max_speed := 2.4
	var arrival_radius := 0.25
	var turn_rate := 10.0
	var crossfade_duration := 0.2
	var idle_clip := 0
	var walk_clip := 0
	var step_index := 0
	var count := 0
	var max_agent_radius := 0.3
	var obs_bounds := Rect2()
	var has_obstacles := false

	# Read-only input views for the duration of one step.
	var prev_positions := PackedVector2Array()
	var positions := PackedVector2Array()
	var velocities := PackedVector2Array()
	var headings := PackedFloat32Array()
	var goals := PackedVector2Array()
	var preferred_speeds := PackedFloat32Array()
	var radii := PackedFloat32Array()
	var clips := PackedInt32Array()
	var next_clips := PackedInt32Array()
	var detours := PackedInt32Array()
	var blends := PackedFloat32Array()
	var phases := PackedFloat32Array()
	var anim_speeds := PackedFloat32Array()
	var flags := PackedInt32Array()
	var agent_seeds := PackedInt32Array()
	var circle_centers := PackedVector2Array()
	var circle_radii := PackedFloat32Array()
	var segment_starts := PackedVector2Array()
	var segment_ends := PackedVector2Array()
	var segment_radii := PackedFloat32Array()
	var clip_durations := PackedFloat32Array()
	var clip_stride_speeds := PackedFloat32Array()
	var clip_loops := PackedByteArray()

	var door_count := 0
	var door_a := PackedVector2Array()
	var door_b := PackedVector2Array()
	var door_centers := PackedVector2Array()
	var door_tangents := PackedVector2Array()
	var door_normals := PackedVector2Array()
	var door_widths := PackedFloat32Array()
	var door_clear_widths := PackedFloat32Array()
	var door_seg_a := PackedInt32Array()
	var door_seg_b := PackedInt32Array()
	var door_wall_min_t := PackedFloat32Array()
	var door_wall_max_t := PackedFloat32Array()
	var door_side_neg_t := PackedFloat32Array()
	var door_side_pos_t := PackedFloat32Array()
	var door_side_dep := PackedFloat32Array()
	var door_holder := PackedInt32Array()
	var door_hold_steps := PackedInt32Array()
	var door_passed := PackedInt32Array()
	var door_idle := PackedInt32Array()
	var door_last_holder := PackedInt32Array()
	var door_draining := PackedInt32Array()
	var door_drain_steps := PackedInt32Array()

	# Worker-private scratch and output buffers (never touched by main thread while running).
	var w_tent_positions := PackedVector2Array()
	var w_sep_positions := PackedVector2Array()
	var w_out_positions := PackedVector2Array()
	var w_out_velocities := PackedVector2Array()
	var w_out_headings := PackedFloat32Array()
	var w_out_phases := PackedFloat32Array()
	var w_out_anim_speeds := PackedFloat32Array()
	var w_out_clips := PackedInt32Array()
	var w_out_next_clips := PackedInt32Array()
	var w_out_detours := PackedInt32Array()
	var w_out_blends := PackedFloat32Array()
	var w_bucket_head := PackedInt32Array()
	var w_bucket_mask := 0
	var w_agent_next := PackedInt32Array()
	var w_agent_cx := PackedInt32Array()
	var w_agent_cz := PackedInt32Array()
	var w_need_pass2 := PackedByteArray()

	var w_agent_door := PackedInt32Array()
	var w_agent_door_side := PackedInt32Array()
	var w_agent_door_role := PackedByteArray()
	var w_agent_door_target := PackedVector2Array()
	var w_out_door_holder := PackedInt32Array()
	var w_out_door_hold_steps := PackedInt32Array()
	var w_out_door_passed := PackedInt32Array()
	var w_out_door_idle := PackedInt32Array()
	var w_out_door_last_holder := PackedInt32Array()
	var w_out_door_draining := PackedInt32Array()
	var w_out_door_drain_steps := PackedInt32Array()

	static func execute(r: _StepRunner) -> void:
		if r == null or r.cancelled:
			return
		r.run()

	func ensure_buffers() -> void:
		if w_tent_positions.size() != count:
			w_tent_positions.resize(count)
			w_sep_positions.resize(count)
			w_out_positions.resize(count)
			w_out_velocities.resize(count)
			w_out_headings.resize(count)
			w_out_phases.resize(count)
			w_out_anim_speeds.resize(count)
			w_out_clips.resize(count)
			w_out_next_clips.resize(count)
			w_out_detours.resize(count)
			w_out_blends.resize(count)
			w_agent_next.resize(count)
			w_agent_cx.resize(count)
			w_agent_cz.resize(count)
			w_need_pass2.resize(count)
			w_agent_door.resize(count)
			w_agent_door_side.resize(count)
			w_agent_door_role.resize(count)
			w_agent_door_target.resize(count)
		var want := 1024
		while want < count * 4:
			want <<= 1
		if w_bucket_head.size() != want:
			w_bucket_head.resize(want)
			w_bucket_mask = want - 1
		if w_out_door_holder.size() != door_count:
			w_out_door_holder.resize(door_count)
			w_out_door_hold_steps.resize(door_count)
			w_out_door_passed.resize(door_count)
			w_out_door_idle.resize(door_count)
			w_out_door_last_holder.resize(door_count)
			w_out_door_draining.resize(door_count)
			w_out_door_drain_steps.resize(door_count)

	func release_inputs() -> void:
		prev_positions = PackedVector2Array()
		positions = PackedVector2Array()
		velocities = PackedVector2Array()
		headings = PackedFloat32Array()
		goals = PackedVector2Array()
		preferred_speeds = PackedFloat32Array()
		radii = PackedFloat32Array()
		clips = PackedInt32Array()
		next_clips = PackedInt32Array()
		detours = PackedInt32Array()
		blends = PackedFloat32Array()
		phases = PackedFloat32Array()
		anim_speeds = PackedFloat32Array()
		flags = PackedInt32Array()
		agent_seeds = PackedInt32Array()
		door_holder = PackedInt32Array()
		door_hold_steps = PackedInt32Array()
		door_passed = PackedInt32Array()
		door_idle = PackedInt32Array()
		door_last_holder = PackedInt32Array()
		door_draining = PackedInt32Array()
		door_drain_steps = PackedInt32Array()

	func run() -> void:
		if cancelled:
			return
		var dt := fixed_dt
		var inv_dt := 1.0 / dt
		var inv_cell := 1.0 / maxf(cell_size, 0.25)
		_build_hash(inv_cell)
		if door_count > 0:
			_plan_doors()
		if cancelled:
			return

		var n_agents := count
		var pos := positions
		var vel := velocities
		var gls := goals
		var prefs := preferred_speeds
		var rad := radii
		var flg := flags
		var seeds := agent_seeds
		var hdgs := headings
		var clps := clips
		var nclps := next_clips
		var dets := detours
		var blnds := blends
		var phs := phases
		var asps := anim_speeds
		var head := w_bucket_head
		var nxt := w_agent_next
		var acx := w_agent_cx
		var acz := w_agent_cz
		var mask := w_bucket_mask
		var nr := neighbor_radius
		var nr_sq := nr * nr
		var tau := ttc_horizon
		var inv_arr := 1.0 / maxf(arrival_radius, 0.05)
		var max_acc := max_accel
		var max_acc_sq := max_acc * max_acc
		var nbr_lim := max_acc * 1.3
		var nbr_lim_sq := nbr_lim * nbr_lim
		var has_obs := has_obstacles
		var obs_lo_x := obs_bounds.position.x - max_agent_radius - 1.5
		var obs_hi_x := obs_bounds.end.x + max_agent_radius + 1.5
		var obs_lo_z := obs_bounds.position.y - max_agent_radius - 1.5
		var obs_hi_z := obs_bounds.end.y + max_agent_radius + 1.5
		var has_doors := door_count > 0

		# Phase A (Jacobi): goal/door seeking + predictive TTC avoidance + obstacle glide -> `w_tent_positions`.
		for i in n_agents:
			var pi := pos[i]
			if (flg[i] & FLAG_ACTIVE) == 0 or (flg[i] & FLAG_HANDED_OVER) != 0:
				w_tent_positions[i] = pi
				continue
			var px := pi.x
			var pz := pi.y
			var vi := vel[i]
			var vx := vi.x
			var vz := vi.y
			var ri := rad[i]
			var pref_speed := prefs[i]
			var role := w_agent_door_role[i] if has_doors else ROLE_NONE
			var d_idx := w_agent_door[i] if has_doors else -1
			var g := w_agent_door_target[i] if role != ROLE_NONE else gls[i]
			var gdx := g.x - px
			var gdz := g.y - pz
			var goal_dist := sqrt(gdx * gdx + gdz * gdz)
			var gx := gdx / goal_dist if goal_dist > 1e-5 else 0.0
			var gz := gdz / goal_dist if goal_dist > 1e-5 else 0.0
			var des_s: float
			if role == ROLE_CROSSING or role == ROLE_EXITING:
				des_s = pref_speed
			elif role == ROLE_QUEUING or role == ROLE_WAITING:
				des_s = pref_speed * clampf(goal_dist / 0.35, 0.0, 1.0)
			else:
				des_s = pref_speed * clampf(goal_dist * inv_arr, 0.0, 1.0)
			if dets[i] > 0 and role == ROLE_NONE:
				# A detour: 70 to 130 degrees off its way, to a side of its own (from its seed and how often it has walked).
				var pick := hash(Vector2i(seeds[i], (step_index + dets[i]) / DETOUR_STEPS))
				var turn := deg_to_rad(70.0 + float((pick >> 1) & 63)) * (1.0 if pick & 1 else -1.0)
				var tx := gx * cos(turn) - gz * sin(turn)
				gz = gz * cos(turn) + gx * sin(turn)
				gx = tx
			var rx := -gz
			var rz := gx
			var nsx := 0.0
			var nsz := 0.0

			var in_door_throat := false
			var door_cross := Vector2.ZERO
			var door_tang := Vector2.ZERO
			var door_t_pos := 0.0
			var door_clear_w := 2.0
			if d_idx >= 0 and (role == ROLE_CROSSING or role == ROLE_EXITING):
				var dc := door_centers[d_idx]
				door_tang = door_tangents[d_idx]
				var dn := door_normals[d_idx]
				var side_f := float(w_agent_door_side[i])
				door_cross = -dn * side_f
				var depth := (pi - dc).dot(dn) * side_f
				door_t_pos = (pi - dc).dot(door_tang)
				door_clear_w = door_clear_widths[d_idx]
				in_door_throat = depth < 0.70 and depth > -0.60 and absf(door_t_pos) < door_widths[d_idx] * 0.5 + 0.35

			var min_cx := floori((px - nr) * inv_cell)
			var max_cx := floori((px + nr) * inv_cell)
			var min_cz := floori((pz - nr) * inv_cell)
			var max_cz := floori((pz + nr) * inv_cell)
			for cz in range(min_cz, max_cz + 1):
				var hz := cz * 19349663
				for cx in range(min_cx, max_cx + 1):
					var j := head[((cx * 73856093) ^ hz) & mask]
					while j != -1:
						if j != i and acx[j] == cx and acz[j] == cz:
							var pj := pos[j]
							var dx := pj.x - px
							var dz := pj.y - pz
							var d_sq := dx * dx + dz * dz
							if d_sq < nr_sq:
								var r_sum := ri + rad[j]
								var r_eff := r_sum + (0.04 if in_door_throat else 0.10)
								var c_val := d_sq - r_eff * r_eff
								if c_val <= 0.0:
									var d := sqrt(d_sq)
									var ax: float
									var az: float
									if d > 1e-5:
										var inv_d := -1.0 / d
										ax = dx * inv_d
										az = dz * inv_d
									else:
										var td := _tie_dir(seeds[i], seeds[j])
										ax = td.x
										az = td.y
									var mag := 10.0 * (r_eff - d) + 2.5
									nsx += ax * mag
									nsz += az * mag
									if not in_door_throat and gx * dx + gz * dz > 0.0:
										nsx += rx * 2.5
										nsz += rz * 2.5
								else:
									var vj := vel[j]
									var rvx := vx - vj.x
									var rvz := vz - vj.y
									var b_val := dx * rvx + dz * rvz
									if b_val > 0.0:
										var a_val := rvx * rvx + rvz * rvz
										if a_val > 1e-6:
											var disc := b_val * b_val - a_val * c_val
											if disc >= 0.0:
												var t_hit := (b_val - sqrt(disc)) / a_val
												if t_hit >= 0.0 and t_hit < tau:
													var mx := dx - rvx * t_hit
													var mz := dz - rvz * t_hit
													var ml := sqrt(mx * mx + mz * mz)
													var ex := -mx / ml if ml > 1e-5 else rx
													var ez := -mz / ml if ml > 1e-5 else rz
													if ex * gx + ez * gz < -0.4:
														var side := 1.0 if (ex * rx + ez * rz) >= -0.05 else -1.0
														ex = rx * (side * 0.92) - gx * 0.39
														ez = rz * (side * 0.92) - gz * 0.39
													var weight := minf((tau - t_hit) / (t_hit + 0.2), 3.8)
													var ev_gain := 0.8 if in_door_throat else 1.9
													nsx += ex * (weight * ev_gain)
													nsz += ez * (weight * ev_gain)
													if not in_door_throat:
														var gj := gls[j]
														if gx * vj.x + gz * vj.y < -0.2 or gx * (gj.x - pj.x) + gz * (gj.y - pj.y) <= 0.0:
															var rb := minf(weight * 1.15, 2.5)
															nsx += rx * rb
															nsz += rz * rb
									var comfort := r_sum + (0.14 if in_door_throat else (0.28 if role == ROLE_WAITING or role == ROLE_QUEUING else 0.52))
									if d_sq < comfort * comfort:
										var d := sqrt(d_sq)
										var inv_d := -1.0 / maxf(d, 1e-5)
										var diff_c := comfort - d
										var push := diff_c * (1.8 if in_door_throat else 3.4)
										nsx += dx * inv_d * push
										nsz += dz * inv_d * push
										if not in_door_throat and role == ROLE_NONE:
											var gj_c := gls[j]
											if gx * (gj_c.x - pj.x) + gz * (gj_c.y - pj.y) < -0.2:
												var esc := diff_c * 2.2
												nsx += rx * esc
												nsz += rz * esc
						j = nxt[j]

			var ns_sq := nsx * nsx + nsz * nsz
			if ns_sq > nbr_lim_sq:
				var sc := nbr_lim / sqrt(ns_sq)
				nsx *= sc
				nsz *= sc
			var v_fwd := vx * gx + vz * gz
			# Allow full braking from forward speed and full lateral sidestepping, without sweeping agents backward.
			if role != ROLE_WAITING and role != ROLE_QUEUING:
				var ns_fwd := nsx * gx + nsz * gz
				var min_ns_fwd := -maxf(v_fwd * 4.5 + 1.0, 1.0)
				if ns_fwd < min_ns_fwd:
					var corr := min_ns_fwd - ns_fwd
					nsx += gx * corr
					nsz += gz * corr
			if in_door_throat:
				# Do not let neighbour pushes stall or shove a crossing walker sideways into the door jambs.
				var nc_along := nsx * door_cross.x + nsz * door_cross.y
				var nc_lat := nsx * door_tang.x + nsz * door_tang.y
				if nc_along < -1.2:
					nc_along = -1.2
				var lat_scale := 0.2 if door_clear_w < 1.25 else 0.5
				nc_lat *= lat_scale
				nsx = door_cross.x * nc_along + door_tang.x * nc_lat
				nsz = door_cross.y * nc_along + door_tang.y * nc_lat

			var goal_gain := 6.0 if v_fwd < 0.0 else 4.0
			var sx := (gx * des_s - vx) * goal_gain + nsx
			var sz := (gz * des_s - vz) * goal_gain + nsz
			if in_door_throat and door_clear_w < 1.25:
				# Gentle centering along the doorway tangent keeps single-file walkers clear of both jambs.
				var center_push := -clampf(door_t_pos * 8.0, -3.5, 3.5)
				sx += door_tang.x * center_push
				sz += door_tang.y * center_push
			if has_obs and px >= obs_lo_x and px <= obs_hi_x and pz >= obs_lo_z and pz <= obs_hi_z:
				var pass_door := d_idx if (d_idx >= 0 and (role == ROLE_CROSSING or role == ROLE_EXITING)) else -1
				var ost := _obstacle_steer(pi, ri, Vector2(gx, gz), Vector2(rx, rz), pass_door, door_cross)
				sx += ost.x
				sz += ost.y
			var s_sq := sx * sx + sz * sz
			if s_sq > max_acc_sq:
				var sc := max_acc / sqrt(s_sq)
				sx *= sc
				sz *= sc
			var vcx := vx + sx * dt
			var vcz := vz + sz * dt
			var speed_lim := maxf(max_speed, pref_speed)
			var vc_sq := vcx * vcx + vcz * vcz
			if vc_sq > speed_lim * speed_lim:
				var sc := speed_lim / sqrt(vc_sq)
				vcx *= sc
				vcz *= sc
			var pt := Vector2(px + vcx * dt, pz + vcz * dt)
			if has_obs and px >= obs_lo_x and px <= obs_hi_x and pz >= obs_lo_z and pz <= obs_hi_z:
				pt = _project_obstacles(pi, pt, ri)
			w_tent_positions[i] = pt

		# Phase B (2 Jacobi separation passes): pass 1 marks nearby pairs symmetrically; pass 2 only re-runs them.
		var sep_reach := 2.0 * max_agent_radius + 2.0 * max_speed * dt + 0.45
		_separate_pass_into(false, sep_reach, inv_cell, obs_lo_x, obs_hi_x, obs_lo_z, obs_hi_z)
		_separate_pass_into(true, sep_reach, inv_cell, obs_lo_x, obs_hi_x, obs_lo_z, obs_hi_z)

		# Commit realized velocity, heading, detours, clip cross-fade and foot-locked animation phase into `w_out_*`.
		for i in n_agents:
			if (flg[i] & FLAG_ACTIVE) == 0 or (flg[i] & FLAG_HANDED_OVER) != 0:
				w_out_positions[i] = pos[i]
				w_out_velocities[i] = vel[i]
				w_out_headings[i] = hdgs[i]
				w_out_phases[i] = phs[i]
				w_out_anim_speeds[i] = asps[i]
				w_out_clips[i] = clps[i]
				w_out_next_clips[i] = nclps[i]
				w_out_detours[i] = dets[i]
				w_out_blends[i] = blnds[i]
				continue
			var v_real := (w_out_positions[i] - pos[i]) * inv_dt
			var ground_speed := v_real.length()
			var speed_lim := maxf(max_speed, prefs[i])
			var v_store := v_real * (speed_lim / ground_speed) if ground_speed > speed_lim else v_real
			w_out_velocities[i] = v_store
			var role := w_agent_door_role[i] if has_doors else ROLE_NONE
			var det := dets[i]
			if role != ROLE_NONE:
				det = 0
			elif det > 0:
				det -= 1
			else:
				var to_goal := gls[i] - pos[i]
				var far_off := to_goal.length()
				if far_off > 4.0 * arrival_radius and v_real.dot(to_goal) < STALL_SPEED * far_off:
					det -= 1
					if det <= -STALL_STEPS:
						det = DETOUR_STEPS
				else:
					det = mini(det + 2, 0)
			w_out_detours[i] = det
			var h_old := hdgs[i]
			w_out_headings[i] = wrapf(h_old + clampf(wrapf(atan2(v_real.x, v_real.y) - h_old, -PI, PI), -turn_rate * dt, turn_rate * dt), -PI, PI) if ground_speed > 0.05 else h_old

			var cur_c := clps[i]
			var dst_c := nclps[i]
			var bl := blnds[i]
			if walk_clip != idle_clip:
				var want := walk_clip if ground_speed > 0.15 else (idle_clip if ground_speed < 0.08 else dst_c)
				if want != dst_c:
					if bl > 0.5:
						cur_c = dst_c
						bl = 1.0 - bl
					dst_c = want
				if dst_c != cur_c:
					bl = minf(1.0, bl + dt / maxf(crossfade_duration, 1e-4))
					if bl >= 1.0:
						cur_c = dst_c
						bl = 0.0
			w_out_clips[i] = cur_c
			w_out_next_clips[i] = dst_c
			w_out_blends[i] = bl
			var c_idx := clampi(dst_c if (bl > 0.5 and dst_c < clip_durations.size()) else cur_c, 0, maxi(clip_durations.size() - 1, 0))
			var stride := clip_stride_speeds[c_idx] if c_idx < clip_stride_speeds.size() else 0.0
			var dur := clip_durations[c_idx] if c_idx < clip_durations.size() else 1.0
			var play_speed := ground_speed / stride if stride > 1e-5 else 1.0
			var p_adv := phs[i] + dt * play_speed / maxf(dur, 1e-4)
			var loops := (clip_loops[c_idx] != 0) if c_idx < clip_loops.size() else true
			w_out_phases[i] = fposmod(p_adv, 1.0) if loops else clampf(p_adv, 0.0, 1.0)
			w_out_anim_speeds[i] = play_speed

	## Assigns walkers to doors, updates door turn-taking state, and computes per-walker waypoints.
	## All decisions derive solely from positions, goals, canonical door geometry and step counts (order-independent).
	func _plan_doors() -> void:
		var pos := positions
		var p_pos := prev_positions
		var gls := goals
		var rad := radii
		var flg := flags
		var seeds := agent_seeds
		var n_agents := count
		var n_doors := door_count
		var n_segs := segment_starts.size()

		# Per-door lists of assigned agent indices (small local arrays inside worker, sorted canonically).
		var door_agents: Array[Array] = []
		door_agents.resize(n_doors)
		for d in n_doors:
			door_agents[d] = []

		for i in n_agents:
			w_agent_door[i] = -1
			w_agent_door_side[i] = 0
			w_agent_door_role[i] = ROLE_NONE
			if (flg[i] & FLAG_ACTIVE) == 0 or (flg[i] & FLAG_HANDED_OVER) != 0:
				continue
			var pi := pos[i]
			var g := gls[i]
			var ri := rad[i]
			var best_d := -1
			var best_side := 0
			var best_cost := INF
			var checked_wall := false
			var hits_wall := false
			for d in n_doors:
				var c := door_centers[d]
				var t := door_tangents[d]
				var n := door_normals[d]
				var s_p := (pi - c).dot(n)
				var s_g := (g - c).dot(n)
				if absf(s_g) < 0.25:
					continue
				var enter_side := -1 if s_g > 0.0 else 1
				var depth := s_p * float(enter_side)
				if depth <= -DOOR_EXIT_DIST:
					continue
				if depth < -0.35 and pi.distance_to(g) < arrival_radius * 2.5:
					continue
				var t_p := (pi - c).dot(t)
				var qualifies := false
				if depth <= 0.30 and absf(t_p) < door_widths[d] * 0.5 + 0.55:
					qualifies = true
				elif depth > 0.0:
					var u := depth / maxf(depth + absf(s_g), 1e-6)
					var t_cross := (pi.lerp(g, u) - c).dot(t)
					if t_cross >= door_wall_min_t[d] - ri and t_cross <= door_wall_max_t[d] + ri:
						qualifies = true
					else:
						if not checked_wall:
							checked_wall = true
							for s_idx in n_segs:
								if Geometry2D.segment_intersects_segment(pi, g, segment_starts[s_idx], segment_ends[s_idx]) != null:
									hits_wall = true
									break
						if hits_wall:
							qualifies = true
				if not qualifies:
					continue
				var cost := pi.distance_to(c) + c.distance_to(g)
				if cost < best_cost:
					best_cost = cost
					best_d = d
					best_side = enter_side
			if best_d >= 0:
				w_agent_door[i] = best_d
				w_agent_door_side[i] = best_side
				(door_agents[best_d] as Array).append(i)

		# Update turn-taking and assign roles + waypoints per door.
		for d in n_doors:
			var c := door_centers[d]
			var t := door_tangents[d]
			var n := door_normals[d]
			var w := door_widths[d]
			var clear_w := door_clear_widths[d]
			var members: Array = door_agents[d]

			var throat_neg := 0
			var throat_pos := 0
			var demand_neg := 0
			var demand_pos := 0
			var min_d_neg := INF
			var min_d_pos := INF
			var newly_passed_neg := 0
			var newly_passed_pos := 0
			var holder := door_holder[d]
			var hold_steps := door_hold_steps[d]
			var passed := door_passed[d]
			var idle := door_idle[d]
			var last_holder := door_last_holder[d]
			var draining := door_draining[d]
			var drain_steps := door_drain_steps[d]

			for idx_v in members:
				var i: int = idx_v
				var pi := pos[i]
				var side := w_agent_door_side[i]
				var sf := float(side)
				var depth := (pi - c).dot(n) * sf
				var t_p := (pi - c).dot(t)
				var dist := pi.distance_to(c)
				if depth < DOOR_THROAT_IN and depth > -DOOR_THROAT_OUT and absf(t_p) < w * 0.5 + 0.45:
					if side < 0:
						throat_neg += 1
					else:
						throat_pos += 1
				if depth > -0.15 and dist <= DOOR_DEMAND_DIST:
					if side < 0:
						demand_neg += 1
						min_d_neg = minf(min_d_neg, dist)
					else:
						demand_pos += 1
						min_d_pos = minf(min_d_pos, dist)
				var prev_depth := (p_pos[i] - c).dot(n) * sf
				if prev_depth >= 0.0 and depth < 0.0 and absf(t_p) < w * 0.5 + 0.65:
					if side < 0:
						newly_passed_neg += 1
					else:
						newly_passed_pos += 1

			# Door state machine: one holding side at a time, yielding cleanly on empty or batch/time quota.
			if holder == 0:
				hold_steps = 0
				passed = 0
				idle = 0
				draining = 0
				drain_steps = 0
				if demand_neg > 0 and demand_pos == 0:
					holder = -1
				elif demand_pos > 0 and demand_neg == 0:
					holder = 1
				elif demand_neg > 0 and demand_pos > 0:
					if min_d_neg < min_d_pos - 0.15:
						holder = -1
					elif min_d_pos < min_d_neg - 0.15:
						holder = 1
					else:
						holder = -last_holder if last_holder != 0 else -1
			else:
				hold_steps += 1
				passed += newly_passed_neg if holder < 0 else newly_passed_pos
				var h_dem := demand_neg if holder < 0 else demand_pos
				var o_dem := demand_pos if holder < 0 else demand_neg
				var h_thr := throat_neg if holder < 0 else throat_pos
				if h_dem == 0 and h_thr == 0:
					idle += 1
				else:
					idle = 0
				if o_dem > 0 and (passed >= DOOR_MAX_BATCH or hold_steps >= DOOR_MAX_HOLD_STEPS):
					draining = 1
				if draining != 0:
					drain_steps += 1
				if (h_dem == 0 and h_thr == 0 and (o_dem > 0 or idle >= DOOR_IDLE_STEPS)) or (draining != 0 and (h_thr == 0 or drain_steps >= DOOR_DRAIN_MAX_STEPS)):
					last_holder = holder
					holder = -holder if o_dem > 0 else 0
					hold_steps = 0
					passed = 0
					idle = 0
					draining = 0
					drain_steps = 0

			w_out_door_holder[d] = holder
			w_out_door_hold_steps[d] = hold_steps
			w_out_door_passed[d] = passed
			w_out_door_idle[d] = idle
			w_out_door_last_holder[d] = last_holder
			w_out_door_draining[d] = draining
			w_out_door_drain_steps[d] = drain_steps

			if members.is_empty():
				continue

			# Partition members into exiting, holding-side approach, and waiting-side approach.
			var hold_list: Array = []  # [score, pos_x, pos_z, goal_x, goal_z, seed, agent_id]
			var wait_list_neg: Array = []
			var wait_list_pos: Array = []
			var entry_pt := c + n * (float(holder) * 0.40)
			for idx_v in members:
				var i: int = idx_v
				var pi := pos[i]
				var g := gls[i]
				var side := w_agent_door_side[i]
				var sf := float(side)
				var depth := (pi - c).dot(n) * sf
				var t_p := (pi - c).dot(t)
				var s_g := (g - c).dot(n)
				if depth < -0.20:
					w_agent_door_role[i] = ROLE_EXITING
					var exit_d := minf(1.65, maxf(absf(s_g), 0.75))
					var exit_pt := c - n * (sf * exit_d)
					w_agent_door_target[i] = g if (depth < -0.80 and absf(t_p) < 1.0) else exit_pt
					continue
				if holder != 0 and side == holder:
					if draining != 0:
						if depth < DOOR_THROAT_IN and absf(t_p) < w * 0.5 + 0.45:
							w_agent_door_role[i] = ROLE_CROSSING
							w_agent_door_target[i] = c - n * (sf * minf(1.65, maxf(absf(s_g), 0.75)))
						else:
							var rec := [pi.distance_to(c), pi.x, pi.y, g.x, g.y, seeds[i], i]
							if side < 0:
								wait_list_neg.append(rec)
							else:
								wait_list_pos.append(rec)
					else:
						hold_list.append([pi.distance_to(entry_pt), pi.x, pi.y, g.x, g.y, seeds[i], i])
				else:
					if depth < 0.25 and absf(t_p) < w * 0.5 + 0.25:
						w_agent_door_role[i] = ROLE_CROSSING
						w_agent_door_target[i] = c - n * (sf * minf(1.65, maxf(absf(s_g), 0.75)))
					else:
						var rec := [pi.distance_to(c), pi.x, pi.y, g.x, g.y, seeds[i], i]
						if side < 0:
							wait_list_neg.append(rec)
						else:
							wait_list_pos.append(rec)

			# Assign single-file funnel targets to the holding side (sorted canonically -> order-independent).
			if not hold_list.is_empty():
				hold_list.sort_custom(_cmp_door_rec)
				var h_sf := float(holder)
				var h_slot := d * 2 + (0 if holder < 0 else 1)
				var free_dep := maxf(door_side_dep[h_slot], 1.5)
				var free_pos := door_side_pos_t[h_slot]
				var free_neg := door_side_neg_t[h_slot]
				var prev_depth := 0.0
				for rank in hold_list.size():
					var i: int = hold_list[rank][6]
					var pi := pos[i]
					var ri := rad[i]
					var depth := (pi - c).dot(n) * h_sf
					var t_p := (pi - c).dot(t)
					var s_g := (gls[i] - c).dot(n)
					var align_tol := maxf(0.06, clear_w * 0.5 - ri - 0.02)
					if rank == 0:
						w_agent_door_role[i] = ROLE_CROSSING
						if depth > 0.25 and absf(t_p) > align_tol:
							w_agent_door_target[i] = c + n * (h_sf * 0.50)
						else:
							w_agent_door_target[i] = c - n * (h_sf * minf(1.65, maxf(absf(s_g), 0.75)))
						prev_depth = maxf(depth, 0.0)
					elif rank <= 3:
						w_agent_door_role[i] = ROLE_QUEUING
						var want_d := clampf(maxf(0.75 + 0.80 * float(rank - 1), prev_depth + 0.76), 0.75, maxf(free_dep - 0.45, 1.2))
						w_agent_door_target[i] = c + n * (h_sf * want_d)
						prev_depth = maxf(depth, want_d)
					else:
						w_agent_door_role[i] = ROLE_QUEUING
						var row := (rank - 4) / 5
						var col := (rank - 4) % 5 - 2
						var want_d := clampf(2.75 + float(row) * 0.85, 1.4, maxf(free_dep - 0.45, 1.6))
						var want_t := clampf(float(col) * 0.80, -maxf(free_neg - 0.2, 0.3), maxf(free_pos - 0.2, 0.3))
						w_agent_door_target[i] = c + n * (h_sf * want_d) + t * want_t

			# Assign bilateral side-waiting spots outside the central exit chute for non-holding walkers.
			for side_pair in [[-1, wait_list_neg], [1, wait_list_pos]]:
				var w_side: int = side_pair[0]
				var w_list: Array = side_pair[1]
				if w_list.is_empty():
					continue
				w_list.sort_custom(_cmp_door_rec)
				var w_sf := float(w_side)
				var w_slot := d * 2 + (0 if w_side < 0 else 1)
				var free_dep := maxf(door_side_dep[w_slot], 1.6)
				var free_pos := door_side_pos_t[w_slot]
				var free_neg := door_side_neg_t[w_slot]
				var pos_count := 0
				var neg_count := 0
				for rec in w_list:
					var i: int = rec[6]
					var pi := pos[i]
					var t_p := (pi - c).dot(t)
					w_agent_door_role[i] = ROLE_WAITING
					var use_pos: bool
					if free_pos >= 1.2 and free_neg >= 1.2:
						if absf(t_p) > 0.05:
							use_pos = t_p > 0.0
						else:
							use_pos = (pos_count <= neg_count)
					else:
						use_pos = free_pos >= free_neg
					var k := pos_count if use_pos else neg_count
					if use_pos:
						pos_count += 1
					else:
						neg_count += 1
					var max_lat := maxf((free_pos if use_pos else free_neg) - 0.15, 0.6)
					var min_lat := minf(1.55, max_lat)
					var cols := maxi(1, int(floor((max_lat - min_lat) / 0.80)) + 1)
					var col := k % cols
					var row := k / cols
					var lat := minf(min_lat + float(col) * 0.80, max_lat) * (1.0 if use_pos else -1.0)
					var dep := clampf(1.95 + float(row) * 0.85, 1.35, maxf(free_dep - 0.45, 1.6))
					w_agent_door_target[i] = c + n * (w_sf * dep) + t * lat

	static func _cmp_door_rec(a: Array, b: Array) -> bool:
		var da: float = a[0]
		var db: float = b[0]
		if absf(da - db) > 1e-5:
			return da < db
		if absf(float(a[1]) - float(b[1])) > 1e-5:
			return float(a[1]) < float(b[1])
		if absf(float(a[2]) - float(b[2])) > 1e-5:
			return float(a[2]) < float(b[2])
		if absf(float(a[3]) - float(b[3])) > 1e-5:
			return float(a[3]) < float(b[3])
		if absf(float(a[4]) - float(b[4])) > 1e-5:
			return float(a[4]) < float(b[4])
		return int(a[5]) < int(b[5])

	func _separate_pass_into(pass_two: bool, sep_reach: float, inv_cell: float,
			obs_lo_x: float, obs_hi_x: float, obs_lo_z: float, obs_hi_z: float) -> void:
		const CUSHION := 0.015
		const DIRTY_PAD := 0.45
		var src := w_sep_positions if pass_two else w_tent_positions
		var pos := positions
		var rad := radii
		var flg := flags
		var seeds := agent_seeds
		var head := w_bucket_head
		var nxt := w_agent_next
		var acx := w_agent_cx
		var acz := w_agent_cz
		var mask := w_bucket_mask
		var has_obs := has_obstacles
		for i in count:
			var pi_old := pos[i]
			if (flg[i] & FLAG_ACTIVE) == 0 or (flg[i] & FLAG_HANDED_OVER) != 0:
				if pass_two:
					w_out_positions[i] = pi_old
				else:
					w_sep_positions[i] = pi_old
					w_need_pass2[i] = 0
				continue
			if pass_two and w_need_pass2[i] == 0:
				w_out_positions[i] = src[i]
				continue
			var pt := src[i]
			var ptx := pt.x
			var ptz := pt.y
			var ri := rad[i]
			var push_x := 0.0
			var push_z := 0.0
			var hits := 0
			var near_any := 0
			var ox := pi_old.x
			var oz := pi_old.y
			var min_cx := floori((ox - sep_reach) * inv_cell)
			var max_cx := floori((ox + sep_reach) * inv_cell)
			var min_cz := floori((oz - sep_reach) * inv_cell)
			var max_cz := floori((oz + sep_reach) * inv_cell)
			for cz in range(min_cz, max_cz + 1):
				var hz := cz * 19349663
				for cx in range(min_cx, max_cx + 1):
					var j := head[((cx * 73856093) ^ hz) & mask]
					while j != -1:
						if j != i and acx[j] == cx and acz[j] == cz:
							var pj := src[j]
							var dx := ptx - pj.x
							var dz := ptz - pj.y
							var min_d := ri + rad[j] + CUSHION
							var d_sq := dx * dx + dz * dz
							if d_sq < min_d * min_d:
								var d := sqrt(d_sq)
								var share := 1.0 if (flg[j] & FLAG_HANDED_OVER) != 0 else 0.5
								var amt := (min_d - d) * share
								if d > 1e-5:
									var scale := amt / d
									push_x += dx * scale
									push_z += dz * scale
								else:
									var td := _tie_dir(seeds[i], seeds[j])
									push_x += td.x * amt
									push_z += td.y * amt
								hits += 1
								near_any = 1
							elif not pass_two and near_any == 0:
								var pad_d := min_d + DIRTY_PAD
								if d_sq < pad_d * pad_d:
									near_any = 1
						j = nxt[j]
			if not pass_two:
				w_need_pass2[i] = near_any
			if hits > 1:
				var max_p := ri * 0.75
				var p_sq := push_x * push_x + push_z * push_z
				if p_sq > max_p * max_p:
					var sc := max_p / sqrt(p_sq)
					push_x *= sc
					push_z *= sc
			var out := Vector2(ptx + push_x, ptz + push_z)
			if hits > 0 and has_obs and ox >= obs_lo_x and ox <= obs_hi_x and oz >= obs_lo_z and oz <= obs_hi_z:
				out = _project_obstacles(pi_old, out, ri)
			if pass_two:
				w_out_positions[i] = out
			else:
				w_sep_positions[i] = out

	func _build_hash(inv_cell: float) -> void:
		w_bucket_head.fill(-1)
		for i in count:
			if (flags[i] & FLAG_ACTIVE) == 0:
				continue
			var p := positions[i]
			var cx := floori(p.x * inv_cell)
			var cz := floori(p.y * inv_cell)
			w_agent_cx[i] = cx
			w_agent_cz[i] = cz
			var b := ((cx * 73856093) ^ (cz * 19349663)) & w_bucket_mask
			w_agent_next[i] = w_bucket_head[b]
			w_bucket_head[b] = i

	static func _tie_dir(seed_a: int, seed_b: int) -> Vector2:
		var angle := float((seed_a ^ seed_b) & 1023) * (TAU / 1024.0)
		return Vector2(cos(angle), sin(angle)) * (1.0 if seed_a >= seed_b else -1.0)

	func _obstacle_steer(pi: Vector2, ri: float, goal_dir: Vector2, right_pref: Vector2,
			pass_door: int, door_cross: Vector2) -> Vector2:
		var steer := Vector2.ZERO
		var reach := ri + 1.35
		for c_idx in circle_centers.size():
			var diff := pi - circle_centers[c_idx]
			var lim := reach + circle_radii[c_idx]
			var d_sq := diff.length_squared()
			if d_sq < lim * lim:
				var d := sqrt(d_sq)
				var n := diff / d if d > 1e-5 else Vector2.RIGHT
				var u := 1.0 - clampf(maxf(d - (ri + circle_radii[c_idx]), 0.0) / 1.35, 0.0, 1.0)
				steer += n * (u * u * 10.0)
				if goal_dir.dot(n) < 0.2:
					var tr := Vector2(-n.y, n.x)
					var align := goal_dir.dot(tr)
					steer += (tr if (align > 0.05 or (absf(align) <= 0.05 and tr.dot(right_pref) >= 0.0)) else -tr) * (u * 6.5)
		var j_a := door_seg_a[pass_door] if pass_door >= 0 else -1
		var j_b := door_seg_b[pass_door] if pass_door >= 0 else -1
		var d_tang := door_tangents[pass_door] if pass_door >= 0 else Vector2.ZERO
		var d_cent := door_centers[pass_door] if pass_door >= 0 else Vector2.ZERO
		var d_half := door_widths[pass_door] * 0.5 + 0.35 if pass_door >= 0 else 0.0
		var near_opening := pass_door >= 0 and absf((pi - d_cent).dot(d_tang)) < d_half
		for s_idx in segment_starts.size():
			var sa := segment_starts[s_idx]
			var sb := segment_ends[s_idx]
			var lim := reach + segment_radii[s_idx]
			if pi.x < minf(sa.x, sb.x) - lim or pi.x > maxf(sa.x, sb.x) + lim or pi.y < minf(sa.y, sb.y) - lim or pi.y > maxf(sa.y, sb.y) + lim:
				continue
			var diff := pi - AaaCrowdSim._closest_on_segment(pi, sa, sb)
			var d_sq := diff.length_squared()
			if d_sq < lim * lim:
				var d := sqrt(d_sq)
				var n := diff / d if d > 1e-5 else Vector2(0.0, 1.0)
				if near_opening and (s_idx == j_a or s_idx == j_b):
					# Keep only gentle centering along the door tangent so jamb caps never push a crossing walker back out.
					var gap := maxf(d - (ri + segment_radii[s_idx]), 0.0)
					if gap < 0.20:
						var uc := 1.0 - gap / 0.20
						var push := n * (uc * uc * 6.0)
						var back := push.dot(door_cross)
						if back < 0.0:
							push -= door_cross * back
						steer += push
					continue
				var u := 1.0 - clampf(maxf(d - (ri + segment_radii[s_idx]), 0.0) / 1.35, 0.0, 1.0)
				steer += n * (u * u * 12.0)
				if goal_dir.dot(n) < 0.2:
					var sd := (sb - sa).normalized()
					var align := goal_dir.dot(sd)
					steer += (sd if align > 0.1 else (-sd if align < -0.1 else (sd if sd.dot(right_pref) >= 0.0 else -sd))) * (u * 7.5)
		return steer

	func _project_obstacles(old_p: Vector2, p: Vector2, agent_r: float) -> Vector2:
		const EPS := 1e-4
		var out := p
		for _pass in 3:
			var moved := false
			for s_idx in segment_starts.size():
				var a := segment_starts[s_idx]
				var b := segment_ends[s_idx]
				var min_d := agent_r + segment_radii[s_idx] + EPS
				var pad := min_d + 0.5
				if out.x < minf(a.x, b.x) - pad or out.x > maxf(a.x, b.x) + pad or out.y < minf(a.y, b.y) - pad or out.y > maxf(a.y, b.y) + pad:
					continue
				if old_p.distance_squared_to(out) > 1e-10 and Geometry2D.segment_intersects_segment(old_p, out, a, b) != null:
					var en := old_p - AaaCrowdSim._closest_on_segment(old_p, a, b)
					var side := en.normalized() if en.length_squared() > 1e-10 else Vector2(-(b - a).y, (b - a).x).normalized()
					out = AaaCrowdSim._closest_on_segment(out, a, b) + side * min_d
					moved = true
				else:
					var c := AaaCrowdSim._closest_on_segment(out, a, b)
					var diff := out - c
					if diff.length_squared() < min_d * min_d:
						var n := diff.normalized() if diff.length_squared() > 1e-10 else Vector2(-(b - a).y, (b - a).x).normalized()
						out = c + n * min_d
						moved = true
			for c_idx in circle_centers.size():
				var diff := out - circle_centers[c_idx]
				var min_d := agent_r + circle_radii[c_idx] + EPS
				if diff.length_squared() < min_d * min_d:
					var n := diff.normalized() if diff.length_squared() > 1e-10 else Vector2.RIGHT
					out = circle_centers[c_idx] + n * min_d
					moved = true
			if not moved:
				break
		return out
