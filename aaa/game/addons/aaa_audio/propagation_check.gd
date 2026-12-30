extends SceneTree
## Headless check of addons/aaa_audio acoustics and propagation:
##
##     godot --headless --path game --script res://addons/aaa_audio/propagation_check.gd
##
## Exercises room reverb (Sabine/Eyring + AudioDirector -> AudioEffectReverb + manual-room restore), mass-law
## wall loss, 3-room portal pathing, doorway direction, door closing, cross-fade, smoothing, tree-order
## independence, non-budgeted movement, freed-player pruning, outdoors-through-building occlusion, Pareto
## multi-label routing, close-range low-pass bus filtering, oblique wall gaps, debug drawing, and budget/zero
## steady-state allocation. Prints "BUILD ACOUSTICS {json}".

const Acoustics := preload("res://addons/aaa_audio/acoustics.gd")
const AudioZone := preload("res://addons/aaa_audio/audio_zone.gd")
const AudioDirector := preload("res://addons/aaa_audio/audio_director.gd")
const AudioPortal := preload("res://addons/aaa_audio/audio_portal.gd")
const SoundPropagation := preload("res://addons/aaa_audio/sound_propagation.gd")
const VoicePool := preload("res://addons/aaa_audio/voice_pool.gd")
const SoundEvent := preload("res://addons/aaa_audio/sound_event.gd")


func _initialize() -> void:
	_main.call_deferred()


func _main() -> void:
	await process_frame
	var rev_report := _check_reverb()
	var buses_before := AudioServer.bus_count
	var report := {
		"reverb": rev_report,
		"mass_law": _check_mass_law(),
		"one_wall": _check_one_wall(),
		"three_rooms": _check_three_rooms(),
		"doorway_direction": _check_doorway_direction(),
		"door_closing": _check_door_closing(),
		"crossfade": _check_crossfade(),
		"smoothing": _check_smoothing(),
		"budget_alloc_debug": _check_budget_alloc_debug(),
		"order_move_lifecycle": _check_order_move_lifecycle(),
		"outdoors_pareto_oblique_lpf": _check_outdoors_pareto_oblique_lpf(),
		"pool_ownership": _check_pool_ownership(),
		"bus_count_delta": AudioServer.bus_count - buses_before,
	}
	print("BUILD ACOUSTICS " + JSON.stringify(report))
	quit(0)


func _room(parent: Node, rname: String, pos: Vector3, sz: Vector3, wall_mat: String) -> Node3D:
	var z := Node3D.new()
	z.name = rname
	z.set_script(AudioZone)
	z.position = pos
	z.set(&"size", sz)
	z.set(&"wall_material", wall_mat)
	parent.add_child(z)
	return z


func _portal(parent: Node, pname: String, pos: Vector3, rot_y_deg: float, sz: Vector2,
		open_f: float = 1.0, door_mat: String = "wood") -> Node3D:
	var p := Node3D.new()
	p.name = pname
	p.set_script(AudioPortal)
	p.position = pos
	p.rotation_degrees = Vector3(0.0, rot_y_deg, 0.0)
	p.set(&"size", sz)
	p.set(&"open_fraction", open_f)
	p.set(&"door_material", door_mat)
	parent.add_child(p)
	return p


func _player(parent: Node, pos: Vector3, vol_db: float = 0.0, cut_hz: float = 20500.0) -> AudioStreamPlayer3D:
	var pl := AudioStreamPlayer3D.new()
	pl.position = pos
	pl.volume_db = vol_db
	pl.attenuation_filter_cutoff_hz = cut_hz
	parent.add_child(pl)
	return pl


func _prop(parent: Node, smooth_s: float = 0.0, budget: int = 8, auto_disc: bool = false) -> Node3D:
	var pr := Node3D.new()
	pr.set_script(SoundPropagation)
	pr.set(&"auto_discover", auto_disc)
	pr.set(&"smoothing_seconds", smooth_s)
	pr.set(&"max_updates_per_frame", budget)
	parent.add_child(pr)
	pr.set_physics_process(false)
	return pr


func _v3(v: Vector3) -> Array:
	return [v.x, v.y, v.z]


func _pfa(a: PackedFloat32Array) -> Array:
	var out: Array = []
	for v in a:
		out.append(v)
	return out


func _check_reverb() -> Dictionary:
	var stage := Node3D.new()
	root.add_child(stage)
	var pool_areas: Dictionary[String, float] = {"water": 180.0, "tile": 684.0, "concrete": 288.0}
	var pool := _room(stage, "PoolHall", Vector3(0.0, 4.0, 0.0), Vector3(24.0, 8.0, 12.0), "tile")
	pool.set(&"auto_reverb", true)
	pool.set(&"surface_areas", pool_areas)
	var office := _room(stage, "Office", Vector3(40.0, 1.5, 0.0), Vector3(6.0, 3.0, 5.0), "plaster")
	office.set(&"auto_reverb", true)
	office.set(&"floor_material", "carpet")
	office.set(&"ceiling_material", "ceiling tile")
	var manual := _room(stage, "Manual", Vector3(80.0, 1.5, 0.0), Vector3(6.0, 3.0, 5.0), "plaster")
	manual.set(&"auto_reverb", false)
	manual.set(&"reverb_room_size", 0.4)
	manual.set(&"reverb_damping", 0.5)
	manual.set(&"reverb_wet", 0.2)
	var pool_params: Dictionary = pool.call(&"reverb_params")
	var office_params: Dictionary = office.call(&"reverb_params")

	var cam := Camera3D.new()
	cam.position = Vector3(0.0, 1.6, 0.0)
	stage.add_child(cam)
	cam.current = true
	var sfx_idx := AudioServer.get_bus_index(&"SFX")
	if sfx_idx < 0:
		AudioServer.add_bus()
		sfx_idx = AudioServer.bus_count - 1
		AudioServer.set_bus_name(sfx_idx, &"SFX")
	var rev: AudioEffectReverb = null
	for ei in AudioServer.get_bus_effect_count(sfx_idx):
		rev = AudioServer.get_bus_effect(sfx_idx, ei) as AudioEffectReverb
		if rev != null:
			break
	if rev == null:
		rev = AudioEffectReverb.new()
		AudioServer.add_bus_effect(sfx_idx, rev)
	var init_ms := rev.predelay_msec
	var init_fb := rev.predelay_feedback
	var dir := Node.new()
	dir.set_script(AudioDirector)
	dir.set(&"fade_seconds", 0.05)
	stage.add_child(dir)
	dir.set_physics_process(false)
	for _i in 20:
		dir.call(&"_physics_process", 0.02)
	var applied_pool := {
		"room_size": rev.room_size, "damping": rev.damping, "wet": rev.wet,
		"predelay_msec": rev.predelay_msec, "predelay_feedback": rev.predelay_feedback,
	}
	cam.position = Vector3(40.0, 1.6, 0.0)
	for _i in 20:
		dir.call(&"_physics_process", 0.02)
	var applied_office := {
		"room_size": rev.room_size, "damping": rev.damping, "wet": rev.wet,
		"predelay_msec": rev.predelay_msec, "predelay_feedback": rev.predelay_feedback,
	}
	cam.position = Vector3(80.0, 1.6, 0.0)
	for _i in 20:
		dir.call(&"_physics_process", 0.02)
	var applied_manual := {
		"room_size": rev.room_size, "damping": rev.damping, "wet": rev.wet,
		"predelay_msec": rev.predelay_msec, "predelay_feedback": rev.predelay_feedback,
	}
	stage.free()
	return {
		"init_predelay_msec": init_ms,
		"init_predelay_feedback": init_fb,
		"pool_sabine": _pfa(pool_params["rt60_sabine"]),
		"pool_eyring": _pfa(pool_params["rt60_eyring"]),
		"pool_early_ms": pool_params["early_delay_ms"],
		"pool_reverb": applied_pool,
		"office_sabine": _pfa(office_params["rt60_sabine"]),
		"office_eyring": _pfa(office_params["rt60_eyring"]),
		"office_early_ms": office_params["early_delay_ms"],
		"office_reverb": applied_office,
		"manual_reverb": applied_manual,
	}


func _check_mass_law() -> Dictionary:
	return {
		"drywall_tl": _pfa(Acoustics.wall_tl_bands("drywall")),
		"plaster_tl": _pfa(Acoustics.wall_tl_bands("plaster")),
		"wood_tl": _pfa(Acoustics.wall_tl_bands("wood")),
		"concrete_tl": _pfa(Acoustics.wall_tl_bands("concrete")),
		"m10_1k": Acoustics.mass_law_tl_db(1000.0, 10.0),
		"m20_1k": Acoustics.mass_law_tl_db(1000.0, 20.0),
		"m10_2k": Acoustics.mass_law_tl_db(2000.0, 10.0),
	}


func _check_one_wall() -> Dictionary:
	var out := {}
	for mat in ["drywall", "concrete"]:
		var stage := Node3D.new()
		root.add_child(stage)
		_room(stage, "A", Vector3(0.0, 1.5, -2.0), Vector3(6.0, 3.0, 4.0), mat)
		_room(stage, "B", Vector3(0.0, 1.5, 2.0), Vector3(6.0, 3.0, 4.0), mat)
		var pl := _player(stage, Vector3(0.0, 1.5, -2.0))
		var pr := _prop(stage, 0.0)
		pr.call(&"register_player", pl)
		pr.call(&"step", 0.016, Vector3(0.0, 1.5, 2.0))
		var info: Dictionary = pr.call(&"inspect", pl)
		out[mat] = {
			"direct_wall_count": info["direct_wall_count"],
			"loss_db": info["loss_db"],
			"volume_db": pl.volume_db,
			"cutoff_hz": pl.attenuation_filter_cutoff_hz,
		}
		stage.free()
	return out


func _check_three_rooms() -> Dictionary:
	var stage := Node3D.new()
	root.add_child(stage)
	_room(stage, "R1", Vector3(0.0, 1.5, 0.0), Vector3(6.0, 3.0, 6.0), "concrete")
	_room(stage, "R2", Vector3(6.0, 1.5, 0.0), Vector3(6.0, 3.0, 6.0), "concrete")
	_room(stage, "R3", Vector3(12.0, 1.5, 0.0), Vector3(6.0, 3.0, 6.0), "concrete")
	_portal(stage, "P1", Vector3(3.0, 1.1, 2.0), 90.0, Vector2(1.0, 2.2))
	_portal(stage, "P2", Vector3(9.0, 1.1, -2.0), 90.0, Vector2(1.0, 2.2))
	var pl := _player(stage, Vector3(0.0, 1.1, 0.0))
	var pr := _prop(stage, 0.0)
	pr.call(&"register_player", pl)
	var listener_pos := Vector3(12.0, 1.1, 0.0)
	pr.call(&"step", 0.016, listener_pos)
	var info: Dictionary = pr.call(&"inspect", pl)
	var res := {
		"portal_count": info["portal_count"],
		"path_length_m": info["path_length_m"],
		"distance_m": info["distance_m"],
		"loss_db": info["loss_db"],
		"cutoff_hz": info["cutoff_hz"],
		"direction": _v3(info["direction"]),
		"virtual_dist_m": pl.global_position.distance_to(listener_pos),
		"virtual_dir": _v3((pl.global_position - listener_pos).normalized()),
	}
	stage.free()
	return res


func _check_doorway_direction() -> Dictionary:
	var stage := Node3D.new()
	root.add_child(stage)
	_room(stage, "A", Vector3(-4.0, 1.5, 0.0), Vector3(8.0, 3.0, 16.0), "concrete")
	_room(stage, "B", Vector3(4.0, 1.5, 0.0), Vector3(8.0, 3.0, 16.0), "concrete")
	_portal(stage, "Door", Vector3(0.0, 1.1, 6.0), 90.0, Vector2(1.0, 2.2))
	var pl := _player(stage, Vector3(-4.0, 1.1, 0.0))
	var pr := _prop(stage, 0.0)
	pr.call(&"register_player", pl)
	var listener_pos := Vector3(4.0, 1.1, 0.0)
	pr.call(&"step", 0.016, listener_pos)
	var info: Dictionary = pr.call(&"inspect", pl)
	var res := {
		"direction": _v3((pl.global_position - listener_pos).normalized()),
		"distance_m": pl.global_position.distance_to(listener_pos),
		"loss_db": info["loss_db"],
		"cutoff_hz": info["cutoff_hz"],
	}
	stage.free()
	return res


func _check_door_closing() -> Dictionary:
	var stage := Node3D.new()
	root.add_child(stage)
	_room(stage, "A", Vector3(-4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	_room(stage, "B", Vector3(4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	var door := _portal(stage, "Door", Vector3(0.0, 1.1, 0.0), 90.0, Vector2(1.0, 2.2), 1.0, "wood")
	var pl := _player(stage, Vector3(-4.0, 1.1, 0.0))
	var pr := _prop(stage, 0.0)
	pr.call(&"register_player", pl)
	var sweep: Array = []
	for frac in [1.0, 0.5, 0.1, 0.0]:
		door.set(&"open_fraction", frac)
		pr.call(&"step", 0.016, Vector3(4.0, 1.1, 0.0))
		var info: Dictionary = pr.call(&"inspect", pl)
		sweep.append({"open": frac, "loss_db": info["loss_db"], "cutoff_hz": info["cutoff_hz"], "volume_db": pl.volume_db})
	stage.free()
	return {"sweep": sweep}


func _check_crossfade() -> Dictionary:
	var stage := Node3D.new()
	root.add_child(stage)
	_room(stage, "A", Vector3(-4.0, 1.5, 0.0), Vector3(8.0, 3.0, 12.0), "concrete")
	_room(stage, "B", Vector3(4.0, 1.5, 0.0), Vector3(8.0, 3.0, 12.0), "concrete")
	_portal(stage, "North", Vector3(0.0, 1.1, 3.0), 90.0, Vector2(1.0, 2.2))
	_portal(stage, "South", Vector3(0.0, 1.1, -3.0), 90.0, Vector2(1.0, 2.2))
	var pl := _player(stage, Vector3(-4.0, 1.1, 0.0))
	var pr := _prop(stage, 0.0)
	pr.call(&"register_player", pl)
	var samples: Array = []
	for i in 17:
		var z := 2.0 - 0.25 * float(i)
		pr.call(&"step", 0.016, Vector3(4.0, 1.1, z))
		var info: Dictionary = pr.call(&"inspect", pl)
		samples.append({
			"z": z, "dir": _v3(info["direction"]),
			"secondary_weight": info["secondary_weight"],
			"loss_db": info["loss_db"], "distance_m": info["distance_m"],
		})
	stage.free()
	return {"samples": samples}


func _check_smoothing() -> Dictionary:
	var stage := Node3D.new()
	root.add_child(stage)
	_room(stage, "A", Vector3(-4.0, 1.5, 0.0), Vector3(8.0, 3.0, 12.0), "concrete")
	_room(stage, "B", Vector3(4.0, 1.5, 0.0), Vector3(8.0, 3.0, 12.0), "concrete")
	var north := _portal(stage, "North", Vector3(0.0, 1.1, 3.0), 90.0, Vector2(1.0, 2.2), 1.0, "wood")
	_portal(stage, "South", Vector3(0.0, 1.1, -3.0), 90.0, Vector2(1.0, 2.2), 1.0, "wood")
	var pl := _player(stage, Vector3(-4.0, 1.1, 0.0))
	var pr := _prop(stage, 0.12)
	pr.call(&"register_player", pl)
	var lpos := Vector3(4.0, 1.1, 1.5)
	pr.call(&"step", 1.0 / 60.0, lpos)
	var before: Dictionary = pr.call(&"inspect", pl)
	north.set(&"open_fraction", 0.0)
	var frames: Array = []
	for _f in 60:
		pr.call(&"step", 1.0 / 60.0, lpos)
		var info: Dictionary = pr.call(&"inspect", pl)
		frames.append({
			"loss_db": info["loss_db"], "target_loss_db": info["target_loss_db"],
			"cutoff_hz": info["cutoff_hz"], "dir": _v3(info["direction"]), "target_dir": _v3(info["target_direction"]),
		})
	stage.free()
	return {"before_dir": _v3(before["direction"]), "before_loss_db": before["loss_db"], "frames": frames}


func _check_budget_alloc_debug() -> Dictionary:
	var stage := Node3D.new()
	root.add_child(stage)
	_room(stage, "A", Vector3(-4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	_room(stage, "B", Vector3(4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	_portal(stage, "Door", Vector3(0.0, 1.1, 2.0), 90.0, Vector2(1.2, 2.2))
	var pr := _prop(stage, 0.12, 4)
	var players: Array[AudioStreamPlayer3D] = []
	for i in 20:
		var pl := _player(stage, Vector3(-4.0, 1.1, -3.0 + 0.3 * float(i)))
		players.append(pl)
		pr.call(&"register_player", pl)
	var per_frame: Array = []
	for _f in 5:
		per_frame.append(int(pr.call(&"step", 1.0 / 60.0, Vector3(4.0, 1.1, 0.0))))
	var all_inited := true
	for pl in players:
		if int(pr.call(&"inspect", pl)["portal_count"]) != 1:
			all_inited = false
	for _w in 20:
		pr.call(&"step", 1.0 / 60.0, Vector3(4.0, 1.1, 0.0))
	var obj_before := int(Performance.get_monitor(Performance.OBJECT_COUNT))
	var mem_before := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var max_usec := 0
	var t_start := Time.get_ticks_usec()
	for _s in 200:
		var t0 := Time.get_ticks_usec()
		pr.call(&"step", 1.0 / 60.0, Vector3(4.0, 1.1, 0.0))
		var dt_u := Time.get_ticks_usec() - t0
		if dt_u > max_usec:
			max_usec = dt_u
	var total_usec := Time.get_ticks_usec() - t_start
	var obj_delta := int(Performance.get_monitor(Performance.OBJECT_COUNT)) - obj_before
	var mem_delta := int(Performance.get_monitor(Performance.MEMORY_STATIC)) - mem_before

	pr.set(&"debug_draw", true)
	pr.call(&"step", 1.0 / 60.0, Vector3(4.0, 1.1, 0.0))
	var dbg := pr.get_node_or_null(^"DebugPropagationWays") as MeshInstance3D
	var debug_surfaces := (dbg.mesh as ImmediateMesh).get_surface_count() if dbg != null and dbg.mesh is ImmediateMesh else 0

	var ext_cb := func(_s: Vector3, _l: Vector3, _p: AudioStreamPlayer3D) -> Dictionary:
		return {"direction": Vector3.UP, "distance_m": 5.0, "loss_db": 18.0, "cutoff_hz": 1200.0}
	pr.set(&"smoothing_seconds", 0.0)
	pr.set(&"max_updates_per_frame", 32)
	pr.set(&"external_solver", ext_cb)
	pr.call(&"step", 1.0 / 60.0, Vector3(4.0, 1.1, 0.0))
	var ext_info: Dictionary = pr.call(&"inspect", players[0])
	stage.free()
	return {
		"per_frame": per_frame,
		"all_inited": all_inited,
		"object_delta_200_frames": obj_delta,
		"memory_delta_200_frames": mem_delta,
		"mean_usec_per_frame": float(total_usec) / 200.0,
		"max_usec_per_frame": max_usec,
		"debug_surfaces": debug_surfaces,
		"ext_loss_db": ext_info["loss_db"],
		"ext_cutoff_hz": ext_info["cutoff_hz"],
	}


func _check_order_move_lifecycle() -> Dictionary:
	# Fault 1: AaaSoundPropagation added FIRST (before rooms, portal and player) with auto_discover=true.
	var s1 := Node3D.new()
	root.add_child(s1)
	var pr1 := _prop(s1, 0.0, 8, true)
	_room(s1, "A", Vector3(-4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	_room(s1, "B", Vector3(4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	_portal(s1, "Door", Vector3(0.0, 1.1, 3.0), 90.0, Vector2(1.0, 2.2))
	var pl1 := _player(s1, Vector3(-4.0, 1.1, 0.0))
	pr1.call(&"step", 0.016, Vector3(4.0, 1.1, 0.0))
	var order_info: Dictionary = pr1.call(&"inspect", pl1)
	var order_ok := not order_info.is_empty() and int(order_info["portal_count"]) == 1
	s1.free()

	# Fault 2: Direct player movement on a non-budgeted frame must not be wiped out.
	var s2 := Node3D.new()
	root.add_child(s2)
	_room(s2, "A", Vector3(-4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	_room(s2, "B", Vector3(4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	var pr2 := _prop(s2, 0.0, 2)
	var pls: Array[AudioStreamPlayer3D] = []
	for i in 6:
		var pl := _player(s2, Vector3(-4.0, 1.1, -2.0 + 0.5 * float(i)))
		pls.append(pl)
		pr2.call(&"register_player", pl)
	for _f in 3:
		pr2.call(&"step", 0.016, Vector3(4.0, 1.1, 0.0))  # cursor returns to 0
	pls[5].position = Vector3(3.0, 1.1, 0.0)  # move player 5 into Room B while cursor solves [0, 1]
	pr2.call(&"step", 0.016, Vector3(4.0, 1.1, 0.0))  # solves 0, 1 (not 5!)
	pr2.call(&"step", 0.016, Vector3(4.0, 1.1, 0.0))  # solves 2, 3
	pr2.call(&"step", 0.016, Vector3(4.0, 1.1, 0.0))  # solves 4, 5
	var moved_info: Dictionary = pr2.call(&"inspect", pls[5])
	s2.free()

	# Fault 3a: Freed players pruned without leaking or starving live players.
	var s3 := Node3D.new()
	root.add_child(s3)
	_room(s3, "A", Vector3(-4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	_room(s3, "B", Vector3(4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	var pr3 := _prop(s3, 0.0, 4)
	var p3: Array[AudioStreamPlayer3D] = []
	for i in 10:
		var pl := _player(s3, Vector3(-4.0, 1.1, -2.0 + 0.4 * float(i)))
		p3.append(pl)
		pr3.call(&"register_player", pl)
	for i in 6:
		p3[i].free()
	var live_solved := int(pr3.call(&"step", 0.016, Vector3(4.0, 1.1, 0.0)))
	var live_count := int(pr3.call(&"aaa_get_state")["audio.propagation.sources"])
	s3.free()

	# Fault 3b: unregister_player() before _cursor does not skip the next player.
	var s4 := Node3D.new()
	root.add_child(s4)
	_room(s4, "A", Vector3(-4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	_room(s4, "B", Vector3(4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	var pr4 := _prop(s4, 0.0, 2)
	var p4: Array[AudioStreamPlayer3D] = []
	for i in 4:
		var pl := _player(s4, Vector3(-4.0, 1.1, -1.0 + 0.5 * float(i)))
		p4.append(pl)
		pr4.call(&"register_player", pl)
	pr4.call(&"step", 0.016, Vector3(4.0, 1.1, 0.0))  # solves p4[0], p4[1]; cursor=2
	pr4.call(&"unregister_player", p4[0])  # removes index 0 (< cursor); p4[2] must still be next
	pr4.call(&"step", 0.016, Vector3(4.0, 1.1, 0.0))  # must solve p4[2] and p4[3]
	var p2_inited := int(pr4.call(&"inspect", p4[2])["direct_wall_count"]) == 1
	var p3_inited := int(pr4.call(&"inspect", p4[3])["direct_wall_count"]) == 1
	s4.free()
	return {
		"order_first_ok": order_ok,
		"moved_nonbudget_same_room": int(moved_info["source_room"]) == int(moved_info["listener_room"]),
		"moved_nonbudget_loss_db": float(moved_info["loss_db"]),
		"freed_live_solved": live_solved,
		"freed_live_count": live_count,
		"unreg_p2_inited": p2_inited,
		"unreg_p3_inited": p3_inited,
	}


func _check_outdoors_pareto_oblique_lpf() -> Dictionary:
	# Fault 4: Outdoors-to-outdoors occluded by building vs unobstructed outdoors.
	var s4 := Node3D.new()
	root.add_child(s4)
	_room(s4, "Building", Vector3(0.0, 1.5, 0.0), Vector3(6.0, 3.0, 6.0), "concrete")
	var plo := _player(s4, Vector3(-6.0, 1.5, 0.0))
	var pro := _prop(s4, 0.0)
	pro.call(&"register_player", plo)
	pro.call(&"step", 0.016, Vector3(6.0, 1.5, 0.0))
	var out_blocked: Dictionary = pro.call(&"inspect", plo)
	pro.call(&"step", 0.016, Vector3(-6.0, 1.5, 5.0))
	var out_clear: Dictionary = pro.call(&"inspect", plo)
	s4.free()

	# Fault 5: Pareto multi-label Dijkstra finds the louder open-door route over a shorter high-loss prefix.
	# At hub U (2,1.5,0): P0 prefix has d=2 m, L~29.97 dB (eff~63.0) < P1 prefix d=64.03 m, L=0 dB (eff=64.03),
	# so single-label Dijkstra drops P1. After a 200 m open corridor to V (202,1.5,0), P1 is ~7.3 dB louder.
	var s5 := Node3D.new()
	root.add_child(s5)
	_room(s5, "R1", Vector3(-1.0, 1.5, 16.0), Vector3(4.0, 3.0, 40.0), "concrete")
	_room(s5, "R2", Vector3(1.5, 1.5, 16.0), Vector3(1.0, 3.0, 40.0), "concrete")
	_room(s5, "R3", Vector3(102.0, 1.5, 0.0), Vector3(200.0, 3.0, 6.0), "concrete")
	_room(s5, "R4", Vector3(204.0, 1.5, 0.0), Vector3(4.0, 3.0, 6.0), "concrete")
	var dp_short := _portal(s5, "P0", Vector3(1.0, 1.5, 0.0), 90.0, Vector2(0.0, 0.0), 0.001, "concrete")
	dp_short.set(&"room_a", dp_short.get_path_to(s5.get_node(^"R1")))
	dp_short.set(&"room_b", dp_short.get_path_to(s5.get_node(^"R2")))
	var dp_open := _portal(s5, "P1", Vector3(1.0, 1.5, 32.0), 90.0, Vector2(0.0, 0.0), 1.0, "wood")
	dp_open.set(&"room_a", dp_open.get_path_to(s5.get_node(^"R1")))
	dp_open.set(&"room_b", dp_open.get_path_to(s5.get_node(^"R2")))
	var dp_u := _portal(s5, "U", Vector3(2.0, 1.5, 0.0), 90.0, Vector2(0.0, 0.0), 1.0, "wood")
	dp_u.set(&"room_a", dp_u.get_path_to(s5.get_node(^"R2")))
	dp_u.set(&"room_b", dp_u.get_path_to(s5.get_node(^"R3")))
	var dp_v := _portal(s5, "V", Vector3(202.0, 1.5, 0.0), 90.0, Vector2(0.0, 0.0), 1.0, "wood")
	dp_v.set(&"room_a", dp_v.get_path_to(s5.get_node(^"R3")))
	dp_v.set(&"room_b", dp_v.get_path_to(s5.get_node(^"R4")))
	var pl5 := _player(s5, Vector3(0.0, 1.5, 0.0))
	var pr5 := _prop(s5, 0.0)
	pr5.call(&"register_player", pl5)
	pr5.call(&"step", 0.016, Vector3(203.0, 1.5, 0.0))
	var pareto: Dictionary = pr5.call(&"inspect", pl5)
	s5.free()

	# Fault 6: Close-range default player (unit_size=10, dist=2 m, loss~8.5 dB -> multiplier>=1) gets LPF bus.
	var s6 := Node3D.new()
	root.add_child(s6)
	_room(s6, "A", Vector3(-2.0, 1.5, 0.0), Vector3(4.0, 3.0, 8.0), "concrete")
	_room(s6, "B", Vector3(2.0, 1.5, 0.0), Vector3(4.0, 3.0, 8.0), "concrete")
	_portal(s6, "Door", Vector3(0.0, 1.5, 1.5), 90.0, Vector2(0.5, 2.2))
	var pl6 := _player(s6, Vector3(-1.0, 1.5, 0.0), 0.0, 5000.0)
	pl6.unit_size = 10.0
	var pr6 := _prop(s6, 0.0)
	pr6.call(&"register_player", pl6)
	pr6.call(&"step", 0.016, Vector3(1.0, 1.5, 0.0))
	var lpf_info: Dictionary = pr6.call(&"inspect", pl6)
	s6.free()

	# Fault 7a: Oblique 60-deg ray across a 0.20 m wall gap counts 1 wall (same as perpendicular ray).
	var s7 := Node3D.new()
	root.add_child(s7)
	_room(s7, "A", Vector3(-4.1, 1.5, 0.0), Vector3(8.0, 3.0, 20.0), "concrete")
	_room(s7, "B", Vector3(4.1, 1.5, 0.0), Vector3(8.0, 3.0, 20.0), "concrete")
	var pl7 := _player(s7, Vector3(-2.1, 1.5, 0.0))
	var pr7 := _prop(s7, 0.0)
	pr7.call(&"register_player", pl7)
	pr7.call(&"step", 0.016, Vector3(2.1, 1.5, 0.0))
	var perp_info: Dictionary = pr7.call(&"inspect", pl7)
	pr7.call(&"set_source_position", pl7, Vector3(-2.1, 1.5, -3.637))
	pr7.call(&"step", 0.016, Vector3(2.1, 1.5, 3.637))
	var obliq_info: Dictionary = pr7.call(&"inspect", pl7)
	# Fault 7b: debug_draw=true with external_solver and 0 portals must not emit a 0-vertex surface error.
	pr7.set(&"debug_draw", true)
	var ext7 := func(_s: Vector3, _l: Vector3, _p: AudioStreamPlayer3D) -> Dictionary:
		return {"direction": Vector3.RIGHT, "distance_m": 4.0, "loss_db": 10.0, "cutoff_hz": 2000.0}
	pr7.set(&"external_solver", ext7)
	pr7.call(&"step", 0.016, Vector3(2.1, 1.5, 3.637))
	var dbg7 := pr7.get_node_or_null(^"DebugPropagationWays") as MeshInstance3D
	var dbg7_surfaces := (dbg7.mesh as ImmediateMesh).get_surface_count() if dbg7 != null and dbg7.mesh is ImmediateMesh else 0
	s7.free()

	return {
		"out_blocked_walls": out_blocked["direct_wall_count"],
		"out_blocked_loss_db": out_blocked["loss_db"],
		"out_clear_walls": out_clear["direct_wall_count"],
		"out_clear_loss_db": out_clear["loss_db"],
		"pareto_path_len_m": pareto["path_length_m"],
		"pareto_loss_db": pareto["loss_db"],
		"pareto_hops": pareto["portal_count"],
		"close_lpf_enabled": lpf_info["lpf_enabled"],
		"close_lpf_cutoff_hz": lpf_info["lpf_cutoff_hz"],
		"close_filter_bus": lpf_info["filter_bus"],
		"perp_walls": perp_info["direct_wall_count"],
		"obliq_walls": obliq_info["direct_wall_count"],
		"perp_loss_db": perp_info["loss_db"],
		"obliq_loss_db": obliq_info["loss_db"],
		"ext_debug_surfaces": dbg7_surfaces,
	}

# A real one-slot pool reuses the same internal player after a priority steal,
# while the virtual low-priority event advances. Propagation must never claim
# that reusable endpoint; it must continue driving ordinary scene players.
func _check_pool_ownership() -> Dictionary:
	var stage := Node3D.new()
	root.add_child(stage)
	_room(stage, "A", Vector3(-4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	_room(stage, "B", Vector3(4.0, 1.5, 0.0), Vector3(8.0, 3.0, 10.0), "concrete")
	var listener_pos := Vector3(4.0, 1.5, 0.0)
	var ordinary := _player(stage, Vector3(-4.0, 1.5, 0.0), -2.0)
	var pool := VoicePool.new()
	pool.max_voices = 1
	pool.auto_process = false
	stage.add_child(pool)
	pool.set_listener_position(listener_pos)
	var player := pool.get_node("Voice3D_0") as AudioStreamPlayer3D
	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = 8000
	wav.loop_mode = AudioStreamWAV.LOOP_FORWARD
	wav.loop_end = 8000
	var pcm := PackedByteArray()
	pcm.resize(16000)
	for i in 32:
		pcm.encode_s16(i * 2, int(8000.0 * (1.0 - float(i) / 32.0)))
	wav.data = pcm
	for info in [[&"low", 10, &"Ambience", -17.0], [&"high", 200, &"SFX", -4.0]]:
		var ev := SoundEvent.new()
		ev.event_name = info[0]
		ev.priority = info[1]
		ev.bus = info[2]
		ev.volume_db = info[3]
		ev.is_3d = true
		ev.looping = true
		ev.virtualize = true
		ev.takes.append(wav)
		pool.register_event(ev)
	var low_pos := Vector3(-3.0, 1.5, 1.0)
	var high_pos := Vector3(3.0, 1.5, -1.0)
	var low := pool.play_at(&"low", low_pos)
	var pr := _prop(stage, 0.0, 8, true)
	var initial_bus := player.bus
	var initial_cut := player.attenuation_filter_cutoff_hz
	var initial_filter := player.attenuation_filter_db
	var count_before := AudioServer.bus_count
	var updates: int = pr.call(&"step", 0.016, listener_pos)
	var ordinary_info: Dictionary = pr.call(&"inspect", ordinary)
	var discovery_ok: bool = pr.call(&"inspect", player).is_empty()
	# Public registration (including parent-player discovery) must respect ownership
	# even when callers obtain internal children by name.
	pr.call(&"register_player", player)
	pr.call(&"step", 0.016, listener_pos)
	var registration_ok: bool = pr.call(&"inspect", player).is_empty()
	var low_ok := player.bus == initial_bus and is_equal_approx(player.volume_db, -17.0) \
		and player.global_position.is_equal_approx(low_pos)
	var high := pool.play_at(&"high", high_pos)
	var stolen := pool.is_virtual(low) and pool.is_physical(high)
	pool.step(0.25)
	pr.call(&"step", 0.016, listener_pos)
	var high_ok := player.bus == &"SFX" and is_equal_approx(player.volume_db, -4.0) \
		and player.global_position.is_equal_approx(high_pos) and player.playing
	pool.stop(high, false)
	pr.call(&"step", 0.016, listener_pos)
	var rejoin := pool.get_voice_info(low)
	var rejoin_ok := pool.is_physical(low) and absf(float(rejoin["last_seek"]) - 0.25) < 0.001 \
		and player.bus == &"Ambience" and is_equal_approx(player.volume_db, -17.0) \
		and player.global_position.is_equal_approx(low_pos) and player.playing
	var filter_ok := is_equal_approx(player.attenuation_filter_cutoff_hz, initial_cut) \
		and is_equal_approx(player.attenuation_filter_db, initial_filter)
	# Removing propagation must not restore properties cached from a previous voice.
	var bus_delta := AudioServer.bus_count - count_before
	pr.free()
	var teardown_ok := player.bus == &"Ambience" and is_equal_approx(player.volume_db, -17.0) \
		and player.global_position.is_equal_approx(low_pos) and AudioServer.bus_count == count_before
	pool.stop_all(false)
	stage.free()
	return {
		"discovery_ok": discovery_ok, "registration_ok": registration_ok,
		"ordinary_updates": updates, "ordinary_loss_db": ordinary_info.get("loss_db", 0.0),
		"initial_voice_unchanged": low_ok, "stolen_to_virtual": stolen,
		"new_voice_unchanged": high_ok, "virtual_rejoined_unchanged": rejoin_ok,
		"filter_unchanged": filter_ok, "bus_delta": bus_delta, "teardown_ok": teardown_ok,
	}
