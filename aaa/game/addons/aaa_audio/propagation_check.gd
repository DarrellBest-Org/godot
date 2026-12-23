extends SceneTree
## Headless check of addons/aaa_audio acoustics and propagation:
##
##     godot --headless --path game --script res://addons/aaa_audio/propagation_check.gd
##
## Exercises room reverb (Sabine/Eyring + AudioDirector -> AudioEffectReverb), mass-law wall loss, 3-room
## portal pathing, doorway direction, door closing, two-opening cross-fade, smoothing without jumps, per-frame
## update budget, zero per-frame allocation, debug path drawing, and the external_solver hook. Prints
## "BUILD ACOUSTICS {json}".

const Acoustics := preload("res://addons/aaa_audio/acoustics.gd")
const AudioZone := preload("res://addons/aaa_audio/audio_zone.gd")
const AudioDirector := preload("res://addons/aaa_audio/audio_director.gd")
const AudioPortal := preload("res://addons/aaa_audio/audio_portal.gd")
const SoundPropagation := preload("res://addons/aaa_audio/sound_propagation.gd")


func _initialize() -> void:
	_main.call_deferred()


func _main() -> void:
	await process_frame
	var report := {
		"reverb": _check_reverb(),
		"mass_law": _check_mass_law(),
		"one_wall": _check_one_wall(),
		"three_rooms": _check_three_rooms(),
		"doorway_direction": _check_doorway_direction(),
		"door_closing": _check_door_closing(),
		"crossfade": _check_crossfade(),
		"smoothing": _check_smoothing(),
		"budget_alloc_debug": _check_budget_alloc_debug(),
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


func _prop(parent: Node, smooth_s: float = 0.0, budget: int = 8) -> Node3D:
	var pr := Node3D.new()
	pr.set_script(SoundPropagation)
	pr.set(&"auto_discover", false)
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
	var pool_params: Dictionary = pool.call(&"reverb_params")
	var office_params: Dictionary = office.call(&"reverb_params")

	# Verify AudioDirector maps auto_reverb rooms onto Godot's AudioEffectReverb on SFX bus.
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
	stage.free()
	return {
		"pool_sabine": _pfa(pool_params["rt60_sabine"]),
		"pool_eyring": _pfa(pool_params["rt60_eyring"]),
		"pool_early_ms": pool_params["early_delay_ms"],
		"pool_reverb": applied_pool,
		"office_sabine": _pfa(office_params["rt60_sabine"]),
		"office_eyring": _pfa(office_params["rt60_eyring"]),
		"office_early_ms": office_params["early_delay_ms"],
		"office_reverb": applied_office,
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
	pr.call(&"step", 1.0 / 60.0, lpos)  # initializes settled on North door
	var before: Dictionary = pr.call(&"inspect", pl)
	north.set(&"open_fraction", 0.0)  # instantaneously slam North door -> forces switch to South door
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

	# Verify external_solver hook leaves room for a future Steam Audio backend.
	pr.set(&"smoothing_seconds", 0.0)
	pr.set(&"max_updates_per_frame", 32)
	var ext_cb := func(_s: Vector3, _l: Vector3, _p: AudioStreamPlayer3D) -> Dictionary:
		return {"direction": Vector3.UP, "distance_m": 5.0, "loss_db": 18.0, "cutoff_hz": 1200.0}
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
