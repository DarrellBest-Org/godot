class_name AaaRagdollBlend
extends SkeletonModifier3D
## Full-body ragdoll and pose-matched get-up transition layered as a `SkeletonModifier3D` (G10).
##
## Lifecycle:
##   1. `ANIMATED` (idle): `active = false`, no `_process` or `_physics_process`, 0 ms cost.
##   2. `start_ragdoll(...)` -> `RAGDOLL`: starts `PhysicalBoneSimulator3D`, applies the optional impulse,
##      caches live world-space bone poses each modification tick, and detects when the body settles.
##   3. `start_get_up(...)` -> `BLENDING_OUT`: snapshots every bone in world space, detects supine vs prone
##      from `hips_forward_axis`, samples the chosen get-up clip to match start time and heading yaw, aligns
##      `character_root` to the floor beneath the ragdoll hips, re-expresses the captured pose in the new
##      skeleton space (0 mm frame-0 pop), stops physics, starts the clip, and smoothsteps into animation.
##   4. Returns to `ANIMATED` with `active = false` and emits `get_up_finished`.
##
## Place this node as a child of `Skeleton3D` after `PhysicalBoneSimulator3D` (if placed earlier, `start_ragdoll`
## reorders it automatically so it captures the simulator's live poses).

signal ragdoll_started()
signal ragdoll_settled(facing_up: bool)
signal get_up_started(clip_name: StringName, facing_up: bool)
signal get_up_finished()
signal state_changed(new_state: int)

enum State {
	ANIMATED,
	RAGDOLL,
	BLENDING_OUT,
}

const CLIP_MATCH_SAMPLES := 6

## Optional path to a sibling `PhysicalBoneSimulator3D`. Auto-discovered on the parent `Skeleton3D` when empty.
@export var simulator_path: NodePath = NodePath()
## Optional path to the `AnimationPlayer` that holds the get-up clips.
@export var animation_player_path: NodePath = NodePath()
## Optional path to the character root `Node3D` moved to match the ragdoll on get-up (defaults to skeleton's parent).
@export var character_root_path: NodePath = NodePath()
## Pelvis/root bone name used for settle velocity, facing detection and ground alignment.
@export var hips_bone_name: StringName = &"hips"
## Upper-torso bone name used with `hips_bone_name` to measure horizontal spine heading (optional).
@export var chest_bone_name: StringName = &"chest"
## Local axis on the hips bone pointing out of the character's belly/front.
@export var hips_forward_axis: Vector3 = Vector3(0.0, 0.0, -1.0):
	set(value):
		if value.is_finite() and value.length_squared() > 1e-8:
			hips_forward_axis = value.normalized()
## Local axis on the hips bone pointing from pelvis toward chest/head.
@export var hips_up_axis: Vector3 = Vector3.UP:
	set(value):
		if value.is_finite() and value.length_squared() > 1e-8:
			hips_up_axis = value.normalized()
## Get-up clip played when lying face-up (supine).
@export var get_up_back_animation: StringName = &"get_up_back"
## Get-up clip played when lying face-down (prone).
@export var get_up_front_animation: StringName = &"get_up_front"
## Blend duration (s) from the captured ragdoll pose into the get-up clip.
@export_range(0.05, 2.0, 0.01, "suffix:s") var blend_out_duration: float = 0.35:
	set(value):
		if is_finite(value) and value >= 0.05:
			blend_out_duration = value
## Peak bone hand-back speed limit (m/s, 0.0 disables). Stretches blend time if a limb landed far from the clip.
@export_range(0.0, 10.0, 0.1, "suffix:m/s") var max_blend_speed: float = 2.4:
	set(value):
		if is_finite(value) and value >= 0.0:
			max_blend_speed = value
## Maximum single-frame world-space bone displacement allowed during hand-back (m, 0.0 disables).
@export_range(0.0, 0.5, 0.005, "suffix:m") var max_frame_jump_m: float = 0.045:
	set(value):
		if is_finite(value) and value >= 0.0:
			max_frame_jump_m = value
## Pelvis linear speed below which the ragdoll counts as settled (m/s).
@export_range(0.01, 2.0, 0.01, "suffix:m/s") var settle_linear_speed: float = 0.15:
	set(value):
		if is_finite(value) and value > 0.0:
			settle_linear_speed = value
## Pelvis angular speed below which the ragdoll counts as settled (rad/s).
@export_range(0.05, 5.0, 0.05, "suffix:rad/s") var settle_angular_speed: float = 0.40:
	set(value):
		if is_finite(value) and value > 0.0:
			settle_angular_speed = value
## Continuous time (s) the ragdoll must remain below settle speeds before emitting `ragdoll_settled`.
@export_range(0.05, 2.0, 0.05, "suffix:s") var settle_hold_time: float = 0.25:
	set(value):
		if is_finite(value) and value > 0.0:
			settle_hold_time = value
## Optional maximum ragdoll time (s) before forcing settle (0.0 disables timeout).
@export_range(0.0, 30.0, 0.1, "suffix:s") var max_ragdoll_time: float = 0.0:
	set(value):
		if is_finite(value) and value >= 0.0:
			max_ragdoll_time = value
## Automatically calls `start_get_up()` when `ragdoll_settled` triggers.
@export var auto_get_up: bool = false
## Searches the opening `clip_match_window` of the get-up clip to pick the closest start time and yaw.
@export var match_clip_start_time: bool = true
## Opening window (s) of the get-up clip inspected during pose matching.
@export_range(0.0, 1.0, 0.01, "suffix:s") var clip_match_window: float = 0.25:
	set(value):
		if is_finite(value) and value >= 0.0:
			clip_match_window = value
## Physics collision mask used to probe the ground height beneath the ragdoll hips.
@export_flags_3d_physics var ground_collision_mask: int = 1
## Downward ray length (m) below the hips when probing ground height.
@export_range(0.1, 5.0, 0.05, "suffix:m") var ground_probe_distance: float = 1.5:
	set(value):
		if is_finite(value) and value > 0.0:
			ground_probe_distance = value
## Maximum delta accepted per modification tick (s).
@export_range(0.005, 0.5, 0.005, "suffix:s") var max_delta: float = 0.1:
	set(value):
		if is_finite(value) and value > 0.0:
			max_delta = value
## Draws ragdoll/blend skeletons, captured ghost pose and root alignment marker while active. Zero cost when false.
@export var debug_draw: bool = false:
	set(value):
		if debug_draw == value:
			return
		debug_draw = value
		if not debug_draw:
			_free_debug_mesh()
		elif _state != State.ANIMATED:
			_ensure_debug_mesh()

## Direct runtime references (override NodePath exports when set via `setup()`).
var simulator: PhysicalBoneSimulator3D = null
var animation_player: AnimationPlayer = null
var character_root: Node3D = null

var _state: int = State.ANIMATED
var _bone_count: int = 0
var _cached_skel_version: int = -1
var _hips_idx: int = 0
var _chest_idx: int = -1
var _parents: PackedInt32Array = PackedInt32Array()
var _live_world_poses: Array[Transform3D] = []
var _has_live_poses: bool = false
var _captured_world_poses: Array[Transform3D] = []
var _captured_local_pos: PackedVector3Array = PackedVector3Array()
var _captured_local_rot: Array[Quaternion] = []
var _captured_local_scale: PackedVector3Array = PackedVector3Array()
var _blend_anim_pos: PackedVector3Array = PackedVector3Array()
var _blend_anim_rot: Array[Quaternion] = []
var _blend_anim_scale: PackedVector3Array = PackedVector3Array()
var _prev_blend_world: PackedVector3Array = PackedVector3Array()

var _prev_hips_world: Transform3D = Transform3D.IDENTITY
var _has_prev_hips: bool = false
var _ragdoll_elapsed: float = 0.0
var _settle_elapsed: float = 0.0
var _settled_emitted: bool = false
var _blend_elapsed: float = 0.0
var _effective_blend_duration: float = 0.35
var _last_blend_alpha: float = 0.0
var _matched_clip: StringName = &""
var _matched_time: float = 0.0
var _last_facing_up: bool = true
var _modification_calls: int = 0
var _in_modification_tick: bool = false
var _pending_clip_start: bool = false
var _pending_clip_name: StringName = &""
var _pending_clip_time: float = 0.0

var _debug_node: MeshInstance3D = null
var _debug_mesh: ImmediateMesh = null
var _debug_dirty_cleared: bool = true


func _init() -> void:
	active = false
	set_process(false)
	set_physics_process(false)


func _exit_tree() -> void:
	_stop_internal(false)
	_free_debug_mesh()


func _skeleton_changed(_old_skeleton: Skeleton3D, new_skeleton: Skeleton3D) -> void:
	_stop_internal(false)
	if is_instance_valid(new_skeleton):
		_rebuild_cache(new_skeleton)
	else:
		_clear_cache()


func _validate_bone_names() -> void:
	var skel := get_skeleton()
	if is_instance_valid(skel):
		_rebuild_cache(skel)


## Explicitly binds runtime nodes (useful when assembling characters from code without NodePaths).
func setup(
	p_simulator: PhysicalBoneSimulator3D,
	p_animation_player: AnimationPlayer = null,
	p_character_root: Node3D = null
) -> void:
	simulator = p_simulator
	animation_player = p_animation_player
	character_root = p_character_root


## Switches the character into full physics ragdoll and optionally applies a world-space impulse (N*s).
func start_ragdoll(
	world_impulse: Vector3 = Vector3.ZERO,
	hit_bone_name: StringName = &"",
	world_hit_point: Vector3 = Vector3(NAN, NAN, NAN)
) -> bool:
	if not world_impulse.is_finite():
		return false
	var use_hit_point: bool = false
	if world_hit_point.is_finite():
		use_hit_point = true
	elif not (is_nan(world_hit_point.x) and is_nan(world_hit_point.y) and is_nan(world_hit_point.z)):
		return false

	var skel := get_skeleton()
	if not is_inside_tree() or not is_instance_valid(skel) or not skel.is_inside_tree():
		return false
	_sync_cache_if_needed(skel)
	if _bone_count <= 0:
		return false

	var sim := _resolve_simulator(skel)
	if not is_instance_valid(sim) or not sim.is_inside_tree():
		return false

	# Ensure this modifier runs after PhysicalBoneSimulator3D so it captures live ragdoll poses.
	if sim.get_parent() == skel and get_index() < sim.get_index():
		skel.move_child(self, sim.get_index())

	# Already ragdolling: keep live poses and body velocities intact, apply only the new impulse.
	if _state == State.RAGDOLL and sim.is_simulating_physics():
		if world_impulse.length_squared() > 1e-12:
			var pb_live := _find_physical_bone(sim, skel, hit_bone_name)
			if is_instance_valid(pb_live):
				if use_hit_point:
					pb_live.apply_impulse(world_impulse, world_hit_point - pb_live.global_position)
				else:
					pb_live.apply_central_impulse(world_impulse)
		_ragdoll_elapsed = 0.0
		_settle_elapsed = 0.0
		_settled_emitted = false
		ragdoll_started.emit()
		return true

	# Clear any sibling hit-reaction springs so they do not fight the ragdoll.
	for child_i: int in skel.get_child_count():
		var child: Node = skel.get_child(child_i)
		if child != self and child.has_method(&"clear_reactions"):
			child.call(&"clear_reactions")

	# Re-entering ragdoll mid-blend: seed Skeleton3D with the current blended pose so physics bodies do not snap.
	if _state == State.BLENDING_OUT:
		if _pending_clip_start:
			_apply_captured_pose(skel)
		else:
			_apply_blend_pose(skel, _last_blend_alpha)
		skel.force_update_all_bone_transforms()
		_pending_clip_start = false

	_snapshot_skeleton_world_poses(skel, _live_world_poses)
	_has_live_poses = true
	_prev_hips_world = _live_world_poses[_hips_idx]
	_has_prev_hips = true

	sim.active = true
	sim.physical_bones_start_simulation()

	var all_pbs: Array[PhysicalBone3D] = []
	_collect_physical_bones(sim, all_pbs)
	for pb_item: PhysicalBone3D in all_pbs:
		pb_item.linear_velocity = Vector3.ZERO
		pb_item.angular_velocity = Vector3.ZERO

	if world_impulse.length_squared() > 1e-12:
		var pb := _find_physical_bone(sim, skel, hit_bone_name)
		if is_instance_valid(pb):
			if use_hit_point:
				pb.apply_impulse(world_impulse, world_hit_point - pb.global_position)
			else:
				pb.apply_central_impulse(world_impulse)

	_state = State.RAGDOLL
	_ragdoll_elapsed = 0.0
	_settle_elapsed = 0.0
	_settled_emitted = false
	_blend_elapsed = 0.0
	_last_blend_alpha = 0.0
	active = true
	if debug_draw:
		_ensure_debug_mesh()

	ragdoll_started.emit()
	state_changed.emit(_state)
	return true


## Captures the ragdoll pose, matches facing/yaw/position to the get-up clip, stops physics, and starts blending out.
func start_get_up(clip_override: StringName = &"") -> bool:
	if _state != State.RAGDOLL:
		return false
	var skel := get_skeleton()
	if not is_inside_tree() or not is_instance_valid(skel) or not skel.is_inside_tree():
		_stop_internal(true)
		return false
	_sync_cache_if_needed(skel)
	if _bone_count <= 0:
		_stop_internal(true)
		return false

	var sim := _resolve_simulator(skel)
	_capture_ragdoll_world_poses(skel, sim)

	var hips_world: Transform3D = _captured_world_poses[_hips_idx]
	var facing_up: bool = _compute_facing_up(hips_world)
	_last_facing_up = facing_up
	var clip_name: StringName = clip_override
	if clip_name == &"":
		clip_name = get_up_back_animation if facing_up else get_up_front_animation

	var anim_player := _resolve_animation_player()
	var root_node := _resolve_character_root(skel)
	var match_info: Dictionary = _match_and_align_root(skel, sim, anim_player, root_node, clip_name, facing_up)
	_matched_clip = clip_name
	_matched_time = float(match_info.get("time", 0.0))

	# Re-express captured world poses in the aligned skeleton's new local space -> 0 mm jump on hand-back.
	var new_skel_inv: Transform3D = skel.global_transform.affine_inverse()
	var skel_globals: Array[Transform3D] = []
	skel_globals.resize(_bone_count)
	for i: int in _bone_count:
		skel_globals[i] = new_skel_inv * _captured_world_poses[i]
		_prev_blend_world[i] = _captured_world_poses[i].origin
	for i: int in _bone_count:
		var p: int = _parents[i]
		var local_xf: Transform3D = skel_globals[i] if p < 0 else (skel_globals[p].affine_inverse() * skel_globals[i])
		_captured_local_pos[i] = local_xf.origin
		_captured_local_rot[i] = local_xf.basis.orthonormalized().get_rotation_quaternion()
		_captured_local_scale[i] = local_xf.basis.get_scale()

	if is_instance_valid(sim):
		sim.physical_bones_stop_simulation()
		sim.active = false

	_state = State.BLENDING_OUT
	_blend_elapsed = 0.0
	_effective_blend_duration = blend_out_duration
	_last_blend_alpha = 0.0
	active = true

	if _in_modification_tick:
		# Inside Skeleton3D::NOTIFICATION_UPDATE_SKELETON: apply captured pose now (0 mm pop on this frame)
		# and defer AnimationPlayer.seek() until after BonePoseBackup restores unmodified poses.
		_apply_captured_pose(skel)
		_pending_clip_start = true
		_pending_clip_name = clip_name
		_pending_clip_time = _matched_time
		_finish_deferred_clip_start.call_deferred()
	else:
		_pending_clip_start = false
		_start_getup_clip_and_estimate_duration(skel, anim_player, clip_name, _matched_time)

	if debug_draw:
		_ensure_debug_mesh()

	get_up_started.emit(clip_name, facing_up)
	state_changed.emit(_state)
	return true


func _deferred_auto_get_up() -> void:
	if is_inside_tree() and _state == State.RAGDOLL and auto_get_up:
		start_get_up()


func _finish_deferred_clip_start() -> void:
	if not _pending_clip_start or _state != State.BLENDING_OUT or not is_inside_tree():
		return
	_pending_clip_start = false
	var skel := get_skeleton()
	if not is_instance_valid(skel) or not skel.is_inside_tree():
		return
	_start_getup_clip_and_estimate_duration(skel, _resolve_animation_player(), _pending_clip_name, _pending_clip_time)


func _start_getup_clip_and_estimate_duration(
	skel: Skeleton3D,
	anim_player: AnimationPlayer,
	clip_name: StringName,
	start_time: float
) -> void:
	if is_instance_valid(anim_player) and clip_name != &"" and anim_player.has_animation(clip_name):
		anim_player.play(clip_name)
		anim_player.seek(start_time, true, true)
		skel.force_update_all_bone_transforms()

	_effective_blend_duration = blend_out_duration
	if max_blend_speed > 0.0:
		var max_delta_m: float = 0.0
		var aligned_xf: Transform3D = skel.global_transform
		for i: int in _bone_count:
			var target_pos: Vector3 = aligned_xf * skel.get_bone_global_pose(i).origin
			max_delta_m = maxf(max_delta_m, _captured_world_poses[i].origin.distance_to(target_pos))
		var needed_s: float = (1.5 * max_delta_m) / max_blend_speed
		var upper_s: float = maxf(blend_out_duration, 2.5)
		_effective_blend_duration = clampf(maxf(blend_out_duration, needed_s), blend_out_duration, upper_s)


## Immediately stops ragdoll simulation or blending and returns to zero-cost `ANIMATED` state.
func stop() -> void:
	_stop_internal(true)


## Alias for `stop()`.
func reset() -> void:
	_stop_internal(true)


## Returns the current `State` (`ANIMATED`, `RAGDOLL`, or `BLENDING_OUT`).
func get_state() -> int:
	return _state


## Returns true while in `RAGDOLL` or `BLENDING_OUT`.
func is_ragdoll_active() -> bool:
	return _state != State.ANIMATED


## Returns true if the hips front axis currently points upward (supine / face-up).
func is_facing_up() -> bool:
	if _has_live_poses and _hips_idx >= 0 and _hips_idx < _live_world_poses.size():
		return _compute_facing_up(_live_world_poses[_hips_idx])
	return _last_facing_up


## Returns the current blend weight in [0, 1] during `BLENDING_OUT` (0 = ragdoll, 1 = animation).
func get_blend_alpha() -> float:
	return _last_blend_alpha


## Returns the get-up clip name chosen on the last `start_get_up()` call.
func get_matched_clip() -> StringName:
	return _matched_clip


## Returns the matched start time (s) chosen within the get-up clip on the last `start_get_up()` call.
func get_matched_time() -> float:
	return _matched_time


## Returns how many times `_process_modification_with_delta` executed since creation or reset.
func get_modification_call_count() -> int:
	return _modification_calls


## Resets the modification call counter.
func reset_modification_call_count() -> void:
	_modification_calls = 0


func _process_modification_with_delta(delta: float) -> void:
	_in_modification_tick = true
	_do_process_modification(delta)
	_in_modification_tick = false


func _do_process_modification(delta: float) -> void:
	_modification_calls += 1
	if _state == State.ANIMATED:
		active = false
		return
	var skel := get_skeleton()
	if not is_instance_valid(skel) or not skel.is_inside_tree():
		_stop_internal(false)
		return
	if skel.get_version() != _cached_skel_version or skel.get_bone_count() != _bone_count:
		_stop_internal(true)
		return
	if is_inside_tree() and get_tree().paused:
		if _state == State.BLENDING_OUT:
			_apply_blend_pose(skel, _last_blend_alpha)
		return

	var dt: float = 0.0
	if is_finite(delta) and delta > 0.0:
		dt = minf(delta, max_delta)

	if _state == State.RAGDOLL:
		_process_ragdoll_tick(skel, dt)
	elif _state == State.BLENDING_OUT:
		_process_blend_tick(skel, dt)


func _process_ragdoll_tick(skel: Skeleton3D, dt: float) -> void:
	_snapshot_skeleton_world_poses(skel, _live_world_poses)
	_has_live_poses = true
	if dt <= 0.0:
		return

	_ragdoll_elapsed += dt
	var hips_xf: Transform3D = _live_world_poses[_hips_idx]
	var lin_speed: float = 0.0
	var ang_speed: float = 0.0
	if _has_prev_hips:
		lin_speed = hips_xf.origin.distance_to(_prev_hips_world.origin) / dt
		var q_prev: Quaternion = _prev_hips_world.basis.orthonormalized().get_rotation_quaternion()
		var q_curr: Quaternion = hips_xf.basis.orthonormalized().get_rotation_quaternion()
		var dot_q: float = clampf(absf(q_prev.dot(q_curr)), 0.0, 1.0)
		ang_speed = (2.0 * acos(dot_q)) / dt
	_prev_hips_world = hips_xf
	_has_prev_hips = true

	if lin_speed <= settle_linear_speed and ang_speed <= settle_angular_speed:
		_settle_elapsed += dt
	else:
		_settle_elapsed = 0.0

	var timed_out: bool = max_ragdoll_time > 0.0 and _ragdoll_elapsed >= max_ragdoll_time - 1e-6
	if not _settled_emitted and (_settle_elapsed >= settle_hold_time - 1e-6 or timed_out):
		_settled_emitted = true
		_last_facing_up = _compute_facing_up(hips_xf)
		ragdoll_settled.emit(_last_facing_up)
		if _state != State.RAGDOLL:
			return
		if auto_get_up:
			_deferred_auto_get_up.call_deferred()
			return

	if debug_draw:
		_update_debug_mesh(skel, 0.0)


func _process_blend_tick(skel: Skeleton3D, dt: float) -> void:
	if _pending_clip_start:
		_pending_clip_start = false
		var ap := _resolve_animation_player()
		if is_instance_valid(ap) and _pending_clip_name != &"" and ap.has_animation(_pending_clip_name):
			ap.play(_pending_clip_name)
			ap.seek(_pending_clip_time + dt, true, true)

	_blend_elapsed += dt
	var dur: float = maxf(_effective_blend_duration, 1e-4)
	var u: float = clampf(_blend_elapsed / dur, 0.0, 1.0)
	var target_alpha: float = u * u * (3.0 - 2.0 * u)
	var alpha: float = target_alpha

	# Cache unmodified animation poses once so any jump-cap refinement blends from the true target pose.
	for i: int in _bone_count:
		_blend_anim_pos[i] = skel.get_bone_pose_position(i)
		_blend_anim_rot[i] = skel.get_bone_pose_rotation(i)
		_blend_anim_scale[i] = skel.get_bone_pose_scale(i)

	_apply_cached_blend_pose(skel, alpha)
	if max_frame_jump_m > 0.0 and alpha > _last_blend_alpha + 1e-4:
		var worst_m: float = _measure_blend_jump_m(skel)
		if worst_m > max_frame_jump_m:
			# Bisect [lo, hi] so affine motion from the underlying clip is accounted for exactly.
			var lo: float = _last_blend_alpha
			var hi: float = target_alpha
			_apply_cached_blend_pose(skel, lo)
			if _measure_blend_jump_m(skel) <= max_frame_jump_m:
				for _iter: int in 6:
					var mid: float = 0.5 * (lo + hi)
					_apply_cached_blend_pose(skel, mid)
					if _measure_blend_jump_m(skel) <= max_frame_jump_m:
						lo = mid
					else:
						hi = mid
				_apply_cached_blend_pose(skel, lo)
			alpha = lo

	var skel_xf: Transform3D = skel.global_transform
	for i: int in _bone_count:
		_prev_blend_world[i] = skel_xf * skel.get_bone_global_pose(i).origin
	_last_blend_alpha = alpha

	var safety_done: bool = _blend_elapsed >= maxf(dur * 3.0, 3.0)
	if alpha >= 1.0 - 1e-4 or safety_done:
		_last_blend_alpha = 1.0
		_state = State.ANIMATED
		active = false
		_clear_debug_mesh_once()
		get_up_finished.emit()
		state_changed.emit(_state)
		return

	if debug_draw:
		_update_debug_mesh(skel, alpha)


func _apply_captured_pose(skel: Skeleton3D) -> void:
	for i: int in _bone_count:
		skel.set_bone_pose_position(i, _captured_local_pos[i])
		skel.set_bone_pose_rotation(i, _captured_local_rot[i])
		skel.set_bone_pose_scale(i, _captured_local_scale[i])


func _measure_blend_jump_m(skel: Skeleton3D) -> float:
	var skel_xf: Transform3D = skel.global_transform
	var worst: float = 0.0
	for i: int in _bone_count:
		var cur_w: Vector3 = skel_xf * skel.get_bone_global_pose(i).origin
		worst = maxf(worst, cur_w.distance_to(_prev_blend_world[i]))
	return worst


func _apply_cached_blend_pose(skel: Skeleton3D, alpha: float) -> void:
	for i: int in _bone_count:
		var anim_pos: Vector3 = _blend_anim_pos[i]
		var anim_rot: Quaternion = _blend_anim_rot[i]
		var cap_rot: Quaternion = _captured_local_rot[i]
		if cap_rot.dot(anim_rot) < 0.0:
			cap_rot = -cap_rot
		skel.set_bone_pose_position(i, _captured_local_pos[i].lerp(anim_pos, alpha))
		skel.set_bone_pose_rotation(i, cap_rot.slerp(anim_rot, alpha).normalized())
		skel.set_bone_pose_scale(i, _captured_local_scale[i].lerp(_blend_anim_scale[i], alpha))


func _apply_blend_pose(skel: Skeleton3D, alpha: float) -> void:
	for i: int in _bone_count:
		var anim_pos: Vector3 = skel.get_bone_pose_position(i)
		var anim_rot: Quaternion = skel.get_bone_pose_rotation(i)
		var anim_scale: Vector3 = skel.get_bone_pose_scale(i)
		var cap_rot: Quaternion = _captured_local_rot[i]
		if cap_rot.dot(anim_rot) < 0.0:
			cap_rot = -cap_rot
		skel.set_bone_pose_position(i, _captured_local_pos[i].lerp(anim_pos, alpha))
		skel.set_bone_pose_rotation(i, cap_rot.slerp(anim_rot, alpha).normalized())
		skel.set_bone_pose_scale(i, _captured_local_scale[i].lerp(anim_scale, alpha))


func _capture_ragdoll_world_poses(skel: Skeleton3D, sim: PhysicalBoneSimulator3D) -> void:
	if _has_live_poses and _live_world_poses.size() == _bone_count:
		for i: int in _bone_count:
			_captured_world_poses[i] = _live_world_poses[i]
		return
	_snapshot_skeleton_world_poses(skel, _captured_world_poses)
	if is_instance_valid(sim):
		var pbs: Array[PhysicalBone3D] = []
		_collect_physical_bones(sim, pbs)
		for pb: PhysicalBone3D in pbs:
			var bid: int = pb.get_bone_id()
			if bid >= 0 and bid < _bone_count:
				_captured_world_poses[bid] = pb.global_transform * pb.body_offset.affine_inverse()


func _snapshot_skeleton_world_poses(skel: Skeleton3D, out: Array[Transform3D]) -> void:
	var skel_xf: Transform3D = skel.global_transform
	for i: int in _bone_count:
		out[i] = skel_xf * skel.get_bone_global_pose(i)


func _compute_facing_up(hips_world: Transform3D) -> bool:
	var front: Vector3 = (hips_world.basis * hips_forward_axis).normalized()
	return front.dot(Vector3.UP) >= 0.0


func _compute_ragdoll_spine_xz() -> Vector3:
	var hips_xf: Transform3D = _captured_world_poses[_hips_idx]
	var dir: Vector3 = Vector3.ZERO
	if _chest_idx >= 0 and _chest_idx < _bone_count:
		dir = _captured_world_poses[_chest_idx].origin - hips_xf.origin
	dir.y = 0.0
	if dir.length_squared() < 1e-4:
		dir = hips_xf.basis * hips_up_axis
		dir.y = 0.0
	if dir.length_squared() < 1e-4:
		dir = Vector3.FORWARD
	return dir.normalized()


func _match_and_align_root(
	skel: Skeleton3D,
	sim: PhysicalBoneSimulator3D,
	anim_player: AnimationPlayer,
	root_node: Node3D,
	clip_name: StringName,
	facing_up: bool
) -> Dictionary:
	var hips_world: Transform3D = _captured_world_poses[_hips_idx]
	var ragdoll_spine_xz: Vector3 = _compute_ragdoll_spine_xz()
	var ground_y: float = _probe_ground_y(skel, sim, root_node, hips_world.origin)
	var root_valid: bool = is_instance_valid(root_node) and root_node.is_inside_tree()
	var root_scale: Vector3 = Vector3.ONE
	var skel_rel: Transform3D = Transform3D.IDENTITY
	if root_valid:
		var root_xf_before: Transform3D = root_node.global_transform
		var raw_scale: Vector3 = root_xf_before.basis.get_scale()
		if raw_scale.is_finite() and absf(raw_scale.x) > 1e-5 and absf(raw_scale.y) > 1e-5 and absf(raw_scale.z) > 1e-5:
			root_scale = raw_scale
		if root_node != skel:
			skel_rel = root_xf_before.affine_inverse() * skel.global_transform
	var scale_basis: Basis = Basis.from_scale(root_scale)

	var best_time: float = 0.0
	var fallback_fwd: Vector3 = -ragdoll_spine_xz if facing_up else ragdoll_spine_xz
	var best_yaw: float = _signed_yaw_between(Vector3.FORWARD, fallback_fwd)
	var best_hips_root: Vector3 = Vector3.ZERO

	if is_instance_valid(anim_player) and clip_name != &"" and anim_player.has_animation(clip_name):
		var anim: Animation = anim_player.get_animation(clip_name)
		var window: float = minf(clip_match_window, maxf(anim.length, 0.0)) if match_clip_start_time else 0.0
		var sample_count: int = CLIP_MATCH_SAMPLES if window > 1e-4 else 1
		var track_map: Dictionary = _map_animation_tracks(anim, skel)
		var best_cost: float = INF
		var hips_world_rot: Quaternion = hips_world.basis.orthonormalized().get_rotation_quaternion()

		for s: int in sample_count:
			var t: float = (float(s) / float(maxi(sample_count - 1, 1))) * window if sample_count > 1 else 0.0
			var pose_sample: Dictionary = _sample_clip_hips_and_chest(anim, skel, track_map, t)
			var clip_hips_xf: Transform3D = pose_sample["hips"] as Transform3D
			var clip_chest_xf: Transform3D = pose_sample["chest"] as Transform3D
			var root_hips_xf: Transform3D = skel_rel * clip_hips_xf
			var root_chest_xf: Transform3D = skel_rel * clip_chest_xf

			var clip_spine_xz: Vector3 = scale_basis * (root_chest_xf.origin - root_hips_xf.origin)
			clip_spine_xz.y = 0.0
			if clip_spine_xz.length_squared() < 1e-4:
				clip_spine_xz = (scale_basis * root_hips_xf.basis) * hips_up_axis
				clip_spine_xz.y = 0.0
			if clip_spine_xz.length_squared() < 1e-4:
				clip_spine_xz = Vector3.FORWARD
			clip_spine_xz = clip_spine_xz.normalized()

			var yaw: float = _signed_yaw_between(clip_spine_xz, ragdoll_spine_xz)
			var rot_y: Quaternion = Quaternion(Vector3.UP, yaw)
			var pred_hips_rot: Quaternion = (rot_y * root_hips_xf.basis.orthonormalized().get_rotation_quaternion()).normalized()
			var dot_q: float = clampf(absf(pred_hips_rot.dot(hips_world_rot)), 0.0, 1.0)
			var ang_err: float = 2.0 * acos(dot_q)
			var scaled_hips_y: float = (scale_basis * root_hips_xf.origin).y
			var height_err: float = absf((ground_y + scaled_hips_y) - hips_world.origin.y)
			var cost: float = ang_err + height_err * 2.0
			if cost < best_cost:
				best_cost = cost
				best_time = t
				best_yaw = yaw
				best_hips_root = root_hips_xf.origin

	if root_valid:
		var root_basis: Basis = Basis(Vector3.UP, best_yaw) * scale_basis
		var rotated_hips: Vector3 = root_basis * best_hips_root
		var root_origin := Vector3(
			hips_world.origin.x - rotated_hips.x,
			ground_y,
			hips_world.origin.z - rotated_hips.z
		)
		root_node.global_transform = Transform3D(root_basis, root_origin)

	return {"time": best_time, "yaw": best_yaw, "ground_y": ground_y}


func _map_animation_tracks(anim: Animation, skel: Skeleton3D) -> Dictionary:
	var tracks: Dictionary = {}
	for ti: int in anim.get_track_count():
		if not anim.track_is_enabled(ti) or anim.track_get_key_count(ti) <= 0:
			continue
		var ttype: Animation.TrackType = anim.track_get_type(ti)
		if ttype != Animation.TYPE_POSITION_3D and ttype != Animation.TYPE_ROTATION_3D:
			continue
		var path: NodePath = anim.track_get_path(ti)
		if path.get_subname_count() < 1:
			continue
		var b_name: StringName = path.get_subname(0)
		var b_idx: int = skel.find_bone(String(b_name))
		if b_idx < 0:
			continue
		var key: String = "%d:%d" % [b_idx, int(ttype)]
		tracks[key] = ti
	return tracks


func _eval_bone_clip_global(
	bone_idx: int,
	anim: Animation,
	skel: Skeleton3D,
	track_map: Dictionary,
	time_sec: float,
	memo: Dictionary
) -> Transform3D:
	if memo.has(bone_idx):
		return memo[bone_idx] as Transform3D
	var stack := PackedInt32Array()
	var cur: int = bone_idx
	while cur >= 0 and not memo.has(cur):
		stack.append(cur)
		cur = _parents[cur]
	var motion_scale: float = skel.motion_scale
	for rev: int in range(stack.size() - 1, -1, -1):
		var b: int = stack[rev]
		var rest: Transform3D = skel.get_bone_rest(b)
		var pos_key: String = "%d:%d" % [b, int(Animation.TYPE_POSITION_3D)]
		var rot_key: String = "%d:%d" % [b, int(Animation.TYPE_ROTATION_3D)]
		var pos: Vector3 = (
			anim.position_track_interpolate(int(track_map[pos_key]), time_sec) * motion_scale
			if track_map.has(pos_key)
			else rest.origin
		)
		var rot: Quaternion = (
			anim.rotation_track_interpolate(int(track_map[rot_key]), time_sec)
			if track_map.has(rot_key)
			else rest.basis.orthonormalized().get_rotation_quaternion()
		)
		var local_xf := Transform3D(Basis(rot.normalized()), pos)
		var p: int = _parents[b]
		memo[b] = (memo[p] as Transform3D) * local_xf if (p >= 0 and memo.has(p)) else local_xf
	return memo[bone_idx] as Transform3D


func _sample_clip_hips_and_chest(
	anim: Animation,
	skel: Skeleton3D,
	track_map: Dictionary,
	time_sec: float
) -> Dictionary:
	var memo: Dictionary = {}
	var hips_xf: Transform3D = _eval_bone_clip_global(_hips_idx, anim, skel, track_map, time_sec, memo)
	var chest_xf: Transform3D = (
		_eval_bone_clip_global(_chest_idx, anim, skel, track_map, time_sec, memo)
		if _chest_idx >= 0
		else hips_xf
	)
	return {"hips": hips_xf, "chest": chest_xf}


static func _signed_yaw_between(from_xz: Vector3, to_xz: Vector3) -> float:
	var cross_y: float = from_xz.x * to_xz.z - from_xz.z * to_xz.x
	var dot_xz: float = from_xz.x * to_xz.x + from_xz.z * to_xz.z
	return atan2(-cross_y, dot_xz)


func _probe_ground_y(
	skel: Skeleton3D,
	sim: PhysicalBoneSimulator3D,
	root_node: Node3D,
	hips_pos: Vector3
) -> float:
	if is_inside_tree() and skel.get_world_3d() != null:
		var space: PhysicsDirectSpaceState3D = skel.get_world_3d().direct_space_state
		if space != null:
			var from_pt: Vector3 = hips_pos + Vector3.UP * 0.4
			var to_pt: Vector3 = hips_pos + Vector3.DOWN * ground_probe_distance
			var query := PhysicsRayQueryParameters3D.create(from_pt, to_pt, ground_collision_mask)
			var exclude: Array[RID] = []
			if is_instance_valid(sim):
				var pbs: Array[PhysicalBone3D] = []
				_collect_physical_bones(sim, pbs)
				for pb: PhysicalBone3D in pbs:
					exclude.append(pb.get_rid())
			if is_instance_valid(root_node) and root_node is CollisionObject3D:
				exclude.append((root_node as CollisionObject3D).get_rid())
			query.exclude = exclude
			var hit: Dictionary = space.intersect_ray(query)
			if not hit.is_empty():
				return (hit["position"] as Vector3).y
	if is_instance_valid(root_node):
		return root_node.global_position.y
	return hips_pos.y


func _stop_internal(emit_signal_flag: bool) -> void:
	var was_active: bool = _state != State.ANIMATED
	var skel := get_skeleton()
	if is_instance_valid(skel):
		var sim := _resolve_simulator(skel)
		if is_instance_valid(sim) and sim.is_simulating_physics():
			sim.physical_bones_stop_simulation()
			sim.active = false
	elif is_instance_valid(simulator) and simulator.is_simulating_physics():
		simulator.physical_bones_stop_simulation()
		simulator.active = false
	_state = State.ANIMATED
	_ragdoll_elapsed = 0.0
	_settle_elapsed = 0.0
	_settled_emitted = false
	_blend_elapsed = 0.0
	_last_blend_alpha = 0.0
	_pending_clip_start = false
	_has_live_poses = false
	_has_prev_hips = false
	active = false
	_clear_debug_mesh_once()
	if emit_signal_flag and was_active:
		state_changed.emit(_state)


func _resolve_simulator(skel: Skeleton3D) -> PhysicalBoneSimulator3D:
	if is_instance_valid(simulator):
		return simulator
	if not simulator_path.is_empty():
		var node: Node = get_node_or_null(simulator_path)
		if node is PhysicalBoneSimulator3D:
			return node as PhysicalBoneSimulator3D
	for i: int in skel.get_child_count():
		var child: Node = skel.get_child(i)
		if child is PhysicalBoneSimulator3D:
			return child as PhysicalBoneSimulator3D
	return null


func _resolve_animation_player() -> AnimationPlayer:
	if is_instance_valid(animation_player):
		return animation_player
	if not animation_player_path.is_empty():
		var node: Node = get_node_or_null(animation_player_path)
		if node is AnimationPlayer:
			return node as AnimationPlayer
	return null


func _resolve_character_root(skel: Skeleton3D) -> Node3D:
	if is_instance_valid(character_root):
		return character_root
	if not character_root_path.is_empty():
		var node: Node = get_node_or_null(character_root_path)
		if node is Node3D:
			return node as Node3D
	var parent: Node = skel.get_parent()
	if parent is Node3D:
		return parent as Node3D
	return skel


func _find_physical_bone(sim: PhysicalBoneSimulator3D, skel: Skeleton3D, bone_name: StringName) -> PhysicalBone3D:
	var pbs: Array[PhysicalBone3D] = []
	_collect_physical_bones(sim, pbs)
	if pbs.is_empty():
		return null
	var target_idx: int = skel.find_bone(bone_name) if bone_name != &"" else _hips_idx
	if target_idx < 0:
		target_idx = _hips_idx
	var cur: int = target_idx
	while cur >= 0:
		for pb: PhysicalBone3D in pbs:
			if pb.get_bone_id() == cur:
				return pb
		cur = _parents[cur]
	return pbs[0]


func _collect_physical_bones(node: Node, out: Array[PhysicalBone3D]) -> void:
	for i: int in node.get_child_count():
		var child: Node = node.get_child(i)
		if child is PhysicalBone3D:
			out.append(child as PhysicalBone3D)
		_collect_physical_bones(child, out)


func _sync_cache_if_needed(skel: Skeleton3D) -> void:
	if skel.get_version() != _cached_skel_version or skel.get_bone_count() != _bone_count:
		_rebuild_cache(skel)


func _clear_cache() -> void:
	_bone_count = 0
	_cached_skel_version = -1
	_hips_idx = 0
	_chest_idx = -1
	_parents.resize(0)
	_live_world_poses.clear()
	_captured_world_poses.clear()
	_captured_local_pos.resize(0)
	_captured_local_rot.clear()
	_captured_local_scale.resize(0)
	_blend_anim_pos.resize(0)
	_blend_anim_rot.clear()
	_blend_anim_scale.resize(0)
	_prev_blend_world.resize(0)
	_has_live_poses = false
	_has_prev_hips = false


func _rebuild_cache(skel: Skeleton3D) -> void:
	var count: int = skel.get_bone_count()
	_bone_count = count
	_cached_skel_version = skel.get_version()
	_parents.resize(count)
	_live_world_poses.resize(count)
	_captured_world_poses.resize(count)
	_captured_local_pos.resize(count)
	_captured_local_rot.resize(count)
	_captured_local_scale.resize(count)
	_blend_anim_pos.resize(count)
	_blend_anim_rot.resize(count)
	_blend_anim_scale.resize(count)
	_prev_blend_world.resize(count)
	for i: int in count:
		_parents[i] = skel.get_bone_parent(i)
		_live_world_poses[i] = Transform3D.IDENTITY
		_captured_world_poses[i] = Transform3D.IDENTITY
		_captured_local_pos[i] = Vector3.ZERO
		_captured_local_rot[i] = Quaternion.IDENTITY
		_captured_local_scale[i] = Vector3.ONE
		_blend_anim_pos[i] = Vector3.ZERO
		_blend_anim_rot[i] = Quaternion.IDENTITY
		_blend_anim_scale[i] = Vector3.ONE
		_prev_blend_world[i] = Vector3.ZERO
	var found_hips: int = skel.find_bone(hips_bone_name)
	_hips_idx = found_hips if found_hips >= 0 else 0
	var found_chest: int = skel.find_bone(chest_bone_name)
	_chest_idx = found_chest
	if _chest_idx < 0 and count > 1:
		for i: int in count:
			if _parents[i] == _hips_idx:
				_chest_idx = i
				break
	_has_live_poses = false
	_has_prev_hips = false


func _ensure_debug_mesh() -> void:
	if not debug_draw or _debug_node != null or not is_inside_tree():
		return
	_debug_mesh = ImmediateMesh.new()
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = true
	mat.no_depth_test = true
	_debug_node = MeshInstance3D.new()
	_debug_node.name = "AaaRagdollBlendDebug"
	_debug_node.mesh = _debug_mesh
	_debug_node.material_override = mat
	_debug_node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_debug_node.top_level = true
	add_child(_debug_node, false, Node.INTERNAL_MODE_FRONT)
	_debug_dirty_cleared = true


func _clear_debug_mesh_once() -> void:
	if _debug_mesh != null and not _debug_dirty_cleared:
		_debug_mesh.clear_surfaces()
		_debug_dirty_cleared = true


func _free_debug_mesh() -> void:
	if is_instance_valid(_debug_node):
		if _debug_node.get_parent() != null:
			_debug_node.get_parent().remove_child(_debug_node)
		_debug_node.free()
	_debug_node = null
	_debug_mesh = null
	_debug_dirty_cleared = true


func _update_debug_mesh(skel: Skeleton3D, alpha: float) -> void:
	_ensure_debug_mesh()
	if _debug_mesh == null:
		return
	_debug_mesh.clear_surfaces()
	var root_node := _resolve_character_root(skel)
	var has_root: bool = is_instance_valid(root_node) and root_node.is_inside_tree()
	var has_bone_lines: bool = false
	for bi: int in _bone_count:
		if _parents[bi] >= 0:
			has_bone_lines = true
			break
	if not has_bone_lines and not has_root:
		_debug_dirty_cleared = true
		return
	_debug_dirty_cleared = false
	var skel_xf: Transform3D = skel.global_transform
	var live_col: Color = Color(1.0, 0.55, 0.1) if _state == State.RAGDOLL else Color(0.15, 0.85, 0.95).lerp(Color(0.2, 0.95, 0.35), alpha)
	_debug_mesh.surface_begin(Mesh.PRIMITIVE_LINES)
	for i: int in _bone_count:
		var p: int = _parents[i]
		if p < 0:
			continue
		var p0: Vector3 = skel_xf * skel.get_bone_global_pose(p).origin
		var p1: Vector3 = skel_xf * skel.get_bone_global_pose(i).origin
		_debug_mesh.surface_set_color(live_col)
		_debug_mesh.surface_add_vertex(p0)
		_debug_mesh.surface_set_color(live_col)
		_debug_mesh.surface_add_vertex(p1)
		if _state == State.BLENDING_OUT:
			var g0: Vector3 = _captured_world_poses[p].origin
			var g1: Vector3 = _captured_world_poses[i].origin
			var ghost_col := Color(0.85, 0.25, 0.85)
			_debug_mesh.surface_set_color(ghost_col)
			_debug_mesh.surface_add_vertex(g0)
			_debug_mesh.surface_set_color(ghost_col)
			_debug_mesh.surface_add_vertex(g1)
	if has_root:
		var rp: Vector3 = root_node.global_position
		var fwd: Vector3 = (-root_node.global_transform.basis.z).normalized() * 0.45
		_debug_mesh.surface_set_color(Color(1.0, 1.0, 0.2))
		_debug_mesh.surface_add_vertex(rp)
		_debug_mesh.surface_set_color(Color(1.0, 1.0, 0.2))
		_debug_mesh.surface_add_vertex(rp + fwd)
	_debug_mesh.surface_end()
