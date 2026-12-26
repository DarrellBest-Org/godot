class_name AaaHitReaction
extends SkeletonModifier3D
## Physics-driven per-bone spring hit reaction layered over animation as a `SkeletonModifier3D` (G10).
##
## A world-space impulse (`apply_hit`) injects angular velocity into the struck bone and propagates it up the
## parent chain and to immediate children with configurable attenuation. Each active bone integrates an exact
## closed-form damped rotational spring in bone-local exponential-map coordinates, clamped to anatomical
## swing-twist limits around `twist_axis`, and blends smoothly back to the underlying animation within
## `blend_out_time` (default 0.5 s).
##
## Efficiency and lifecycle guarantees:
## - Zero cost when unused: no autoload, no `_process` or `_physics_process`, and `active = false` whenever
##   no bone has spring energy, so `Skeleton3D` skips `_process_modification_with_delta` in C++.
## - Zero per-frame heap allocation while reacting: all per-bone state lives in flat pre-allocated packed arrays
##   and only active bones are visited each tick.
## - Frame-rate independent: the damped harmonic oscillator uses an exact analytical propagator (one step per
##   bone when inside limits; fine per-bone substepping only on ticks that cross a joint limit).
## - Budget: <= 0.05 ms per active hit character, 0 ms when idle.

signal hit_applied(bone_name: StringName, world_impulse: Vector3)
signal hit_finished()

const LIMIT_SUBSTEP_DT := 1.0 / 144.0
const ANGLE_EPS_SQ := 1e-10
const OMEGA_EPS_SQ := 1e-8
const MIN_INERTIA := 0.005
const MIN_LEVER_M := 0.05
const MAX_LEVER_M := 1.5
const DEFAULT_LEAF_LENGTH_M := 0.24
const MAX_LIMIT_RAD := PI - 0.02

## Natural angular frequency of the bone spring (rad/s). Higher values snap back faster.
@export_range(1.0, 80.0, 0.5, "suffix:rad/s") var default_frequency: float = 18.0:
	set(value):
		if is_finite(value) and value >= 1.0:
			default_frequency = value
			_apply_all_configs()
## Damping ratio (1.0 = critically damped, <1 underdamped bounce, >1 overdamped).
@export_range(0.05, 4.0, 0.05) var default_damping_ratio: float = 1.0:
	set(value):
		if is_finite(value) and value >= 0.05:
			default_damping_ratio = value
			_apply_all_configs()
## Default effective segment mass (kg) used to compute rotational inertia I = (1/3) m L^2.
@export_range(0.1, 100.0, 0.1, "suffix:kg") var default_mass: float = 3.0:
	set(value):
		if is_finite(value) and value > 0.0:
			default_mass = value
			_apply_all_configs()
## Default maximum swing deflection away from `twist_axis` (rad).
@export_range(0.0, 3.12, 0.01, "suffix:rad") var default_swing_limit_rad: float = 0.7854:
	set(value):
		if is_finite(value):
			default_swing_limit_rad = clampf(value, 0.0, MAX_LIMIT_RAD)
			_apply_all_configs()
## Default maximum twist angle around `twist_axis` (rad).
@export_range(0.0, 3.12, 0.01, "suffix:rad") var default_twist_limit_rad: float = 0.5236:
	set(value):
		if is_finite(value):
			default_twist_limit_rad = clampf(value, 0.0, MAX_LIMIT_RAD)
			_apply_all_configs()
## Total recovery window (s) before the reaction is guaranteed blended back to 0.0. Set 0.0 for natural decay only.
@export_range(0.0, 5.0, 0.01, "suffix:s") var blend_out_time: float = 0.5:
	set(value):
		if is_finite(value) and value >= 0.0:
			blend_out_time = value
## Fraction of `blend_out_time` where the smoothstep tail fade to zero begins (e.g. 0.75 -> last 25 %).
@export_range(0.0, 0.99, 0.01) var blend_out_tail_start: float = 0.75:
	set(value):
		if is_finite(value):
			blend_out_tail_start = clampf(value, 0.0, 0.99)
## Cap on injected per-bone angular velocity (rad/s) to keep extreme hits numerically stable.
@export_range(1.0, 200.0, 1.0, "suffix:rad/s") var max_angular_velocity: float = 40.0:
	set(value):
		if is_finite(value) and value > 0.0:
			max_angular_velocity = value
## Maximum delta accepted per modification tick (s) so pause/stall spikes cannot blow up the step.
@export_range(0.005, 0.5, 0.005, "suffix:s") var max_delta: float = 0.1:
	set(value):
		if is_finite(value) and value > 0.0:
			max_delta = value
## Bone-local longitudinal axis used for swing-twist decomposition and default leaf lever direction.
@export var twist_axis: Vector3 = Vector3.UP:
	set(value):
		if value.is_finite() and value.length_squared() > 1e-8:
			twist_axis = value.normalized()
			_rebuild_bone_cache()
## Draws bone deflection heat colors, limit rings and last impulse vector while reacting. Zero cost when false.
@export var debug_draw: bool = false:
	set(value):
		if debug_draw == value:
			return
		debug_draw = value
		if not debug_draw:
			_free_debug_mesh()
		elif _running:
			_ensure_debug_mesh()

var _bone_count: int = 0
var _cached_skel_version: int = -1
var _running: bool = false
var _last_hit_elapsed: float = 0.0
var _modification_calls: int = 0

var _bone_configs: Dictionary = {}  # StringName -> Dictionary of per-bone overrides
var _parents: PackedInt32Array = PackedInt32Array()
var _child_offsets: PackedInt32Array = PackedInt32Array()
var _child_indices: PackedInt32Array = PackedInt32Array()
var _theta: PackedVector3Array = PackedVector3Array()
var _omega: PackedVector3Array = PackedVector3Array()
var _bone_elapsed: PackedFloat64Array = PackedFloat64Array()
var _freq: PackedFloat64Array = PackedFloat64Array()
var _zeta: PackedFloat64Array = PackedFloat64Array()
var _inertia: PackedFloat64Array = PackedFloat64Array()
var _lever_vec: PackedVector3Array = PackedVector3Array()
var _default_lever_vec: PackedVector3Array = PackedVector3Array()
var _default_length: PackedFloat64Array = PackedFloat64Array()
var _swing_limit: PackedFloat64Array = PackedFloat64Array()
var _twist_limit: PackedFloat64Array = PackedFloat64Array()
var _min_lim: PackedFloat64Array = PackedFloat64Array()
var _min_lim_sq: PackedFloat64Array = PackedFloat64Array()
var _active_flags: PackedByteArray = PackedByteArray()
var _active_list: PackedInt32Array = PackedInt32Array()
var _active_count: int = 0

var _last_hit_world_origin: Vector3 = Vector3.ZERO
var _last_hit_world_impulse: Vector3 = Vector3.ZERO
var _has_last_hit: bool = false
var _debug_node: MeshInstance3D = null
var _debug_mesh: ImmediateMesh = null
var _debug_dirty_cleared: bool = true


func _init() -> void:
	active = false
	set_process(false)
	set_physics_process(false)


func _exit_tree() -> void:
	_clear_state_silent()
	_free_debug_mesh()


func _skeleton_changed(_old_skeleton: Skeleton3D, new_skeleton: Skeleton3D) -> void:
	_clear_state_silent()
	if is_instance_valid(new_skeleton):
		_rebuild_bone_cache()
	else:
		_clear_bone_cache()


func _validate_bone_names() -> void:
	_rebuild_bone_cache()


## Configures spring and anatomical joint limits for `bone_name`. Pass negative values to keep defaults.
## Stored by name so re-entering the tree or rebuilding the skeleton preserves all settings.
func configure_bone(
	bone_name: StringName,
	frequency_rad_s: float = -1.0,
	damping_ratio: float = -1.0,
	mass_kg: float = -1.0,
	swing_limit_rad: float = -1.0,
	twist_limit_rad: float = -1.0,
	lever_length_m: float = -1.0
) -> bool:
	if bone_name == &"":
		return false
	for val: float in [frequency_rad_s, damping_ratio, mass_kg, swing_limit_rad, twist_limit_rad, lever_length_m]:
		if not is_finite(val):
			return false
	var cfg: Dictionary = {}
	if _bone_configs.has(bone_name):
		cfg = (_bone_configs[bone_name] as Dictionary).duplicate()
	if frequency_rad_s > 0.0:
		cfg["freq"] = maxf(frequency_rad_s, 1.0)
	if damping_ratio > 0.0:
		cfg["zeta"] = maxf(damping_ratio, 0.05)
	if mass_kg > 0.0:
		cfg["mass"] = mass_kg
	if swing_limit_rad >= 0.0:
		cfg["swing"] = clampf(swing_limit_rad, 0.0, MAX_LIMIT_RAD)
	if twist_limit_rad >= 0.0:
		cfg["twist"] = clampf(twist_limit_rad, 0.0, MAX_LIMIT_RAD)
	if lever_length_m > 0.0:
		cfg["length"] = clampf(lever_length_m, MIN_LEVER_M, MAX_LEVER_M)
	_bone_configs[bone_name] = cfg
	_apply_single_config_by_name(bone_name)
	return true


## Applies anatomically reasonable spring and joint-limit presets to standard humanoid bone names if present.
func configure_humanoid_defaults() -> void:
	configure_bone(&"hips", 22.0, 1.0, 14.0, 0.35, 0.25)
	configure_bone(&"spine", 20.0, 1.0, 10.0, 0.45, 0.35)
	configure_bone(&"chest", 19.0, 1.0, 9.0, 0.50, 0.40)
	configure_bone(&"neck", 17.0, 1.0, 2.0, 0.65, 0.60)
	configure_bone(&"head", 16.0, 1.0, 4.5, 0.75, 0.70)
	for side: String in ["l", "r"]:
		configure_bone(StringName("shoulder_" + side), 18.0, 1.0, 2.5, 0.60, 0.35)
		configure_bone(StringName("upper_arm_" + side), 16.0, 1.0, 2.8, 1.15, 0.70)
		configure_bone(StringName("forearm_" + side), 18.0, 1.0, 1.8, 1.05, 0.50)
		configure_bone(StringName("thigh_" + side), 20.0, 1.0, 8.0, 0.85, 0.40)
		configure_bone(StringName("shin_" + side), 22.0, 1.0, 4.0, 0.90, 0.20)
		configure_bone(StringName("foot_" + side), 24.0, 1.0, 1.2, 0.55, 0.25)


## Removes per-bone overrides for `bone_name`, reverting it to the modifier defaults.
func clear_bone_config(bone_name: StringName) -> void:
	if _bone_configs.erase(bone_name):
		_apply_single_config_by_name(bone_name)


## Applies a world-space linear impulse (N*s) to `bone_name`, propagating through connected bones.
## Omit `world_hit_point` (default NaN sentinel) to apply the impulse at the bone's center of mass.
func apply_hit(
	bone_name: StringName,
	world_impulse: Vector3,
	world_hit_point: Vector3 = Vector3(NAN, NAN, NAN),
	propagation_depth: int = 2,
	propagation_falloff: float = 0.55
) -> bool:
	if bone_name == &"" or not is_inside_tree():
		return false
	var skel := get_skeleton()
	if not is_instance_valid(skel) or not skel.is_inside_tree():
		return false
	_sync_cache_if_needed(skel)
	var bone_idx: int = skel.find_bone(bone_name)
	if bone_idx < 0:
		return false
	return apply_hit_bone_index(bone_idx, world_impulse, world_hit_point, propagation_depth, propagation_falloff)


## Applies a world-space linear impulse (N*s) to `bone_idx`, propagating up parents and to immediate children.
func apply_hit_bone_index(
	bone_idx: int,
	world_impulse: Vector3,
	world_hit_point: Vector3 = Vector3(NAN, NAN, NAN),
	propagation_depth: int = 2,
	propagation_falloff: float = 0.55
) -> bool:
	if not world_impulse.is_finite() or world_impulse.length_squared() <= 1e-12:
		return false
	if propagation_depth < 0 or not is_finite(propagation_falloff):
		return false
	if propagation_falloff < 0.0 or propagation_falloff > 1.0:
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
	if bone_idx < 0 or bone_idx >= _bone_count:
		return false

	var skel_xf: Transform3D = skel.global_transform
	if not skel_xf.is_finite() or absf(skel_xf.basis.determinant()) < 1e-9:
		return false
	var skel_inv: Transform3D = skel_xf.affine_inverse()
	var skel_impulse: Vector3 = skel_inv.basis * world_impulse
	if not skel_impulse.is_finite() or skel_impulse.length_squared() <= 1e-12:
		return false

	var hit_pose: Transform3D = skel.get_bone_global_pose(bone_idx)
	var hit_skel_pos: Vector3
	if use_hit_point:
		hit_skel_pos = skel_inv * world_hit_point
	else:
		hit_skel_pos = hit_pose.origin + hit_pose.basis * _lever_vec[bone_idx]

	var injected_any: bool = _inject_bone_impulse(skel, bone_idx, skel_impulse, hit_skel_pos, 1.0)
	if propagation_depth > 0 and propagation_falloff > 0.0:
		var atten: float = propagation_falloff
		var cur_parent: int = _parents[bone_idx]
		for _hop: int in propagation_depth:
			if cur_parent < 0:
				break
			if _inject_bone_impulse(skel, cur_parent, skel_impulse, hit_skel_pos, atten):
				injected_any = true
			cur_parent = _parents[cur_parent]
			atten *= propagation_falloff

		var c_start: int = _child_offsets[bone_idx]
		var c_end: int = _child_offsets[bone_idx + 1]
		var child_atten: float = propagation_falloff * 0.5
		for ci: int in range(c_start, c_end):
			var child_idx: int = _child_indices[ci]
			var child_pose: Transform3D = skel.get_bone_global_pose(child_idx)
			var child_hit: Vector3 = child_pose.origin + child_pose.basis * _lever_vec[child_idx]
			if _inject_bone_impulse(skel, child_idx, skel_impulse, child_hit, child_atten):
				injected_any = true

	if not injected_any:
		return false

	_last_hit_elapsed = 0.0
	_running = true
	active = true
	_last_hit_world_origin = skel_xf * hit_skel_pos
	_last_hit_world_impulse = world_impulse
	_has_last_hit = true
	if debug_draw:
		_ensure_debug_mesh()

	var b_name: StringName = StringName(skel.get_bone_name(bone_idx))
	hit_applied.emit(b_name, world_impulse)
	return true


## Injects a bone-local angular velocity increment (rad/s) directly into `bone_idx`.
func apply_local_angular_impulse(bone_idx: int, local_angular_velocity: Vector3) -> bool:
	if not local_angular_velocity.is_finite() or local_angular_velocity.length_squared() <= 1e-12:
		return false
	var skel := get_skeleton()
	if not is_inside_tree() or not is_instance_valid(skel) or not skel.is_inside_tree():
		return false
	_sync_cache_if_needed(skel)
	if bone_idx < 0 or bone_idx >= _bone_count:
		return false

	_bake_bone_envelope_if_active(bone_idx)
	var new_om: Vector3 = _omega[bone_idx] + local_angular_velocity
	var om_len: float = new_om.length()
	if om_len > max_angular_velocity:
		new_om = new_om * (max_angular_velocity / om_len)
	_omega[bone_idx] = new_om
	_bone_elapsed[bone_idx] = 0.0
	_mark_bone_active(bone_idx)
	_last_hit_elapsed = 0.0
	_running = true
	active = true
	if debug_draw:
		_ensure_debug_mesh()
	hit_applied.emit(StringName(skel.get_bone_name(bone_idx)), Vector3.ZERO)
	return true


## Immediately stops all active springs and returns the modifier to zero-cost idle state.
func clear_reactions() -> void:
	_clear_state_silent()


## Alias for `clear_reactions()`.
func stop() -> void:
	_clear_state_silent()


## Returns true while at least one bone spring is actively reacting.
func is_reacting() -> bool:
	return _running


## Returns the current bone-local exponential-map deflection vector (rad) for `bone_idx`.
func get_bone_angle(bone_idx: int) -> Vector3:
	if bone_idx < 0 or bone_idx >= _bone_count:
		return Vector3.ZERO
	return _theta[bone_idx]


## Returns the current bone-local angular velocity vector (rad/s) for `bone_idx`.
func get_bone_velocity(bone_idx: int) -> Vector3:
	if bone_idx < 0 or bone_idx >= _bone_count:
		return Vector3.ZERO
	return _omega[bone_idx]


## Returns how many bones currently hold spring energy.
func get_active_bone_count() -> int:
	return _active_count


## Returns how many times `_process_modification_with_delta` has executed since creation or reset.
func get_modification_call_count() -> int:
	return _modification_calls


## Resets the modification call counter (useful for idle-cost verification).
func reset_modification_call_count() -> void:
	_modification_calls = 0


## Decomposes `q` into swing angle (x, in [0, pi]) and signed twist angle (y, in [-pi, pi]) about `axis`.
static func decompose_swing_twist(q: Quaternion, axis: Vector3 = Vector3.UP) -> Vector2:
	if not q.is_finite() or q.length_squared() <= 1e-12:
		return Vector2.ZERO
	var u: Vector3 = axis.normalized() if axis.is_finite() and axis.length_squared() > 1e-8 else Vector3.UP
	var qn: Quaternion = q.normalized()
	if qn.w < 0.0:
		qn = -qn
	var qv: Vector3 = Vector3(qn.x, qn.y, qn.z)
	var proj: Vector3 = u * qv.dot(u)
	var q_twist: Quaternion = Quaternion(proj.x, proj.y, proj.z, qn.w)
	if q_twist.length_squared() > 1e-12:
		q_twist = q_twist.normalized()
	else:
		q_twist = Quaternion.IDENTITY
	if q_twist.w < 0.0:
		q_twist = -q_twist
	var q_swing: Quaternion = (qn * q_twist.inverse()).normalized()
	if q_swing.w < 0.0:
		q_swing = -q_swing
	var twist_sin: float = Vector3(q_twist.x, q_twist.y, q_twist.z).dot(u)
	var twist_angle: float = 2.0 * atan2(twist_sin, q_twist.w)
	var swing_sin: float = Vector3(q_swing.x, q_swing.y, q_swing.z).length()
	var swing_angle: float = 2.0 * atan2(swing_sin, q_swing.w)
	return Vector2(swing_angle, twist_angle)


func _process_modification_with_delta(delta: float) -> void:
	_modification_calls += 1
	if not _running:
		active = false
		return
	var skel := get_skeleton()
	if not is_instance_valid(skel):
		_clear_state_silent()
		return
	if is_inside_tree() and get_tree().paused:
		_apply_current_poses_only(skel)
		return
	if not is_finite(delta) or delta <= 0.0:
		_apply_current_poses_only(skel)
		return
	if delta > max_delta:
		delta = max_delta

	if skel.get_version() != _cached_skel_version or skel.get_bone_count() != _bone_count:
		_rebuild_bone_cache()
		if _active_count == 0:
			_finish_reaction()
			return

	_last_hit_elapsed += delta
	var slot: int = 0
	while slot < _active_count:
		var b: int = _active_list[slot]
		var b_elapsed: float = _bone_elapsed[b] + delta
		_bone_elapsed[b] = b_elapsed
		if blend_out_time > 0.0 and b_elapsed >= blend_out_time - 1e-6:
			_theta[b] = Vector3.ZERO
			_omega[b] = Vector3.ZERO
			_bone_elapsed[b] = 0.0
			_active_flags[b] = 0
			_active_count -= 1
			_active_list[slot] = _active_list[_active_count]
			continue

		var prev_th: Vector3 = _theta[b]
		var prev_om: Vector3 = _omega[b]
		var w: float = _freq[b]
		var z: float = _zeta[b]
		var stepped: Vector3 = _step_spring_write(b, prev_th, prev_om, w, z, delta)
		var th: Vector3 = _theta[b]
		var om: Vector3 = _omega[b]
		var th_sq: float = stepped.x  # squared length returned by _step_spring_write
		var may_cross: bool = th_sq > _min_lim_sq[b]
		if not may_cross and delta > LIMIT_SUBSTEP_DT:
			var peak_est: float = prev_th.length() + prev_om.length() * minf(delta, 2.0 / w)
			may_cross = peak_est > _min_lim[b]
		if may_cross:
			if delta > LIMIT_SUBSTEP_DT:
				var substeps: int = mini(32, maxi(ceili(delta / LIMIT_SUBSTEP_DT), ceili((delta * w) / 0.35)))
				var sub_dt: float = delta / float(substeps)
				th = prev_th
				om = prev_om
				for _s: int in substeps:
					th_sq = _step_spring_write(b, th, om, w, z, sub_dt).x
					th = _theta[b]
					om = _omega[b]
					if th_sq > _min_lim_sq[b]:
						_clamp_bone_limits(b)
						th = _theta[b]
						om = _omega[b]
						th_sq = th.length_squared()
			else:
				_clamp_bone_limits(b)
				th = _theta[b]
				om = _omega[b]
				th_sq = th.length_squared()

		if th_sq < ANGLE_EPS_SQ and om.length_squared() < OMEGA_EPS_SQ:
			_theta[b] = Vector3.ZERO
			_omega[b] = Vector3.ZERO
			_bone_elapsed[b] = 0.0
			_active_flags[b] = 0
			_active_count -= 1
			_active_list[slot] = _active_list[_active_count]
			continue

		if th_sq > 1e-14:
			var env_weight: float = _compute_bone_envelope(b_elapsed)
			var angle: float = sqrt(th_sq)
			var applied: float = angle * env_weight
			if applied > 1e-7:
				var delta_q := Quaternion(th / angle, applied)
				skel.set_bone_pose_rotation(b, (skel.get_bone_pose_rotation(b) * delta_q).normalized())
		slot += 1

	if _active_count == 0:
		_finish_reaction()
		return

	if debug_draw:
		_update_debug_mesh(skel)


func _compute_bone_envelope(elapsed: float) -> float:
	if blend_out_time <= 0.0:
		return 1.0
	var tail_start: float = blend_out_time * blend_out_tail_start
	if elapsed <= tail_start:
		return 1.0
	var span: float = maxf(blend_out_time - tail_start, 1e-6)
	var u: float = clampf((elapsed - tail_start) / span, 0.0, 1.0)
	return 1.0 - u * u * (3.0 - 2.0 * u)


func _bake_bone_envelope_if_active(bone_idx: int) -> void:
	if _active_flags[bone_idx] == 0:
		return
	var prev_env: float = _compute_bone_envelope(_bone_elapsed[bone_idx])
	if prev_env < 1.0:
		_theta[bone_idx] = _theta[bone_idx] * prev_env
		_omega[bone_idx] = _omega[bone_idx] * prev_env


func _apply_current_poses_only(skel: Skeleton3D) -> void:
	for slot: int in _active_count:
		var b: int = _active_list[slot]
		var th: Vector3 = _theta[b]
		var th_sq: float = th.length_squared()
		if th_sq > 1e-14:
			var env_weight: float = _compute_bone_envelope(_bone_elapsed[b])
			var angle: float = sqrt(th_sq)
			var applied: float = angle * env_weight
			if applied > 1e-7:
				var delta_q := Quaternion(th / angle, applied)
				skel.set_bone_pose_rotation(b, (skel.get_bone_pose_rotation(b) * delta_q).normalized())


func _step_spring_write(b: int, th0: Vector3, om0: Vector3, w: float, z: float, dt: float) -> Vector3:
	var th: Vector3
	var om: Vector3
	if absf(z - 1.0) < 1e-5:
		var e: float = exp(-w * dt)
		var c: Vector3 = om0 + th0 * w
		th = (th0 + c * dt) * e
		om = (om0 - c * (w * dt)) * e
	elif z < 1.0:
		var wd: float = w * sqrt(1.0 - z * z)
		var zw: float = z * w
		var e: float = exp(-zw * dt)
		var cs: float = cos(wd * dt)
		var sn: float = sin(wd * dt)
		var b_vec: Vector3 = (om0 + th0 * zw) / wd
		th = (th0 * cs + b_vec * sn) * e
		om = ((b_vec * wd - th0 * zw) * cs - (th0 * wd + b_vec * zw) * sn) * e
	else:
		var al: float = w * sqrt(z * z - 1.0)
		var r1: float = -z * w + al
		var r2: float = -z * w - al
		var c1: Vector3 = (om0 - th0 * r2) / (2.0 * al)
		var c2: Vector3 = th0 - c1
		var e1: float = exp(r1 * dt)
		var e2: float = exp(r2 * dt)
		th = c1 * e1 + c2 * e2
		om = c1 * (r1 * e1) + c2 * (r2 * e2)
	_theta[b] = th
	_omega[b] = om
	return Vector3(th.length_squared(), 0.0, 0.0)


func _clamp_bone_limits(b: int) -> bool:
	var th: Vector3 = _theta[b]
	var phi: float = th.length()
	if phi <= 1e-8:
		return false
	var swing_lim: float = _swing_limit[b]
	var twist_lim: float = _twist_limit[b]
	var q: Quaternion = Quaternion(th / phi, minf(phi, MAX_LIMIT_RAD))
	if q.w < 0.0:
		q = -q
	var qv: Vector3 = Vector3(q.x, q.y, q.z)
	var proj: Vector3 = twist_axis * qv.dot(twist_axis)
	var q_twist: Quaternion = Quaternion(proj.x, proj.y, proj.z, q.w)
	if q_twist.length_squared() > 1e-12:
		q_twist = q_twist.normalized()
	else:
		q_twist = Quaternion.IDENTITY
	if q_twist.w < 0.0:
		q_twist = -q_twist
	var q_swing: Quaternion = (q * q_twist.inverse()).normalized()
	if q_swing.w < 0.0:
		q_swing = -q_swing

	var twist_sin: float = Vector3(q_twist.x, q_twist.y, q_twist.z).dot(twist_axis)
	var twist_angle: float = 2.0 * atan2(twist_sin, q_twist.w)
	var swing_vec: Vector3 = Vector3(q_swing.x, q_swing.y, q_swing.z)
	var swing_sin: float = swing_vec.length()
	var swing_angle: float = 2.0 * atan2(swing_sin, q_swing.w)

	var clamped_twist: bool = absf(twist_angle) > twist_lim
	var clamped_swing: bool = swing_angle > swing_lim
	if not clamped_twist and not clamped_swing and phi <= MAX_LIMIT_RAD:
		return false

	var om: Vector3 = _omega[b]
	if clamped_twist:
		var clamped_ta: float = clampf(twist_angle, -twist_lim, twist_lim)
		q_twist = Quaternion(twist_axis, clamped_ta)
		var om_twist: float = om.dot(twist_axis)
		if (twist_angle > 0.0 and om_twist > 0.0) or (twist_angle < 0.0 and om_twist < 0.0):
			om -= twist_axis * om_twist
	if clamped_swing:
		if swing_sin > 1e-8:
			var swing_axis: Vector3 = swing_vec / swing_sin
			q_swing = Quaternion(swing_axis, swing_lim)
			var om_swing: float = om.dot(swing_axis)
			if om_swing > 0.0:
				om -= swing_axis * om_swing
		else:
			q_swing = Quaternion.IDENTITY

	var q_out: Quaternion = (q_swing * q_twist).normalized()
	if q_out.w < 0.0:
		q_out = -q_out
	var ov: Vector3 = Vector3(q_out.x, q_out.y, q_out.z)
	var osin: float = ov.length()
	var oang: float = 2.0 * atan2(osin, q_out.w)
	_theta[b] = (ov / osin) * oang if osin > 1e-8 else Vector3.ZERO
	_omega[b] = om
	return true


func _inject_bone_impulse(
	skel: Skeleton3D,
	bone_idx: int,
	skel_impulse: Vector3,
	hit_skel_pos: Vector3,
	attenuation: float
) -> bool:
	var pose: Transform3D = skel.get_bone_global_pose(bone_idx)
	var bone_basis: Basis = pose.basis.orthonormalized()
	var r_skel: Vector3 = hit_skel_pos - pose.origin
	var r_len: float = r_skel.length()
	if r_len < MIN_LEVER_M:
		r_skel = bone_basis * _lever_vec[bone_idx]
		r_len = r_skel.length()
	elif r_len > MAX_LEVER_M:
		r_skel = r_skel * (MAX_LEVER_M / r_len)
	var tau_skel: Vector3 = r_skel.cross(skel_impulse * attenuation)
	if tau_skel.length_squared() < 1e-10:
		# Axial hit along the lever: fall back to a deterministic perpendicular lever so the joint still yields.
		var fallback: Vector3 = bone_basis * (Vector3.RIGHT if absf(twist_axis.dot(Vector3.RIGHT)) < 0.9 else Vector3.FORWARD)
		tau_skel = (fallback * MIN_LEVER_M).cross(skel_impulse * attenuation)
		if tau_skel.length_squared() < 1e-12:
			return false
	var local_tau: Vector3 = bone_basis.transposed() * tau_skel
	var delta_om: Vector3 = local_tau / _inertia[bone_idx]
	if not delta_om.is_finite() or delta_om.length_squared() <= 1e-12:
		return false
	_bake_bone_envelope_if_active(bone_idx)
	var new_om: Vector3 = _omega[bone_idx] + delta_om
	var om_len: float = new_om.length()
	if om_len > max_angular_velocity:
		new_om = new_om * (max_angular_velocity / om_len)
	_omega[bone_idx] = new_om
	_bone_elapsed[bone_idx] = 0.0
	_mark_bone_active(bone_idx)
	return true


func _mark_bone_active(bone_idx: int) -> void:
	if _active_flags[bone_idx] == 0:
		_active_flags[bone_idx] = 1
		_active_list[_active_count] = bone_idx
		_active_count += 1


func _finish_reaction() -> void:
	_clear_state_silent()
	hit_finished.emit()


func _clear_state_silent() -> void:
	for slot: int in _active_count:
		var b: int = _active_list[slot]
		if b >= 0 and b < _bone_count:
			_theta[b] = Vector3.ZERO
			_omega[b] = Vector3.ZERO
			_bone_elapsed[b] = 0.0
			_active_flags[b] = 0
	_active_count = 0
	_last_hit_elapsed = 0.0
	_running = false
	_has_last_hit = false
	active = false
	_clear_debug_mesh_once()


func _sync_cache_if_needed(skel: Skeleton3D) -> void:
	if skel.get_version() != _cached_skel_version or skel.get_bone_count() != _bone_count:
		_rebuild_bone_cache()


func _clear_bone_cache() -> void:
	_bone_count = 0
	_cached_skel_version = -1
	_parents.resize(0)
	_child_offsets.resize(0)
	_child_indices.resize(0)
	_theta.resize(0)
	_omega.resize(0)
	_bone_elapsed.resize(0)
	_freq.resize(0)
	_zeta.resize(0)
	_inertia.resize(0)
	_lever_vec.resize(0)
	_default_lever_vec.resize(0)
	_default_length.resize(0)
	_swing_limit.resize(0)
	_twist_limit.resize(0)
	_min_lim.resize(0)
	_min_lim_sq.resize(0)
	_active_flags.resize(0)
	_active_list.resize(0)
	_active_count = 0


func _rebuild_bone_cache() -> void:
	var skel := get_skeleton()
	if not is_instance_valid(skel):
		_clear_bone_cache()
		return
	var count: int = skel.get_bone_count()
	_bone_count = count
	_cached_skel_version = skel.get_version()
	_parents.resize(count)
	_child_offsets.resize(count + 1)
	_theta.resize(count)
	_omega.resize(count)
	_bone_elapsed.resize(count)
	_freq.resize(count)
	_zeta.resize(count)
	_inertia.resize(count)
	_lever_vec.resize(count)
	_default_lever_vec.resize(count)
	_default_length.resize(count)
	_swing_limit.resize(count)
	_twist_limit.resize(count)
	_min_lim.resize(count)
	_min_lim_sq.resize(count)
	_active_flags.resize(count)
	_active_list.resize(count)
	_active_count = 0

	var child_counts := PackedInt32Array()
	child_counts.resize(count)
	child_counts.fill(0)
	for i: int in count:
		var p: int = skel.get_bone_parent(i)
		_parents[i] = p
		if p >= 0 and p < count:
			child_counts[p] += 1
		_theta[i] = Vector3.ZERO
		_omega[i] = Vector3.ZERO
		_bone_elapsed[i] = 0.0
		_active_flags[i] = 0

	var total_children: int = 0
	for i: int in count:
		_child_offsets[i] = total_children
		total_children += child_counts[i]
	_child_offsets[count] = total_children
	_child_indices.resize(total_children)
	var write_cursor := PackedInt32Array()
	write_cursor.resize(count)
	for i: int in count:
		write_cursor[i] = _child_offsets[i]
	for i: int in count:
		var p: int = _parents[i]
		if p >= 0 and p < count:
			var pos: int = write_cursor[p]
			_child_indices[pos] = i
			write_cursor[p] = pos + 1

	for i: int in count:
		var c0: int = _child_offsets[i]
		var c1: int = _child_offsets[i + 1]
		if c1 > c0:
			var avg := Vector3.ZERO
			for ci: int in range(c0, c1):
				avg += skel.get_bone_rest(_child_indices[ci]).origin
			avg /= float(c1 - c0)
			var seg_len: float = clampf(avg.length(), MIN_LEVER_M, MAX_LEVER_M)
			_default_length[i] = seg_len
			_default_lever_vec[i] = avg * 0.5 if avg.length_squared() > 1e-6 else twist_axis * (seg_len * 0.5)
		else:
			_default_length[i] = DEFAULT_LEAF_LENGTH_M
			_default_lever_vec[i] = twist_axis * (DEFAULT_LEAF_LENGTH_M * 0.5)

	_apply_all_configs()


func _apply_all_configs() -> void:
	var skel := get_skeleton()
	if not is_instance_valid(skel) or _bone_count == 0:
		return
	for i: int in _bone_count:
		_apply_bone_config_index(i, StringName(skel.get_bone_name(i)))


func _apply_single_config_by_name(bone_name: StringName) -> void:
	var skel := get_skeleton()
	if not is_instance_valid(skel):
		return
	_sync_cache_if_needed(skel)
	var idx: int = skel.find_bone(bone_name)
	if idx >= 0 and idx < _bone_count:
		_apply_bone_config_index(idx, bone_name)


func _apply_bone_config_index(i: int, bone_name: StringName) -> void:
	var cfg: Dictionary = _bone_configs.get(bone_name, {}) as Dictionary
	var freq: float = float(cfg.get("freq", default_frequency))
	var zeta: float = float(cfg.get("zeta", default_damping_ratio))
	var mass: float = float(cfg.get("mass", default_mass))
	var swing: float = float(cfg.get("swing", default_swing_limit_rad))
	var twist: float = float(cfg.get("twist", default_twist_limit_rad))
	var seg_len: float = float(cfg.get("length", _default_length[i]))
	_freq[i] = freq
	_zeta[i] = zeta
	_inertia[i] = maxf((1.0 / 3.0) * mass * seg_len * seg_len, MIN_INERTIA)
	var def_lev: Vector3 = _default_lever_vec[i]
	if cfg.has("length"):
		var dir: Vector3 = def_lev.normalized() if def_lev.length_squared() > 1e-8 else twist_axis
		_lever_vec[i] = dir * (seg_len * 0.5)
	else:
		_lever_vec[i] = def_lev
	_swing_limit[i] = swing
	_twist_limit[i] = twist
	var min_lim: float = minf(swing, twist)
	_min_lim[i] = min_lim
	_min_lim_sq[i] = min_lim * min_lim


func _ensure_debug_mesh() -> void:
	if not debug_draw or _debug_node != null or not is_inside_tree():
		return
	_debug_mesh = ImmediateMesh.new()
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = true
	mat.no_depth_test = true
	_debug_node = MeshInstance3D.new()
	_debug_node.name = "AaaHitReactionDebug"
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


func _update_debug_mesh(skel: Skeleton3D) -> void:
	_ensure_debug_mesh()
	if _debug_mesh == null:
		return
	_debug_mesh.clear_surfaces()
	var has_bone_lines: bool = false
	for bi: int in _bone_count:
		if _parents[bi] >= 0:
			has_bone_lines = true
			break
	if not has_bone_lines and not _has_last_hit:
		_debug_dirty_cleared = true
		return
	_debug_dirty_cleared = false
	var skel_xf: Transform3D = skel.global_transform
	_debug_mesh.surface_begin(Mesh.PRIMITIVE_LINES)
	for i: int in _bone_count:
		var p: int = _parents[i]
		if p < 0:
			continue
		var p0: Vector3 = skel_xf * skel.get_bone_global_pose(p).origin
		var p1: Vector3 = skel_xf * skel.get_bone_global_pose(i).origin
		var ratio: float = 0.0
		if _active_flags[p] != 0:
			var lim: float = maxf(_swing_limit[p], 0.05)
			var p_env: float = _compute_bone_envelope(_bone_elapsed[p])
			ratio = clampf(_theta[p].length() * p_env / lim, 0.0, 1.0)
		var col: Color = Color(0.15 + 0.85 * ratio, 0.90 - 0.70 * ratio, 0.20 * (1.0 - ratio))
		_debug_mesh.surface_set_color(col)
		_debug_mesh.surface_add_vertex(p0)
		_debug_mesh.surface_set_color(col)
		_debug_mesh.surface_add_vertex(p1)
	if _has_last_hit:
		var hit_env: float = _compute_bone_envelope(_last_hit_elapsed)
		var tip: Vector3 = _last_hit_world_origin + _last_hit_world_impulse.normalized() * (0.45 * hit_env)
		_debug_mesh.surface_set_color(Color(1.0, 0.25, 0.15))
		_debug_mesh.surface_add_vertex(_last_hit_world_origin)
		_debug_mesh.surface_set_color(Color(1.0, 0.85, 0.2))
		_debug_mesh.surface_add_vertex(tip)
	_debug_mesh.surface_end()
