extends SceneTree
## Headless verification harness for `addons/aaa_motion/` (G10: hit reactions & ragdoll blend).
##
## Run:
##   godot --headless --path game --script res://addons/aaa_motion/hit_check.gd
##
## Prints one JSON line: `BUILD HITREACTION {json}`.

const HitReaction := preload("res://addons/aaa_motion/hit_reaction.gd")
const RagdollBlend := preload("res://addons/aaa_motion/ragdoll_blend.gd")

const FLOOR_Y := 0.0
const HUMAN_BONES: Array = [
	["hips", "", Vector3(0.0, 0.95, 0.0), 12.0, 0.11, 0.24],
	["spine", "hips", Vector3(0.0, 0.20, 0.0), 9.0, 0.10, 0.22],
	["chest", "spine", Vector3(0.0, 0.22, 0.0), 9.0, 0.11, 0.24],
	["neck", "chest", Vector3(0.0, 0.18, 0.0), 2.0, 0.05, 0.12],
	["head", "neck", Vector3(0.0, 0.12, 0.0), 4.5, 0.09, 0.20],
	["shoulder_l", "chest", Vector3(-0.16, 0.12, 0.0), 2.5, 0.06, 0.14],
	["upper_arm_l", "shoulder_l", Vector3(-0.06, -0.02, 0.0), 2.8, 0.05, 0.26],
	["forearm_l", "upper_arm_l", Vector3(0.0, -0.28, 0.0), 1.8, 0.045, 0.26],
	["shoulder_r", "chest", Vector3(0.16, 0.12, 0.0), 2.5, 0.06, 0.14],
	["upper_arm_r", "shoulder_r", Vector3(0.06, -0.02, 0.0), 2.8, 0.05, 0.26],
	["forearm_r", "upper_arm_r", Vector3(0.0, -0.28, 0.0), 1.8, 0.045, 0.26],
	["thigh_l", "hips", Vector3(-0.10, -0.05, 0.0), 7.5, 0.075, 0.40],
	["shin_l", "thigh_l", Vector3(0.0, -0.44, 0.0), 4.0, 0.055, 0.40],
	["foot_l", "shin_l", Vector3(0.0, -0.42, 0.0), 1.2, 0.045, 0.14],
	["thigh_r", "hips", Vector3(0.10, -0.05, 0.0), 7.5, 0.075, 0.40],
	["shin_r", "thigh_r", Vector3(0.0, -0.44, 0.0), 4.0, 0.055, 0.40],
	["foot_r", "shin_r", Vector3(0.0, -0.42, 0.0), 1.2, 0.045, 0.14],
]


class _PoseRecorder extends RefCounted:
	var skel: Skeleton3D
	var world_pos: PackedVector3Array = PackedVector3Array()
	var prev_world_pos: PackedVector3Array = PackedVector3Array()
	var local_rot: Array[Quaternion] = []
	var updates: int = 0
	var track_jumps: bool = false
	var tracked_frames: int = 0
	var first_jump_cm: float = 0.0
	var max_jump_cm: float = 0.0

	func _init(p_skel: Skeleton3D) -> void:
		skel = p_skel
		var n: int = skel.get_bone_count()
		world_pos.resize(n)
		prev_world_pos.resize(n)
		local_rot.resize(n)
		snapshot_now()
		skel.skeleton_updated.connect(_on_updated)

	func begin_jump_tracking() -> void:
		for i: int in world_pos.size():
			prev_world_pos[i] = world_pos[i]
		track_jumps = true
		tracked_frames = 0
		first_jump_cm = 0.0
		max_jump_cm = 0.0

	func _on_updated() -> void:
		snapshot_now()
		updates += 1
		if track_jumps:
			var step_cm: float = 0.0
			for i: int in world_pos.size():
				step_cm = maxf(step_cm, prev_world_pos[i].distance_to(world_pos[i]) * 100.0)
				prev_world_pos[i] = world_pos[i]
			if tracked_frames == 0:
				first_jump_cm = step_cm
			max_jump_cm = maxf(max_jump_cm, step_cm)
			tracked_frames += 1

	func snapshot_now() -> void:
		if not is_instance_valid(skel):
			return
		var xf: Transform3D = skel.global_transform
		var n: int = skel.get_bone_count()
		for i: int in n:
			world_pos[i] = xf * skel.get_bone_global_pose(i).origin
			local_rot[i] = skel.get_bone_pose_rotation(i)


class _SignalProbe extends RefCounted:
	var applied: int = 0
	var finished: int = 0
	var settled: int = 0
	var settled_facing_up: bool = false
	var getup_started: int = 0
	var getup_clip: StringName = &""
	var getup_finished: int = 0
	var hit_ref: HitReaction = null
	var ragdoll_ref: RagdollBlend = null
	var rec_ref: _PoseRecorder = null
	var retrigger_on_apply: int = 0
	var retrigger_on_finish: int = 0
	var getup_on_settle: bool = false
	var track_on_settle: bool = false

	func on_hit_applied(_bone: StringName, _imp: Vector3) -> void:
		applied += 1
		if retrigger_on_apply > 0 and is_instance_valid(hit_ref):
			retrigger_on_apply -= 1
			hit_ref.apply_hit(&"head", Vector3(0.0, 0.0, 5.0), Vector3(NAN, NAN, NAN), 0, 0.0)

	func on_hit_finished() -> void:
		finished += 1
		if retrigger_on_finish > 0 and is_instance_valid(hit_ref):
			retrigger_on_finish -= 1
			hit_ref.apply_hit(&"shoulder_r", Vector3(0.0, 0.0, 8.0), Vector3(NAN, NAN, NAN), 1, 0.5)

	func on_ragdoll_settled(facing_up: bool) -> void:
		settled += 1
		settled_facing_up = facing_up
		if track_on_settle and rec_ref != null:
			rec_ref.begin_jump_tracking()
		if getup_on_settle and is_instance_valid(ragdoll_ref):
			ragdoll_ref.start_get_up()

	func on_getup_started(clip_name: StringName, _facing_up: bool) -> void:
		getup_started += 1
		getup_clip = clip_name

	func on_getup_finished() -> void:
		getup_finished += 1


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var report: Dictionary = {
		"analytic_spring": _check_analytic_spring(),
		"return_to_anim": _check_return_to_anim(),
		"two_hits_add": _check_two_hits_add(),
		"joint_limits": _check_joint_limits(),
		"fps_30_vs_144": _check_fps_30_vs_144(),
		"tail_fade_no_pop": _check_tail_fade_no_pop(),
		"ragdoll_blend": await _check_ragdoll_blend(),
		"ragdoll_advanced": await _check_ragdoll_advanced(),
		"edge_cases": await _check_edge_cases(),
		"two_instances": _check_two_instances(),
		"determinism": _check_determinism(),
	}
	var perf_rep: Dictionary = await _check_perf()
	report["perf"] = perf_rep
	report["cpu_ms"] = perf_rep["cpu_ms"]
	report["idle_cpu_ms"] = perf_rep["idle_cpu_ms"]
	report["memory_bytes"] = perf_rep["memory_bytes"]
	await process_frame
	report["orphans"] = int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	print("BUILD HITREACTION " + JSON.stringify(report))
	quit(0)


# --- Synthetic humanoid rig builder -----------------------------------------------------------------------------


func _build_humanoid_rig(with_physics: bool = false, manual_mode: bool = true) -> Dictionary:
	var holder := Node3D.new()
	holder.name = "CharacterRoot"
	var skel := Skeleton3D.new()
	skel.name = "Skeleton3D"
	var idx_by_name: Dictionary = {}
	for entry: Array in HUMAN_BONES:
		var b_name: String = String(entry[0])
		var parent_name: String = String(entry[1])
		var rest_pos: Vector3 = entry[2] as Vector3
		var idx: int = skel.add_bone(b_name)
		if parent_name != "" and idx_by_name.has(parent_name):
			skel.set_bone_parent(idx, int(idx_by_name[parent_name]))
		skel.set_bone_rest(idx, Transform3D(Basis.IDENTITY, rest_pos))
		idx_by_name[b_name] = idx
	skel.reset_bone_poses()
	skel.modifier_callback_mode_process = (
		Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
		if manual_mode
		else Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_PHYSICS
	)
	holder.add_child(skel)

	var sim: PhysicalBoneSimulator3D = null
	if with_physics:
		sim = PhysicalBoneSimulator3D.new()
		sim.name = "PhysicalBoneSimulator3D"
		sim.active = false
		skel.add_child(sim)
		for entry: Array in HUMAN_BONES:
			var b_name: String = String(entry[0])
			var parent_name: String = String(entry[1])
			var mass_kg: float = float(entry[3])
			var radius: float = float(entry[4])
			var length_m: float = float(entry[5])
			var pb := PhysicalBone3D.new()
			pb.name = "PB_" + b_name
			pb.set(&"bone_name", b_name)
			pb.mass = mass_kg
			pb.friction = 0.85
			pb.bounce = 0.05
			pb.linear_damp = 1.0
			pb.angular_damp = 1.6
			pb.collision_layer = 2
			pb.collision_mask = 1
			pb.joint_type = PhysicalBone3D.JOINT_TYPE_NONE if parent_name == "" else PhysicalBone3D.JOINT_TYPE_CONE
			if parent_name != "":
				var is_torso: bool = b_name == "spine" or b_name == "chest" or b_name == "neck" or b_name == "head"
				pb.set(&"joint_constraints/swing_span", 18.0 if is_torso else 35.0)
				pb.set(&"joint_constraints/twist_span", 18.0 if is_torso else 40.0)
			var shape := CollisionShape3D.new()
			if b_name == "hips" or b_name == "chest":
				var box := BoxShape3D.new()
				box.size = Vector3(0.28, 0.20, 0.16) if b_name == "hips" else Vector3(0.32, 0.24, 0.18)
				shape.shape = box
			else:
				var cap := CapsuleShape3D.new()
				cap.radius = radius
				cap.height = maxf(length_m, radius * 2.0 + 0.02)
				shape.shape = cap
			pb.add_child(shape)
			sim.add_child(pb)

	var ragdoll := RagdollBlend.new()
	ragdoll.name = "AaaRagdollBlend"
	skel.add_child(ragdoll)

	var hit := HitReaction.new()
	hit.name = "AaaHitReaction"
	skel.add_child(hit)

	var player := AnimationPlayer.new()
	player.name = "AnimationPlayer"
	player.callback_mode_process = (
		AnimationMixer.ANIMATION_CALLBACK_MODE_PROCESS_MANUAL
		if manual_mode
		else AnimationMixer.ANIMATION_CALLBACK_MODE_PROCESS_PHYSICS
	)
	var lib := AnimationLibrary.new()
	lib.add_animation(&"idle", _make_idle_animation())
	lib.add_animation(&"get_up_back", _make_getup_animation(true))
	lib.add_animation(&"get_up_front", _make_getup_animation(false))
	player.add_animation_library(&"", lib)
	holder.add_child(player)

	root.add_child(holder)
	ragdoll.setup(sim, player, holder)
	hit.configure_humanoid_defaults()
	var rec := _PoseRecorder.new(skel)
	return {
		"holder": holder, "skel": skel, "sim": sim, "ragdoll": ragdoll,
		"hit": hit, "player": player, "rec": rec,
	}


func _make_idle_animation() -> Animation:
	var anim := Animation.new()
	anim.length = 1.0
	anim.loop_mode = Animation.LOOP_LINEAR
	var t_hips := anim.add_track(Animation.TYPE_POSITION_3D)
	anim.track_set_path(t_hips, NodePath("Skeleton3D:hips"))
	for k: Array in [[0.0, 0.95], [0.5, 0.97], [1.0, 0.95]]:
		anim.position_track_insert_key(t_hips, float(k[0]), Vector3(0.0, float(k[1]), 0.0))
	for spec: Array in [
		["Skeleton3D:spine", Vector3.RIGHT, 0.06],
		["Skeleton3D:chest", Vector3.UP, 0.08],
		["Skeleton3D:upper_arm_r", Vector3.RIGHT, 0.12],
		["Skeleton3D:thigh_l", Vector3.RIGHT, 0.05],
		["Skeleton3D:head", Vector3.UP, 0.07],
	]:
		var tr := anim.add_track(Animation.TYPE_ROTATION_3D)
		anim.track_set_path(tr, NodePath(String(spec[0])))
		var ax: Vector3 = spec[1] as Vector3
		var amp: float = float(spec[2])
		for kt: Array in [[0.0, 0.0], [0.25, 1.0], [0.5, 0.0], [0.75, -1.0], [1.0, 0.0]]:
			anim.rotation_track_insert_key(tr, float(kt[0]), Quaternion(ax, float(kt[1]) * amp))
	return anim


func _make_getup_animation(supine: bool) -> Animation:
	var anim := Animation.new()
	anim.length = 1.0
	anim.loop_mode = Animation.LOOP_NONE
	var t_pos := anim.add_track(Animation.TYPE_POSITION_3D)
	anim.track_set_path(t_pos, NodePath("Skeleton3D:hips"))
	anim.position_track_insert_key(t_pos, 0.0, Vector3(0.0, 0.16, 0.0))
	anim.position_track_insert_key(t_pos, 0.15, Vector3(0.0, 0.20, 0.0))
	anim.position_track_insert_key(t_pos, 0.55, Vector3(0.0, 0.56, 0.0))
	anim.position_track_insert_key(t_pos, 1.0, Vector3(0.0, 0.95, 0.0))

	var t_rot := anim.add_track(Animation.TYPE_ROTATION_3D)
	anim.track_set_path(t_rot, NodePath("Skeleton3D:hips"))
	var start_pitch: float = PI * 0.5 if supine else -PI * 0.5
	anim.rotation_track_insert_key(t_rot, 0.0, Quaternion(Vector3.RIGHT, start_pitch))
	anim.rotation_track_insert_key(t_rot, 0.15, Quaternion(Vector3.RIGHT, start_pitch * 0.92))
	anim.rotation_track_insert_key(t_rot, 0.55, Quaternion(Vector3.RIGHT, start_pitch * 0.42))
	anim.rotation_track_insert_key(t_rot, 1.0, Quaternion.IDENTITY)
	return anim


func _make_floor() -> StaticBody3D:
	var floor_body := StaticBody3D.new()
	floor_body.name = "TestFloor"
	floor_body.collision_layer = 1
	floor_body.collision_mask = 0
	var col := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(40.0, 1.0, 40.0)
	col.shape = box
	col.position = Vector3(0.0, FLOOR_Y - 0.5, 0.0)
	floor_body.add_child(col)
	root.add_child(floor_body)
	return floor_body


func _free_rig(rig: Dictionary) -> void:
	var holder: Node3D = rig["holder"] as Node3D
	if is_instance_valid(holder):
		if holder.get_parent() != null:
			holder.get_parent().remove_child(holder)
		holder.free()


func _step_manual(rig: Dictionary, dt: float, step_anim: bool = false) -> PackedVector3Array:
	var skel: Skeleton3D = rig["skel"] as Skeleton3D
	var rec: _PoseRecorder = rig["rec"] as _PoseRecorder
	if step_anim:
		var player: AnimationPlayer = rig["player"] as AnimationPlayer
		player.advance(dt)
	var before: int = rec.updates
	skel.advance(dt)
	skel.notification(Skeleton3D.NOTIFICATION_UPDATE_SKELETON)
	if rec.updates == before:
		rec.snapshot_now()
	return rec.world_pos.duplicate()


static func _max_pos_diff_mm(a: PackedVector3Array, b: PackedVector3Array) -> float:
	var worst: float = 0.0
	var n: int = mini(a.size(), b.size())
	for i: int in n:
		worst = maxf(worst, a[i].distance_to(b[i]) * 1000.0)
	return worst


# --- 1. Independent analytical damped harmonic oscillator check -------------------------------------------------


func _check_analytic_spring() -> Dictionary:
	var worst_crit_rad: float = 0.0
	var worst_crit_mm: float = 0.0
	var worst_under_rad: float = 0.0
	var worst_over_rad: float = 0.0
	var v0: float = 6.0
	var w_n: float = 18.0
	var dt: float = 1.0 / 60.0

	var zetas := PackedFloat64Array([1.0, 0.5, 1.4])
	for mode_idx: int in 3:
		var zeta: float = zetas[mode_idx]
		var rig := _build_humanoid_rig(false, true)
		var skel: Skeleton3D = rig["skel"] as Skeleton3D
		var hit: HitReaction = rig["hit"] as HitReaction
		var arm_idx: int = skel.find_bone(&"upper_arm_r")
		var fore_idx: int = skel.find_bone(&"forearm_r")
		hit.blend_out_time = 0.0
		hit.configure_bone(&"upper_arm_r", w_n, zeta, 2.0, 2.5, 2.5)
		var arm_rest_pos: Vector3 = skel.get_bone_global_rest(arm_idx).origin
		var fore_offset: Vector3 = skel.get_bone_rest(fore_idx).origin
		hit.apply_local_angular_impulse(arm_idx, Vector3(v0, 0.0, 0.0))

		var t: float = 0.0
		for _step: int in 24:
			var poses := _step_manual(rig, dt, false)
			t += dt
			var expected_theta: float = 0.0
			if absf(zeta - 1.0) < 1e-5:
				expected_theta = v0 * t * exp(-w_n * t)
			elif zeta < 1.0:
				var wd: float = w_n * sqrt(1.0 - zeta * zeta)
				expected_theta = (v0 / wd) * exp(-zeta * w_n * t) * sin(wd * t)
			else:
				var al: float = w_n * sqrt(zeta * zeta - 1.0)
				var r1: float = -zeta * w_n + al
				var r2: float = -zeta * w_n - al
				expected_theta = (v0 / (2.0 * al)) * (exp(r1 * t) - exp(r2 * t))
			var got_theta: float = hit.get_bone_angle(arm_idx).x
			var ang_err: float = absf(got_theta - expected_theta)
			if mode_idx == 0:
				worst_crit_rad = maxf(worst_crit_rad, ang_err)
				var expected_tip: Vector3 = arm_rest_pos + Quaternion(Vector3.RIGHT, expected_theta) * fore_offset
				worst_crit_mm = maxf(worst_crit_mm, poses[fore_idx].distance_to(expected_tip) * 1000.0)
			elif mode_idx == 1:
				worst_under_rad = maxf(worst_under_rad, ang_err)
			else:
				worst_over_rad = maxf(worst_over_rad, ang_err)
		_free_rig(rig)

	return {
		"crit_angle_err_rad": worst_crit_rad,
		"crit_tip_err_mm": worst_crit_mm,
		"under_angle_err_rad": worst_under_rad,
		"over_angle_err_rad": worst_over_rad,
	}


# --- 2. Shoulder, leg and head hits return to moving animation within 0.5 s and 1 mm ----------------------------


func _check_return_to_anim() -> Dictionary:
	var cases: Array = [
		["shoulder", &"shoulder_r", Vector3(0.0, 0.0, 14.0)],
		["leg", &"thigh_l", Vector3(12.0, 0.0, 14.0)],
		["head", &"head", Vector3(8.0, 0.0, 12.0)],
	]
	var out: Dictionary = {}
	var dt: float = 1.0 / 60.0
	for spec: Array in cases:
		var label: String = String(spec[0])
		var bone_name: StringName = spec[1] as StringName
		var impulse: Vector3 = spec[2] as Vector3
		var rig := _build_humanoid_rig(false, true)
		var ref_rig := _build_humanoid_rig(false, true)
		var hit: HitReaction = rig["hit"] as HitReaction
		var probe := _SignalProbe.new()
		hit.hit_applied.connect(probe.on_hit_applied)
		hit.hit_finished.connect(probe.on_hit_finished)

		(rig["player"] as AnimationPlayer).play(&"idle")
		(ref_rig["player"] as AnimationPlayer).play(&"idle")
		(rig["player"] as AnimationPlayer).seek(0.0, true, true)
		(ref_rig["player"] as AnimationPlayer).seek(0.0, true, true)

		var ok: bool = hit.apply_hit(bone_name, impulse)
		var peak_mm: float = 0.0
		var end_mm: float = 0.0
		for step_i: int in 30:  # 30 * (1/60) = 0.50 s exactly
			var p_hit := _step_manual(rig, dt, true)
			var p_ref := _step_manual(ref_rig, dt, true)
			var diff_mm: float = _max_pos_diff_mm(p_hit, p_ref)
			peak_mm = maxf(peak_mm, diff_mm)
			if step_i == 29:
				end_mm = diff_mm

		out[label] = {
			"applied_ok": ok,
			"peak_deflection_mm": peak_mm,
			"err_at_0_5s_mm": end_mm,
			"reacting_at_0_5s": hit.is_reacting(),
			"active_at_0_5s": hit.active,
			"applied_signals": probe.applied,
			"finished_signals": probe.finished,
		}
		_free_rig(rig)
		_free_rig(ref_rig)
	return out


# --- 3. Two hits add up (linear superposition inside joint limits) ----------------------------------------------


func _check_two_hits_add() -> Dictionary:
	var dt: float = 1.0 / 60.0
	var imp1 := Vector3(0.0, 0.0, 7.0)
	var imp2 := Vector3(5.0, 0.0, 4.0)
	var rig_a := _build_humanoid_rig(false, true)
	var rig_b := _build_humanoid_rig(false, true)
	var rig_c := _build_humanoid_rig(false, true)
	var rig_double := _build_humanoid_rig(false, true)

	for r: Dictionary in [rig_a, rig_b, rig_c, rig_double]:
		var h: HitReaction = r["hit"] as HitReaction
		h.blend_out_time = 0.0  # pure linear spring without tail cap
		h.configure_bone(&"upper_arm_r", 16.0, 1.0, 3.0, 2.0, 2.0)

	var bone_idx: int = (rig_a["skel"] as Skeleton3D).find_bone(&"upper_arm_r")
	var fore_idx: int = (rig_a["skel"] as Skeleton3D).find_bone(&"forearm_r")
	var rest_fore: Vector3 = (rig_a["skel"] as Skeleton3D).get_bone_global_rest(fore_idx).origin

	(rig_a["hit"] as HitReaction).apply_hit(&"upper_arm_r", imp1, Vector3(NAN, NAN, NAN), 0, 0.0)
	(rig_c["hit"] as HitReaction).apply_hit(&"upper_arm_r", imp1, Vector3(NAN, NAN, NAN), 0, 0.0)
	(rig_double["hit"] as HitReaction).apply_hit(&"upper_arm_r", imp1, Vector3(NAN, NAN, NAN), 0, 0.0)
	(rig_double["hit"] as HitReaction).apply_hit(&"upper_arm_r", imp1, Vector3(NAN, NAN, NAN), 0, 0.0)

	var worst_super_rad: float = 0.0
	var peak_a_mm: float = 0.0
	var peak_b_mm: float = 0.0
	var peak_c_mm: float = 0.0
	var double_ratio: float = 0.0

	for step_i: int in 18:
		if step_i == 3:  # t = 0.05 s: second hit arrives
			(rig_b["hit"] as HitReaction).apply_hit(&"upper_arm_r", imp2, Vector3(NAN, NAN, NAN), 0, 0.0)
			(rig_c["hit"] as HitReaction).apply_hit(&"upper_arm_r", imp2, Vector3(NAN, NAN, NAN), 0, 0.0)
		var pa := _step_manual(rig_a, dt, false)
		var pb := _step_manual(rig_b, dt, false)
		var pc := _step_manual(rig_c, dt, false)
		_step_manual(rig_double, dt, false)
		peak_a_mm = maxf(peak_a_mm, pa[fore_idx].distance_to(rest_fore) * 1000.0)
		peak_b_mm = maxf(peak_b_mm, pb[fore_idx].distance_to(rest_fore) * 1000.0)
		peak_c_mm = maxf(peak_c_mm, pc[fore_idx].distance_to(rest_fore) * 1000.0)
		if step_i == 3:
			var ang_a: float = (rig_a["hit"] as HitReaction).get_bone_angle(bone_idx).length()
			var ang_2a: float = (rig_double["hit"] as HitReaction).get_bone_angle(bone_idx).length()
			double_ratio = ang_2a / maxf(ang_a, 1e-9)
		if step_i >= 4:
			var th_a: Vector3 = (rig_a["hit"] as HitReaction).get_bone_angle(bone_idx)
			var th_b: Vector3 = (rig_b["hit"] as HitReaction).get_bone_angle(bone_idx)
			var th_c: Vector3 = (rig_c["hit"] as HitReaction).get_bone_angle(bone_idx)
			worst_super_rad = maxf(worst_super_rad, th_c.distance_to(th_a + th_b))

	for r: Dictionary in [rig_a, rig_b, rig_c, rig_double]:
		_free_rig(r)

	return {
		"superposition_err_rad": worst_super_rad,
		"double_hit_ratio": double_ratio,
		"peak_a_mm": peak_a_mm,
		"peak_b_mm": peak_b_mm,
		"peak_combined_mm": peak_c_mm,
	}


# --- 4. Joints stay inside their swing and twist limits under extreme impulses ----------------------------------


func _check_joint_limits() -> Dictionary:
	var rig := _build_humanoid_rig(false, true)
	var skel: Skeleton3D = rig["skel"] as Skeleton3D
	var hit: HitReaction = rig["hit"] as HitReaction
	var test_bones: Array[StringName] = [&"head", &"shoulder_r", &"forearm_r", &"shin_l"]
	var swing_lims: Dictionary = {&"head": 0.60, &"shoulder_r": 0.55, &"forearm_r": 0.80, &"shin_l": 0.70}
	var twist_lims: Dictionary = {&"head": 0.45, &"shoulder_r": 0.30, &"forearm_r": 0.40, &"shin_l": 0.20}
	for bn: StringName in test_bones:
		hit.configure_bone(bn, 16.0, 0.8, 2.0, float(swing_lims[bn]), float(twist_lims[bn]))

	# Slam every test bone with an extreme off-axis + twist impulse (250 N*s + direct 35 rad/s twist).
	for bn: StringName in test_bones:
		var bi: int = skel.find_bone(bn)
		hit.apply_hit(bn, Vector3(180.0, 60.0, 220.0), Vector3(NAN, NAN, NAN), 1, 0.5)
		hit.apply_local_angular_impulse(bi, Vector3(25.0, 35.0, 20.0))

	var max_swing_excess: float = 0.0
	var max_twist_excess: float = 0.0
	var peak_swing_ratio: float = 0.0
	var peak_twist_ratio: float = 0.0
	var dt: float = 1.0 / 60.0

	for _step: int in 30:
		_step_manual(rig, dt, false)
		for bn: StringName in test_bones:
			var bi: int = skel.find_bone(bn)
			var th: Vector3 = hit.get_bone_angle(bi)
			var ang: float = th.length()
			if ang > 1e-8:
				var q := Quaternion(th / ang, ang)
				var st: Vector2 = HitReaction.decompose_swing_twist(q, hit.twist_axis)
				var s_lim: float = float(swing_lims[bn])
				var t_lim: float = float(twist_lims[bn])
				max_swing_excess = maxf(max_swing_excess, st.x - s_lim)
				max_twist_excess = maxf(max_twist_excess, absf(st.y) - t_lim)
				peak_swing_ratio = maxf(peak_swing_ratio, st.x / s_lim)
				peak_twist_ratio = maxf(peak_twist_ratio, absf(st.y) / t_lim)

	_free_rig(rig)
	return {
		"max_swing_excess_rad": max_swing_excess,
		"max_twist_excess_rad": max_twist_excess,
		"peak_swing_ratio": peak_swing_ratio,
		"peak_twist_ratio": peak_twist_ratio,
	}


# --- 5. 30 fps and 144 fps agree within 5 mm (both in-limit and limit-clamped hits) -----------------------------


func _check_fps_30_vs_144() -> Dictionary:
	var unclamped_mm: float = _compare_30_144_case(Vector3(0.0, 0.0, 14.0), false)
	var clamped_mm: float = _compare_30_144_case(Vector3(120.0, 30.0, 160.0), true)
	# Coarse mid-step overshoot case (Fault 9): freq=60 rad/s, twist_limit=0.25 rad, omega=50 rad/s peaks > 0.25
	# mid-step at 30 fps while decaying below 0.25 by t=1/30 s. Both 30 and 144 fps must clamp and agree.
	var r30 := _build_humanoid_rig(false, true)
	var r144 := _build_humanoid_rig(false, true)
	var bi: int = (r30["skel"] as Skeleton3D).find_bone(&"upper_arm_r")
	for r: Dictionary in [r30, r144]:
		var h: HitReaction = r["hit"] as HitReaction
		h.blend_out_time = 0.0
		h.configure_bone(&"upper_arm_r", 60.0, 1.0, 2.0, 0.25, 0.25)
		h.apply_local_angular_impulse(bi, Vector3(0.0, 50.0, 0.0))
	var worst_midstep_mm: float = 0.0
	var worst_midstep_rad: float = 0.0
	for _block: int in 2:
		var p30 := PackedVector3Array()
		for _k30: int in 5:
			p30 = _step_manual(r30, 1.0 / 30.0, false)
		var p144 := PackedVector3Array()
		for _k144: int in 24:
			p144 = _step_manual(r144, 1.0 / 144.0, false)
		worst_midstep_mm = maxf(worst_midstep_mm, _max_pos_diff_mm(p30, p144))
		worst_midstep_rad = maxf(
			worst_midstep_rad,
			(r30["hit"] as HitReaction).get_bone_angle(bi).distance_to((r144["hit"] as HitReaction).get_bone_angle(bi))
		)
	# Also verify at t=1/30 s vs 5/144 s (0.0333 vs 0.0347 s) that 30 fps actually clamped below unconstrained 0.226 rad.
	var r30_one := _build_humanoid_rig(false, true)
	var r144_one := _build_humanoid_rig(false, true)
	for r: Dictionary in [r30_one, r144_one]:
		var h: HitReaction = r["hit"] as HitReaction
		h.blend_out_time = 0.0
		h.configure_bone(&"upper_arm_r", 60.0, 1.0, 2.0, 0.25, 0.25)
		h.apply_local_angular_impulse(bi, Vector3(0.0, 50.0, 0.0))
	_step_manual(r30_one, 1.0 / 30.0, false)
	for _k: int in 5:
		_step_manual(r144_one, 1.0 / 144.0, false)
	var ang30_1tick: float = (r30_one["hit"] as HitReaction).get_bone_angle(bi).y
	var ang144_5ticks: float = (r144_one["hit"] as HitReaction).get_bone_angle(bi).y
	for r: Dictionary in [r30, r144, r30_one, r144_one]:
		_free_rig(r)
	return {
		"max_diff_unclamped_mm": unclamped_mm,
		"max_diff_clamped_mm": clamped_mm,
		"midstep_overshoot_mm": worst_midstep_mm,
		"midstep_overshoot_rad": worst_midstep_rad,
		"midstep_ang30_1tick": ang30_1tick,
		"midstep_ang144_5ticks": ang144_5ticks,
	}


# --- 5b. Overlapping hit on bone B during bone A's tail fade must not pop bone A outward (Fault 4) --------------


func _check_tail_fade_no_pop() -> Dictionary:
	var dt: float = 1.0 / 60.0
	var rig := _build_humanoid_rig(false, true)
	var skel: Skeleton3D = rig["skel"] as Skeleton3D
	var hit: HitReaction = rig["hit"] as HitReaction
	hit.blend_out_time = 0.5
	hit.blend_out_tail_start = 0.75
	hit.configure_bone(&"upper_arm_l", 6.0, 0.25, 2.0, 2.0, 2.0)
	var arm_idx: int = skel.find_bone(&"upper_arm_l")
	var fore_idx: int = skel.find_bone(&"forearm_l")
	var rest_fore: Vector3 = skel.get_bone_global_rest(fore_idx).origin

	hit.apply_local_angular_impulse(arm_idx, Vector3(8.0, 0.0, 0.0))
	var poses := PackedVector3Array()
	for _s: int in 28:  # t = 0.4667 s (deep inside tail fade, env ~ 0.17)
		poses = _step_manual(rig, dt, false)
	var disp_before_mm: float = poses[fore_idx].distance_to(rest_fore) * 1000.0
	var raw_angle_before: float = hit.get_bone_angle(arm_idx).length()

	# Hit unrelated bone B (head) with propagation_depth=0.
	hit.apply_hit(&"head", Vector3(0.0, 0.0, 12.0), Vector3(NAN, NAN, NAN), 0, 0.0)
	var p_next := _step_manual(rig, dt, false)  # t = 0.4833 s
	var disp_after_mm: float = p_next[fore_idx].distance_to(rest_fore) * 1000.0
	var p_end := _step_manual(rig, dt, false)  # t = 0.5000 s (bone A done, bone B still active)
	var disp_at_0_5s_mm: float = p_end[fore_idx].distance_to(rest_fore) * 1000.0
	var still_reacting_for_b: bool = hit.is_reacting() and hit.get_bone_angle(skel.find_bone(&"head")).length() > 1e-3
	_free_rig(rig)
	return {
		"raw_angle_before_rad": raw_angle_before,
		"disp_before_mm": disp_before_mm,
		"disp_after_mm": disp_after_mm,
		"disp_at_0_5s_mm": disp_at_0_5s_mm,
		"still_reacting_for_b": still_reacting_for_b,
	}


func _compare_30_144_case(impulse: Vector3, heavy_clamp: bool) -> float:
	var rig30 := _build_humanoid_rig(false, true)
	var rig144 := _build_humanoid_rig(false, true)
	for r: Dictionary in [rig30, rig144]:
		if heavy_clamp:
			(r["hit"] as HitReaction).configure_bone(&"shoulder_r", 18.0, 1.0, 2.5, 0.35, 0.25)
		(r["player"] as AnimationPlayer).play(&"idle")
		(r["player"] as AnimationPlayer).seek(0.0, true, true)
		(r["hit"] as HitReaction).apply_hit(&"shoulder_r", impulse)

	var worst_mm: float = 0.0
	var dt30: float = 1.0 / 30.0
	var dt144: float = 1.0 / 144.0
	# Exact shared timestamps every 1/6 s: 5 steps at 30 fps == 24 steps at 144 fps.
	# Also compare at 2/30 s = 0.0667 s (near peak!) via linear interpolation of 144 fps steps 9 and 10.
	var p30_peak := PackedVector3Array()
	var p144_s9 := PackedVector3Array()
	var p144_s10 := PackedVector3Array()
	for block: int in 3:
		var p30 := PackedVector3Array()
		for k30: int in 5:
			p30 = _step_manual(rig30, dt30, true)
			if block == 0 and k30 == 1:
				p30_peak = p30
		var p144 := PackedVector3Array()
		for k144: int in 24:
			p144 = _step_manual(rig144, dt144, true)
			if block == 0 and k144 == 8:
				p144_s9 = p144
			elif block == 0 and k144 == 9:
				p144_s10 = p144
		worst_mm = maxf(worst_mm, _max_pos_diff_mm(p30, p144))

	# Compare t = 2/30 = 9.6 / 144 s (0.6 between step 9 and step 10 of 144 fps).
	var p144_interp := PackedVector3Array()
	p144_interp.resize(p144_s9.size())
	for bi: int in p144_s9.size():
		p144_interp[bi] = p144_s9[bi].lerp(p144_s10[bi], 0.6)
	worst_mm = maxf(worst_mm, _max_pos_diff_mm(p30_peak, p144_interp))

	_free_rig(rig30)
	_free_rig(rig144)
	return worst_mm


# --- 6. Full ragdoll fall, settle, pose-matched get-up, and <= 5 cm per-frame hand-back jump --------------------


func _check_ragdoll_blend() -> Dictionary:
	var floor_body := _make_floor()
	var supine_rep: Dictionary = await _run_ragdoll_case(0.45, 28.0, true)
	var prone_rep: Dictionary = await _run_ragdoll_case(-0.55, -28.0, false)
	floor_body.get_parent().remove_child(floor_body)
	floor_body.free()
	return {"supine": supine_rep, "prone": prone_rep}


func _run_ragdoll_case(start_yaw: float, back_impulse_ns: float, expect_supine: bool) -> Dictionary:
	var rig := _build_humanoid_rig(true, false)
	var holder: Node3D = rig["holder"] as Node3D
	var skel: Skeleton3D = rig["skel"] as Skeleton3D
	var ragdoll: RagdollBlend = rig["ragdoll"] as RagdollBlend
	var rec: _PoseRecorder = rig["rec"] as _PoseRecorder
	# Lift slightly above floor so foot capsules start with zero ground penetration; rotate for non-zero yaw test.
	holder.position = Vector3(0.0, 0.08, 0.0)
	holder.rotation = Vector3(0.0, start_yaw, 0.0)
	rec.snapshot_now()
	var probe := _SignalProbe.new()
	probe.ragdoll_ref = ragdoll
	ragdoll.blend_out_duration = 0.35
	ragdoll.settle_hold_time = 0.20
	ragdoll.max_ragdoll_time = 0.0  # must settle by real velocity detection, never timeout
	ragdoll.auto_get_up = false
	ragdoll.ragdoll_settled.connect(probe.on_ragdoll_settled)
	ragdoll.get_up_started.connect(probe.on_getup_started)
	ragdoll.get_up_finished.connect(probe.on_getup_finished)

	await physics_frame
	var hips_idx: int = skel.find_bone(&"hips")
	var start_hips_pos: Vector3 = rec.world_pos[hips_idx]
	var impulse: Vector3 = holder.global_transform.basis.z * back_impulse_ns
	var started_ok: bool = ragdoll.start_ragdoll(impulse, &"chest")

	# Wait on condition: real velocity settle (safety cap 360 ticks = 6.0 s).
	for _f: int in 360:
		await physics_frame
		if probe.settled > 0:
			break

	var landed_hips_pos: Vector3 = rec.world_pos[hips_idx]
	var hips_drop_m: float = start_hips_pos.y - landed_hips_pos.y
	var hips_drift_m: float = Vector2(landed_hips_pos.x - start_hips_pos.x, landed_hips_pos.z - start_hips_pos.z).length()

	# Hand back to pose-matched get-up clip and measure EVERY bone jump on EVERY skeleton_updated tick.
	var actual_facing_up: bool = ragdoll.is_facing_up()
	var hips_front_dot_up: float = (ragdoll._live_world_poses[hips_idx].basis * ragdoll.hips_forward_axis).normalized().dot(Vector3.UP)
	rec.begin_jump_tracking()
	var getup_ok: bool = ragdoll.start_get_up()
	var root_after_align: Vector3 = holder.global_position
	var blend_frames: int = 0
	var post_finish_frames: int = 0

	# Wait on condition: get_up_finished emitted + 6 stable post-handback ticks (safety cap 240 ticks).
	for _f_idx: int in 240:
		await physics_frame
		if ragdoll.get_state() == RagdollBlend.State.BLENDING_OUT:
			blend_frames += 1
		elif probe.getup_finished > 0:
			post_finish_frames += 1
			if post_finish_frames >= 6:
				break

	var frame0_jump_cm: float = rec.first_jump_cm
	var max_blend_jump_cm: float = rec.max_jump_cm
	var final_state: int = ragdoll.get_state()
	var final_active: bool = ragdoll.active
	var matched_clip: String = String(ragdoll.get_matched_clip())
	var expected_clip: String = "get_up_back" if actual_facing_up else "get_up_front"
	_free_rig(rig)

	return {
		"started_ok": started_ok,
		"settled_signals": probe.settled,
		"expect_supine": expect_supine,
		"actual_facing_up": actual_facing_up,
		"hips_front_dot_up": hips_front_dot_up,
		"facing_up": probe.settled_facing_up,
		"hips_drop_m": hips_drop_m,
		"hips_drift_m": hips_drift_m,
		"getup_ok": getup_ok,
		"matched_clip": matched_clip,
		"clip_matches_facing": matched_clip == expected_clip,
		"root_aligned_xz_err_m": Vector2(root_after_align.x - landed_hips_pos.x, root_after_align.z - landed_hips_pos.z).length(),
		"frame0_jump_cm": frame0_jump_cm,
		"max_blend_jump_cm": max_blend_jump_cm,
		"blend_frames": blend_frames,
		"getup_started_signals": probe.getup_started,
		"getup_finished_signals": probe.getup_finished,
		"final_state": final_state,
		"final_active": final_active,
	}


# --- 6b. Advanced ragdoll cases (Faults 1, 3, 5, 6, 7) ----------------------------------------------------------


func _check_ragdoll_advanced() -> Dictionary:
	var floor_body := _make_floor()

	# Fault 1A: auto_get_up = true -> deferred start_get_up, 0 mm pop, clip advances after NOTIFICATION_UPDATE_SKELETON.
	var auto_rep: Dictionary = await _run_ragdoll_auto_or_listener(true)
	# Fault 1B: ragdoll_settled listener calls start_get_up() synchronously during NOTIFICATION_UPDATE_SKELETON.
	var listener_rep: Dictionary = await _run_ragdoll_auto_or_listener(false)

	# Fault 3: start_ragdoll() while in BLENDING_OUT (no snap) and while already in RAGDOLL (keeps velocity & live poses).
	var reenter_rep: Dictionary = await _run_ragdoll_reenter_cases()

	# Fault 6: scaled character_root preserves scale across get-up.
	var scale_rep: Dictionary = await _run_scaled_root_case()

	# Fault 5: motion_scale != 1.0 + disabled track + 0-key track + sibling root->hips, root->chest topology.
	var clip_match_rep: Dictionary = _run_clip_matching_edge_case()

	# Fault 7: blend_out_duration = 1.8 is not clamped down to 1.5, and 30 fps splayed hand-back stays <= 5 cm/frame.
	var blend7_rep: Dictionary = _run_long_blend_and_30fps_case()

	floor_body.get_parent().remove_child(floor_body)
	floor_body.free()
	return {
		"auto_get_up": auto_rep,
		"listener_get_up": listener_rep,
		"reenter": reenter_rep,
		"scaled_root": scale_rep,
		"clip_matching": clip_match_rep,
		"blend_bounds": blend7_rep,
	}


func _run_ragdoll_auto_or_listener(use_auto: bool) -> Dictionary:
	var rig := _build_humanoid_rig(true, false)
	var holder: Node3D = rig["holder"] as Node3D
	var ragdoll: RagdollBlend = rig["ragdoll"] as RagdollBlend
	var player: AnimationPlayer = rig["player"] as AnimationPlayer
	var rec: _PoseRecorder = rig["rec"] as _PoseRecorder
	holder.position = Vector3(0.0, 0.08, 0.0)
	rec.snapshot_now()
	var probe := _SignalProbe.new()
	probe.ragdoll_ref = ragdoll
	probe.rec_ref = rec
	probe.track_on_settle = true
	probe.getup_on_settle = not use_auto
	ragdoll.auto_get_up = use_auto
	ragdoll.blend_out_duration = 0.35
	ragdoll.settle_hold_time = 0.20
	ragdoll.max_ragdoll_time = 0.0
	ragdoll.ragdoll_settled.connect(probe.on_ragdoll_settled)
	ragdoll.get_up_started.connect(probe.on_getup_started)
	ragdoll.get_up_finished.connect(probe.on_getup_finished)

	await physics_frame
	ragdoll.start_ragdoll(Vector3(0.0, 0.0, 20.0), &"chest")
	var anim_time_after_start: float = -1.0
	var anim_time_later: float = -1.0
	var post_finish: int = 0
	for _f: int in 420:
		await physics_frame
		if probe.getup_started > 0 and anim_time_after_start < 0.0 and player.is_playing():
			anim_time_after_start = player.current_animation_position
		if probe.getup_finished > 0:
			if anim_time_later < 0.0:
				anim_time_later = player.current_animation_position
			post_finish += 1
			if post_finish >= 4:
				break
	var max_jump_cm: float = rec.max_jump_cm
	var finished_ok: bool = probe.getup_finished == 1 and ragdoll.get_state() == RagdollBlend.State.ANIMATED
	var anim_advanced: bool = anim_time_after_start >= 0.0 and anim_time_later > anim_time_after_start + 0.1
	_free_rig(rig)
	return {
		"settled": probe.settled,
		"getup_started": probe.getup_started,
		"getup_finished": probe.getup_finished,
		"max_jump_cm": max_jump_cm,
		"finished_ok": finished_ok,
		"anim_advanced": anim_advanced,
	}


func _run_ragdoll_reenter_cases() -> Dictionary:
	var rig := _build_humanoid_rig(true, false)
	var holder: Node3D = rig["holder"] as Node3D
	var skel: Skeleton3D = rig["skel"] as Skeleton3D
	var sim: PhysicalBoneSimulator3D = rig["sim"] as PhysicalBoneSimulator3D
	var ragdoll: RagdollBlend = rig["ragdoll"] as RagdollBlend
	var rec: _PoseRecorder = rig["rec"] as _PoseRecorder
	holder.position = Vector3(0.0, 0.08, 0.0)
	var probe := _SignalProbe.new()
	ragdoll.settle_hold_time = 0.20
	ragdoll.max_ragdoll_time = 0.0
	ragdoll.ragdoll_settled.connect(probe.on_ragdoll_settled)
	await physics_frame
	var hips_pb: PhysicalBone3D = sim.get_node("PB_hips") as PhysicalBone3D

	# Case 3B: wait until falling fast (condition), then apply second start_ragdoll without zeroing velocity.
	ragdoll.start_ragdoll(Vector3(0.0, 0.0, 20.0), &"chest")
	for _f1: int in 90:
		await physics_frame
		if hips_pb.linear_velocity.length() > 0.6:
			break
	var vel_before: Vector3 = hips_pb.linear_velocity
	var hips_y_before: float = rec.world_pos[skel.find_bone(&"hips")].y
	var second_ok: bool = ragdoll.start_ragdoll(Vector3(12.0, 0.0, 0.0), &"chest")
	var vel_after: Vector3 = hips_pb.linear_velocity
	var preserved_vel: bool = second_ok and vel_before.length() > 0.3 and vel_after.distance_to(vel_before) < 2.0 and vel_after.length() > 0.25
	var live_pose_kept: bool = absf(ragdoll._live_world_poses[skel.find_bone(&"hips")].origin.y - hips_y_before) < 0.05

	# Wait on condition: settled, then blend until alpha >= 0.20, then re-enter ragdoll mid-BLENDING_OUT.
	for _f2: int in 360:
		await physics_frame
		if probe.settled > 0:
			break
	ragdoll.start_get_up()
	for _f3: int in 90:
		await physics_frame
		if ragdoll.get_state() == RagdollBlend.State.BLENDING_OUT and ragdoll.get_blend_alpha() >= 0.20:
			break
	var in_blend_before: bool = ragdoll.get_state() == RagdollBlend.State.BLENDING_OUT
	rec.begin_jump_tracking()
	var reenter_ok: bool = ragdoll.start_ragdoll(Vector3(0.0, 0.0, 10.0), &"chest")
	await physics_frame
	await physics_frame
	var reenter_jump_cm: float = rec.first_jump_cm
	var back_in_ragdoll: bool = reenter_ok and ragdoll.get_state() == RagdollBlend.State.RAGDOLL and sim.is_simulating_physics()
	_free_rig(rig)
	return {
		"preserved_vel": preserved_vel,
		"live_pose_kept": live_pose_kept,
		"in_blend_before": in_blend_before,
		"back_in_ragdoll": back_in_ragdoll,
		"reenter_jump_cm": reenter_jump_cm,
	}


func _run_scaled_root_case() -> Dictionary:
	var rig := _build_humanoid_rig(true, false)
	var holder: Node3D = rig["holder"] as Node3D
	var ragdoll: RagdollBlend = rig["ragdoll"] as RagdollBlend
	var rec: _PoseRecorder = rig["rec"] as _PoseRecorder
	var probe := _SignalProbe.new()
	var target_scale := Vector3(1.25, 1.25, 1.25)
	holder.position = Vector3(0.0, 0.10, 0.0)
	holder.scale = target_scale
	ragdoll.settle_hold_time = 0.20
	ragdoll.max_ragdoll_time = 0.0
	ragdoll.ragdoll_settled.connect(probe.on_ragdoll_settled)
	await physics_frame
	ragdoll.start_ragdoll(Vector3(0.0, 0.0, 22.0), &"chest")
	for _f: int in 360:
		await physics_frame
		if probe.settled > 0:
			break
	rec.begin_jump_tracking()
	ragdoll.start_get_up()
	await physics_frame
	await physics_frame
	var scale_err: float = holder.scale.distance_to(target_scale)
	var frame0_cm: float = rec.first_jump_cm
	_free_rig(rig)
	return {"scale_err": scale_err, "frame0_jump_cm": frame0_cm}


func _run_clip_matching_edge_case() -> Dictionary:
	# Sibling topology: root -> hips, root -> chest; motion_scale = 1.5; disabled + 0-key tracks.
	var holder := Node3D.new()
	var skel := Skeleton3D.new()
	skel.name = "Skeleton3D"
	skel.motion_scale = 1.5
	var b_root: int = skel.add_bone("root")
	skel.set_bone_rest(b_root, Transform3D(Basis.IDENTITY, Vector3(0.0, 0.30, 0.0)))
	var b_hips: int = skel.add_bone("hips")
	skel.set_bone_parent(b_hips, b_root)
	skel.set_bone_rest(b_hips, Transform3D(Basis.IDENTITY, Vector3(0.0, 0.65, 0.0)))
	var b_chest: int = skel.add_bone("chest")
	skel.set_bone_parent(b_chest, b_root)
	skel.set_bone_rest(b_chest, Transform3D(Basis.IDENTITY, Vector3(0.0, 1.05, 0.0)))
	skel.reset_bone_poses()
	skel.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	holder.add_child(skel)

	var sim := PhysicalBoneSimulator3D.new()
	sim.active = false
	skel.add_child(sim)
	var ragdoll := RagdollBlend.new()
	skel.add_child(ragdoll)

	var anim := Animation.new()
	anim.length = 1.0
	# Scaled hips pos track: raw (0.2, 0.0, 0.4) * motion_scale(1.5) = (0.3, 0.0, 0.6) relative to root.
	var tp := anim.add_track(Animation.TYPE_POSITION_3D)
	anim.track_set_path(tp, NodePath("Skeleton3D:hips"))
	anim.position_track_insert_key(tp, 0.0, Vector3(0.2, 0.0, 0.4))
	# Disabled bogus rotation track (must be ignored).
	var t_dis := anim.add_track(Animation.TYPE_ROTATION_3D)
	anim.track_set_path(t_dis, NodePath("Skeleton3D:hips"))
	anim.rotation_track_insert_key(t_dis, 0.0, Quaternion(Vector3.UP, PI))
	anim.track_set_enabled(t_dis, false)
	# Empty 0-key rotation track on chest (must be skipped without engine error).
	var t_empty := anim.add_track(Animation.TYPE_ROTATION_3D)
	anim.track_set_path(t_empty, NodePath("Skeleton3D:chest"))

	var player := AnimationPlayer.new()
	var lib := AnimationLibrary.new()
	lib.add_animation(&"get_up_back", anim)
	player.add_animation_library(&"", lib)
	holder.add_child(player)
	root.add_child(holder)
	ragdoll.setup(sim, player, holder)

	var track_map: Dictionary = ragdoll._map_animation_tracks(anim, skel)
	var sample: Dictionary = ragdoll._sample_clip_hips_and_chest(anim, skel, track_map, 0.0)
	var hips_xf: Transform3D = sample["hips"] as Transform3D
	var chest_xf: Transform3D = sample["chest"] as Transform3D
	# Expected: root (0,0.3,0) + scaled hips pos (0.3, 0.0, 0.6) = (0.3, 0.3, 0.6); chest = (0, 1.35, 0).
	var hips_err_mm: float = hips_xf.origin.distance_to(Vector3(0.3, 0.3, 0.6)) * 1000.0
	var chest_err_mm: float = chest_xf.origin.distance_to(Vector3(0.0, 1.35, 0.0)) * 1000.0
	var disabled_skipped: bool = not track_map.has("%d:%d" % [b_hips, int(Animation.TYPE_ROTATION_3D)])
	var empty_skipped: bool = not track_map.has("%d:%d" % [b_chest, int(Animation.TYPE_ROTATION_3D)])

	root.remove_child(holder)
	holder.free()
	return {
		"hips_err_mm": hips_err_mm,
		"chest_err_mm": chest_err_mm,
		"disabled_skipped": disabled_skipped,
		"empty_skipped": empty_skipped,
	}


func _run_long_blend_and_30fps_case() -> Dictionary:
	# 7A: blend_out_duration = 1.8 must not be shortened to 1.5.
	var rig_long := _build_humanoid_rig(true, true)
	var rag_long: RagdollBlend = rig_long["ragdoll"] as RagdollBlend
	rag_long.blend_out_duration = 1.8
	rag_long.max_blend_speed = 2.4
	rag_long.max_frame_jump_m = 0.0
	rag_long.start_ragdoll(Vector3.ZERO, &"chest")
	rag_long.start_get_up()
	for _t1: int in 96:  # 1.60 s at 60 Hz
		_step_manual(rig_long, 1.0 / 60.0, true)
	var still_blending_at_1_6s: bool = rag_long.get_state() == RagdollBlend.State.BLENDING_OUT
	for _t2: int in 16:  # up to 1.87 s
		_step_manual(rig_long, 1.0 / 60.0, true)
	var finished_by_1_9s: bool = rag_long.get_state() == RagdollBlend.State.ANIMATED
	_free_rig(rig_long)

	# 7B: 30 fps splayed hand-back must stay <= 5 cm/frame via max_frame_jump_m.
	var rig_30 := _build_humanoid_rig(true, true)
	var skel_30: Skeleton3D = rig_30["skel"] as Skeleton3D
	var rag_30: RagdollBlend = rig_30["ragdoll"] as RagdollBlend
	var rec_30: _PoseRecorder = rig_30["rec"] as _PoseRecorder
	rag_30.blend_out_duration = 0.35
	rag_30.max_blend_speed = 2.4
	rag_30.max_frame_jump_m = 0.045
	# Splay arms and legs wildly on the floor before capture.
	skel_30.set_bone_pose_position(skel_30.find_bone(&"hips"), Vector3(0.0, 0.16, 0.0))
	skel_30.set_bone_pose_rotation(skel_30.find_bone(&"hips"), Quaternion(Vector3.RIGHT, PI * 0.5))
	skel_30.set_bone_pose_rotation(skel_30.find_bone(&"upper_arm_l"), Quaternion(Vector3.BACK, 1.4))
	skel_30.set_bone_pose_rotation(skel_30.find_bone(&"upper_arm_r"), Quaternion(Vector3.BACK, -1.4))
	skel_30.set_bone_pose_rotation(skel_30.find_bone(&"thigh_l"), Quaternion(Vector3.BACK, 0.9))
	skel_30.force_update_all_bone_transforms()
	rec_30.snapshot_now()
	rag_30.start_ragdoll(Vector3.ZERO, &"chest")
	rec_30.begin_jump_tracking()
	rag_30.start_get_up()
	for _f30: int in 60:
		_step_manual(rig_30, 1.0 / 30.0, true)
		if rag_30.get_state() == RagdollBlend.State.ANIMATED:
			break
	var max_jump_30fps_cm: float = rec_30.max_jump_cm
	var finished_30fps: bool = rag_30.get_state() == RagdollBlend.State.ANIMATED
	_free_rig(rig_30)
	return {
		"still_blending_at_1_6s": still_blending_at_1_6s,
		"finished_by_1_9s": finished_by_1_9s,
		"max_jump_30fps_cm": max_jump_30fps_cm,
		"finished_30fps": finished_30fps,
	}


# --- 7. Edge cases: NaN/Inf/empty, pause, stop, leave/re-enter tree, freed nodes, re-entrancy, debug draw -------


func _check_edge_cases() -> Dictionary:
	var rig := _build_humanoid_rig(true, true)
	var holder: Node3D = rig["holder"] as Node3D
	var skel: Skeleton3D = rig["skel"] as Skeleton3D
	var hit: HitReaction = rig["hit"] as HitReaction
	var ragdoll: RagdollBlend = rig["ragdoll"] as RagdollBlend
	var sim: PhysicalBoneSimulator3D = rig["sim"] as PhysicalBoneSimulator3D
	var player: AnimationPlayer = rig["player"] as AnimationPlayer

	# NaN / Inf / empty / unknown bone refusals.
	var bad_inputs_rejected: bool = (
		not hit.apply_hit(&"shoulder_r", Vector3(NAN, 0.0, 0.0))
		and not hit.apply_hit(&"shoulder_r", Vector3(INF, 0.0, 0.0))
		and not hit.apply_hit(&"shoulder_r", Vector3.ZERO)
		and not hit.apply_hit(&"", Vector3(0.0, 0.0, 10.0))
		and not hit.apply_hit(&"nonexistent_bone", Vector3(0.0, 0.0, 10.0))
		and not hit.apply_hit(&"shoulder_r", Vector3(0.0, 0.0, 10.0), Vector3(1.0, NAN, 0.0))
		and not hit.apply_hit(&"shoulder_r", Vector3(0.0, 0.0, 10.0), Vector3(INF, 0.0, 0.0))
		and not hit.configure_bone(&"head", NAN, 1.0, 2.0, 0.5, 0.5)
		and not hit.configure_bone(&"", 15.0)
		and not ragdoll.start_ragdoll(Vector3(NAN, 0.0, 0.0))
		and not ragdoll.start_ragdoll(Vector3(0.0, 0.0, 5.0), &"chest", Vector3(INF, 0.0, 0.0))
		and not ragdoll.start_get_up()
		and not hit.is_reacting()
		and not ragdoll.is_ragdoll_active()
	)

	# Empty 0-bone skeleton safety.
	var empty_skel := Skeleton3D.new()
	var empty_hit := HitReaction.new()
	var empty_rag := RagdollBlend.new()
	empty_skel.add_child(empty_hit)
	empty_skel.add_child(empty_rag)
	root.add_child(empty_skel)
	var empty_skel_safe: bool = (
		not empty_hit.apply_hit(&"hips", Vector3(0.0, 0.0, 10.0))
		and not empty_rag.start_ragdoll(Vector3(0.0, 0.0, 10.0))
		and not empty_hit.active
		and not empty_rag.active
	)
	root.remove_child(empty_skel)
	empty_skel.free()

	# Pause freezes spring advance, unpause resumes cleanly.
	var sh_idx: int = skel.find_bone(&"shoulder_r")
	hit.apply_hit(&"shoulder_r", Vector3(0.0, 0.0, 14.0))
	_step_manual(rig, 1.0 / 60.0, false)
	var ang_before_pause: Vector3 = hit.get_bone_angle(sh_idx)
	paused = true
	for _p: int in 5:
		_step_manual(rig, 1.0 / 60.0, false)
	var ang_during_pause: Vector3 = hit.get_bone_angle(sh_idx)
	paused = false
	_step_manual(rig, 1.0 / 60.0, false)
	var ang_after_unpause: Vector3 = hit.get_bone_angle(sh_idx)
	var pause_ok: bool = (
		ang_before_pause.distance_to(ang_during_pause) < 1e-6
		and ang_after_unpause.distance_to(ang_during_pause) > 1e-4
	)

	# Stop / clear resets cleanly to zero-cost idle.
	hit.clear_reactions()
	var stop_hit_ok: bool = not hit.is_reacting() and not hit.active and hit.get_bone_angle(sh_idx) == Vector3.ZERO

	# Leave and re-enter tree resets transient state, rejects out-of-tree calls (Fault 8), and preserves config.
	hit.configure_bone(&"head", 25.0, 1.0, 4.0, 0.40, 0.30)
	hit.apply_hit(&"head", Vector3(0.0, 0.0, 14.0))
	_step_manual(rig, 1.0 / 60.0, false)
	root.remove_child(holder)
	var clean_after_exit: bool = not hit.is_reacting() and not hit.active
	var out_of_tree_rejected: bool = (
		not hit.apply_hit(&"head", Vector3(0.0, 0.0, 10.0))
		and not hit.apply_local_angular_impulse(0, Vector3(0.0, 5.0, 0.0))
		and not ragdoll.start_ragdoll(Vector3(0.0, 0.0, 10.0), &"chest")
		and not hit.active
		and not ragdoll.active
	)
	root.add_child(holder)
	var reenter_hit_ok: bool = hit.apply_hit(&"head", Vector3(120.0, 0.0, 120.0))
	for _re: int in 3:
		_step_manual(rig, 1.0 / 60.0, false)
	var head_th: Vector3 = hit.get_bone_angle(skel.find_bone(&"head"))
	var head_ang: float = head_th.length()
	var head_st: Vector2 = HitReaction.decompose_swing_twist(Quaternion(head_th / head_ang, head_ang), hit.twist_axis) if head_ang > 1e-8 else Vector2.ZERO
	var reenter_config_preserved: bool = reenter_hit_ok and head_ang > 0.05 and head_st.x <= 0.402 and absf(head_st.y) <= 0.302
	hit.clear_reactions()

	# True mid-RAGDOLL tree exit (auto_get_up = false): stops active physics simulation cleanly.
	ragdoll.auto_get_up = false
	ragdoll.max_ragdoll_time = 0.0
	ragdoll.start_ragdoll(Vector3(0.0, 0.0, 8.0), &"chest")
	var was_simulating_mid_ragdoll: bool = ragdoll.get_state() == RagdollBlend.State.RAGDOLL and sim.is_simulating_physics()
	root.remove_child(holder)
	var rag_exit_clean: bool = (
		was_simulating_mid_ragdoll
		and ragdoll.get_state() == RagdollBlend.State.ANIMATED
		and not ragdoll.active
		and not sim.is_simulating_physics()
	)
	root.add_child(holder)

	# 1-bone skeleton with debug_draw = true + apply_local_angular_impulse must not log ImmediateMesh error (Fault 10).
	var one_skel := Skeleton3D.new()
	one_skel.add_bone("root")
	one_skel.reset_bone_poses()
	one_skel.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	var one_hit := HitReaction.new()
	one_hit.debug_draw = true
	one_skel.add_child(one_hit)
	root.add_child(one_skel)
	var one_bone_ok: bool = one_hit.apply_local_angular_impulse(0, Vector3(0.0, 8.0, 0.0))
	for _ob: int in 3:
		one_skel.advance(1.0 / 60.0)
		one_skel.notification(Skeleton3D.NOTIFICATION_UPDATE_SKELETON)
	root.remove_child(one_skel)
	one_skel.free()

	# Re-entrant signal listeners: hit_applied adds another hit, hit_finished restarts a hit.
	var probe := _SignalProbe.new()
	probe.hit_ref = hit
	probe.ragdoll_ref = ragdoll
	probe.retrigger_on_apply = 1
	probe.retrigger_on_finish = 1
	hit.hit_applied.connect(probe.on_hit_applied)
	hit.hit_finished.connect(probe.on_hit_finished)
	hit.apply_hit(&"shoulder_r", Vector3(0.0, 0.0, 10.0), Vector3(NAN, NAN, NAN), 0, 0.0)
	var reentrant_apply_ok: bool = probe.applied == 2 and hit.get_active_bone_count() >= 2
	for _s: int in 31:
		_step_manual(rig, 1.0 / 60.0, false)
	# At 0.5 s hit_finished fires and listener immediately starts a fresh hit.
	var reentrant_finish_ok: bool = probe.finished == 1 and hit.is_reacting() and hit.active
	hit.hit_applied.disconnect(probe.on_hit_applied)
	hit.hit_finished.disconnect(probe.on_hit_finished)
	hit.clear_reactions()

	# Re-entrant ragdoll_settled listener + auto_get_up must trigger start_get_up only once.
	var rag_probe := _SignalProbe.new()
	rag_probe.ragdoll_ref = ragdoll
	rag_probe.getup_on_settle = true
	ragdoll.auto_get_up = true
	ragdoll.max_ragdoll_time = 0.05
	ragdoll.ragdoll_settled.connect(rag_probe.on_ragdoll_settled)
	ragdoll.get_up_started.connect(rag_probe.on_getup_started)
	ragdoll.start_ragdoll(Vector3(0.0, 0.0, 5.0), &"chest")
	for _rs: int in 5:
		_step_manual(rig, 1.0 / 60.0, false)
	await process_frame
	var rag_reentrant_ok: bool = rag_probe.settled == 1 and rag_probe.getup_started == 1 and ragdoll.get_state() == RagdollBlend.State.BLENDING_OUT
	ragdoll.stop()
	ragdoll.ragdoll_settled.disconnect(rag_probe.on_ragdoll_settled)
	ragdoll.get_up_started.disconnect(rag_probe.on_getup_started)
	ragdoll.auto_get_up = false

	# Debug draw lifecycle: creates internal mesh only when toggled on + active, cleans up when off.
	var children_before_dbg: int = hit.get_child_count(true)
	hit.debug_draw = true
	hit.apply_hit(&"shoulder_r", Vector3(0.0, 0.0, 12.0))
	_step_manual(rig, 1.0 / 60.0, false)
	var children_during_dbg: int = hit.get_child_count(true)
	hit.clear_reactions()
	hit.debug_draw = false
	var children_after_dbg: int = hit.get_child_count(true)
	var debug_draw_ok: bool = children_during_dbg == children_before_dbg + 1 and children_after_dbg == children_before_dbg

	# Freed target nodes (AnimationPlayer and PhysicalBoneSimulator3D freed) do not crash.
	ragdoll.stop()
	sim.get_parent().remove_child(sim)
	sim.free()
	player.get_parent().remove_child(player)
	player.free()
	var freed_targets_safe: bool = not ragdoll.start_ragdoll(Vector3(0.0, 0.0, 10.0)) and not ragdoll.active
	ragdoll.stop()

	_free_rig(rig)
	await process_frame
	return {
		"bad_inputs_rejected": bad_inputs_rejected,
		"empty_skel_safe": empty_skel_safe,
		"pause_ok": pause_ok,
		"stop_hit_ok": stop_hit_ok,
		"clean_after_exit": clean_after_exit,
		"out_of_tree_rejected": out_of_tree_rejected,
		"reenter_config_preserved": reenter_config_preserved,
		"one_bone_debug_ok": one_bone_ok,
		"reentrant_apply_ok": reentrant_apply_ok,
		"reentrant_finish_ok": reentrant_finish_ok,
		"rag_reentrant_ok": rag_reentrant_ok,
		"rag_exit_clean": rag_exit_clean,
		"debug_draw_ok": debug_draw_ok,
		"freed_targets_safe": freed_targets_safe,
	}


# --- 8. Two independent instances at once (zero cross-talk) -----------------------------------------------------


func _check_two_instances() -> Dictionary:
	var dt: float = 1.0 / 60.0
	var solo_a := _build_humanoid_rig(false, true)
	var solo_b := _build_humanoid_rig(false, true)
	var pair_a := _build_humanoid_rig(false, true)
	var pair_b := _build_humanoid_rig(false, true)
	(pair_b["holder"] as Node3D).position = Vector3(3.0, 0.0, 0.0)
	(solo_b["holder"] as Node3D).position = Vector3(3.0, 0.0, 0.0)

	(solo_a["hit"] as HitReaction).apply_hit(&"shoulder_r", Vector3(12.0, 0.0, 8.0))
	(pair_a["hit"] as HitReaction).apply_hit(&"shoulder_r", Vector3(12.0, 0.0, 8.0))

	var max_diff_a_mm: float = 0.0
	var max_diff_b_mm: float = 0.0
	for step_i: int in 20:
		if step_i == 3:
			(solo_b["hit"] as HitReaction).apply_hit(&"thigh_l", Vector3(0.0, 0.0, -15.0))
			(pair_b["hit"] as HitReaction).apply_hit(&"thigh_l", Vector3(0.0, 0.0, -15.0))
		var psa := _step_manual(solo_a, dt, false)
		var psb := _step_manual(solo_b, dt, false)
		var ppa := _step_manual(pair_a, dt, false)
		var ppb := _step_manual(pair_b, dt, false)
		max_diff_a_mm = maxf(max_diff_a_mm, _max_pos_diff_mm(psa, ppa))
		max_diff_b_mm = maxf(max_diff_b_mm, _max_pos_diff_mm(psb, ppb))

	for r: Dictionary in [solo_a, solo_b, pair_a, pair_b]:
		_free_rig(r)
	return {"max_diff_a_mm": max_diff_a_mm, "max_diff_b_mm": max_diff_b_mm}


# --- 9. Determinism ---------------------------------------------------------------------------------------------


func _check_determinism() -> Dictionary:
	var dt: float = 1.0 / 60.0
	var r1 := _build_humanoid_rig(false, true)
	var r2 := _build_humanoid_rig(false, true)
	for r: Dictionary in [r1, r2]:
		(r["hit"] as HitReaction).apply_hit(&"shoulder_r", Vector3(10.0, -2.0, 14.0))
		(r["hit"] as HitReaction).apply_hit(&"head", Vector3(-6.0, 1.0, 9.0))
	var max_diff_mm: float = 0.0
	for _s: int in 30:
		var p1 := _step_manual(r1, dt, false)
		var p2 := _step_manual(r2, dt, false)
		max_diff_mm = maxf(max_diff_mm, _max_pos_diff_mm(p1, p2))
	_free_rig(r1)
	_free_rig(r2)
	return {"max_diff_mm": max_diff_mm}


# --- 10. Performance & zero-idle cost benchmark -----------------------------------------------------------------


func _check_perf() -> Dictionary:
	var dt: float = 1.0 / 60.0
	var mem_before_setup: int = OS.get_static_memory_usage()
	var rig := _build_humanoid_rig(false, true)
	var skel: Skeleton3D = rig["skel"] as Skeleton3D
	var hit: HitReaction = rig["hit"] as HitReaction
	var ragdoll: RagdollBlend = rig["ragdoll"] as RagdollBlend
	var mem_after_setup: int = OS.get_static_memory_usage()

	# Idle measurement: best of 3 passes (200 ticks each) with idle modifiers vs bare skeleton, draining
	# SceneTree deferred notifications between passes so engine queues do not skew timing or memory.
	var bare_rig := _build_humanoid_rig(false, true)
	var bare_skel: Skeleton3D = bare_rig["skel"] as Skeleton3D
	var bare_hit: HitReaction = bare_rig["hit"] as HitReaction
	var bare_rag: RagdollBlend = bare_rig["ragdoll"] as RagdollBlend
	bare_skel.remove_child(bare_hit)
	bare_hit.free()
	bare_skel.remove_child(bare_rag)
	bare_rag.free()
	for _bw: int in 200:
		bare_skel.advance(dt)
		bare_skel.notification(Skeleton3D.NOTIFICATION_UPDATE_SKELETON)
	await process_frame
	var best_bare_idle_ms: float = INF
	for _bp: int in 3:
		var bare_t0: int = Time.get_ticks_usec()
		for _b: int in 200:
			bare_skel.advance(dt)
			bare_skel.notification(Skeleton3D.NOTIFICATION_UPDATE_SKELETON)
		best_bare_idle_ms = minf(best_bare_idle_ms, (float(Time.get_ticks_usec() - bare_t0) / 200.0) / 1000.0)
		await process_frame
	_free_rig(bare_rig)

	hit.reset_modification_call_count()
	ragdoll.reset_modification_call_count()
	for _iw: int in 200:
		skel.advance(dt)
		skel.notification(Skeleton3D.NOTIFICATION_UPDATE_SKELETON)
	await process_frame
	var best_idle_with_ms: float = INF
	var best_idle_mem_delta: int = 1 << 30
	for _ip: int in 3:
		var idle_mem_before: int = OS.get_static_memory_usage()
		var idle_t0: int = Time.get_ticks_usec()
		for _i: int in 200:
			skel.advance(dt)
			skel.notification(Skeleton3D.NOTIFICATION_UPDATE_SKELETON)
		best_idle_with_ms = minf(best_idle_with_ms, (float(Time.get_ticks_usec() - idle_t0) / 200.0) / 1000.0)
		best_idle_mem_delta = mini(best_idle_mem_delta, maxi(0, OS.get_static_memory_usage() - idle_mem_before))
		await process_frame
	var idle_calls: int = hit.get_modification_call_count() + ragdoll.get_modification_call_count()

	# Active hit reaction measurement: full 200-tick warmup (matching the exact re-hit pattern so engine
	# CallQueue/StringName caches are at steady state), then best of 3 passes of 200 ticks.
	hit.blend_out_time = 0.0
	var active_bones: int = 0
	for w_i: int in 200:
		if w_i % 20 == 0:
			hit.apply_hit(&"shoulder_r", Vector3(0.0, 0.0, 12.0), Vector3(NAN, NAN, NAN), 2, 0.55)
			if active_bones == 0:
				active_bones = hit.get_active_bone_count()
		skel.advance(dt)
		skel.notification(Skeleton3D.NOTIFICATION_UPDATE_SKELETON)
	await process_frame

	var samples_us := PackedFloat64Array()
	samples_us.resize(200)
	var sorted: Array[float] = []
	sorted.resize(200)
	var best_median_ms: float = INF
	var best_mean_ms: float = INF
	var best_p95_ms: float = INF
	var best_worst_ms: float = INF
	var best_active_mem_delta: int = 1 << 30
	var best_active_objs_delta: int = 1 << 30

	for _pass: int in 3:
		var active_mem_before: int = OS.get_static_memory_usage()
		var active_objs_before: int = int(Performance.get_monitor(Performance.OBJECT_COUNT))
		var sum_us: float = 0.0
		for s: int in 200:
			if s % 20 == 0:
				hit.apply_hit(&"shoulder_r", Vector3(0.0, 0.0, 12.0), Vector3(NAN, NAN, NAN), 2, 0.55)
			var t0: int = Time.get_ticks_usec()
			skel.advance(dt)
			skel.notification(Skeleton3D.NOTIFICATION_UPDATE_SKELETON)
			var elapsed: float = float(Time.get_ticks_usec() - t0)
			samples_us[s] = elapsed
			sum_us += elapsed
		var pass_mem_delta: int = maxi(0, OS.get_static_memory_usage() - active_mem_before)
		var pass_objs_delta: int = maxi(0, int(Performance.get_monitor(Performance.OBJECT_COUNT)) - active_objs_before)
		for s: int in 200:
			sorted[s] = samples_us[s]
		sorted.sort()
		best_median_ms = minf(best_median_ms, sorted[100] / 1000.0)
		best_p95_ms = minf(best_p95_ms, sorted[190] / 1000.0)
		best_worst_ms = minf(best_worst_ms, sorted[199] / 1000.0)
		best_mean_ms = minf(best_mean_ms, (sum_us / 200.0) / 1000.0)
		best_active_mem_delta = mini(best_active_mem_delta, pass_mem_delta)
		best_active_objs_delta = mini(best_active_objs_delta, pass_objs_delta)
		await process_frame
	_free_rig(rig)

	# RagdollBlend BLENDING_OUT active tick cost: best of 3 passes (60 ticks each).
	var rag_rig := _build_humanoid_rig(true, true)
	var rag_skel: Skeleton3D = rag_rig["skel"] as Skeleton3D
	var rag_mod: RagdollBlend = rag_rig["ragdoll"] as RagdollBlend
	rag_mod.blend_out_duration = 2.0
	rag_mod.max_frame_jump_m = 0.045
	var rag_samples: Array[float] = []
	rag_samples.resize(60)
	var best_rag_blend_ms: float = INF
	for _rp: int in 3:
		rag_mod.stop()
		rag_mod.start_ragdoll(Vector3.ZERO, &"chest")
		rag_mod.start_get_up()
		for rs: int in 60:
			var rt0: int = Time.get_ticks_usec()
			rag_skel.advance(dt)
			rag_skel.notification(Skeleton3D.NOTIFICATION_UPDATE_SKELETON)
			rag_samples[rs] = float(Time.get_ticks_usec() - rt0)
		rag_samples.sort()
		best_rag_blend_ms = minf(best_rag_blend_ms, rag_samples[30] / 1000.0)
		await process_frame
	_free_rig(rag_rig)

	return {
		"active_bones": active_bones,
		"ticks": 200,
		"passes": 3,
		"cpu_ms": best_median_ms,
		"mean_ms": best_mean_ms,
		"p95_ms": best_p95_ms,
		"worst_ms": best_worst_ms,
		"ragdoll_blend_ms": best_rag_blend_ms,
		"idle_calls": idle_calls,
		"idle_bare_ms": best_bare_idle_ms,
		"idle_cpu_ms": best_idle_with_ms,
		"idle_overhead_ms": maxf(0.0, best_idle_with_ms - best_bare_idle_ms),
		"idle_mem_delta_bytes": best_idle_mem_delta,
		"active_mem_delta_bytes": best_active_mem_delta,
		"active_objects_delta": best_active_objs_delta,
		"memory_bytes": maxi(0, mem_after_setup - mem_before_setup),
	}
