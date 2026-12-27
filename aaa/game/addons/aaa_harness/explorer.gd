extends Node
## Exploratory QA bot (T12): drives a player through real Godot inputs to visit unexplored areas of a level
## and reports falls out of the world, stuck spots, floor holes, and engine/script errors, each with a
## reproducible `--spot`.
##
## Design constraints:
## - Free when unused: not an autoload; disables `_process` and `_physics_process` until `begin()` is called,
##   and allocates its grid buffers only when started.
## - Zero per-frame heap allocation: flat `PackedByteArray` / `PackedInt32Array` / `PackedFloat32Array` grid,
##   generation-stamped BFS frontier planner, single reused `PhysicsRayQueryParameters3D`, and a 4-slot ring
##   of `InputEventMouseMotion` objects.
## - Deterministic: seeded `RandomNumberGenerator` and canonical grid index ordering; same seed gives the same
##   exploration path and fault list on fixed-step physics.
## - Game-agnostic: interacts only through the `aaa_player` contract (`place`) and standard input actions
##   (`move_forward`, `move_back`, `move_left`, `move_right`, `sprint`, `jump`, mouse motion).

signal finished(result: Dictionary)

const CELL_UNKNOWN := 0
const CELL_OPEN := 1
const CELL_VISITED := 2
const CELL_BLOCKED := 3
const CELL_HAZARD := 4

const STATE_EXPLORE := 0
const STATE_ESCAPE := 1
const STATE_RECOVER := 2

const TURN_PIXELS_PER_DEGREE := 6.0
const MAX_TURN_PIXELS := 180.0
const STUCK_TRIGGER_SECONDS := 1.1
const ESCAPE_PHASE_SECONDS := 0.65
const ESCAPE_PHASES := 5
const ESCAPE_DISTANCE_M := 0.85
const DEDUP_RADIUS_M := 2.2
const ERROR_DEDUP_RADIUS_M := 2.5
const MAX_EDGE_FAILS := 2
const SAFE_RING_SIZE := 8
const TRAIL_CAP := 16384
const TIMING_CAP := 4096

## Game time limit in seconds (default 600 s = 10 minutes).
var max_seconds := 600.0
## Deterministic PRNG seed for frontier tie-breaking.
var explore_seed := 0
## Coverage grid cell size in metres.
var cell_size := 1.5
## Coverage grid cells per side (128 * 1.5 m = 192 m square centered on spawn).
var grid_size := 128
## Metres below the lowest confirmed safe floor that counts as falling out of the world.
var fall_depth := 6.0
## Sheer floor drop in metres that counts as a floor hole / pit.
var hole_drop_min := 1.8
## When true, stops as soon as no reachable open frontier cells remain.
var stop_when_explored := false
## Optional ` --scene res://...` suffix for each fault's `reproduce` CLI command.
var scene_flag := ""
## Optional absolute PNG path where `_finish()` writes the headless top-down coverage map.
var coverage_map_path := ""

var _active := false
var _finished_emitted := false
var _harness: Node
var _player: Node3D
var _error_log: RefCounted
var _rng := RandomNumberGenerator.new()

var _origin_x := 0.0
var _origin_z := 0.0
var _half_grid := 64
var _cell_count := 0
var _cells := PackedByteArray()
var _blocked_edges := PackedByteArray()
var _edge_fails := PackedByteArray()
var _cell_visits := PackedInt32Array()
var _bfs_queue := PackedInt32Array()
var _bfs_parent := PackedInt32Array()
var _bfs_stamp := PackedInt32Array()
var _bfs_gen := 0
var _path := PackedInt32Array()
var _path_len := 0
var _path_pos := 0

var _trail_x := PackedFloat32Array()
var _trail_z := PackedFloat32Array()
var _trail_len := 0
var _last_trail_x := 0.0
var _last_trail_z := 0.0

var _safe_pos := PackedVector3Array()
var _safe_yaw := PackedFloat32Array()
var _safe_head := 0
var _safe_count := 0
var _spawn_pos := Vector3.ZERO
var _spawn_yaw := 0.0
var _last_floor_y := 0.0
var _min_safe_floor_y := 0.0
var _elev_anchor := Vector3.ZERO

var _turn_events: Array[InputEventMouseMotion] = []
var _turn_slot := 0
var _frame_at_send := -1
var _ray_query: PhysicsRayQueryParameters3D

var _state := STATE_EXPLORE
var _elapsed := 0.0
var _tick_count := 0
var _recover_ticks := 0
var _seen_errors := 0
var _seen_error_entries := 0
var _error_overflow_reported := false
var _last_bfs_tail := 0
var _replan_cooldown := 0.0

var _on_floor_prev := true
var _air_time := 0.0
var _air_entry_pos := Vector3.ZERO
var _air_entry_yaw := 0.0
var _air_entry_locked := false

var _progress_pos := Vector3.ZERO
var _progress_time := 0.0
var _escape_origin := Vector3.ZERO
var _escape_origin_yaw := 0.0
var _escape_time := 0.0
var _escape_phase := -1
var _jump_release_next := false
var _last_from_cell := -1
var _last_to_dir := -1
var _visited_count := 0
var _frontier_resets := 0
var _left_area_count := 0
var _left_neg_x := 0
var _left_pos_x := 0
var _left_neg_z := 0
var _left_pos_z := 0

var _faults: Array[Dictionary] = []

var _step_us := PackedInt32Array()
var _step_samples := 0
var _step_total_us := 0
var _step_max_us := 0
var _mem_start_bytes := 0
var _mem_peak_bytes := 0

const _DIR_DX: PackedInt32Array = [1, -1, 0, 0]
const _DIR_DZ: PackedInt32Array = [0, 0, 1, -1]
const _DIR_OPP: PackedInt32Array = [1, 0, 3, 2]


func _init() -> void:
	set_process(false)
	set_physics_process(false)


func _ready() -> void:
	if not _active:
		set_process(false)
		set_physics_process(false)


## Starts exploration on `player` (must obey the `aaa_player` contract). Pass `error_log` (an `ErrorLog`
## instance from `error_log.gd`) to capture script and engine errors with the spot where they fired.
func begin(harness: Node, player: Node3D, error_log: RefCounted = null) -> void:
	_harness = harness
	_player = player
	_error_log = error_log
	_rng.seed = explore_seed
	_finished_emitted = false
	if _player == null or not is_instance_valid(_player):
		_finish("player_freed")
		return
	_allocate_buffers()
	_reset_state()
	_active = true
	set_physics_process(true)


func _allocate_buffers() -> void:
	_mem_start_bytes = OS.get_static_memory_usage()
	_half_grid = grid_size >> 1
	_cell_count = grid_size * grid_size
	_cells.resize(_cell_count)
	_cells.fill(CELL_UNKNOWN)
	_blocked_edges.resize(_cell_count)
	_blocked_edges.fill(0)
	_edge_fails.resize(_cell_count * 4)
	_edge_fails.fill(0)
	_cell_visits.resize(_cell_count)
	_cell_visits.fill(0)
	_bfs_queue.resize(_cell_count)
	_bfs_parent.resize(_cell_count)
	_bfs_stamp.resize(_cell_count)
	_bfs_stamp.fill(0)
	_bfs_gen = 0
	_path.resize(mini(_cell_count, 4096))
	_trail_x.resize(TRAIL_CAP)
	_trail_z.resize(TRAIL_CAP)
	_safe_pos.resize(SAFE_RING_SIZE)
	_safe_yaw.resize(SAFE_RING_SIZE)
	_step_us.resize(TIMING_CAP)
	_step_us.fill(0)
	_turn_events.clear()
	for _i in 4:
		_turn_events.append(InputEventMouseMotion.new())
	_ray_query = PhysicsRayQueryParameters3D.new()
	_ray_query.collide_with_areas = false
	_ray_query.collide_with_bodies = true
	if _player is CollisionObject3D:
		var excluded: Array[RID] = [(_player as CollisionObject3D).get_rid()]
		_ray_query.exclude = excluded
	_mem_peak_bytes = OS.get_static_memory_usage()


func _reset_state() -> void:
	var pos := _player.global_position
	_origin_x = pos.x
	_origin_z = pos.z
	_spawn_pos = pos
	_spawn_yaw = _player.global_rotation_degrees.y
	_last_floor_y = pos.y
	_min_safe_floor_y = pos.y
	_elev_anchor = pos
	_safe_pos[0] = pos
	_safe_yaw[0] = _spawn_yaw
	_safe_head = 0
	_safe_count = 1
	_trail_x[0] = pos.x
	_trail_z[0] = pos.z
	_trail_len = 1
	_last_trail_x = pos.x
	_last_trail_z = pos.z
	_state = STATE_EXPLORE
	_elapsed = 0.0
	_tick_count = 0
	_recover_ticks = 0
	_seen_errors = _current_error_count()
	_seen_error_entries = _current_error_entry_count()
	_error_overflow_reported = false
	_last_bfs_tail = 0
	_replan_cooldown = 0.0
	_on_floor_prev = true
	_air_time = 0.0
	_air_entry_pos = pos
	_air_entry_yaw = _spawn_yaw
	_air_entry_locked = false
	_progress_pos = pos
	_progress_time = 0.0
	_escape_phase = -1
	_jump_release_next = false
	_path_len = 0
	_path_pos = 0
	_last_from_cell = -1
	_last_to_dir = -1
	_visited_count = 0
	_frontier_resets = 0
	_left_area_count = 0
	_left_neg_x = 0
	_left_pos_x = 0
	_left_neg_z = 0
	_left_pos_z = 0
	_faults.clear()
	_step_samples = 0
	_step_total_us = 0
	_step_max_us = 0
	_frame_at_send = -1


func _physics_process(delta: float) -> void:
	if not _active or get_tree().paused:
		return
	if _player == null or not is_instance_valid(_player):
		_finish("player_freed")
		return
	var t0 := Time.get_ticks_usec()
	_step(delta)
	if not is_instance_valid(self) or not _active:
		return
	var dt_us := Time.get_ticks_usec() - t0
	var timing_cap := _step_us.size()
	if timing_cap > 0:
		_step_us[_step_samples % timing_cap] = dt_us
	_step_samples += 1
	_step_total_us += dt_us
	if dt_us > _step_max_us:
		_step_max_us = dt_us
	if _elapsed >= max_seconds and _active:
		_finish("time_limit")


func _step(delta: float) -> void:
	_elapsed += delta
	_tick_count += 1
	if _jump_release_next:
		_release(&"jump")
		_jump_release_next = false

	var pos := _player.global_position
	var on_floor := _is_player_on_floor()
	var vel_y := _player_vel_y()
	var space := _player.get_world_3d().direct_space_state
	var was_on_floor := _on_floor_prev

	_check_errors(pos)

	if _state == STATE_RECOVER:
		_recover_ticks -= 1
		if _recover_ticks <= 0:
			_state = STATE_EXPLORE
			_progress_pos = pos
			_progress_time = 0.0
		_on_floor_prev = on_floor
		return

	# Track leaving floor so fall/pit reports carry the exact entry rim spot.
	if was_on_floor and not on_floor:
		_air_time = 0.0
		_air_entry_pos = pos
		_air_entry_yaw = _player.global_rotation_degrees.y
		_air_entry_locked = false
	elif not on_floor:
		_air_time += delta
		if not _air_entry_locked and _air_time >= 0.08:
			var vel := _player_velocity()
			var hvel := Vector2(vel.x, vel.z)
			var entry_yaw := _air_entry_yaw
			if hvel.length_squared() > 0.09:
				entry_yaw = rad_to_deg(atan2(-hvel.x, -hvel.y))
			_air_entry_pos = Vector3(pos.x, _air_entry_pos.y + 0.1, pos.z)
			_air_entry_yaw = entry_yaw
			_air_entry_locked = true
	_on_floor_prev = on_floor

	# 1. Fall out of the world detection.
	if not on_floor and pos.y < _min_safe_floor_y - fall_depth and vel_y < -3.0:
		var fault_at := Vector3(_air_entry_pos.x, _min_safe_floor_y, _air_entry_pos.z)
		_record_fault("fall_out_of_world", _air_entry_pos, _air_entry_yaw, fault_at,
				"fell %.1f m below safe floor (y=%.2f)" % [_min_safe_floor_y - pos.y, pos.y])
		_mark_unvisited_hazard(_air_entry_pos.x, _air_entry_pos.z)
		_mark_current_target_hazard()
		_recover_from(fault_at)
		return

	# 2. Dropped into a sunken floor hole / pit (any sheer drop >= hole_drop_min landing on a floor, even below fall_depth).
	if on_floor and not was_on_floor and (_air_entry_pos.y - pos.y) >= hole_drop_min:
		var drop := _air_entry_pos.y - pos.y
		var fault_at := Vector3(pos.x, _air_entry_pos.y, pos.z)
		_record_fault("hole", _air_entry_pos, _air_entry_yaw, fault_at,
				"dropped %.2f m into floor pit" % drop)
		_mark_unvisited_hazard(pos.x, pos.z)
		_mark_current_target_hazard()
		_recover_from(fault_at)
		return

	# Record breadcrumb trail every ~0.5 m.
	var tdx := pos.x - _last_trail_x
	var tdz := pos.z - _last_trail_z
	if _trail_len < TRAIL_CAP and (tdx * tdx + tdz * tdz) >= 0.25:
		_trail_x[_trail_len] = pos.x
		_trail_z[_trail_len] = pos.z
		_trail_len += 1
		_last_trail_x = pos.x
		_last_trail_z = pos.z

	if _state == STATE_ESCAPE:
		_step_escape(delta, pos)
		return

	# Guard against positions outside the visit grid (e.g., player pushed off the map): count as "left the area"
	# and steer back toward the grid origin without indexing past any PackedArray.
	var cur_cell := _world_to_cell(pos.x, pos.z)
	if cur_cell < 0:
		_record_left_area(pos.x, pos.z)
		_path_len = 0
		_path_pos = 0
		var home := Vector3(_origin_x, pos.y, _origin_z)
		var back_err := _turn_towards(home)
		if absf(back_err) < 45.0:
			_press(&"move_forward")
			_release(&"sprint")
		else:
			_release(&"move_forward")
			_release(&"sprint")
		return

	# Update continuous floor elevation (ramps, stairs, upper floors) without accepting sudden trap drops.
	if on_floor:
		var step_diff := absf(pos.y - _last_floor_y)
		if (was_on_floor and step_diff <= 0.6) or step_diff <= 0.55:
			_last_floor_y = pos.y
			_min_safe_floor_y = minf(_min_safe_floor_y, pos.y)
			_elev_anchor = pos
			_maybe_push_safe(pos)
		else:
			var ed := Vector2(pos.x - _elev_anchor.x, pos.z - _elev_anchor.z).length()
			if ed >= 2.0:
				_last_floor_y = pos.y
				_min_safe_floor_y = minf(_min_safe_floor_y, pos.y)
				_elev_anchor = pos
				_maybe_push_safe(pos)

		var elev_diff := absf(pos.y - _last_floor_y)
		# Mark current cell visited once near its centre and discover unobstructed neighbours.
		if elev_diff <= 0.55:
			var cx := cur_cell % grid_size
			var cz := _cell_z(cur_cell)
			var wx := _cell_world_x(cx)
			var wz := _cell_world_z(cz)
			var dc2 := (pos.x - wx) * (pos.x - wx) + (pos.z - wz) * (pos.z - wz)
			var visit_r := cell_size * 0.34
			if dc2 <= visit_r * visit_r:
				_visit_cell(cur_cell, cx, cz, pos, space)

		# 3. Forward floor-hole probe on solid floor (every tick so narrow seams are never stepped over).
		if elev_diff <= 0.75:
			_probe_hole_ahead(pos, space)

	# 4. Path following & frontier selection.
	if _path_pos >= _path_len:
		if _replan_cooldown > 0.0:
			_replan_cooldown -= delta
			_release_movement()
			return
		if not _plan_next_frontier(pos, space):
			if stop_when_explored:
				_finish("explored")
				return
			if not _reset_exhausted_frontier(pos) or not _plan_next_frontier(pos, space):
				_replan_cooldown = 0.5
				_release_movement()
				return

	# Advance along planned grid waypoints (tight arrive radius avoids cutting corners into adjacent pits/voids).
	while _path_pos < _path_len:
		var widx := _path[_path_pos]
		var wx := _cell_world_x(widx % grid_size)
		var wz := _cell_world_z(_cell_z(widx))
		var dist := Vector2(wx - pos.x, wz - pos.z).length()
		var arrive_r := cell_size * (0.24 if _path_pos == _path_len - 1 else 0.28)
		if dist <= arrive_r:
			_path_pos += 1
			if _path_pos < _path_len:
				_update_current_edge(pos)
		else:
			break

	if _path_pos >= _path_len:
		# On confirmed safe visited cells, replan immediately without braking to zero between cells.
		# On unvisited cells (e.g. stepping over a stuck pocket), release movement so the player settles in.
		if _cells[cur_cell] == CELL_VISITED and _plan_next_frontier(pos, space):
			pass
		else:
			_release_movement()
			return

	var target_idx := _path[_path_pos]
	var target_world := Vector3(_cell_world_x(target_idx % grid_size), pos.y, _cell_world_z(_cell_z(target_idx)))
	var yaw_err := _turn_towards(target_world)
	if absf(yaw_err) < 35.0:
		_press(&"move_forward")
		if absf(yaw_err) < 15.0 and _path_pos < _path_len - 1:
			_press(&"sprint")
		else:
			_release(&"sprint")
		# Track progress for stuck detection.
		var moved := Vector2(pos.x - _progress_pos.x, pos.z - _progress_pos.z).length()
		if moved >= 0.25:
			_progress_pos = pos
			_progress_time = 0.0
		else:
			_progress_time += delta
			if _progress_time >= STUCK_TRIGGER_SECONDS:
				_begin_escape(pos)
	else:
		_release(&"move_forward")
		_release(&"sprint")


## Probes the floor directly ahead for sunken pits (`>= hole_drop_min` m) or narrow void seams/cracks.
## Marks only verified pit cells as `CELL_HAZARD` and aborts the current path only if its next waypoint enters
## that pit, so turning away from a known pit never paints safe neighbours as hazards.
func _probe_hole_ahead(pos: Vector3, space: PhysicsDirectSpaceState3D) -> void:
	var basis := _player.global_basis
	var fwd := Vector3(-basis.z.x, 0.0, -basis.z.z)
	if fwd.length_squared() < 1e-6:
		return
	fwd = fwd.normalized()
	var right := Vector3(-fwd.z, 0.0, fwd.x)

	# Never probe through a solid wall or railing at waist height.
	var waist_from := Vector3(pos.x, pos.y + 0.9, pos.z)
	if _ray_hits(space, waist_from, waist_from + fwd * 0.65):
		return

	var p1 := pos + fwd * 0.45
	var r1 := _ray_down(space, p1, pos.y + 0.65, pos.y - fall_depth - 2.0)
	var yaw := _player.global_rotation_degrees.y

	if not r1.is_empty():
		var hit_y := (r1["position"] as Vector3).y
		var drop := pos.y - hit_y
		if drop >= hole_drop_min:
			var p2 := pos + fwd * 0.53
			var r2 := _ray_down(space, p2, pos.y + 0.65, pos.y - fall_depth - 2.0)
			if not r2.is_empty() and (pos.y - (r2["position"] as Vector3).y) >= hole_drop_min:
				var pit_spot := Vector3(p1.x, pos.y, p1.z)
				_record_fault("hole", pos, yaw, pit_spot,
						"sunken floor pit %.2f m deep" % drop)
				var cur_cell := _world_to_cell(pos.x, pos.z)
				var pit_cell := -1
				var ahead := pos + fwd * 0.90
				var r_ahead := _ray_down(space, ahead, pos.y + 0.65, pos.y - fall_depth - 2.0)
				if not r_ahead.is_empty() and (pos.y - (r_ahead["position"] as Vector3).y) >= hole_drop_min:
					pit_cell = _world_to_cell(ahead.x, ahead.z)
				else:
					pit_cell = _world_to_cell(p2.x, p2.z)
				if pit_cell >= 0 and pit_cell < _cell_count and pit_cell != cur_cell and _cells[pit_cell] != CELL_VISITED:
					_cells[pit_cell] = CELL_HAZARD
				if _path_pos < _path_len and _path[_path_pos] == pit_cell:
					_path_len = 0
					_path_pos = 0
					_release_movement()
		return

	# First ray missed completely (void): confirm at +8 cm to rule out zero-width tile seams.
	var p2 := pos + fwd * 0.53
	if not _ray_down(space, p2, pos.y + 0.65, pos.y - fall_depth - 2.0).is_empty():
		return

	# Narrow void crack/seam vs wide open drop (or diagonal corner graze of a wide void):
	# require solid floor across the full width of the far rim (centre + both sides), OR both sides of the gap.
	var far_solid := false
	if not _ray_hits(space, waist_from, waist_from + fwd * 1.00):
		var p_far := pos + fwd * 0.95
		if _floor_near(space, p_far, pos.y) and _floor_near(space, p_far - right * 0.45, pos.y) \
				and _floor_near(space, p_far + right * 0.45, pos.y):
			far_solid = true
	var sides_solid := false
	if not far_solid:
		sides_solid = _floor_near(space, p1 - right * 0.45, pos.y) and _floor_near(space, p1 + right * 0.45, pos.y)

	if far_solid or sides_solid:
		_record_fault("hole", pos, yaw, Vector3(p1.x, pos.y, p1.z),
				"floor void gap / missing collider seam")


func _floor_near(space: PhysicsDirectSpaceState3D, at: Vector3, ref_y: float) -> bool:
	var hit := _ray_down(space, at, ref_y + 0.65, ref_y - 1.0)
	return not hit.is_empty() and absf((hit["position"] as Vector3).y - ref_y) < 0.6


func _begin_escape(pos: Vector3) -> void:
	_release_movement()
	_state = STATE_ESCAPE
	_escape_origin = pos
	_escape_origin_yaw = _player.global_rotation_degrees.y
	_escape_time = 0.0
	_escape_phase = -1


func _step_escape(delta: float, pos: Vector3) -> void:
	_escape_time += delta
	var dist := Vector2(pos.x - _escape_origin.x, pos.z - _escape_origin.z).length()
	if dist >= ESCAPE_DISTANCE_M and absf(pos.y - _escape_origin.y) < 1.5:
		_release_movement()
		_record_edge_fail()
		_path_len = 0
		_path_pos = 0
		_progress_pos = pos
		_progress_time = 0.0
		_state = STATE_EXPLORE
		return

	var phase := int(_escape_time / ESCAPE_PHASE_SECONDS)
	if phase >= ESCAPE_PHASES:
		_release_movement()
		_record_fault("stuck", _escape_origin, _escape_origin_yaw, _escape_origin,
				"trapped within %.2f m after %.1f s of movement and jump inputs" % [dist, _escape_time])
		_mark_hazard_at(_escape_origin.x, _escape_origin.z)
		_mark_current_target_hazard()
		_recover_from(_escape_origin)
		return

	if phase != _escape_phase:
		_release_movement()
		_escape_phase = phase
		match phase:
			0:
				_press(&"move_back")
			1:
				_press(&"move_back")
				_press(&"move_left")
				_tap_jump()
			2:
				_press(&"move_back")
				_press(&"move_right")
				_tap_jump()
			3:
				_press(&"move_forward")
				_tap_jump()
			4:
				_press(&"move_forward")
				_tap_jump()

	if phase == 3:
		_turn_to_yaw(_escape_origin_yaw + 90.0)
	elif phase == 4:
		_turn_to_yaw(_escape_origin_yaw + 180.0)


func _tap_jump() -> void:
	if InputMap.has_action(&"jump"):
		Input.action_press(&"jump")
		_jump_release_next = true


func _press(action: StringName) -> void:
	if InputMap.has_action(action):
		Input.action_press(action)


func _release(action: StringName) -> void:
	if InputMap.has_action(action):
		Input.action_release(action)


func _visit_cell(cidx: int, cx: int, cz: int, pos: Vector3, space: PhysicsDirectSpaceState3D) -> void:
	if cidx < 0 or cidx >= _cell_count or cx < 0 or cx >= grid_size or cz < 0 or cz >= grid_size:
		return
	_cell_visits[cidx] += 1
	if _cells[cidx] == CELL_VISITED or _cells[cidx] == CELL_HAZARD:
		return
	_cells[cidx] = CELL_VISITED
	_visited_count += 1
	var ray_y := pos.y + 1.15
	var cell_x := _cell_world_x(cx)
	var cell_z := _cell_world_z(cz)
	for d in 4:
		var nx := cx + _DIR_DX[d]
		var nz := cz + _DIR_DZ[d]
		if nx < 0 or nx >= grid_size or nz < 0 or nz >= grid_size:
			_blocked_edges[cidx] = _blocked_edges[cidx] | (1 << d)
			continue
		var nidx := nz * grid_size + nx
		var to_x := _cell_world_x(nx)
		var to_z := _cell_world_z(nz)
		# Check centre and +/- 0.28 m capsule-shoulder rays from cell centre to neighbour centre so
		# doorways/jambs narrower than the player capsule are blocked immediately rather than snagged.
		var perp_x := float(-_DIR_DZ[d]) * 0.28
		var perp_z := float(_DIR_DX[d]) * 0.28
		var blocked := (
			_ray_hits(space, Vector3(cell_x, ray_y, cell_z), Vector3(to_x, ray_y, to_z))
			or _ray_hits(space, Vector3(cell_x + perp_x, ray_y, cell_z + perp_z), Vector3(to_x + perp_x, ray_y, to_z + perp_z))
			or _ray_hits(space, Vector3(cell_x - perp_x, ray_y, cell_z - perp_z), Vector3(to_x - perp_x, ray_y, to_z - perp_z))
		)
		if blocked:
			_blocked_edges[cidx] = _blocked_edges[cidx] | (1 << d)
			_blocked_edges[nidx] = _blocked_edges[nidx] | (1 << _DIR_OPP[d])
		elif _cells[nidx] == CELL_UNKNOWN:
			_cells[nidx] = CELL_OPEN


func _plan_next_frontier(pos: Vector3, space: PhysicsDirectSpaceState3D) -> bool:
	var start := _world_to_cell(pos.x, pos.z)
	if start < 0:
		_last_bfs_tail = 0
		return false
	if _cells[start] == CELL_UNKNOWN or _cells[start] == CELL_OPEN:
		if absf(pos.y - _last_floor_y) <= 0.55:
			_visit_cell(start, start % grid_size, _cell_z(start), pos, space)

	_bfs_gen += 1
	var gen := _bfs_gen
	var head := 0
	var tail := 0
	_bfs_queue[tail] = start
	_bfs_parent[start] = -1
	_bfs_stamp[start] = gen
	tail += 1

	var dir_offset := _rng.randi() & 3
	var found := -1
	while head < tail:
		var cur := _bfs_queue[head]
		head += 1
		if cur != start and _cells[cur] == CELL_OPEN:
			found = cur
			break
		if cur != start and _cells[cur] != CELL_VISITED:
			continue
		var cx := cur % grid_size
		var cz := _cell_z(cur)
		var edges := _blocked_edges[cur]
		for k in 4:
			var d := (k + dir_offset) & 3
			if (edges & (1 << d)) != 0:
				continue
			var nx := cx + _DIR_DX[d]
			var nz := cz + _DIR_DZ[d]
			if nx < 0 or nx >= grid_size or nz < 0 or nz >= grid_size:
				continue
			var nidx := nz * grid_size + nx
			if _bfs_stamp[nidx] == gen:
				continue
			var st := _cells[nidx]
			if st == CELL_BLOCKED or st == CELL_HAZARD or st == CELL_UNKNOWN:
				continue
			_bfs_stamp[nidx] = gen
			_bfs_parent[nidx] = cur
			_bfs_queue[tail] = nidx
			tail += 1

	_last_bfs_tail = tail
	if found < 0:
		_path_len = 0
		_path_pos = 0
		return false

	# Reconstruct path into pre-allocated `_path` (in forward order, excluding `start`).
	var count := 0
	var node := found
	while node != start and node >= 0 and count < _path.size():
		_path[count] = node
		count += 1
		node = _bfs_parent[node]
	for i in count >> 1:
		var tmp := _path[i]
		_path[i] = _path[count - 1 - i]
		_path[count - 1 - i] = tmp
	_path_len = count
	_path_pos = 0
	_update_current_edge(pos)
	return _path_len > 0


## Picks the least-visited cell that was actually reached in the last BFS (`_bfs_queue[1 .. _last_bfs_tail - 1]`),
## keeping patrol O(reachable) instead of scanning all 16,384 cells or picking unreachable cells.
func _reset_exhausted_frontier(pos: Vector3) -> bool:
	_frontier_resets += 1
	var cur := _world_to_cell(pos.x, pos.z)
	var best := -1
	var best_visits := 1 << 30
	for i in range(1, _last_bfs_tail):
		var idx := _bfs_queue[i]
		if _cells[idx] == CELL_VISITED and idx != cur and _cell_visits[idx] < best_visits:
			best_visits = _cell_visits[idx]
			best = idx
	if best >= 0:
		_cells[best] = CELL_OPEN
		return true
	return false


func _update_current_edge(pos: Vector3) -> void:
	_last_from_cell = _world_to_cell(pos.x, pos.z)
	_last_to_dir = -1
	if _last_from_cell < 0 or _path_pos >= _path_len:
		return
	var next := _path[_path_pos]
	var dx := (next % grid_size) - (_last_from_cell % grid_size)
	var dz := _cell_z(next) - _cell_z(_last_from_cell)
	for d in 4:
		if _DIR_DX[d] == dx and _DIR_DZ[d] == dz:
			_last_to_dir = d
			return


func _record_edge_fail() -> void:
	if _last_from_cell < 0 or _last_from_cell >= _cell_count or _last_to_dir < 0 or _last_to_dir >= 4:
		return
	var slot := _last_from_cell * 4 + _last_to_dir
	_edge_fails[slot] = mini(_edge_fails[slot] + 1, 255)
	if _edge_fails[slot] >= MAX_EDGE_FAILS:
		_blocked_edges[_last_from_cell] = _blocked_edges[_last_from_cell] | (1 << _last_to_dir)
		var nx := (_last_from_cell % grid_size) + _DIR_DX[_last_to_dir]
		var nz := _cell_z(_last_from_cell) + _DIR_DZ[_last_to_dir]
		if nx >= 0 and nx < grid_size and nz >= 0 and nz < grid_size:
			var nidx := nz * grid_size + nx
			_blocked_edges[nidx] = _blocked_edges[nidx] | (1 << _DIR_OPP[_last_to_dir])


func _mark_hazard_at(wx: float, wz: float) -> void:
	var cidx := _world_to_cell(wx, wz)
	if cidx >= 0 and cidx < _cell_count:
		_cells[cidx] = CELL_HAZARD


func _mark_unvisited_hazard(wx: float, wz: float) -> void:
	var cidx := _world_to_cell(wx, wz)
	if cidx >= 0 and cidx < _cell_count and _cells[cidx] != CELL_VISITED:
		_cells[cidx] = CELL_HAZARD


func _mark_current_target_hazard() -> void:
	if _path_pos < _path_len:
		var tidx := _path[_path_pos]
		if tidx >= 0 and tidx < _cell_count and _cells[tidx] != CELL_VISITED:
			_cells[tidx] = CELL_HAZARD


func _maybe_push_safe(pos: Vector3) -> void:
	var cidx := _world_to_cell(pos.x, pos.z)
	if cidx < 0 or _cells[cidx] == CELL_HAZARD:
		return
	var cur := _safe_pos[_safe_head]
	if Vector2(pos.x - cur.x, pos.z - cur.z).length() < 1.5:
		return
	_safe_head = (_safe_head + 1) % SAFE_RING_SIZE
	_safe_pos[_safe_head] = pos
	_safe_yaw[_safe_head] = _player.global_rotation_degrees.y
	if _safe_count < SAFE_RING_SIZE:
		_safe_count += 1


func _recover_from(fault_at: Vector3) -> void:
	_release_movement()
	var best_pos := _spawn_pos
	var best_yaw := _spawn_yaw
	for k in _safe_count:
		var idx := (_safe_head - k + SAFE_RING_SIZE) % SAFE_RING_SIZE
		var candidate := _safe_pos[idx]
		if Vector2(candidate.x - fault_at.x, candidate.z - fault_at.z).length() >= 1.8:
			best_pos = candidate
			best_yaw = _safe_yaw[idx]
			break
	if _player.has_method(&"place"):
		_player.call(&"place", best_pos, best_yaw)
	else:
		_player.global_position = best_pos
	_air_time = 0.0
	_air_entry_pos = best_pos
	_air_entry_yaw = best_yaw
	_air_entry_locked = false
	_on_floor_prev = true
	_last_floor_y = best_pos.y
	_elev_anchor = best_pos
	_path_len = 0
	_path_pos = 0
	_progress_pos = best_pos
	_progress_time = 0.0
	_replan_cooldown = 0.0
	_state = STATE_RECOVER
	_recover_ticks = 3


func _check_errors(pos: Vector3) -> void:
	var now := _current_error_count()
	if now <= _seen_errors:
		return
	var snap: Dictionary = _error_log.call(&"snapshot")
	var errors: Array = snap.get("errors", [])
	var yaw := _player.global_rotation_degrees.y
	if _seen_error_entries < errors.size():
		for i in range(_seen_error_entries, errors.size()):
			var entry: Dictionary = errors[i]
			var msg := String(entry.get("message", "engine error"))
			_record_fault("error", pos, yaw, pos, msg)
		_seen_error_entries = errors.size()
	if now > errors.size() and not _error_overflow_reported:
		_error_overflow_reported = true
		_record_fault("error", pos, yaw, pos,
				"error log overflow (%d additional error(s) beyond log cap %d)" % [now - errors.size(), errors.size()])
	_seen_errors = now


func _current_error_count() -> int:
	if _error_log == null:
		return 0
	return int(_error_log.call(&"error_count"))


func _current_error_entry_count() -> int:
	if _error_log == null:
		return 0
	var snap: Dictionary = _error_log.call(&"snapshot")
	return (snap.get("errors", []) as Array).size()


func _record_fault(kind: String, spot_pos: Vector3, spot_yaw: float, fault_pos: Vector3, detail: String) -> void:
	for existing in _faults:
		if String(existing["kind"]) != kind:
			continue
		var fp: Array = existing["fault_position"]
		var d := Vector2(fault_pos.x - float(fp[0]), fault_pos.z - float(fp[2])).length()
		if kind == "error":
			if String(existing["detail"]) == detail and d < ERROR_DEDUP_RADIUS_M:
				return
		elif d < DEDUP_RADIUS_M:
			return
	var spot := _format_spot(spot_pos, spot_yaw, 0.0)
	var idx := _faults.size() + 1
	_faults.append({
		"id": "fault_%03d" % idx,
		"kind": kind,
		"spot": spot,
		"position": [snappedf(spot_pos.x, 0.001), snappedf(spot_pos.y, 0.001), snappedf(spot_pos.z, 0.001)],
		"fault_position": [snappedf(fault_pos.x, 0.001), snappedf(fault_pos.y, 0.001), snappedf(fault_pos.z, 0.001)],
		"time_s": snappedf(_elapsed, 0.01),
		"detail": detail,
		"reproduce": "aaa playtest%s --spot=%s" % [scene_flag, spot],
	})


func _turn_towards(world_target: Vector3) -> float:
	var forward := -_player.global_basis.z
	var wanted := world_target - _player.global_position
	var error := rad_to_deg(Vector2(forward.x, forward.z).angle_to(Vector2(wanted.x, wanted.z)))
	_send_turn_error(error)
	return error


func _turn_to_yaw(target_yaw_deg: float) -> void:
	var current := _player.global_rotation_degrees.y
	var diff := wrapf(current - target_yaw_deg, -180.0, 180.0)
	_send_turn_error(diff)


func _send_turn_error(error_deg: float) -> void:
	if Engine.get_process_frames() == _frame_at_send:
		return
	_frame_at_send = Engine.get_process_frames()
	var ev := _turn_events[_turn_slot]
	_turn_slot = (_turn_slot + 1) & 3
	var px := clampf(error_deg * TURN_PIXELS_PER_DEGREE, -MAX_TURN_PIXELS, MAX_TURN_PIXELS)
	ev.relative = Vector2(px, 0.0)
	ev.screen_relative = ev.relative
	Input.parse_input_event(ev)


func _ray_hits(space: PhysicsDirectSpaceState3D, from: Vector3, to: Vector3) -> bool:
	_ray_query.from = from
	_ray_query.to = to
	return not space.intersect_ray(_ray_query).is_empty()


func _ray_down(space: PhysicsDirectSpaceState3D, at: Vector3, top_y: float, bottom_y: float) -> Dictionary:
	_ray_query.from = Vector3(at.x, top_y, at.z)
	_ray_query.to = Vector3(at.x, bottom_y, at.z)
	return space.intersect_ray(_ray_query)


func _is_player_on_floor() -> bool:
	if _player is CharacterBody3D:
		return (_player as CharacterBody3D).is_on_floor()
	return true


func _player_vel_y() -> float:
	if _player is CharacterBody3D:
		return (_player as CharacterBody3D).velocity.y
	return 0.0


func _player_velocity() -> Vector3:
	if _player is CharacterBody3D:
		return (_player as CharacterBody3D).velocity
	return Vector3.ZERO


func _world_to_cell(wx: float, wz: float) -> int:
	if not is_finite(wx) or not is_finite(wz) or cell_size <= 0.0 or grid_size <= 0 or _cell_count <= 0:
		return -1
	var fx := floor((wx - _origin_x) / cell_size + 0.5)
	var fz := floor((wz - _origin_z) / cell_size + 0.5)
	var min_g := -float(_half_grid)
	var max_g := float(grid_size - _half_grid)
	if fx < min_g or fx >= max_g:
		return -1
	if fz < min_g or fz >= max_g:
		return -1
	var cx := int(fx) + _half_grid
	var cz := int(fz) + _half_grid
	if cx < 0 or cx >= grid_size or cz < 0 or cz >= grid_size:
		return -1
	return cz * grid_size + cx


func _record_left_area(wx: float, wz: float) -> void:
	_left_area_count += 1
	if not is_finite(wx) or not is_finite(wz) or cell_size <= 0.0:
		return
	var fx := floor((wx - _origin_x) / cell_size + 0.5)
	var fz := floor((wz - _origin_z) / cell_size + 0.5)
	var min_g := -float(_half_grid)
	var max_g := float(grid_size - _half_grid)
	if fx < min_g:
		_left_neg_x += 1
	elif fx >= max_g:
		_left_pos_x += 1
	if fz < min_g:
		_left_neg_z += 1
	elif fz >= max_g:
		_left_pos_z += 1


@warning_ignore("integer_division")
func _cell_z(idx: int) -> int:
	return idx / grid_size


func _cell_world_x(cx: int) -> float:
	return _origin_x + float(cx - _half_grid) * cell_size


func _cell_world_z(cz: int) -> float:
	return _origin_z + float(cz - _half_grid) * cell_size


static func _format_spot(at: Vector3, yaw_deg: float, pitch_deg: float) -> String:
	var x := snappedf(at.x, 0.001) + 0.0
	var y := snappedf(at.y, 0.001) + 0.0
	var z := snappedf(at.z, 0.001) + 0.0
	var yaw := snappedf(wrapf(yaw_deg, -180.0, 180.0), 0.01) + 0.0
	var pitch := snappedf(pitch_deg, 0.01) + 0.0
	return "%.3f,%.3f,%.3f,%.2f,%.2f" % [x, y, z, yaw, pitch]


func _release_movement() -> void:
	for action: StringName in [&"move_forward", &"move_back", &"move_left", &"move_right", &"sprint", &"jump"]:
		if InputMap.has_action(action) and Input.is_action_pressed(action):
			Input.action_release(action)
	_jump_release_next = false


## Builds the coverage summary dictionary (grid cells, trail, bounds, and fault markers) for JSON and plotting.
func coverage_data() -> Dictionary:
	var visited: Array[Array] = []
	var hazards: Array[Array] = []
	var min_cx := grid_size
	var max_cx := -1
	var min_cz := grid_size
	var max_cz := -1
	for idx in _cell_count:
		var st := _cells[idx]
		if st != CELL_VISITED and st != CELL_HAZARD:
			continue
		var cx := idx % grid_size
		var cz := _cell_z(idx)
		min_cx = mini(min_cx, cx)
		max_cx = maxi(max_cx, cx)
		min_cz = mini(min_cz, cz)
		max_cz = maxi(max_cz, cz)
		if st == CELL_VISITED:
			visited.append([cx - _half_grid, cz - _half_grid])
		else:
			hazards.append([cx - _half_grid, cz - _half_grid])
	if max_cx < min_cx:
		min_cx = _half_grid
		max_cx = _half_grid
		min_cz = _half_grid
		max_cz = _half_grid
	var trail: Array[Array] = []
	for i in _trail_len:
		trail.append([snappedf(_trail_x[i], 0.01), snappedf(_trail_z[i], 0.01)])
	return {
		"origin": [snappedf(_origin_x, 0.001), snappedf(_origin_z, 0.001)],
		"cell_size": cell_size,
		"bounds": [min_cx - _half_grid, max_cx - _half_grid, min_cz - _half_grid, max_cz - _half_grid],
		"visited_count": visited.size(),
		"hazard_count": hazards.size(),
		"left_area": _left_area_count,
		"covered_area_m2": snappedf(float(visited.size()) * cell_size * cell_size, 0.1),
		"visited_cells": visited,
		"hazard_cells": hazards,
		"trail": trail,
	}


## Renders a standalone top-down RGBA8 PNG coverage map (works headless, no GPU required) with visited cells,
## hazard cells, bot trail, spawn point, and color-coded fault markers.
func save_coverage_map(png_path: String) -> Error:
	if _cell_count <= 0:
		return ERR_UNCONFIGURED
	var cov := coverage_data()
	var bounds: Array = cov["bounds"]
	var min_cx := int(bounds[0]) - 2
	var max_cx := int(bounds[1]) + 2
	var min_cz := int(bounds[2]) - 2
	var max_cz := int(bounds[3]) + 2
	var span_x := maxi(1, max_cx - min_cx + 1)
	var span_z := maxi(1, max_cz - min_cz + 1)
	var px_per_cell := clampi(int(512.0 / float(maxi(span_x, span_z))), 8, 32)
	var pad := 16
	var width := span_x * px_per_cell + pad * 2
	var height := span_z * px_per_cell + pad * 2
	var img := Image.create_empty(width, height, false, Image.FORMAT_RGBA8)
	img.fill(Color(0.09, 0.10, 0.12, 1.0))

	# Draw visited and hazard cells.
	for cell: Array in cov["visited_cells"]:
		_fill_rect(img, pad + (int(cell[0]) - min_cx) * px_per_cell + 1,
				pad + (int(cell[1]) - min_cz) * px_per_cell + 1,
				px_per_cell - 2, px_per_cell - 2, Color(0.18, 0.56, 0.48, 1.0))
	for cell: Array in cov["hazard_cells"]:
		_fill_rect(img, pad + (int(cell[0]) - min_cx) * px_per_cell + 1,
				pad + (int(cell[1]) - min_cz) * px_per_cell + 1,
				px_per_cell - 2, px_per_cell - 2, Color(0.55, 0.24, 0.14, 1.0))

	# Draw trail points.
	for i in _trail_len:
		var tx := pad + int(round(((_trail_x[i] - _origin_x) / cell_size - float(min_cx) + 0.5) * float(px_per_cell)))
		var tz := pad + int(round(((_trail_z[i] - _origin_z) / cell_size - float(min_cz) + 0.5) * float(px_per_cell)))
		_fill_rect(img, tx - 1, tz - 1, 2, 2, Color(0.75, 0.94, 1.0, 1.0))

	# Draw spawn diamond.
	var sx := pad + int(round((0.5 - float(min_cx)) * float(px_per_cell)))
	var sz := pad + int(round((0.5 - float(min_cz)) * float(px_per_cell)))
	_fill_rect(img, sx - 3, sz - 3, 7, 7, Color(1.0, 1.0, 1.0, 1.0))

	# Draw color-coded fault markers.
	var fault_colors := {
		"fall_out_of_world": Color(0.95, 0.22, 0.22, 1.0),
		"hole": Color(0.98, 0.56, 0.08, 1.0),
		"stuck": Color(0.90, 0.16, 0.55, 1.0),
		"error": Color(0.99, 0.88, 0.20, 1.0),
	}
	for fault in _faults:
		var fp: Array = fault["fault_position"]
		var fx := pad + int(round(((float(fp[0]) - _origin_x) / cell_size - float(min_cx) + 0.5) * float(px_per_cell)))
		var fz := pad + int(round(((float(fp[2]) - _origin_z) / cell_size - float(min_cz) + 0.5) * float(px_per_cell)))
		var col: Color = fault_colors.get(String(fault["kind"]), Color(1.0, 0.3, 0.3, 1.0))
		_fill_rect(img, fx - 5, fz - 1, 11, 3, col)
		_fill_rect(img, fx - 1, fz - 5, 3, 11, col)

	DirAccess.make_dir_recursive_absolute(png_path.get_base_dir())
	return img.save_png(png_path)


static func _fill_rect(img: Image, x0: int, y0: int, w: int, h: int, color: Color) -> void:
	var width := img.get_width()
	var height := img.get_height()
	for y in range(maxi(0, y0), mini(height, y0 + h)):
		for x in range(maxi(0, x0), mini(width, x0 + w)):
			img.set_pixel(x, y, color)


func _cpu_stats() -> Dictionary:
	var n := mini(_step_samples, _step_us.size())
	if n <= 0:
		return {"mean": 0.0, "median": 0.0, "p95": 0.0, "max": 0.0, "ticks": 0}
	var sample := _step_us.slice(0, n)
	sample.sort()
	var med := float(sample[n >> 1]) / 1000.0
	var p95 := float(sample[mini(n - 1, int(float(n - 1) * 0.95))]) / 1000.0
	var mean := float(_step_total_us) / float(maxi(1, _step_samples)) / 1000.0
	return {
		"mean": snappedf(mean, 0.0001),
		"median": snappedf(med, 0.0001),
		"p95": snappedf(p95, 0.0001),
		"max": snappedf(float(_step_max_us) / 1000.0, 0.0001),
		"ticks": _step_samples,
	}


func _finish(stop_reason: String) -> void:
	if _finished_emitted:
		return
	_finished_emitted = true
	_active = false
	set_physics_process(false)
	set_process(false)
	_release_movement()
	var mem_end := OS.get_static_memory_usage()
	var mem_delta := maxi(0, maxi(mem_end, _mem_peak_bytes) - _mem_start_bytes)
	var cpu := _cpu_stats()
	var by_kind := {"fall_out_of_world": 0, "hole": 0, "stuck": 0, "error": 0}
	for fault in _faults:
		var k := String(fault["kind"])
		by_kind[k] = int(by_kind.get(k, 0)) + 1
	var map_written := ""
	if not coverage_map_path.is_empty():
		if save_coverage_map(coverage_map_path) == OK:
			map_written = coverage_map_path
	var reason := "" if _faults.is_empty() else "%d fault(s) found during exploration" % _faults.size()
	if stop_reason == "player_freed":
		reason = "The player disappeared before exploration finished."
	var report := {
		"ok": reason.is_empty(),
		"stop_reason": stop_reason,
		"seed": explore_seed,
		"game_seconds": snappedf(_elapsed, 0.01),
		"max_seconds": max_seconds,
		"ticks": _tick_count,
		"fault_count": _faults.size(),
		"faults_by_kind": by_kind,
		"faults": _faults.duplicate(true),
		"left_area": _left_area_count,
		"left_area_sides": {
			"neg_x": _left_neg_x,
			"pos_x": _left_pos_x,
			"neg_z": _left_neg_z,
			"pos_z": _left_pos_z,
		},
		"coverage": coverage_data(),
		"coverage_map": map_written,
		"cpu_ms": float(cpu["p95"]),
		"cpu_ms_stats": cpu,
		"memory_bytes": mem_delta,
		"reason": reason,
	}
	finished.emit(report)
	if is_instance_valid(self) and not is_queued_for_deletion():
		queue_free()
