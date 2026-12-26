extends SceneTree
# Makes the test data from the Microsoft Rocketbox avatar library (MIT), https://github.com/microsoft/Microsoft-Rocketbox:
#   godot --headless --path . --script convert.gd -- <Assets/Animations of a clone> <out dir> loco
# "all" instead of "loco" takes all of its clips, two hours of motion, for bench.gd.

const MAP := {
	"Bip01": "Hips", "Bip01 Pelvis": "Pelvis", "Bip01 Spine": "Spine", "Bip01 Spine1": "Chest", "Bip01 Spine2": "UpperChest",
	"Bip01 Neck": "Neck", "Bip01 Head": "Head", "Bip01 HeadNub": "HeadTop",
	"Bip01 L Clavicle": "LeftShoulder", "Bip01 L UpperArm": "LeftUpperArm", "Bip01 L Forearm": "LeftLowerArm", "Bip01 L Hand": "LeftHand",
	"Bip01 R Clavicle": "RightShoulder", "Bip01 R UpperArm": "RightUpperArm", "Bip01 R Forearm": "RightLowerArm", "Bip01 R Hand": "RightHand",
	"Bip01 L Thigh": "LeftUpperLeg", "Bip01 L Calf": "LeftLowerLeg", "Bip01 L Foot": "LeftFoot", "Bip01 L Toe0": "LeftToes", "Bip01 L Toe0Nub": "LeftToesEnd",
	"Bip01 R Thigh": "RightUpperLeg", "Bip01 R Calf": "RightLowerLeg", "Bip01 R Foot": "RightFoot", "Bip01 R Toe0": "RightToes", "Bip01 R Toe0Nub": "RightToesEnd"}
const LOCO := ["m_idle_neutral_01","m_idle_neutral_02","m_idle_breathe_01","m_crouch_idle","m_crouch_in","m_crouch_out",
	"m_walk_neutral","m_walk_neutral_01","m_walk_neutral_02","m_walk_neutral_03","m_walk_slow_01","m_walk_slow_02","m_walk_fast_01","m_walk_fast_02","m_walk_stroll_01","m_walk_stroll_02",
	"m_walk_start","m_walk_stop","m_walk_to_run","m_run_neutral","m_run_neutral_01","m_run_neutral_02","m_run_slow_01","m_run_slow_02","m_run_fast_01","m_run_start","m_run_stop","m_run_to_walk",
	"m_turn_left_60","m_turn_left_90","m_turn_left_120","m_turn_left_180","m_turn_right_60","m_turn_right_90","m_turn_right_120","m_turn_right_180",
	"m_turn_left_60_to_walk","m_turn_left_120_to_walk","m_turn_left_180_to_walk","m_turn_right_60_to_walk","m_turn_right_120_to_walk","m_turn_right_180_to_walk"]
func _init():
	var args := OS.get_cmdline_user_args()
	var files := []
	for sub in DirAccess.get_directories_at(args[0]):
		for f in DirAccess.get_files_at(args[0] + "/" + sub):
			var n := f.trim_suffix(".max.fbx")
			if f.ends_with(".fbx") and (args[2] == "all" or n in LOCO): files.append([args[0] + "/" + sub + "/" + f, n])
	files.sort_custom(func(a, b): return a[1] < b[1])
	var lib := AnimationLibrary.new()
	var out_sk: Skeleton3D
	var total := 0.0
	for e in files:
		var d := FBXDocument.new(); var s := FBXState.new()
		if d.append_from_file(e[0], s) != OK: print("FAIL ", e[1]); continue
		var n := d.generate_scene(s, 30)
		var sk: Skeleton3D = n.find_children("*","Skeleton3D",true,false)[0]
		if out_sk == null or e[1] == "m_walk_start":
			if out_sk: out_sk.free()
			out_sk = Skeleton3D.new(); out_sk.name = "Skeleton3D"
			for i in sk.get_bone_count():
				if MAP.has(sk.get_bone_name(i)):
					var j := out_sk.add_bone(MAP[sk.get_bone_name(i)])
					var p := sk.get_bone_parent(i)
					if p >= 0: out_sk.set_bone_parent(j, out_sk.find_bone(MAP[sk.get_bone_name(p)]))
					out_sk.set_bone_rest(j, sk.get_bone_rest(i))
			out_sk.reset_bone_poses()
		var ap: AnimationPlayer = n.find_children("*","AnimationPlayer",true,false)[0]
		var a := ap.get_animation(ap.get_animation_list()[0])
		var b := Animation.new(); b.length = a.length
		var worst := 0.0; var yaw := 0.0; var travel := 0.0
		for t in a.get_track_count():
			var path := a.track_get_path(t)
			if path.get_subname_count() != 1 or not MAP.has(String(path.get_subname(0))): continue
			var bone: String = MAP[String(path.get_subname(0))]
			var type := a.track_get_type(t)
			var frames := int(round(a.length * 30))
			if type == Animation.TYPE_ROTATION_3D:
				var nt := b.add_track(type); b.track_set_path(nt, "Skeleton3D:" + bone)
				for k in frames + 1:
					var q := a.rotation_track_interpolate(t, minf(k / 30.0, a.length))
					b.rotation_track_insert_key(nt, minf(k / 30.0, a.length), q)
				var x := a.rotation_track_interpolate(t, 0).angle_to(a.rotation_track_interpolate(t, a.length))
				worst = maxf(worst, x)
			elif type == Animation.TYPE_POSITION_3D:
				var box := AABB(a.position_track_interpolate(t, 0), Vector3.ZERO)
				for k in frames + 1: box = box.expand(a.position_track_interpolate(t, minf(k / 30.0, a.length)))
				if bone == "Hips":
					var delta := a.position_track_interpolate(t, a.length) - a.position_track_interpolate(t, 0)
					travel = Vector2(delta.x, delta.z).length(); worst = maxf(worst, absf(delta.y) * 5)
				elif box.size.length() < 0.004: continue
				var nt := b.add_track(type); b.track_set_path(nt, "Skeleton3D:" + bone)
				for k in frames + 1: b.position_track_insert_key(nt, minf(k / 30.0, a.length), a.position_track_interpolate(t, minf(k / 30.0, a.length)))
		if worst < deg_to_rad(6) and not (e[1].contains("start") or e[1].contains("stop") or e[1].contains("_to_") or e[1].contains("turn")): b.loop_mode = Animation.LOOP_LINEAR
		b.optimize(0.0005, 0.0005, 3)
		total += b.length
		print("%-28s len %.2f loop %d ends differ %5.1f deg travel %.2f speed %.2f tracks %d" % [e[1], b.length, b.loop_mode, rad_to_deg(worst), travel, travel / b.length, b.get_track_count()])
		lib.add_animation(e[1], b)
		n.free()
	DirAccess.make_dir_recursive_absolute(args[1])
	print("total ", total, " s; ", ResourceSaver.save(lib, args[1] + "/motion_library.res", ResourceSaver.FLAG_COMPRESS))
	var ps := PackedScene.new(); ps.pack(out_sk)
	print(ResourceSaver.save(ps, args[1] + "/motion_skeleton.scn", ResourceSaver.FLAG_COMPRESS))
	out_sk.free()
	quit()
