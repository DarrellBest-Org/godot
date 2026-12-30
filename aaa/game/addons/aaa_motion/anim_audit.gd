class_name AaaAnimAudit
extends RefCounted
## Offline animation auditor (G10): checks clips on a Skeleton3D for foot slide while planted,
## foot ground penetration, open loops, joints past their limits, pops, and non-finite keyframes.
##
## Evaluates Animation tracks directly against Skeleton3D rest poses without mutating the live
## skeleton or AnimationPlayer, without requiring the nodes to be in the SceneTree, and with zero
## runtime cost when unused (no autoload, no _process, no background threads, no global state).
## Two instances can run independently with different thresholds.

const MAX_DURATION_S := 3600.0
const MAX_SAMPLES := 200000
const MAX_ENTRIES := 10000000

const DEBUG_COLOR_SWING := Color(0.15, 0.72, 0.92)
const DEBUG_COLOR_PLANT := Color(0.18, 0.82, 0.34)
const DEBUG_COLOR_SLIDE := Color(0.92, 0.18, 0.16)
const DEBUG_COLOR_PENETRATION := Color(0.90, 0.15, 0.85)
const DEBUG_COLOR_POP := Color(0.98, 0.86, 0.14)

## Sample rate in Hz used to evaluate each clip.
var sample_fps: float = 60.0
## Ground plane height in metres (skeleton/character root space).
var ground_y: float = 0.0
## Vertical offset in metres from a foot bone origin down to the sole.
var foot_sole_offset: float = 0.0
## Sole clearance in metres at or below which a foot is considered planted.
var plant_height_m: float = 0.02
## Maximum allowed horizontal travel in metres during one contiguous planted contact (1 cm passes, 2 cm fails).
var max_foot_slide_m: float = 0.015
## Maximum allowed sole depth below ground_y in metres.
var max_penetration_m: float = 0.005
## Maximum allowed local bone position gap in metres between t = 0 and t = length on looping clips.
var max_loop_pos_m: float = 0.01
## Maximum allowed local bone rotation gap in degrees between t = 0 and t = length on looping clips.
var max_loop_rot_deg: float = 2.0
## Maximum allowed local bone scale gap between t = 0 and t = length on looping clips.
var max_loop_scale: float = 0.01
## When true, root bones may translate horizontally (X, Z) over a looping clip while Y, rotation and children must close.
var allow_root_motion_xz: bool = true
## Maximum central-difference linear discontinuity in metres before flagging a pop.
var max_pop_pos_m: float = 0.04
## Maximum central-difference rotational discontinuity in degrees before flagging a pop.
var max_pop_rot_deg: float = 15.0
## Instantaneous linear speed ceiling in m/s for catching 1-frame pops even when oversampled.
var max_pop_speed_mps: float = 12.0
## Instantaneous angular speed ceiling in deg/s for catching 1-frame rotational pops even when oversampled.
var max_pop_ang_speed_dps: float = 900.0
## Optional in-place clip travel velocity in m/s added to world positions (Vector3.ZERO for root-motion clips).
var stride_velocity: Vector3 = Vector3.ZERO
## Explicit foot bone names; when empty, bones matching foot/ankle/toe heuristics are auto-detected.
var foot_bones: PackedStringArray = PackedStringArray()
## Per-bone angular limits relative to rest pose in degrees (gimbal-free rotation vector components):
##   bone_name -> {"min": [x, y, z], "max": [x, y, z], "max_angle_deg": float}
var joint_limits: Dictionary = {}
## Apply conservative axis-agnostic anatomical swing limits to standard humanoid bone names when not overridden.
var use_default_limits: bool = true
## Include per-foot time/height/speed/planted/position traces in the clip report (for plotting and debug meshes).
var include_traces: bool = false

var _config_error: String = ""


## Builds a configured auditor from a JSON/Dictionary map (missing keys keep defaults; bad types record an error).
## Uses bare `new()` (not the global `class_name`) so the script also compiles via dynamic `GDScript.reload()` in
## external projects that do not register `AaaAnimAudit` in `global_script_class_cache.cfg`.
static func from_dict(cfg: Dictionary) -> RefCounted:
	var auditor: Variant = new()
	auditor.call(&"apply_dict", cfg)
	return auditor as RefCounted


## Applies a Dictionary of config overrides safely without throwing on malformed JSON types; returns "" or an error.
func apply_dict(cfg: Dictionary) -> String:
	_config_error = ""
	var float_fields := [
		"sample_fps", "ground_y", "foot_sole_offset", "plant_height_m", "max_foot_slide_m",
		"max_penetration_m", "max_loop_pos_m", "max_loop_rot_deg", "max_loop_scale",
		"max_pop_pos_m", "max_pop_rot_deg", "max_pop_speed_mps", "max_pop_ang_speed_dps",
	]
	for fname: String in float_fields:
		if cfg.has(fname):
			var raw: Variant = cfg[fname]
			if not _is_number(raw):
				_config_error = "%s must be a number." % fname
				return _config_error
			set(fname, float(raw))
	var bool_fields := ["allow_root_motion_xz", "use_default_limits", "include_traces"]
	for bname: String in bool_fields:
		if cfg.has(bname):
			var raw_b: Variant = cfg[bname]
			if not (raw_b is bool):
				_config_error = "%s must be a bool." % bname
				return _config_error
			set(bname, raw_b as bool)
	if cfg.has("stride_velocity"):
		var sv: Variant = cfg["stride_velocity"]
		if not _is_vec3_like(sv):
			_config_error = "stride_velocity must be a Vector3 or 3-number Array."
			return _config_error
		stride_velocity = _to_vec3(sv)
	if cfg.has("foot_bones"):
		var raw_fb: Variant = cfg["foot_bones"]
		if not (raw_fb is Array):
			_config_error = "foot_bones must be an Array of bone names."
			return _config_error
		var fb := PackedStringArray()
		for item: Variant in (raw_fb as Array):
			if not (item is String or item is StringName):
				_config_error = "foot_bones entries must be strings."
				return _config_error
			fb.append(String(item))
		foot_bones = fb
	if cfg.has("joint_limits"):
		var raw_jl: Variant = cfg["joint_limits"]
		if not (raw_jl is Dictionary):
			_config_error = "joint_limits must be a Dictionary."
			return _config_error
		joint_limits = (raw_jl as Dictionary).duplicate(true)
	return validate_config()


## Validates all numeric parameters and joint limits; returns "" when valid, or an error description.
func validate_config() -> String:
	if _config_error != "":
		return _config_error
	if not is_finite(sample_fps) or sample_fps <= 0.0 or sample_fps > 1000.0:
		return "sample_fps must be finite in (0, 1000] Hz."
	if not is_finite(ground_y) or not is_finite(foot_sole_offset):
		return "ground_y and foot_sole_offset must be finite metres."
	if not _vec3_finite(stride_velocity):
		return "stride_velocity must have finite components."
	var non_neg := [
		["plant_height_m", plant_height_m],
		["max_foot_slide_m", max_foot_slide_m],
		["max_penetration_m", max_penetration_m],
		["max_loop_pos_m", max_loop_pos_m],
		["max_loop_rot_deg", max_loop_rot_deg],
		["max_loop_scale", max_loop_scale],
		["max_pop_pos_m", max_pop_pos_m],
		["max_pop_rot_deg", max_pop_rot_deg],
		["max_pop_speed_mps", max_pop_speed_mps],
		["max_pop_ang_speed_dps", max_pop_ang_speed_dps],
	]
	for pair: Array in non_neg:
		var val: float = float(pair[1])
		if not is_finite(val) or val < 0.0:
			return "%s must be finite and >= 0." % str(pair[0])
	for bkey: Variant in joint_limits:
		var entry: Variant = joint_limits[bkey]
		if not (entry is Dictionary):
			return "joint_limits[%s] must be a Dictionary." % str(bkey)
		var d: Dictionary = entry as Dictionary
		if d.has("max_angle_deg"):
			var raw_ang: Variant = d["max_angle_deg"]
			if not _is_number(raw_ang):
				return "joint_limits[%s].max_angle_deg must be a number." % str(bkey)
			var ang: float = float(raw_ang)
			if not is_finite(ang) or ang < 0.0 or ang > 180.0:
				return "joint_limits[%s].max_angle_deg must be finite in [0, 180]." % str(bkey)
		if d.has("min") or d.has("max"):
			if not (d.has("min") and d.has("max")):
				return "joint_limits[%s] requires both min and max." % str(bkey)
			if not _is_vec3_like(d["min"]) or not _is_vec3_like(d["max"]):
				return "joint_limits[%s] min/max must be Vector3 or 3-number Array." % str(bkey)
			var lo := _to_vec3(d["min"])
			var hi := _to_vec3(d["max"])
			if not _vec3_finite(lo) or not _vec3_finite(hi):
				return "joint_limits[%s] min/max must be finite." % str(bkey)
			if lo.x > hi.x or lo.y > hi.y or lo.z > hi.z:
				return "joint_limits[%s] min must be <= max on every axis." % str(bkey)
	return ""


## Audits one Animation against `skeleton` without modifying either resource or node.
## When `anim_root` is provided, only tracks whose relative node path resolves to `skeleton` are bound.
func audit_animation(
		skeleton: Skeleton3D,
		anim: Animation,
		clip_name: String = "",
		skeleton_xform: Transform3D = Transform3D.IDENTITY,
		anim_root: Node = null,
) -> Dictionary:
	var cfg_err := validate_config()
	if cfg_err != "":
		return {"ok": false, "passed": false, "clip": clip_name, "error": cfg_err, "faults": []}
	if skeleton == null or skeleton.get_bone_count() < 1:
		return {"ok": false, "passed": false, "clip": clip_name, "error": "Skeleton3D is null or has no bones.", "faults": []}
	if anim == null:
		return {"ok": false, "passed": false, "clip": clip_name, "error": "Animation is null.", "faults": []}

	var t0_usec := Time.get_ticks_usec()
	var mem_start := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var bone_count := skeleton.get_bone_count()
	var bone_names := PackedStringArray()
	var parents := PackedInt32Array()
	var rest_pos := PackedVector3Array()
	var rest_rot: Array[Quaternion] = []
	var rest_scl := PackedVector3Array()
	bone_names.resize(bone_count)
	parents.resize(bone_count)
	rest_pos.resize(bone_count)
	rest_rot.resize(bone_count)
	rest_scl.resize(bone_count)
	for b in bone_count:
		bone_names[b] = skeleton.get_bone_name(b)
		parents[b] = skeleton.get_bone_parent(b)
		var rest := skeleton.get_bone_rest(b)
		rest_pos[b] = rest.origin
		rest_rot[b] = rest.basis.orthonormalized().get_rotation_quaternion().normalized()
		rest_scl[b] = rest.basis.get_scale()

	var order := _topological_order(parents)
	for requested in foot_bones:
		if skeleton.find_bone(requested) < 0:
			return {
				"ok": false, "passed": false, "clip": clip_name,
				"error": "Requested foot bone '%s' was not found." % requested, "faults": [],
			}
	var foot_indices := _resolve_foot_bones(skeleton, bone_names)
	var foot_names := PackedStringArray()
	for fi in foot_indices:
		foot_names.append(bone_names[fi])

	var duration := anim.length
	if not is_finite(duration) or duration <= 0.0:
		var empty_ms := (Time.get_ticks_usec() - t0_usec) / 1000.0
		return {
			"ok": true, "passed": true, "clip": clip_name, "duration": 0.0, "sample_fps": sample_fps,
			"samples": 0, "bone_count": bone_count, "foot_bones": Array(foot_names), "faults": [],
			"summary": _summarize_faults([]), "cpu_ms": empty_ms, "working_memory_bytes": 0,
		}
	if duration > MAX_DURATION_S:
		return {
			"ok": false, "passed": false, "clip": clip_name,
			"error": "Clip duration %.2f s exceeds limit %.0f s." % [duration, MAX_DURATION_S], "faults": [],
		}

	var est_steps := duration * sample_fps
	if est_steps > float(MAX_SAMPLES - 1):
		return {
			"ok": false, "passed": false, "clip": clip_name,
			"error": "Clip requires %.0f samples (limit %d)." % [est_steps + 1.0, MAX_SAMPLES], "faults": [],
		}
	var step_count := maxi(2, roundi(est_steps))
	var n_samples := step_count + 1
	if n_samples * bone_count > MAX_ENTRIES:
		return {
			"ok": false, "passed": false, "clip": clip_name,
			"error": "Clip buffer %d entries exceeds limit %d." % [n_samples * bone_count, MAX_ENTRIES], "faults": [],
		}

	var dt := duration / float(step_count)
	var looping := anim.loop_mode == Animation.LOOP_LINEAR
	var motion_scale := skeleton.motion_scale if is_finite(skeleton.motion_scale) else 1.0

	var faults: Array[Dictionary] = []
	var non_finite_seen := {}

	# Pre-scan and bind tracks once per clip: rejects non-finite/degenerate keys and keys-past-length before
	# calling Animation.*_track_interpolate (preventing Quaternion::slerp and track-unavailable engine ERRORs).
	var track_ids := PackedInt32Array()
	var track_bones := PackedInt32Array()
	var track_types := PackedInt32Array()
	var track_safe_rot := PackedByteArray()  # 1 = use manual normalized slerp instead of engine slerp
	for ti in anim.get_track_count():
		if not anim.track_is_enabled(ti):
			continue
		var key_count := anim.track_get_key_count(ti)
		if key_count <= 0:
			continue
		var ttype := anim.track_get_type(ti)
		if ttype != Animation.TYPE_POSITION_3D and ttype != Animation.TYPE_ROTATION_3D and ttype != Animation.TYPE_SCALE_3D:
			continue
		var path := anim.track_get_path(ti)
		if path.get_subname_count() != 1:
			continue
		if anim_root != null and _resolve_track_node(anim_root, path) != skeleton:
			continue
		var bname := String(path.get_subname(0))
		var bidx := skeleton.find_bone(bname)
		if bidx < 0:
			continue
		var first_kt := anim.track_get_key_time(ti, 0)
		if not is_finite(first_kt):
			_record_non_finite(faults, non_finite_seen, clip_name, bone_names[bidx], 0.0, _track_field(ttype))
			continue
		if not is_equal_approx(first_kt, duration) and first_kt > duration:
			continue
		var scan := _scan_track_keys(anim, ti, ttype, key_count, clip_name, bone_names[bidx], faults, non_finite_seen)
		if scan < 0:
			continue  # corrupt track recorded as non_finite; bone stays at rest pose with zero engine errors
		track_ids.append(ti)
		track_bones.append(bidx)
		track_types.append(ttype)
		track_safe_rot.append(1 if scan == 1 else 0)

	var sample_times := PackedFloat64Array()
	sample_times.resize(n_samples)

	# Flat buffers: [sample * bone_count + bone] to avoid nested per-frame allocations.
	var total_entries := n_samples * bone_count
	var world_pos := PackedVector3Array()
	world_pos.resize(total_entries)
	var local_pos_m := PackedVector3Array()
	local_pos_m.resize(total_entries)
	var local_rot: Array[Quaternion] = []
	local_rot.resize(total_entries)
	var first_pos := PackedVector3Array()
	var last_pos := PackedVector3Array()
	var first_scl := PackedVector3Array()
	var last_scl := PackedVector3Array()
	var first_parent_scale := PackedVector3Array()
	first_pos.resize(bone_count)
	last_pos.resize(bone_count)
	first_scl.resize(bone_count)
	last_scl.resize(bone_count)
	first_parent_scale.resize(bone_count)

	# Reusable per-frame scratch buffers.
	var cur_pos := PackedVector3Array()
	var cur_rot: Array[Quaternion] = []
	var cur_scl := PackedVector3Array()
	var global_xf: Array[Transform3D] = []
	cur_pos.resize(bone_count)
	cur_rot.resize(bone_count)
	cur_scl.resize(bone_count)
	global_xf.resize(bone_count)

	var mem_peak := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var track_count := track_ids.size()
	for s in n_samples:
		var t := duration if s == step_count else float(s) * dt
		sample_times[s] = t
		for b in bone_count:
			cur_pos[b] = rest_pos[b]
			cur_rot[b] = rest_rot[b]
			cur_scl[b] = rest_scl[b]
		for k in track_count:
			var ti := track_ids[k]
			var bi := track_bones[k]
			var tt := track_types[k]
			if tt == Animation.TYPE_POSITION_3D:
				var p := anim.position_track_interpolate(ti, t) * motion_scale
				if _vec3_finite(p):
					cur_pos[bi] = p
				else:
					_record_non_finite(faults, non_finite_seen, clip_name, bone_names[bi], t, "position")
			elif tt == Animation.TYPE_ROTATION_3D:
				var q := _sample_unnormalized_rot(anim, ti, t) if track_safe_rot[k] != 0 else anim.rotation_track_interpolate(ti, t)
				if _quat_finite(q) and q.length_squared() > 1e-12:
					cur_rot[bi] = q.normalized()
				else:
					_record_non_finite(faults, non_finite_seen, clip_name, bone_names[bi], t, "rotation")
			else:
				var sc := anim.scale_track_interpolate(ti, t)
				if _vec3_finite(sc):
					cur_scl[bi] = sc
				else:
					_record_non_finite(faults, non_finite_seen, clip_name, bone_names[bi], t, "scale")

		var stride_offset := stride_velocity * t
		var base_idx := s * bone_count
		for oi in order.size():
			var b := order[oi]
			var p_idx := parents[b]
			var sc_b := cur_scl[b]
			var basis := Basis(cur_rot[b]) if sc_b == Vector3.ONE else Basis(cur_rot[b]) * Basis.from_scale(sc_b)
			var local_xf := Transform3D(basis, cur_pos[b])
			var is_root := p_idx < 0 or p_idx >= bone_count
			var gxf := skeleton_xform * local_xf if is_root else global_xf[p_idx] * local_xf
			global_xf[b] = gxf
			world_pos[base_idx + b] = gxf.origin + stride_offset
			local_rot[base_idx + b] = cur_rot[b]
			if is_root:
				local_pos_m[base_idx + b] = skeleton_xform.basis * cur_pos[b]
				if s == 0:
					first_parent_scale[b] = skeleton_xform.basis.get_scale()
			else:
				var p_scale := global_xf[p_idx].basis.get_scale()
				local_pos_m[base_idx + b] = cur_pos[b] * p_scale
				if s == 0:
					first_parent_scale[b] = p_scale
		if s == 0:
			for b in bone_count:
				first_pos[b] = cur_pos[b]
				first_scl[b] = cur_scl[b]
		if s == step_count:
			for b in bone_count:
				last_pos[b] = cur_pos[b]
				last_scl[b] = cur_scl[b]

	mem_peak = maxi(mem_peak, int(Performance.get_monitor(Performance.MEMORY_STATIC)))

	# 1 & 2. Foot slide and ground penetration (per-foot root ancestor + stride_velocity seam delta).
	var traces := {}
	var stride_delta_xz := Vector3(stride_velocity.x, 0.0, stride_velocity.z) * duration
	for fi in foot_indices:
		var foot_delta_xz := stride_delta_xz
		if looping and allow_root_motion_xz:
			var rb := _root_ancestor(parents, fi)
			if rb >= 0:
				var d_root := (world_pos[step_count * bone_count + rb] - stride_velocity * duration) - world_pos[rb]
				foot_delta_xz += Vector3(d_root.x, 0.0, d_root.z)
		var trace := _check_foot(
				clip_name, bone_names[fi], fi, bone_count, n_samples, dt,
				sample_times, world_pos, looping, foot_delta_xz, faults,
		)
		if include_traces:
			traces[bone_names[fi]] = trace

	# 3. Loop closure (LOOP_LINEAR only, in character-space metres).
	if looping:
		_check_loop(clip_name, duration, bone_names, parents, first_pos, last_pos, local_rot, first_scl, last_scl,
				first_parent_scale, skeleton_xform, bone_count, step_count, faults)

	# 4. Joint limits (gimbal-free rotation vector components + total swing angle).
	var resolved_limits := _resolve_joint_limits(bone_names)
	for b in bone_count:
		var lim: Variant = resolved_limits[b]
		if lim != null:
			_check_joint_limits(clip_name, bone_names[b], b, bone_count, n_samples, sample_times,
					rest_rot[b], local_rot, lim as Dictionary, faults)

	# 5. Pops (on local scaled bone positions and local bone rotations so descendants never inherit ancestor pops).
	_check_pops(clip_name, bone_names, bone_count, n_samples, dt, sample_times,
			local_pos_m, world_pos, local_rot, looping, faults)

	faults.sort_custom(_fault_less)
	var elapsed_ms := (Time.get_ticks_usec() - t0_usec) / 1000.0
	var out := {
		"ok": true,
		"passed": faults.is_empty(),
		"clip": clip_name,
		"duration": duration,
		"sample_fps": sample_fps,
		"samples": n_samples,
		"bone_count": bone_count,
		"foot_bones": Array(foot_names),
		"faults": faults,
		"summary": _summarize_faults(faults),
		"cpu_ms": elapsed_ms,
		"working_memory_bytes": maxi(0, mem_peak - mem_start),
	}
	if include_traces:
		out["foot_traces"] = traces
	return out


## Audits every non-RESET animation on `player` against `skeleton` in sorted name order.
func audit_player(
		skeleton: Skeleton3D,
		player: AnimationPlayer,
		skeleton_xform: Transform3D = Transform3D.IDENTITY,
		anim_root: Node = null,
) -> Dictionary:
	var cfg_err := validate_config()
	if cfg_err != "":
		return {"ok": false, "passed": false, "error": cfg_err, "clips": [], "faults": []}
	if skeleton == null or player == null:
		return {"ok": false, "passed": false, "error": "Skeleton3D and AnimationPlayer are required.", "clips": [], "faults": []}
	var listed := Array(player.get_animation_list())
	listed.sort()
	var clip_names: Array[String] = []
	for item: Variant in listed:
		var cname := str(item)
		if cname != "RESET" or listed.size() == 1:
			clip_names.append(cname)
	var clips: Array[Dictionary] = []
	var all_faults: Array[Dictionary] = []
	var all_ok := true
	var all_passed := true
	var total_ms := 0.0
	for cname in clip_names:
		var anim := player.get_animation(cname)
		var rep := audit_animation(skeleton, anim, cname, skeleton_xform, anim_root)
		all_ok = all_ok and bool(rep.get("ok", false))
		all_passed = all_passed and bool(rep.get("passed", false))
		clips.append(rep)
		total_ms += float(rep.get("cpu_ms", 0.0))
		for f: Variant in (rep.get("faults", []) as Array):
			all_faults.append(f as Dictionary)
	return {
		"ok": all_ok,
		"passed": all_ok and all_passed and all_faults.is_empty(),
		"clip_count": clips.size(),
		"fault_count": all_faults.size(),
		"clips": clips,
		"faults": all_faults,
		"summary": _summarize_faults(all_faults),
		"cpu_ms": total_ms,
	}


## Audits every (AnimationPlayer, Skeleton3D) pair found under `scene_root` without entering the SceneTree.
func audit_scene_root(scene_root: Node, source_path: String = "") -> Dictionary:
	var cfg_err := validate_config()
	if cfg_err != "":
		return {"ok": false, "passed": false, "source": source_path, "error": cfg_err, "clips": [], "faults": []}
	if scene_root == null:
		return {"ok": false, "passed": false, "source": source_path, "error": "scene_root is null.", "clips": [], "faults": []}
	var players: Array[AnimationPlayer] = []
	var skeletons: Array[Skeleton3D] = []
	_collect_nodes(scene_root, players, skeletons)
	var clips: Array[Dictionary] = []
	var all_faults: Array[Dictionary] = []
	var all_ok := true
	var all_passed := true
	var total_ms := 0.0
	for player in players:
		var anim_root := _resolve_player_root(player)
		var targets := _find_player_skeletons(player, anim_root, skeletons)
		var use_filter := anim_root != null and not targets.is_empty()
		if targets.is_empty() and skeletons.size() == 1 and not player.root_node.is_absolute():
			targets.append(skeletons[0])
		for skel in targets:
			var rel_xf := _relative_transform(scene_root, skel)
			var rep := audit_player(skel, player, rel_xf, anim_root if use_filter else null)
			all_ok = all_ok and bool(rep.get("ok", false))
			all_passed = all_passed and bool(rep.get("passed", false))
			total_ms += float(rep.get("cpu_ms", 0.0))
			for c: Variant in (rep.get("clips", []) as Array):
				var cd: Dictionary = (c as Dictionary).duplicate()
				cd["source"] = source_path
				cd["player"] = _relative_path(scene_root, player)
				cd["skeleton"] = _relative_path(scene_root, skel)
				clips.append(cd)
			for f: Variant in (rep.get("faults", []) as Array):
				var fd: Dictionary = (f as Dictionary).duplicate()
				fd["source"] = source_path
				all_faults.append(fd)
	return {
		"ok": all_ok,
		"passed": all_ok and all_passed and all_faults.is_empty(),
		"source": source_path,
		"clip_count": clips.size(),
		"fault_count": all_faults.size(),
		"clips": clips,
		"faults": all_faults,
		"summary": _summarize_faults(all_faults),
		"cpu_ms": total_ms,
	}


## Builds an on-demand 3D line ArrayMesh for visualizing foot paths and faults (zero _process or per-frame work).
## Colours: green = clean plant, cyan = airborne swing, red = sliding while planted, magenta = reported ground
## penetration, yellow cross = pop marker.
static func build_debug_mesh(clip_report: Dictionary, _g_y: float = 0.0) -> ArrayMesh:
	var mesh := ArrayMesh.new()
	if not clip_report.has("foot_traces"):
		return mesh
	var traces: Dictionary = clip_report["foot_traces"]
	var verts := PackedVector3Array()
	var colors := PackedColorArray()
	var slide_spans: Array[Array] = []
	var pen_spans: Array[Array] = []
	var pop_points := PackedVector3Array()
	for f: Variant in (clip_report.get("faults", []) as Array):
		var fd: Dictionary = f as Dictionary
		var kind := str(fd.get("kind", ""))
		if kind == "foot_slide":
			slide_spans.append([str(fd.get("bone", "")), float(fd.get("start_time", 0.0)), float(fd.get("end_time", 0.0))])
		elif kind == "ground_penetration":
			pen_spans.append([str(fd.get("bone", "")), float(fd.get("start_time", 0.0)), float(fd.get("end_time", 0.0))])
		elif kind == "pop" and fd.has("position"):
			var p: Array = fd["position"]
			if p.size() == 3:
				pop_points.append(Vector3(float(p[0]), float(p[1]), float(p[2])))
	for bone_name: String in traces:
		var tr: Dictionary = traces[bone_name]
		var times: Array = tr.get("times", [])
		var pos_arr: Array = tr.get("positions", [])
		var planted: Array = tr.get("planted", [])
		for i in range(1, mini(pos_arr.size(), times.size())):
			var a_arr: Array = pos_arr[i - 1]
			var b_arr: Array = pos_arr[i]
			var pa := Vector3(float(a_arr[0]), float(a_arr[1]), float(a_arr[2]))
			var pb := Vector3(float(b_arr[0]), float(b_arr[1]), float(b_arr[2]))
			var t := float(times[i])
			var t_prev := float(times[i - 1])
			var col := DEBUG_COLOR_SWING
			if _in_any_span(pen_spans, bone_name, t) or (i == 1 and _in_any_span(pen_spans, bone_name, t_prev)):
				col = DEBUG_COLOR_PENETRATION
			elif i < planted.size() and bool(planted[i]):
				col = DEBUG_COLOR_SLIDE if _in_any_span(slide_spans, bone_name, t) else DEBUG_COLOR_PLANT
			verts.append(pa)
			verts.append(pb)
			colors.append(col)
			colors.append(col)
	for pp in pop_points:
		for axis: Vector3 in [Vector3.RIGHT, Vector3.UP, Vector3.BACK]:
			verts.append(pp - axis * 0.05)
			verts.append(pp + axis * 0.05)
			colors.append(DEBUG_COLOR_POP)
			colors.append(DEBUG_COLOR_POP)
	if verts.is_empty():
		return mesh
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_COLOR] = colors
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES, arrays)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = true
	mesh.surface_set_material(0, mat)
	return mesh


# --- internal checks ----------------------------------------------------------------------------------------------


func _check_foot(
		clip_name: String,
		bone_name: String,
		bone_idx: int,
		bone_count: int,
		n_samples: int,
		dt: float,
		times: PackedFloat64Array,
		world_pos: PackedVector3Array,
		looping: bool,
		foot_delta_xz: Vector3,
		faults: Array[Dictionary],
) -> Dictionary:
	var heights := PackedFloat64Array()
	var speeds := PackedFloat64Array()
	var planted := PackedByteArray()
	var pos_out: Array[Array] = []
	heights.resize(n_samples)
	speeds.resize(n_samples)
	planted.resize(n_samples)
	if include_traces:
		pos_out.resize(n_samples)

	var plant_cut := ground_y + plant_height_m
	for s in n_samples:
		var p := world_pos[s * bone_count + bone_idx]
		var sole_y := p.y - foot_sole_offset
		heights[s] = sole_y
		planted[s] = 1 if sole_y <= plant_cut else 0
		if s == 0:
			speeds[s] = 0.0
		else:
			var prev := world_pos[(s - 1) * bone_count + bone_idx]
			speeds[s] = Vector2(p.x - prev.x, p.z - prev.z).length() / dt
		if include_traces:
			pos_out[s] = [p.x, sole_y, p.z]
	if n_samples > 1:
		speeds[0] = speeds[1]

	# Contiguous ground-penetration events.
	var pen_active := false
	var pen_start := 0.0
	var pen_max := 0.0
	var pen_worst_t := 0.0
	for s in n_samples:
		var depth := ground_y - heights[s]
		if depth > max_penetration_m:
			if not pen_active:
				pen_active = true
				pen_start = times[s]
				pen_max = depth
				pen_worst_t = times[s]
			elif depth > pen_max:
				pen_max = depth
				pen_worst_t = times[s]
		elif pen_active:
			faults.append({
				"kind": "ground_penetration", "clip": clip_name, "bone": bone_name,
				"time": pen_worst_t, "start_time": pen_start, "end_time": times[s - 1],
				"value": pen_max, "limit": max_penetration_m, "unit": "m",
			})
			pen_active = false
	if pen_active:
		faults.append({
			"kind": "ground_penetration", "clip": clip_name, "bone": bone_name,
			"time": pen_worst_t, "start_time": pen_start, "end_time": times[n_samples - 1],
			"value": pen_max, "limit": max_penetration_m, "unit": "m",
		})

	# Contiguous planted segments -> cumulative horizontal travel.
	var segs: Array[Dictionary] = []
	var s_idx := 0
	while s_idx < n_samples:
		if planted[s_idx] == 0:
			s_idx += 1
			continue
		var start_i := s_idx
		while s_idx + 1 < n_samples and planted[s_idx + 1] != 0:
			s_idx += 1
		var end_i := s_idx
		var anchor := world_pos[start_i * bone_count + bone_idx]
		var slide := 0.0
		var max_disp := 0.0
		var peak_spd := 0.0
		var worst_t := times[start_i]
		for k in range(start_i + 1, end_i + 1):
			var p0 := world_pos[(k - 1) * bone_count + bone_idx]
			var p1 := world_pos[k * bone_count + bone_idx]
			var step_h := Vector2(p1.x - p0.x, p1.z - p0.z).length()
			slide += step_h
			var disp := Vector2(p1.x - anchor.x, p1.z - anchor.z).length()
			if disp > max_disp:
				max_disp = disp
			var spd := step_h / dt
			if spd > peak_spd:
				peak_spd = spd
				worst_t = times[k]
		segs.append({
			"start_i": start_i, "end_i": end_i, "start_time": times[start_i], "end_time": times[end_i],
			"slide": slide, "max_disp": max_disp, "peak_spd": peak_spd, "worst_t": worst_t,
		})
		s_idx += 1

	# Merge a contact split across the loop seam (accounting for root_motion + stride_velocity).
	if looping and segs.size() >= 2 and int(segs[0]["start_i"]) == 0 and int(segs[segs.size() - 1]["end_i"]) == n_samples - 1:
		var first: Dictionary = segs[0]
		var last: Dictionary = segs.pop_back()
		var p_end := world_pos[(n_samples - 1) * bone_count + bone_idx]
		var p_start := world_pos[bone_idx] + foot_delta_xz
		var seam_h := Vector2(p_start.x - p_end.x, p_start.z - p_end.z).length()
		first["slide"] = float(last["slide"]) + seam_h + float(first["slide"])
		first["max_disp"] = maxf(float(last["max_disp"]), float(first["max_disp"]))
		if float(last["peak_spd"]) > float(first["peak_spd"]):
			first["peak_spd"] = float(last["peak_spd"])
			first["worst_t"] = float(last["worst_t"])
		first["start_time"] = float(last["start_time"])

	var max_slide_seen := 0.0
	for seg in segs:
		var sl: float = float(seg["slide"])
		if sl > max_slide_seen:
			max_slide_seen = sl
		if sl > max_foot_slide_m:
			faults.append({
				"kind": "foot_slide", "clip": clip_name, "bone": bone_name,
				"time": float(seg["worst_t"]), "start_time": float(seg["start_time"]),
				"end_time": float(seg["end_time"]), "value": sl, "limit": max_foot_slide_m,
				"displacement_m": float(seg["max_disp"]), "peak_speed_mps": float(seg["peak_spd"]),
				"unit": "m",
			})

	if not include_traces:
		return {}
	var planted_out: Array[bool] = []
	planted_out.resize(n_samples)
	for s in n_samples:
		planted_out[s] = planted[s] != 0
	return {
		"times": Array(times), "height_m": Array(heights), "speed_mps": Array(speeds),
		"planted": planted_out, "positions": pos_out, "max_slide_m": max_slide_seen,
	}


func _check_loop(
		clip_name: String,
		duration: float,
		bone_names: PackedStringArray,
		parents: PackedInt32Array,
		first_pos: PackedVector3Array,
		last_pos: PackedVector3Array,
		local_rot: Array[Quaternion],
		first_scl: PackedVector3Array,
		last_scl: PackedVector3Array,
		first_parent_scale: PackedVector3Array,
		skeleton_xform: Transform3D,
		bone_count: int,
		step_count: int,
		faults: Array[Dictionary],
) -> void:
	var last_base := step_count * bone_count
	for b in bone_count:
		var raw_dp := last_pos[b] - first_pos[b]
		var dp: Vector3
		if parents[b] < 0 or parents[b] >= bone_count:
			dp = skeleton_xform.basis * raw_dp
			if allow_root_motion_xz:
				dp.x = 0.0
				dp.z = 0.0
		else:
			dp = raw_dp * first_parent_scale[b]
		var pos_err := dp.length()
		var rot_err := rad_to_deg(_quat_angle(local_rot[b], local_rot[last_base + b]))
		var scl_err := (last_scl[b] - first_scl[b]).length()
		if pos_err > max_loop_pos_m or rot_err > max_loop_rot_deg or scl_err > max_loop_scale:
			faults.append({
				"kind": "loop_mismatch", "clip": clip_name, "bone": bone_names[b], "time": duration,
				"pos_error_m": pos_err, "rot_error_deg": rot_err, "scale_error": scl_err,
				"limit_pos_m": max_loop_pos_m, "limit_rot_deg": max_loop_rot_deg,
			})


func _check_joint_limits(
		clip_name: String,
		bone_name: String,
		bone_idx: int,
		bone_count: int,
		n_samples: int,
		times: PackedFloat64Array,
		q_rest: Quaternion,
		local_rot: Array[Quaternion],
		lim: Dictionary,
		faults: Array[Dictionary],
) -> void:
	var inv_rest := q_rest.normalized().inverse()
	var has_swing := lim.has("max_angle_deg")
	var max_swing := float(lim.get("max_angle_deg", 180.0))
	var has_axes := lim.has("min") and lim.has("max")
	var a_min := Vector3(-180.0, -180.0, -180.0)
	var a_max := Vector3(180.0, 180.0, 180.0)
	if has_axes:
		a_min = _to_vec3(lim["min"])
		a_max = _to_vec3(lim["max"])

	var active := false
	var start_t := 0.0
	var worst_t := 0.0
	var worst_over := 0.0
	var worst_val := 0.0
	var worst_lim := 0.0
	var worst_axis := "swing"

	for s in n_samples:
		var q_delta := (inv_rest * local_rot[s * bone_count + bone_idx]).normalized()
		var over := 0.0
		var val := 0.0
		var bound := 0.0
		var axis := "swing"
		if has_swing:
			var ang := rad_to_deg(_quat_angle(Quaternion.IDENTITY, q_delta))
			if ang - max_swing > over:
				over = ang - max_swing
				val = ang
				bound = max_swing
				axis = "swing"
		if has_axes:
			# Gimbal-free rotation vector (exponential map) avoids YXZ asin() flips past +-90 deg on X.
			var rv := _quat_log_diff(Quaternion.IDENTITY, q_delta)
			var dx := rad_to_deg(rv.x)
			var dy := rad_to_deg(rv.y)
			var dz := rad_to_deg(rv.z)
			if dx < a_min.x and (a_min.x - dx) > over:
				over = a_min.x - dx
				val = dx
				bound = a_min.x
				axis = "x"
			elif dx > a_max.x and (dx - a_max.x) > over:
				over = dx - a_max.x
				val = dx
				bound = a_max.x
				axis = "x"
			if dy < a_min.y and (a_min.y - dy) > over:
				over = a_min.y - dy
				val = dy
				bound = a_min.y
				axis = "y"
			elif dy > a_max.y and (dy - a_max.y) > over:
				over = dy - a_max.y
				val = dy
				bound = a_max.y
				axis = "y"
			if dz < a_min.z and (a_min.z - dz) > over:
				over = a_min.z - dz
				val = dz
				bound = a_min.z
				axis = "z"
			elif dz > a_max.z and (dz - a_max.z) > over:
				over = dz - a_max.z
				val = dz
				bound = a_max.z
				axis = "z"
		if over > 1e-4:
			if not active:
				active = true
				start_t = times[s]
				worst_t = times[s]
				worst_over = over
				worst_val = val
				worst_lim = bound
				worst_axis = axis
			elif over > worst_over:
				worst_over = over
				worst_t = times[s]
				worst_val = val
				worst_lim = bound
				worst_axis = axis
		elif active:
			faults.append({
				"kind": "joint_limit", "clip": clip_name, "bone": bone_name,
				"time": worst_t, "start_time": start_t, "end_time": times[s - 1],
				"value": worst_val, "limit": worst_lim, "excess_deg": worst_over, "axis": worst_axis, "unit": "deg",
			})
			active = false
	if active:
		faults.append({
			"kind": "joint_limit", "clip": clip_name, "bone": bone_name,
			"time": worst_t, "start_time": start_t, "end_time": times[n_samples - 1],
			"value": worst_val, "limit": worst_lim, "excess_deg": worst_over, "axis": worst_axis, "unit": "deg",
		})


func _check_pops(
		clip_name: String,
		bone_names: PackedStringArray,
		bone_count: int,
		n_samples: int,
		dt: float,
		times: PackedFloat64Array,
		local_pos_m: PackedVector3Array,
		world_pos: PackedVector3Array,
		local_rot: Array[Quaternion],
		looping: bool,
		faults: Array[Dictionary],
) -> void:
	if n_samples < 3:
		return
	var steps := n_samples - 1
	var dp := PackedVector3Array()
	var rv := PackedVector3Array()
	dp.resize(steps)
	rv.resize(steps)
	for b in bone_count:
		for i in steps:
			dp[i] = local_pos_m[(i + 1) * bone_count + b] - local_pos_m[i * bone_count + b]
			rv[i] = _quat_log_diff(local_rot[i * bone_count + b], local_rot[(i + 1) * bone_count + b])
		var active := false
		var start_t := 0.0
		var worst_t := 0.0
		var worst_score := 0.0
		var worst_pos_j := 0.0
		var worst_rot_j := 0.0
		var worst_pos_spd := 0.0
		var worst_rot_spd := 0.0
		var worst_world := Vector3.ZERO
		for i in steps:
			var prev_i := i - 1
			var next_i := i + 1
			var pred_dp: Vector3
			var pred_rv: Vector3
			if prev_i >= 0 and next_i < steps:
				pred_dp = (dp[prev_i] + dp[next_i]) * 0.5
				pred_rv = (rv[prev_i] + rv[next_i]) * 0.5
			elif looping and steps >= 2:
				var p_idx := (i - 1 + steps) % steps
				var n_idx := (i + 1) % steps
				pred_dp = (dp[p_idx] + dp[n_idx]) * 0.5
				pred_rv = (rv[p_idx] + rv[n_idx]) * 0.5
			elif next_i < steps:
				pred_dp = dp[next_i]
				pred_rv = rv[next_i]
			else:
				pred_dp = dp[prev_i]
				pred_rv = rv[prev_i]
			var pos_j := (dp[i] - pred_dp).length()
			var rot_j := rad_to_deg((rv[i] - pred_rv).length())
			var pos_spd := dp[i].length() / dt
			var rot_spd := rad_to_deg(rv[i].length()) / dt
			var hit := (
				pos_j > max_pop_pos_m
				or rot_j > max_pop_rot_deg
				or pos_spd > max_pop_speed_mps
				or rot_spd > max_pop_ang_speed_dps
			)
			if hit:
				var score := maxf(
					maxf(pos_j / maxf(max_pop_pos_m, 1e-6), rot_j / maxf(max_pop_rot_deg, 1e-6)),
					maxf(pos_spd / maxf(max_pop_speed_mps, 1e-6), rot_spd / maxf(max_pop_ang_speed_dps, 1e-6)),
				)
				var t_at := times[i + 1]
				if not active:
					active = true
					start_t = t_at
					worst_t = t_at
					worst_score = score
					worst_pos_j = pos_j
					worst_rot_j = rot_j
					worst_pos_spd = pos_spd
					worst_rot_spd = rot_spd
					worst_world = world_pos[(i + 1) * bone_count + b]
				elif score > worst_score:
					worst_score = score
					worst_t = t_at
					worst_pos_j = pos_j
					worst_rot_j = rot_j
					worst_pos_spd = pos_spd
					worst_rot_spd = rot_spd
					worst_world = world_pos[(i + 1) * bone_count + b]
			elif active:
				faults.append({
					"kind": "pop", "clip": clip_name, "bone": bone_names[b],
					"time": worst_t, "start_time": start_t, "end_time": times[i],
					"pos_jump_m": worst_pos_j, "rot_jump_deg": worst_rot_j,
					"speed_mps": worst_pos_spd, "ang_speed_dps": worst_rot_spd,
					"position": [worst_world.x, worst_world.y, worst_world.z],
				})
				active = false
		if active:
			faults.append({
				"kind": "pop", "clip": clip_name, "bone": bone_names[b],
				"time": worst_t, "start_time": start_t, "end_time": times[steps],
				"pos_jump_m": worst_pos_j, "rot_jump_deg": worst_rot_j,
				"speed_mps": worst_pos_spd, "ang_speed_dps": worst_rot_spd,
				"position": [worst_world.x, worst_world.y, worst_world.z],
			})


# --- helpers ------------------------------------------------------------------------------------------------------


## Pre-scans all raw keys on a 3D track. Returns: 0 = safe for engine interpolate, 1 = finite unnormalized rotation
## (use manual normalized slerp), -1 = corrupt/non-finite key found (recorded in faults; skip track).
static func _scan_track_keys(
		anim: Animation,
		ti: int,
		ttype: int,
		key_count: int,
		clip_name: String,
		bone_name: String,
		faults: Array[Dictionary],
		seen: Dictionary,
) -> int:
	var field := _track_field(ttype)
	var needs_safe_rot := false
	for ki in key_count:
		var kt := anim.track_get_key_time(ti, ki)
		if not is_finite(kt):
			_record_non_finite(faults, seen, clip_name, bone_name, 0.0, field)
			return -1
		var kv: Variant = anim.track_get_key_value(ti, ki)
		if ttype == Animation.TYPE_ROTATION_3D:
			if not (kv is Quaternion):
				_record_non_finite(faults, seen, clip_name, bone_name, kt, field)
				return -1
			var q: Quaternion = kv as Quaternion
			if not _quat_finite(q) or q.length_squared() <= 1e-12:
				_record_non_finite(faults, seen, clip_name, bone_name, kt, field)
				return -1
			if not q.is_normalized():
				needs_safe_rot = true
		else:
			if not (kv is Vector3) or not _vec3_finite(kv as Vector3):
				_record_non_finite(faults, seen, clip_name, bone_name, kt, field)
				return -1
	return 1 if needs_safe_rot else 0


## Fallback normalized slerp for rotation tracks whose finite non-zero keys are not unit length.
static func _sample_unnormalized_rot(anim: Animation, ti: int, t: float) -> Quaternion:
	var n := anim.track_get_key_count(ti)
	if n <= 0:
		return Quaternion.IDENTITY
	var t0 := anim.track_get_key_time(ti, 0)
	if n == 1 or t <= t0:
		return (anim.track_get_key_value(ti, 0) as Quaternion).normalized()
	var t_last := anim.track_get_key_time(ti, n - 1)
	if t >= t_last:
		return (anim.track_get_key_value(ti, n - 1) as Quaternion).normalized()
	var lo := 0
	var hi := n - 1
	while lo + 1 < hi:
		var mid := (lo + hi) >> 1
		if anim.track_get_key_time(ti, mid) <= t:
			lo = mid
		else:
			hi = mid
	var ta := anim.track_get_key_time(ti, lo)
	var tb := anim.track_get_key_time(ti, hi)
	var qa := (anim.track_get_key_value(ti, lo) as Quaternion).normalized()
	var qb := (anim.track_get_key_value(ti, hi) as Quaternion).normalized()
	var span := tb - ta
	if span <= 1e-12:
		return qb
	return qa.slerp(qb, clampf((t - ta) / span, 0.0, 1.0)).normalized()


static func _track_field(ttype: int) -> String:
	if ttype == Animation.TYPE_POSITION_3D:
		return "position"
	if ttype == Animation.TYPE_ROTATION_3D:
		return "rotation"
	return "scale"


func _resolve_foot_bones(skeleton: Skeleton3D, bone_names: PackedStringArray) -> PackedInt32Array:
	var out := PackedInt32Array()
	if not foot_bones.is_empty():
		for fname in foot_bones:
			var idx := skeleton.find_bone(fname)
			if idx >= 0 and not out.has(idx):
				out.append(idx)
		return out
	for b in bone_names.size():
		var low := bone_names[b].to_lower()
		if low.contains("ik") or low.contains("target") or low.contains("pole") or low.contains("root"):
			continue
		if low.contains("foot"):
			out.append(b)
	if not out.is_empty():
		return out
	for b in bone_names.size():
		var low := bone_names[b].to_lower()
		if low.contains("ik") or low.contains("target") or low.contains("pole") or low.contains("root"):
			continue
		if low.contains("ankle") or low.contains("toe") or low.contains("ball"):
			out.append(b)
	return out


func _resolve_joint_limits(bone_names: PackedStringArray) -> Array:
	var out: Array = []
	out.resize(bone_names.size())
	for b in bone_names.size():
		var bname := bone_names[b]
		if joint_limits.has(bname) and joint_limits[bname] is Dictionary:
			out[b] = joint_limits[bname]
			continue
		var low := bname.to_lower()
		if joint_limits.has(low) and joint_limits[low] is Dictionary:
			out[b] = joint_limits[low]
			continue
		if not use_default_limits:
			out[b] = null
			continue
		var def_ang := _default_max_angle(low)
		out[b] = {"max_angle_deg": def_ang} if def_ang > 0.0 else null
	return out


static func _default_max_angle(low: String) -> float:
	if low.contains("knee") or low.contains("shin") or low.contains("calf") or low.contains("lower_leg") or low.contains("lowerleg"):
		return 155.0
	if low.contains("elbow") or low.contains("forearm") or low.contains("lower_arm") or low.contains("lowerarm"):
		return 160.0
	if low.contains("foot") or low.contains("ankle"):
		return 80.0
	if low.contains("neck") or low.contains("head"):
		return 90.0
	if low.contains("spine") or low.contains("chest"):
		return 75.0
	if low.contains("thigh") or low.contains("upper_leg") or low.contains("upperleg"):
		return 150.0
	if low.contains("upper_arm") or low.contains("upperarm") or low.contains("shoulder"):
		return 165.0
	return 0.0


static func _topological_order(parents: PackedInt32Array) -> PackedInt32Array:
	var n := parents.size()
	var order := PackedInt32Array()
	var visited := PackedByteArray()
	visited.resize(n)
	for b in n:
		if visited[b] != 0:
			continue
		var chain := PackedInt32Array()
		var cur := b
		var steps := 0
		while cur >= 0 and cur < n and visited[cur] == 0 and steps <= n:
			chain.append(cur)
			visited[cur] = 1
			cur = parents[cur]
			steps += 1
		for k in range(chain.size() - 1, -1, -1):
			order.append(chain[k])
	return order


static func _root_ancestor(parents: PackedInt32Array, bone_idx: int) -> int:
	var n := parents.size()
	var cur := bone_idx
	var steps := 0
	while cur >= 0 and cur < n and steps <= n:
		var p := parents[cur]
		if p < 0 or p >= n:
			return cur
		cur = p
		steps += 1
	return bone_idx


static func _quat_angle(a: Quaternion, b: Quaternion) -> float:
	var d := clampf(absf(a.dot(b)), 0.0, 1.0)
	return 2.0 * acos(d)


static func _quat_log_diff(a: Quaternion, b: Quaternion) -> Vector3:
	var dq := (a.normalized().inverse() * b.normalized()).normalized()
	if dq.w < 0.0:
		dq = Quaternion(-dq.x, -dq.y, -dq.z, -dq.w)
	var v := Vector3(dq.x, dq.y, dq.z)
	var v_len := v.length()
	if v_len < 1e-8:
		return Vector3.ZERO
	var ang := 2.0 * atan2(v_len, clampf(dq.w, 0.0, 1.0))
	return v * (ang / v_len)


static func _is_number(val: Variant) -> bool:
	return val is int or val is float


static func _vec3_finite(v: Vector3) -> bool:
	return is_finite(v.x) and is_finite(v.y) and is_finite(v.z)


static func _quat_finite(q: Quaternion) -> bool:
	return is_finite(q.x) and is_finite(q.y) and is_finite(q.z) and is_finite(q.w)


static func _is_vec3_like(val: Variant) -> bool:
	if val is Vector3:
		return true
	if val is Array and (val as Array).size() == 3:
		var a: Array = val as Array
		return _is_number(a[0]) and _is_number(a[1]) and _is_number(a[2])
	return false


static func _to_vec3(val: Variant) -> Vector3:
	if val is Vector3:
		return val as Vector3
	if val is Array and (val as Array).size() == 3:
		var a: Array = val as Array
		return Vector3(float(a[0]), float(a[1]), float(a[2]))
	return Vector3.ZERO


static func _in_any_span(spans: Array[Array], bone_name: String, t: float) -> bool:
	for sp: Array in spans:
		if str(sp[0]) != bone_name:
			continue
		var s0 := float(sp[1])
		var s1 := float(sp[2])
		if s0 <= s1:
			if t >= s0 - 1e-4 and t <= s1 + 1e-4:
				return true
		else:
			if t >= s0 - 1e-4 or t <= s1 + 1e-4:
				return true
	return false


static func _record_non_finite(
		faults: Array[Dictionary], seen: Dictionary, clip: String, bone: String, t: float, field: String,
) -> void:
	var key := "%s:%s" % [bone, field]
	if seen.has(key):
		return
	seen[key] = true
	faults.append({
		"kind": "non_finite", "clip": clip, "bone": bone, "time": t,
		"detail": "Non-finite or degenerate %s keyframe." % field,
	})


static func _fault_less(a: Dictionary, b: Dictionary) -> bool:
	var ta := float(a.get("time", 0.0))
	var tb := float(b.get("time", 0.0))
	if not is_equal_approx(ta, tb):
		return ta < tb
	var ba := str(a.get("bone", ""))
	var bb := str(b.get("bone", ""))
	if ba != bb:
		return ba < bb
	return str(a.get("kind", "")) < str(b.get("kind", ""))


static func _summarize_faults(faults: Array) -> Dictionary:
	var counts := {
		"foot_slide": 0, "ground_penetration": 0, "loop_mismatch": 0,
		"joint_limit": 0, "pop": 0, "non_finite": 0,
	}
	for f: Variant in faults:
		var k := str((f as Dictionary).get("kind", ""))
		counts[k] = int(counts.get(k, 0)) + 1
	return counts


static func _collect_nodes(node: Node, players: Array[AnimationPlayer], skeletons: Array[Skeleton3D]) -> void:
	if node is AnimationPlayer:
		players.append(node as AnimationPlayer)
	if node is Skeleton3D:
		skeletons.append(node as Skeleton3D)
	for child in node.get_children():
		_collect_nodes(child, players, skeletons)


static func _resolve_player_root(player: AnimationPlayer) -> Node:
	if player.root_node.is_empty():
		return player.get_parent()
	if player.root_node.is_absolute():
		return player.get_node_or_null(player.root_node) if player.is_inside_tree() else null
	return _resolve_relative_node(player, player.root_node)


static func _resolve_relative_node(origin: Node, path: NodePath) -> Node:
	if origin == null or path.is_absolute():
		return null
	var cur: Node = origin
	for i in path.get_name_count():
		var part := String(path.get_name(i))
		if part == "." or part == "":
			continue
		if part == "..":
			cur = cur.get_parent()
		else:
			cur = cur.get_node_or_null(NodePath(part))
		if cur == null:
			return null
	return cur


static func _resolve_track_node(anim_root: Node, path: NodePath) -> Node:
	if anim_root == null or path.is_absolute():
		return null
	if path.get_name_count() == 0:
		return anim_root
	return _resolve_relative_node(anim_root, path)


static func _find_player_skeletons(
		player: AnimationPlayer, anim_root: Node, skeletons: Array[Skeleton3D],
) -> Array[Skeleton3D]:
	var found: Array[Skeleton3D] = []
	if anim_root == null:
		return found
	var listed := Array(player.get_animation_list())
	listed.sort()
	for item: Variant in listed:
		var anim := player.get_animation(str(item))
		if anim == null:
			continue
		for ti in anim.get_track_count():
			if not anim.track_is_enabled(ti) or anim.track_get_key_count(ti) <= 0:
				continue
			var ttype := anim.track_get_type(ti)
			if ttype != Animation.TYPE_POSITION_3D and ttype != Animation.TYPE_ROTATION_3D and ttype != Animation.TYPE_SCALE_3D:
				continue
			var path := anim.track_get_path(ti)
			if path.get_subname_count() != 1:
				continue
			var node := _resolve_track_node(anim_root, path)
			if node is Skeleton3D and not found.has(node as Skeleton3D) and skeletons.has(node as Skeleton3D):
				found.append(node as Skeleton3D)
	return found


static func _relative_path(scene_root: Node, target: Node) -> String:
	if target == scene_root:
		return "."
	var parts: Array[String] = []
	var cur: Node = target
	while cur != null and cur != scene_root:
		parts.append(String(cur.name))
		cur = cur.get_parent()
	parts.reverse()
	return "/".join(parts)


static func _relative_transform(scene_root: Node, target: Node3D) -> Transform3D:
	var xf := Transform3D.IDENTITY
	var cur: Node = target
	while cur != null and cur != scene_root:
		if cur is Node3D:
			xf = (cur as Node3D).transform * xf
		cur = cur.get_parent()
	return xf
