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
## Threading and synchronization policy:
## - `start_step_async()` executes the entire step on a WorkerThreadPool task reading only the current finished
##   arrays (`positions`, `velocities`, `headings`, ...) and writing exclusively into worker-private `_w_*`
##   buffers. Meanwhile the main thread reads `prev_positions`/`prev_headings` and `positions`/`headings` to draw
##   interpolated poses with zero data races.
## - When `finish_step_async()` runs on the main thread after `WorkerThreadPool.wait_for_task_completion`, the
##   three distinct position/heading buffers rotate in O(1) so `prev_*` holds step N-1, current holds step N, and
##   `_w_out_*` receives step N+1 on the next task.
## - External mutations (`add_agent`, `set_goal`, `set_preferred_speed`, `add_circle_obstacle`,
##   `add_segment_obstacle`, `set_handed_over`, `configure_clips`, `reset`, and synchronous `step`) **wait** for
##   any running worker step via `wait_for_step()` before mutating arrays, guaranteeing identical results to
##   direct synchronous stepping (`state_hash()` matches bit-for-bit).

## A walker slower than this (m/s) away from its goal for STALL_STEPS steps is stuck, as two queues pressing on
## each other round a corner in perfect balance are: it walks off to one side for DETOUR_STEPS, then turns back.
const STALL_SPEED := 0.15
const STALL_STEPS := 45
const DETOUR_STEPS := 45
const FLAG_ACTIVE := 1
const FLAG_HANDED_OVER := 2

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

var step_index := 0
var _rng := RandomNumberGenerator.new()
var _max_agent_radius := 0.3
var _task_id := -1

# Worker-private buffers (never read by the main thread while `_task_id != -1`).
var _w_tent_positions := PackedVector2Array()
var _w_sep_positions := PackedVector2Array()
var _w_out_positions := PackedVector2Array()
var _w_out_velocities := PackedVector2Array()
var _w_out_headings := PackedFloat32Array()
var _w_out_phases := PackedFloat32Array()
var _w_out_anim_speeds := PackedFloat32Array()
var _w_out_clips := PackedInt32Array()
var _w_out_next_clips := PackedInt32Array()
var _w_out_detours := PackedInt32Array()
var _w_out_blends := PackedFloat32Array()
var _w_bucket_head := PackedInt32Array()
var _w_bucket_mask := 0
var _w_agent_next := PackedInt32Array()
var _w_agent_cx := PackedInt32Array()
var _w_agent_cz := PackedInt32Array()
var _w_need_pass2 := PackedByteArray()
var _obs_bounds := Rect2()
var _has_obstacles := false


func _init(seed_value: int = 1) -> void:
	reset(seed_value)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_task_id)
		_task_id = -1


## Clears agents, obstacles and step counter, waiting for any running worker step first.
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


func add_segment_obstacle(start_xz: Vector2, end_xz: Vector2, radius: float = 0.0) -> void:
	wait_for_step()
	var r := maxf(radius, 0.0)
	segment_starts.append(start_xz)
	segment_ends.append(end_xz)
	segment_radii.append(r)
	var lo := Vector2(minf(start_xz.x, end_xz.x) - r, minf(start_xz.y, end_xz.y) - r)
	var hi := Vector2(maxf(start_xz.x, end_xz.x) + r, maxf(start_xz.y, end_xz.y) + r)
	_expand_obstacle_bounds(Rect2(lo, hi - lo))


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
	_ensure_buffers()
	_task_id = WorkerThreadPool.add_task(_run_step_worker)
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
	_ensure_buffers()
	_run_step_worker()
	_commit_step()


## SHA-256 hex digest of positions, velocities, headings and animation phases (waits for running step).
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
	return ctx.finish().hex_encode()


func _expand_obstacle_bounds(rect: Rect2) -> void:
	_obs_bounds = _obs_bounds.merge(rect) if _has_obstacles else rect
	_has_obstacles = true


func _ensure_buffers() -> void:
	if _w_tent_positions.size() != count:
		_w_tent_positions.resize(count)
		_w_sep_positions.resize(count)
		_w_out_positions.resize(count)
		_w_out_velocities.resize(count)
		_w_out_headings.resize(count)
		_w_out_phases.resize(count)
		_w_out_anim_speeds.resize(count)
		_w_out_clips.resize(count)
		_w_out_next_clips.resize(count)
		_w_out_detours.resize(count)
		_w_out_blends.resize(count)
		_w_agent_next.resize(count)
		_w_agent_cx.resize(count)
		_w_agent_cz.resize(count)
		_w_need_pass2.resize(count)
	var want := 1024
	while want < count * 4:
		want <<= 1
	if _w_bucket_head.size() != want:
		_w_bucket_head.resize(want)
		_w_bucket_mask = want - 1


## O(1) triple-buffer rotation on the main thread after the worker finishes.
func _commit_step() -> void:
	var recycled_p := prev_positions
	prev_positions = positions
	positions = _w_out_positions
	_w_out_positions = recycled_p

	var recycled_h := prev_headings
	prev_headings = headings
	headings = _w_out_headings
	_w_out_headings = recycled_h

	prev_heights = heights

	var tv := velocities
	velocities = _w_out_velocities
	_w_out_velocities = tv
	var tf := phases
	phases = _w_out_phases
	_w_out_phases = tf
	tf = anim_speeds
	anim_speeds = _w_out_anim_speeds
	_w_out_anim_speeds = tf
	tf = blends
	blends = _w_out_blends
	_w_out_blends = tf
	var ti := clips
	clips = _w_out_clips
	_w_out_clips = ti
	ti = next_clips
	next_clips = _w_out_next_clips
	_w_out_next_clips = ti
	ti = detours
	detours = _w_out_detours
	_w_out_detours = ti
	step_index += 1


## Pure worker body: reads only current finished state and writes exclusively into `_w_*` arrays.
func _run_step_worker() -> void:
	var dt := fixed_dt
	var inv_dt := 1.0 / dt
	var inv_cell := 1.0 / maxf(cell_size, 0.25)
	_build_hash(inv_cell)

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
	var head := _w_bucket_head
	var nxt := _w_agent_next
	var acx := _w_agent_cx
	var acz := _w_agent_cz
	var mask := _w_bucket_mask
	var nr := neighbor_radius
	var nr_sq := nr * nr
	var tau := ttc_horizon
	var inv_arr := 1.0 / maxf(arrival_radius, 0.05)
	var max_acc := max_accel
	var max_acc_sq := max_acc * max_acc
	var nbr_lim := max_acc * 1.3
	var nbr_lim_sq := nbr_lim * nbr_lim
	var has_obs := _has_obstacles
	var obs_lo_x := _obs_bounds.position.x - _max_agent_radius - 1.5
	var obs_hi_x := _obs_bounds.end.x + _max_agent_radius + 1.5
	var obs_lo_z := _obs_bounds.position.y - _max_agent_radius - 1.5
	var obs_hi_z := _obs_bounds.end.y + _max_agent_radius + 1.5

	# Phase A (Jacobi): goal seeking + predictive TTC avoidance + obstacle glide -> `_w_tent_positions`.
	for i in n_agents:
		var pi := pos[i]
		if (flg[i] & FLAG_ACTIVE) == 0 or (flg[i] & FLAG_HANDED_OVER) != 0:
			_w_tent_positions[i] = pi
			continue
		var px := pi.x
		var pz := pi.y
		var vi := vel[i]
		var vx := vi.x
		var vz := vi.y
		var ri := rad[i]
		var pref_speed := prefs[i]
		var g := gls[i]
		var gdx := g.x - px
		var gdz := g.y - pz
		var goal_dist := sqrt(gdx * gdx + gdz * gdz)
		var gx := gdx / goal_dist if goal_dist > 1e-5 else 0.0
		var gz := gdz / goal_dist if goal_dist > 1e-5 else 0.0
		var des_s := pref_speed * clampf(goal_dist * inv_arr, 0.0, 1.0)
		if dets[i] > 0:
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
							var r_eff := r_sum + 0.10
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
								if gx * dx + gz * dz > 0.0:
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
												nsx += ex * (weight * 1.9)
												nsz += ez * (weight * 1.9)
												var gj := gls[j]
												if gx * vj.x + gz * vj.y < -0.2 or gx * (gj.x - pj.x) + gz * (gj.y - pj.y) <= 0.0:
													var rb := minf(weight * 1.15, 2.5)
													nsx += rx * rb
													nsz += rz * rb
								var comfort := r_sum + 0.52
								if d_sq < comfort * comfort:
									var d := sqrt(d_sq)
									var inv_d := -1.0 / maxf(d, 1e-5)
									var diff_c := comfort - d
									var push := diff_c * 3.4
									nsx += dx * inv_d * push
									nsz += dz * inv_d * push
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
		var ns_fwd := nsx * gx + nsz * gz
		var min_ns_fwd := -maxf(v_fwd * 4.5 + 1.0, 1.0)
		if ns_fwd < min_ns_fwd:
			var corr := min_ns_fwd - ns_fwd
			nsx += gx * corr
			nsz += gz * corr
		var goal_gain := 6.0 if v_fwd < 0.0 else 4.0
		var sx := (gx * des_s - vx) * goal_gain + nsx
		var sz := (gz * des_s - vz) * goal_gain + nsz
		if has_obs and px >= obs_lo_x and px <= obs_hi_x and pz >= obs_lo_z and pz <= obs_hi_z:
			var ost := _obstacle_steer(pi, ri, Vector2(gx, gz), Vector2(rx, rz))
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
		_w_tent_positions[i] = pt

	# Phase B (2 Jacobi separation passes): pass 1 marks nearby pairs symmetrically; pass 2 only re-runs them.
	var sep_reach := 2.0 * _max_agent_radius + 2.0 * max_speed * dt + 0.45
	_separate_pass_into(false, sep_reach, inv_cell, obs_lo_x, obs_hi_x, obs_lo_z, obs_hi_z)
	_separate_pass_into(true, sep_reach, inv_cell, obs_lo_x, obs_hi_x, obs_lo_z, obs_hi_z)

	# Commit realized velocity, heading, clip cross-fade and foot-locked animation phase into `_w_out_*`.
	for i in n_agents:
		if (flg[i] & FLAG_ACTIVE) == 0 or (flg[i] & FLAG_HANDED_OVER) != 0:
			_w_out_positions[i] = pos[i]
			_w_out_velocities[i] = vel[i]
			_w_out_headings[i] = hdgs[i]
			_w_out_phases[i] = phs[i]
			_w_out_anim_speeds[i] = asps[i]
			_w_out_clips[i] = clps[i]
			_w_out_next_clips[i] = nclps[i]
			_w_out_detours[i] = dets[i]
			_w_out_blends[i] = blnds[i]
			continue
		var v_real := (_w_out_positions[i] - pos[i]) * inv_dt
		var ground_speed := v_real.length()
		var speed_lim := maxf(max_speed, prefs[i])
		var v_store := v_real * (speed_lim / ground_speed) if ground_speed > speed_lim else v_real
		_w_out_velocities[i] = v_store
		var det := dets[i]
		if det > 0:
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
		_w_out_detours[i] = det
		var h_old := hdgs[i]
		_w_out_headings[i] = wrapf(h_old + clampf(wrapf(atan2(v_real.x, v_real.y) - h_old, -PI, PI), -turn_rate * dt, turn_rate * dt), -PI, PI) if ground_speed > 0.05 else h_old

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
		_w_out_clips[i] = cur_c
		_w_out_next_clips[i] = dst_c
		_w_out_blends[i] = bl
		var c_idx := clampi(dst_c if (bl > 0.5 and dst_c < clip_durations.size()) else cur_c, 0, maxi(clip_durations.size() - 1, 0))
		var stride := clip_stride_speeds[c_idx] if c_idx < clip_stride_speeds.size() else 0.0
		var dur := clip_durations[c_idx] if c_idx < clip_durations.size() else 1.0
		var play_speed := ground_speed / stride if stride > 1e-5 else 1.0
		var p_adv := phs[i] + dt * play_speed / maxf(dur, 1e-4)
		var loops := (clip_loops[c_idx] != 0) if c_idx < clip_loops.size() else true
		_w_out_phases[i] = fposmod(p_adv, 1.0) if loops else clampf(p_adv, 0.0, 1.0)
		_w_out_anim_speeds[i] = play_speed


func _separate_pass_into(pass_two: bool, sep_reach: float, inv_cell: float,
		obs_lo_x: float, obs_hi_x: float, obs_lo_z: float, obs_hi_z: float) -> void:
	const CUSHION := 0.015
	const DIRTY_PAD := 0.45
	var src := _w_sep_positions if pass_two else _w_tent_positions
	var pos := positions
	var rad := radii
	var flg := flags
	var seeds := agent_seeds
	var head := _w_bucket_head
	var nxt := _w_agent_next
	var acx := _w_agent_cx
	var acz := _w_agent_cz
	var mask := _w_bucket_mask
	var has_obs := _has_obstacles
	for i in count:
		var pi_old := pos[i]
		if (flg[i] & FLAG_ACTIVE) == 0 or (flg[i] & FLAG_HANDED_OVER) != 0:
			if pass_two:
				_w_out_positions[i] = pi_old
			else:
				_w_sep_positions[i] = pi_old
				_w_need_pass2[i] = 0
			continue
		if pass_two and _w_need_pass2[i] == 0:
			_w_out_positions[i] = src[i]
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
			_w_need_pass2[i] = near_any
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
			_w_out_positions[i] = out
		else:
			_w_sep_positions[i] = out


func _build_hash(inv_cell: float) -> void:
	_w_bucket_head.fill(-1)
	for i in count:
		if (flags[i] & FLAG_ACTIVE) == 0:
			continue
		var p := positions[i]
		var cx := floori(p.x * inv_cell)
		var cz := floori(p.y * inv_cell)
		_w_agent_cx[i] = cx
		_w_agent_cz[i] = cz
		var b := ((cx * 73856093) ^ (cz * 19349663)) & _w_bucket_mask
		_w_agent_next[i] = _w_bucket_head[b]
		_w_bucket_head[b] = i


static func _tie_dir(seed_a: int, seed_b: int) -> Vector2:
	var angle := float((seed_a ^ seed_b) & 1023) * (TAU / 1024.0)
	return Vector2(cos(angle), sin(angle)) * (1.0 if seed_a >= seed_b else -1.0)


static func _closest_on_segment(p: Vector2, a: Vector2, b: Vector2) -> Vector2:
	var ab := b - a
	var len_sq := ab.length_squared()
	return a if len_sq <= 1e-10 else a + ab * clampf((p - a).dot(ab) / len_sq, 0.0, 1.0)


func _obstacle_steer(pi: Vector2, ri: float, goal_dir: Vector2, right_pref: Vector2) -> Vector2:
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
	for s_idx in segment_starts.size():
		var sa := segment_starts[s_idx]
		var sb := segment_ends[s_idx]
		var lim := reach + segment_radii[s_idx]
		if pi.x < minf(sa.x, sb.x) - lim or pi.x > maxf(sa.x, sb.x) + lim or pi.y < minf(sa.y, sb.y) - lim or pi.y > maxf(sa.y, sb.y) + lim:
			continue
		var diff := pi - _closest_on_segment(pi, sa, sb)
		var d_sq := diff.length_squared()
		if d_sq < lim * lim:
			var d := sqrt(d_sq)
			var n := diff / d if d > 1e-5 else Vector2(0.0, 1.0)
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
				var en := old_p - _closest_on_segment(old_p, a, b)
				var side := en.normalized() if en.length_squared() > 1e-10 else Vector2(-(b - a).y, (b - a).x).normalized()
				out = _closest_on_segment(out, a, b) + side * min_d
				moved = true
			else:
				var c := _closest_on_segment(out, a, b)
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
