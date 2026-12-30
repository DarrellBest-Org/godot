class_name AaaSoundPropagation
extends Node3D
## Light-path room-and-portal acoustic propagation and occlusion driver for existing AudioStreamPlayer3D nodes.
## Discovers rooms (`aaa_audio_zone`) and openings (`aaa_audio_portal`) lazily regardless of scene-tree order,
## finds Pareto-optimal shortest portal ways plus the direct mass-law wall path, cross-fades between two
## near-equal openings, and drives each player's virtual position, volume and low-pass filter (via a dedicated
## per-source AudioEffectLowPassFilter bus so muffling works even at close range where Godot's distance-coupled
## attenuation filter is bypassed) with exponential smoothing. Solves at most `max_updates_per_frame` players per
## step in round-robin order using preallocated buffers (zero per-frame allocation). Set `external_solver` to
## plug in a future backend (e.g. Steam Audio).

const Acoustics := preload("res://addons/aaa_audio/acoustics.gd")
const AudioPortal := preload("res://addons/aaa_audio/audio_portal.gd")

const MAX_HOPS := 16
const MAX_HITS := 64
const LABELS_PER_PORTAL := 4  ## Pareto-optimal (dist, loss) labels per portal (shift by 2).
const WALL_MERGE_M := 0.35  ## Perpendicular wall thickness below which adjacent room faces merge into one wall.
const MIN_DIST_M := 0.25
const OCCLUDED_FILTER_DB := -24.0
const LPF_BYPASS_HZ := 19500.0

## Listener node used in `_physics_process`; empty falls back to the viewport's Camera3D.
@export var listener: Node3D
## Maximum sounds solved per frame (round-robin budget).
@export_range(1, 256) var max_updates_per_frame := 8
## Exponential smoothing time constant (s) for direction, distance, loss and low-pass cutoff.
@export_range(0.0, 2.0, 0.01, "suffix:s") var smoothing_seconds := 0.12
## Effective-length window (m) over which two near-equal openings cross-fade instead of snapping.
@export_range(0.1, 20.0, 0.1, "suffix:m") var crossfade_distance_m := 2.0
## Maximum dedicated low-pass buses created on AudioServer for distance-independent close-range muffling (0 = off).
@export_range(0, 64) var max_filter_buses := 8
## Auto-register parent (if AudioStreamPlayer3D) or scene AudioStreamPlayer3D nodes on first step.
## Reusable physical players owned by AaaVoicePool are never registered.
@export var auto_discover := true
## Draws live propagation paths and portal rectangles using one world-space ImmediateMesh.
@export var debug_draw := false
## Optional hook `func(src: Vector3, listener: Vector3, player: AudioStreamPlayer3D) -> Dictionary` returning
## `{direction, distance_m, loss_db, cutoff_hz}` to override the light solver (leaves room for Steam Audio).
var external_solver: Callable

var last_frame_updates := 0
var total_updates := 0

var _entries: Array[_Entry] = []
var _by_id: Dictionary[int, _Entry] = {}
var _rooms: Array[_Room] = []  # index 0 = open air; 1..R = for_listener audio_zone rooms
var _portals: Array[_Portal] = []
var _cursor := 0
var _graph_built := false
var _discovered := false
var _filter_bus_count := 0

var _lbl_dist := PackedFloat32Array()
var _lbl_loss := PackedFloat32Array()
var _lbl_eff := PackedFloat32Array()
var _lbl_prev := PackedInt32Array()
var _lbl_state := PackedByteArray()  # 0 = empty, 1 = open, 2 = settled
var _path_pids := PackedInt32Array()
var _path_pts := PackedVector3Array()
var _wall_t := PackedFloat32Array()
var _wall_room := PackedInt32Array()
var _wall_nrm := PackedVector3Array()
var _wall_bands := PackedFloat32Array()
var _tmp_bands := PackedFloat32Array()
var _c1: _Cand
var _c2: _Cand
var _best_p: _Cand
var _debug_instance: MeshInstance3D = null
var _debug_mesh: ImmediateMesh = null
var _debug_begun := false


class _Room extends RefCounted:
	var node: Node3D
	var inv := Transform3D.IDENTITY
	var basis := Basis.IDENTITY
	var half := Vector3.ZERO
	var prio := -2147483648
	var vol := INF
	var mass := 0.0
	var tl := PackedFloat32Array()
	var portals := PackedInt32Array()


class _Portal extends RefCounted:
	var node: Node3D
	var xf := Transform3D.IDENTITY
	var inv := Transform3D.IDENTITY
	var pos := Vector3.ZERO
	var half := Vector2.ZERO
	var ra := 0
	var rb := 0
	var open := -1.0
	var door_tl := PackedFloat32Array()
	var loss := 0.0
	var cut := 20000.0


class _Cand extends RefCounted:
	var pid := -1
	var eff := INF
	var length := INF
	var loss := 0.0
	var cutoff := 20000.0
	var dir := Vector3.FORWARD
	var hops := 0


class _Entry extends RefCounted:
	var player: AudioStreamPlayer3D
	var player_id := 0
	var anchor: Node3D
	var parent3d: Node3D
	var local_pos := Vector3.ZERO
	var world_pos := Vector3.ZERO
	var last_local := Vector3.ZERO
	var base_vol_db := 0.0
	var base_cut_hz := 5000.0
	var base_filt_db := -24.0
	var base_bus := &"Master"
	var filter_bus := &""
	var lpf: AudioEffectLowPassFilter = null
	var lpf_enabled := false
	var init := false
	var t_dir := Vector3.FORWARD
	var t_dist := 1.0
	var t_loss := 0.0
	var t_cut := 20000.0
	var c_dir := Vector3.FORWARD
	var c_dist := 1.0
	var c_loss := 0.0
	var c_cut := 20000.0
	var src_room := 0
	var dst_room := 0
	var p1 := -1
	var p2 := -1
	var w2 := 0.0
	var p1_len := 0.0
	var hops := 0
	var walls := 0
	var wall_loss := 0.0
	var path1 := PackedVector3Array()
	var n1 := 0
	var path2 := PackedVector3Array()
	var n2 := 0

	func _init() -> void:
		path1.resize(MAX_HOPS + 2)
		path2.resize(MAX_HOPS + 2)


func _init() -> void:
	_c1 = _Cand.new()
	_c2 = _Cand.new()
	_best_p = _Cand.new()
	_path_pids.resize(MAX_HOPS)
	_path_pts.resize(MAX_HOPS + 2)
	_wall_t.resize(MAX_HITS)
	_wall_room.resize(MAX_HITS)
	_wall_nrm.resize(MAX_HITS)
	_wall_bands.resize(Acoustics.BAND_COUNT)
	_tmp_bands.resize(Acoustics.BAND_COUNT)


func _enter_tree() -> void:
	add_to_group(&"aaa_state")


func _exit_tree() -> void:
	for e in _entries:
		_restore(e)
	_entries.clear()
	_by_id.clear()
	_cursor = 0
	_graph_built = false
	_discovered = false


func _physics_process(delta: float) -> void:
	var target := listener if listener != null else (get_viewport().get_camera_3d() if get_viewport() != null else null)
	if target != null:
		step(delta, target.global_position)


## Rebuilds the cached room and portal graph from the scene tree. Call after adding or removing rooms/portals.
func rebuild_graph() -> void:
	_graph_built = true
	_rooms.clear()
	_rooms.append(_Room.new())
	var tree := get_tree()
	if tree != null:
		for node in tree.get_nodes_in_group(&"aaa_audio_zone"):
			var z := node as Node3D
			if z == null or not bool(z.get(&"for_listener")):
				continue
			var rm := _Room.new()
			var sz: Vector3 = z.get(&"size")
			rm.node = z
			rm.inv = z.global_transform.affine_inverse()
			rm.basis = z.global_transform.basis.orthonormalized()
			rm.half = sz * 0.5
			rm.prio = int(z.get(&"priority"))
			rm.vol = sz.x * sz.y * sz.z
			rm.mass = float(z.call(&"effective_wall_mass_kg_m2")) if z.has_method(&"effective_wall_mass_kg_m2") \
					else Acoustics.surface_mass_for("concrete")
			rm.tl = Acoustics.wall_tl_bands(rm.mass)
			_rooms.append(rm)
	_portals.clear()
	if tree != null:
		for node in tree.get_nodes_in_group(&"aaa_audio_portal"):
			var p := node as Node3D
			if p == null:
				continue
			var pr := _Portal.new()
			pr.node = p
			pr.xf = p.global_transform
			pr.inv = pr.xf.affine_inverse()
			pr.pos = p.global_position
			pr.half = Vector2(p.get(&"size")) * 0.5
			var linked: Array = p.call(&"resolve_rooms", tree)
			pr.ra = _room_index(linked[0] as Node3D)
			pr.rb = _room_index(linked[1] as Node3D)
			pr.door_tl = Acoustics.wall_tl_bands(float(p.call(&"effective_mass_kg_m2")))
			var pid := _portals.size()
			_portals.append(pr)
			_rooms[pr.ra].portals.append(pid)
			if pr.rb != pr.ra:
				_rooms[pr.rb].portals.append(pid)
	var lc := _portals.size() * LABELS_PER_PORTAL
	_lbl_dist.resize(lc)
	_lbl_loss.resize(lc)
	_lbl_eff.resize(lc)
	_lbl_prev.resize(lc)
	_lbl_state.resize(lc)


## Registers an existing, independently owned AudioStreamPlayer3D to be driven by this component.
## AaaVoicePool physical endpoints are excluded even on explicit registration: their base bus, gain
## and position belong to the current logical voice, not to the physical node.
func register_player(player: AudioStreamPlayer3D, anchor: Node3D = null) -> void:
	if not is_instance_valid(player) or player.is_in_group(&"aaa_voice_pool_endpoint"):
		return
	var pid := player.get_instance_id()
	if _by_id.has(pid):
		return
	var e := _Entry.new()
	e.player = player
	e.player_id = pid
	e.anchor = anchor
	e.parent3d = player.get_parent() as Node3D
	e.local_pos = player.position
	e.world_pos = anchor.global_position if anchor != null \
			else (player.global_position if player.is_inside_tree() else player.position)
	e.last_local = player.position
	e.base_vol_db = player.volume_db
	e.base_cut_hz = player.attenuation_filter_cutoff_hz
	e.base_filt_db = player.attenuation_filter_db
	e.base_bus = player.bus
	_attach_filter_bus(e)
	_entries.append(e)
	_by_id[pid] = e


## Stops driving `player` and restores its original position, volume, bus and filter settings.
func unregister_player(player: AudioStreamPlayer3D) -> void:
	if not is_instance_valid(player):
		return
	var pid := player.get_instance_id()
	if not _by_id.has(pid):
		return
	var e: _Entry = _by_id[pid]
	var idx := _entries.find(e)
	_restore(e)
	_by_id.erase(pid)
	if idx >= 0:
		_entries.remove_at(idx)
		if idx < _cursor:
			_cursor -= 1
	if _entries.is_empty():
		_cursor = 0
	elif _cursor >= _entries.size():
		_cursor %= _entries.size()


## Explicitly updates the true world source position of a registered player.
func set_source_position(player: AudioStreamPlayer3D, world_pos: Vector3) -> void:
	if not is_instance_valid(player):
		return
	var pid := player.get_instance_id()
	if not _by_id.has(pid):
		return
	var e: _Entry = _by_id[pid]
	e.world_pos = world_pos
	e.local_pos = e.parent3d.to_local(world_pos) if e.parent3d != null and is_instance_valid(e.parent3d) else world_pos


## Steps propagation: lazily builds the graph, prunes freed players, syncs all source positions, solves at most
## `max_updates_per_frame` players (zero allocation), smooths/applies all players, and draws debug paths.
func step(delta: float, listener_pos: Vector3) -> int:
	if not _graph_built:
		rebuild_graph()
	if auto_discover and not _discovered:
		_discovered = true
		_discover_players()
	_prune_invalid()
	for pr in _portals:
		if not is_instance_valid(pr.node):
			continue
		var open_f := clampf(float(pr.node.get(&"open_fraction")), 0.0, 1.0)
		if absf(open_f - pr.open) > 1e-5:
			pr.open = open_f
			Acoustics.fill_portal_tl(open_f, pr.door_tl, _tmp_bands)
			pr.loss = Acoustics.broadband_loss_db(_tmp_bands)
			pr.cut = Acoustics.bands_cutoff_hz(_tmp_bands)
	var n := _entries.size()
	for i in n:
		_sync_source_pos(_entries[i])
	var budget := mini(n, maxi(max_updates_per_frame, 1))
	var dst_room := _find_room(listener_pos)
	var solved := 0
	for _i in budget:
		var e := _entries[_cursor]
		_cursor = (_cursor + 1) % n
		_solve_entry(e, listener_pos, dst_room)
		solved += 1
	var alpha := 1.0 if smoothing_seconds <= 0.0 else (1.0 - exp(-maxf(delta, 0.0) / smoothing_seconds))
	for i in n:
		var e := _entries[i]
		if e.init:
			_smooth_and_apply(e, listener_pos, alpha)
	last_frame_updates = solved
	total_updates += solved
	if debug_draw:
		_draw_debug(listener_pos)
	elif _debug_instance != null:
		_debug_instance.visible = false
	return solved


## Diagnostic snapshot of a player's propagation state (for tests/tools, not called in the hot loop).
func inspect(player: AudioStreamPlayer3D) -> Dictionary:
	if not is_instance_valid(player):
		return {}
	var pid := player.get_instance_id()
	if not _by_id.has(pid):
		return {}
	var e: _Entry = _by_id[pid]
	var pts: Array[Vector3] = []
	for i in e.n1:
		pts.append(e.path1[i])
	return {
		"source_room": e.src_room, "listener_room": e.dst_room,
		"direction": e.c_dir, "target_direction": e.t_dir,
		"distance_m": e.c_dist, "target_distance_m": e.t_dist,
		"loss_db": e.c_loss, "target_loss_db": e.t_loss,
		"cutoff_hz": e.c_cut, "target_cutoff_hz": e.t_cut,
		"path_length_m": e.p1_len, "portal_count": e.hops,
		"primary_portal": e.p1, "secondary_portal": e.p2, "secondary_weight": e.w2,
		"direct_wall_count": e.walls, "direct_loss_db": e.wall_loss,
		"filter_bus": String(e.filter_bus), "lpf_enabled": e.lpf_enabled,
		"lpf_cutoff_hz": e.lpf.cutoff_hz if e.lpf != null else e.player.attenuation_filter_cutoff_hz,
		"virtual_position": e.player.global_position, "path_points": pts,
	}


func aaa_get_state() -> Dictionary:
	return {"audio.propagation.sources": _entries.size(), "audio.propagation.updates": last_frame_updates}


func _attach_filter_bus(e: _Entry) -> void:
	if max_filter_buses <= 0 or _filter_bus_count >= max_filter_buses:
		return
	var send_bus := e.base_bus if AudioServer.get_bus_index(e.base_bus) >= 0 else &"Master"
	var bname := StringName("AaaProp_%d_%d" % [get_instance_id(), e.player_id])
	AudioServer.add_bus()
	var idx := AudioServer.bus_count - 1
	AudioServer.set_bus_name(idx, bname)
	AudioServer.set_bus_send(idx, send_bus)
	var lpf := AudioEffectLowPassFilter.new()
	lpf.cutoff_hz = Acoustics.MAX_CUTOFF_HZ
	lpf.db = AudioEffectFilter.FILTER_12DB
	AudioServer.add_bus_effect(idx, lpf)
	AudioServer.set_bus_effect_enabled(idx, 0, false)
	e.filter_bus = bname
	e.lpf = lpf
	e.lpf_enabled = false
	e.player.bus = bname
	_filter_bus_count += 1


func _free_filter_bus(e: _Entry) -> void:
	if e.filter_bus == &"":
		return
	var idx := AudioServer.get_bus_index(e.filter_bus)
	if idx > 0:
		AudioServer.remove_bus(idx)
	e.filter_bus = &""
	e.lpf = null
	e.lpf_enabled = false
	_filter_bus_count = maxi(_filter_bus_count - 1, 0)


func _prune_invalid() -> void:
	var i := _entries.size() - 1
	while i >= 0:
		var e := _entries[i]
		if not is_instance_valid(e.player):
			_free_filter_bus(e)
			_by_id.erase(e.player_id)
			_entries.remove_at(i)
			if i < _cursor:
				_cursor -= 1
		i -= 1
	if _entries.is_empty():
		_cursor = 0
	elif _cursor >= _entries.size():
		_cursor %= _entries.size()


func _discover_players() -> void:
	if get_parent() is AudioStreamPlayer3D:
		register_player(get_parent() as AudioStreamPlayer3D)
		return
	var root := get_tree().current_scene if get_tree() != null and get_tree().current_scene != null else get_parent()
	if root != null:
		_scan_players(root)


func _scan_players(node: Node) -> void:
	if node is AudioStreamPlayer3D:
		register_player(node as AudioStreamPlayer3D)
	for child in node.get_children():
		_scan_players(child)


func _restore(e: _Entry) -> void:
	if is_instance_valid(e.player):
		e.player.volume_db = e.base_vol_db
		e.player.attenuation_filter_cutoff_hz = e.base_cut_hz
		e.player.attenuation_filter_db = e.base_filt_db
		e.player.bus = e.base_bus
		if e.player.is_inside_tree():
			e.player.global_position = e.world_pos
		else:
			e.player.position = e.local_pos
	_free_filter_bus(e)


func _room_index(zone: Node3D) -> int:
	for r in range(1, _rooms.size()):
		if _rooms[r].node == zone:
			return r
	return 0


func _find_room(pt: Vector3) -> int:
	var chosen := 0
	for r in range(1, _rooms.size()):
		var rm := _rooms[r]
		var l := rm.inv * pt
		if absf(l.x) <= rm.half.x and absf(l.y) <= rm.half.y and absf(l.z) <= rm.half.z:
			var prev := _rooms[chosen]
			if chosen == 0 or rm.prio > prev.prio or (rm.prio == prev.prio and rm.vol < prev.vol):
				chosen = r
	return chosen


func _sync_source_pos(e: _Entry) -> void:
	if e.anchor != null and is_instance_valid(e.anchor):
		e.world_pos = e.anchor.global_position
		return
	if e.player.position.distance_squared_to(e.last_local) > 1e-5:
		e.local_pos = e.player.position
		e.world_pos = e.player.global_position
	elif e.parent3d != null and is_instance_valid(e.parent3d):
		e.world_pos = e.parent3d.to_global(e.local_pos)
	else:
		e.world_pos = e.local_pos


func _solve_entry(e: _Entry, dst: Vector3, dst_room: int) -> void:
	var src := e.world_pos
	e.src_room = _find_room(src)
	e.dst_room = dst_room
	e.p1 = -1
	e.p2 = -1
	e.w2 = 0.0
	e.hops = 0
	e.walls = 0
	e.wall_loss = 0.0
	e.n1 = 0
	e.n2 = 0
	if external_solver.is_valid():
		var ext: Dictionary = external_solver.call(src, dst, e.player)
		_set_target(
			e,
			Vector3(ext.get("direction", (src - dst).normalized())),
			maxf(float(ext.get("distance_m", src.distance_to(dst))), MIN_DIST_M),
			maxf(float(ext.get("loss_db", 0.0)), 0.0),
			clampf(float(ext.get("cutoff_hz", Acoustics.MAX_CUTOFF_HZ)), Acoustics.MIN_CUTOFF_HZ, Acoustics.MAX_CUTOFF_HZ),
		)
		return
	var to_src := src - dst
	var d_direct := to_src.length()
	var dir_direct := to_src / d_direct if d_direct > 1e-5 else Vector3.FORWARD
	if e.src_room == dst_room and dst_room != 0:
		e.p1_len = d_direct
		e.path1[0] = src
		e.path1[1] = dst
		e.n1 = 2
		_set_target(e, dir_direct, maxf(d_direct, MIN_DIST_M), 0.0, Acoustics.MAX_CUTOFF_HZ)
		return
	var traced_outdoors := false
	if e.src_room == 0 and dst_room == 0:
		e.walls = _trace_wall_bands(src, dst, 0, 0)
		e.wall_loss = Acoustics.broadband_loss_db(_wall_bands)
		traced_outdoors = true
		if e.walls == 0 and e.wall_loss < 0.01:
			e.p1_len = d_direct
			e.path1[0] = src
			e.path1[1] = dst
			e.n1 = 2
			_set_target(e, dir_direct, maxf(d_direct, MIN_DIST_M), 0.0, Acoustics.MAX_CUTOFF_HZ)
			return

	_find_top_portals(e, src, dst, dir_direct)
	var e_portal := 0.0
	var d_portal := d_direct
	var dir_portal := dir_direct
	var cut_portal := Acoustics.MAX_CUTOFF_HZ
	if _c1.pid >= 0:
		e.p1 = _c1.pid
		e.p1_len = _c1.length
		e.hops = _c1.hops
		var g1 := pow(10.0, -_c1.loss * 0.05) / maxf(_c1.length, MIN_DIST_M)
		var e1 := g1 * g1
		var w2 := 0.0
		if _c2.pid >= 0:
			var t := clampf((_c2.eff - _c1.eff) / maxf(crossfade_distance_m, 0.25 * _c1.eff), 0.0, 1.0)
			w2 = 0.5 * (1.0 - t * t * (3.0 - 2.0 * t))
		e.p2 = _c2.pid if w2 > 0.001 else -1
		e.w2 = w2
		if w2 > 0.001:
			var w1 := 1.0 - w2
			var g2 := pow(10.0, -_c2.loss * 0.05) / maxf(_c2.length, MIN_DIST_M)
			e_portal = e1 + (2.0 * w2) * (g2 * g2)
			d_portal = w1 * _c1.length + w2 * _c2.length
			dir_portal = _blend_dir(_c1.dir, _c2.dir, w2)
			cut_portal = exp(w1 * log(_c1.cutoff) + w2 * log(_c2.cutoff))
		else:
			e_portal = e1
			d_portal = _c1.length
			dir_portal = _c1.dir
			cut_portal = _c1.cutoff
			e.n2 = 0

	var e_direct := 0.0
	var cut_wall := Acoustics.MAX_CUTOFF_HZ
	if not (_c1.pid >= 0 and (_c1.length - d_direct) < 0.01):
		if not traced_outdoors:
			e.walls = _trace_wall_bands(src, dst, e.src_room, dst_room)
			e.wall_loss = Acoustics.broadband_loss_db(_wall_bands)
		cut_wall = Acoustics.bands_cutoff_hz(_wall_bands)
		var gd := pow(10.0, -e.wall_loss * 0.05) / maxf(d_direct, MIN_DIST_M)
		e_direct = gd * gd

	var e_total := maxf(e_portal + e_direct, 1e-18)
	var sp := e_portal / e_total
	var sd := 1.0 - sp
	var d_eff := maxf(sp * d_portal + sd * d_direct, MIN_DIST_M)
	_set_target(
		e,
		_blend_dir(dir_portal, dir_direct, sd) if sp > 1e-4 else dir_direct,
		d_eff,
		maxf(0.0, -10.0 * log(maxf(e_total * d_eff * d_eff, 1e-12)) / Acoustics.LN10),
		clampf(exp(sp * log(cut_portal) + sd * log(cut_wall)), Acoustics.MIN_CUTOFF_HZ, Acoustics.MAX_CUTOFF_HZ),
	)


func _set_target(e: _Entry, dir: Vector3, dist: float, loss: float, cut: float) -> void:
	e.t_dir = dir
	e.t_dist = dist
	e.t_loss = loss
	e.t_cut = cut
	if not e.init:
		e.init = true
		e.c_dir = dir
		e.c_dist = dist
		e.c_loss = loss
		e.c_cut = cut


func _find_top_portals(e: _Entry, src: Vector3, dst: Vector3, fallback_dir: Vector3) -> void:
	_c1.pid = -1
	_c1.eff = INF
	_c2.pid = -1
	_c2.eff = INF
	if _portals.is_empty():
		return
	_run_dijkstra(src, e.src_room, e.dst_room)
	var min_hops := 2 if (e.src_room == 0 and e.dst_room == 0) else 1
	var lportals := _rooms[e.dst_room].portals
	for a in lportals.size():
		var pid := lportals[a]
		_best_p.pid = -1
		_best_p.eff = INF
		var best_slot := -1
		var base := pid * LABELS_PER_PORTAL
		for k in LABELS_PER_PORTAL:
			var s := base + k
			if _lbl_state[s] != 2:
				continue
			var hops := _build_portal_path(s, src, dst)
			if hops < min_hops:
				continue
			var plen := 0.0
			for j in hops + 1:
				plen += _path_pts[j].distance_to(_path_pts[j + 1])
			var bend_loss := 0.0
			var bend_sum := 0.0
			var door_loss := 0.0
			var door_cut := Acoustics.MAX_CUTOFF_HZ
			for j in hops:
				var vin := _path_pts[j + 1] - _path_pts[j]
				var vout := _path_pts[j + 2] - _path_pts[j + 1]
				var prod := vin.length() * vout.length()
				if prod > 1e-10:
					var ang := acos(clampf(vin.dot(vout) / prod, -1.0, 1.0))
					bend_loss += Acoustics.bend_loss_db(ang)
					bend_sum += sin(ang * 0.5)
				var pr := _portals[_path_pids[j]]
				door_loss += pr.loss
				door_cut = Acoustics.cascade_cutoff_hz(door_cut, pr.cut)
			var tloss := bend_loss + door_loss
			var tcut := Acoustics.cascade_cutoff_hz(Acoustics.bend_cutoff_hz(bend_sum), door_cut)
			var eff := maxf(plen, 0.05) * pow(10.0, tloss * 0.05)
			if eff < _best_p.eff:
				var lv := _path_pts[hops] - dst
				var pv := _path_pts[hops - 1] - dst
				var dir := lv.normalized() if lv.length_squared() > 1e-8 \
						else (pv.normalized() if pv.length_squared() > 1e-8 else fallback_dir)
				_fill_cand(_best_p, pid, eff, plen, tloss, tcut, dir, hops)
				best_slot = s
		if best_slot < 0:
			continue
		if _best_p.eff < _c1.eff:
			_copy_cand(_c2, _c1)
			e.n2 = e.n1
			for k in e.n1:
				e.path2[k] = e.path1[k]
			_copy_cand(_c1, _best_p)
			var h1 := _build_portal_path(best_slot, src, dst)
			e.n1 = h1 + 2
			for k in e.n1:
				e.path1[k] = _path_pts[k]
		elif _best_p.eff < _c2.eff:
			_copy_cand(_c2, _best_p)
			var h2 := _build_portal_path(best_slot, src, dst)
			e.n2 = h2 + 2
			for k in e.n2:
				e.path2[k] = _path_pts[k]


static func _fill_cand(c: _Cand, pid: int, eff: float, ln: float, ls: float, ct: float, dr: Vector3, hp: int) -> void:
	c.pid = pid
	c.eff = eff
	c.length = ln
	c.loss = ls
	c.cutoff = ct
	c.dir = dr
	c.hops = hp


static func _copy_cand(dst: _Cand, src: _Cand) -> void:
	_fill_cand(dst, src.pid, src.eff, src.length, src.loss, src.cutoff, src.dir, src.hops)


## Pareto-optimal multi-label Dijkstra ordered by (loss, dist) so a short high-loss prefix can never discard a
## longer lower-loss open-door route that becomes louder after further hops.
func _run_dijkstra(src: Vector3, src_room: int, dst_room: int) -> void:
	var lc := _lbl_state.size()
	for s in lc:
		_lbl_state[s] = 0
	for pid in _rooms[src_room].portals:
		var pr := _portals[pid]
		_push_label(pid, src.distance_to(pr.pos), pr.loss, -1)
	for _iter in lc:
		var u_slot := -1
		var best_loss := INF
		var best_dist := INF
		for s in lc:
			if _lbl_state[s] != 1:
				continue
			var l := _lbl_loss[s]
			var d := _lbl_dist[s]
			if l < best_loss - 1e-4 or (absf(l - best_loss) <= 1e-4 and d < best_dist):
				best_loss = l
				best_dist = d
				u_slot = s
		if u_slot < 0:
			break
		_lbl_state[u_slot] = 2
		var u := u_slot >> 2
		var pu := _portals[u]
		var ud := _lbl_dist[u_slot]
		var ul := _lbl_loss[u_slot]
		for side in 2:
			var room := pu.ra if side == 0 else pu.rb
			if room == src_room or room == dst_room:
				continue
			for v in _rooms[room].portals:
				if v == u:
					continue
				var pv := _portals[v]
				_push_label(v, ud + pu.pos.distance_to(pv.pos), ul + pv.loss, u_slot)


func _push_label(pid: int, nd: float, nl: float, prev_slot: int) -> void:
	var neff := maxf(nd, 0.05) * pow(10.0, nl * 0.05)
	var base := pid * LABELS_PER_PORTAL
	var empty_slot := -1
	var worst_open := -1
	var worst_eff := -1.0
	for k in LABELS_PER_PORTAL:
		var s := base + k
		var st := _lbl_state[s]
		if st == 0:
			if empty_slot < 0:
				empty_slot = s
			continue
		if _lbl_loss[s] <= nl + 1e-4 and _lbl_eff[s] <= neff + 1e-4:
			return
		if st == 1 and nl <= _lbl_loss[s] + 1e-4 and neff <= _lbl_eff[s] + 1e-4:
			_lbl_state[s] = 0
			if empty_slot < 0:
				empty_slot = s
			continue
		if st == 1 and _lbl_eff[s] > worst_eff:
			worst_eff = _lbl_eff[s]
			worst_open = s
	var slot := empty_slot if empty_slot >= 0 else (worst_open if worst_open >= 0 and neff < worst_eff else -1)
	if slot < 0:
		return
	_lbl_dist[slot] = nd
	_lbl_loss[slot] = nl
	_lbl_eff[slot] = neff
	_lbl_prev[slot] = prev_slot
	_lbl_state[slot] = 1


func _build_portal_path(last_slot: int, src: Vector3, dst: Vector3) -> int:
	var count := 0
	var cur := last_slot
	while cur >= 0 and count < MAX_HOPS:
		_path_pids[count] = cur >> 2
		count += 1
		cur = _lbl_prev[cur]
	if cur >= 0:
		return 0
	for i in (count >> 1):
		var tmp := _path_pids[i]
		_path_pids[i] = _path_pids[count - 1 - i]
		_path_pids[count - 1 - i] = tmp
	_path_pts[0] = src
	for i in count:
		_path_pts[i + 1] = _portals[_path_pids[i]].pos
	_path_pts[count + 1] = dst
	for _pass in 2:
		for i in count:
			var pr := _portals[_path_pids[i]]
			_path_pts[i + 1] = AudioPortal.clamp_point_between(pr.xf, pr.inv, pr.half, _path_pts[i], _path_pts[i + 2])
	return count


func _trace_wall_bands(src: Vector3, dst: Vector3, src_room: int, dst_room: int) -> int:
	for k in Acoustics.BAND_COUNT:
		_wall_bands[k] = 0.0
	var seg_len := src.distance_to(dst)
	if seg_len <= 1e-5:
		return 0
	var ray_dir := (dst - src) / seg_len
	var hc := 0
	for r in range(1, _rooms.size()):
		var rm := _rooms[r]
		var a := rm.inv * src
		var d := (rm.inv * dst) - a
		var tmin := 0.0
		var tmax := 1.0
		var enter_axis := -1
		var exit_axis := -1
		var hit := true
		for axis in 3:
			if absf(d[axis]) < 1e-7:
				if absf(a[axis]) > rm.half[axis]:
					hit = false
					break
			else:
				var t0 := (-rm.half[axis] - a[axis]) / d[axis]
				var t1 := (rm.half[axis] - a[axis]) / d[axis]
				var lo := minf(t0, t1)
				var hi := maxf(t0, t1)
				if lo > tmin:
					tmin = lo
					enter_axis = axis
				if hi < tmax:
					tmax = hi
					exit_axis = axis
				if tmin > tmax:
					hit = false
					break
		if not hit:
			continue
		if tmin > 1e-4 and tmin < 1.0 - 1e-4 and enter_axis >= 0 and hc < MAX_HITS:
			_wall_t[hc] = tmin
			_wall_room[hc] = r
			_wall_nrm[hc] = _axis_col(rm.basis, enter_axis)
			hc += 1
		if tmax > 1e-4 and tmax < 1.0 - 1e-4 and exit_axis >= 0 and absf(tmax - tmin) > 1e-4 and hc < MAX_HITS:
			_wall_t[hc] = tmax
			_wall_room[hc] = r
			_wall_nrm[hc] = _axis_col(rm.basis, exit_axis)
			hc += 1
	for i in range(1, hc):
		var kt := _wall_t[i]
		var kr := _wall_room[i]
		var kn := _wall_nrm[i]
		var j := i - 1
		while j >= 0 and _wall_t[j] > kt:
			_wall_t[j + 1] = _wall_t[j]
			_wall_room[j + 1] = _wall_room[j]
			_wall_nrm[j + 1] = _wall_nrm[j]
			j -= 1
		_wall_t[j + 1] = kt
		_wall_room[j + 1] = kr
		_wall_nrm[j + 1] = kn
	var walls := 0
	var idx := 0
	while idx < hc:
		var ct := _wall_t[idx]
		var last_t := ct
		var br := _wall_room[idx]
		var cn := _wall_nrm[idx]
		idx += 1
		while idx < hc:
			var ray_gap := (_wall_t[idx] - ct) * seg_len
			var perp_gap := ray_gap * maxf(absf(ray_dir.dot(cn)), absf(ray_dir.dot(_wall_nrm[idx])))
			if (_wall_room[idx] != br and perp_gap <= WALL_MERGE_M) or ray_gap <= 0.05:
				last_t = _wall_t[idx]
				if _rooms[_wall_room[idx]].mass > _rooms[br].mass:
					br = _wall_room[idx]
				idx += 1
			else:
				break
		var pid := _portal_at_point(src.lerp(dst, 0.5 * (ct + last_t)))
		if pid >= 0:
			Acoustics.fill_portal_tl(_portals[pid].open, _portals[pid].door_tl, _tmp_bands)
			for k in Acoustics.BAND_COUNT:
				_wall_bands[k] += _tmp_bands[k]
		else:
			for k in Acoustics.BAND_COUNT:
				_wall_bands[k] += _rooms[br].tl[k]
			walls += 1
	if hc == 0 and src_room != dst_room:
		var fb := src_room if _rooms[src_room].mass >= _rooms[dst_room].mass else dst_room
		if fb > 0:
			for k in Acoustics.BAND_COUNT:
				_wall_bands[k] = _rooms[fb].tl[k]
			walls = 1
	return walls


static func _axis_col(b: Basis, axis: int) -> Vector3:
	return b.x if axis == 0 else (b.y if axis == 1 else b.z)


func _portal_at_point(pt: Vector3) -> int:
	for p in _portals.size():
		var pr := _portals[p]
		var l := pr.inv * pt
		if absf(l.z) <= WALL_MERGE_M and absf(l.x) <= pr.half.x and absf(l.y) <= pr.half.y:
			return p
	return -1


func _smooth_and_apply(e: _Entry, dst: Vector3, alpha: float) -> void:
	e.c_dir = _blend_dir(e.c_dir, e.t_dir, alpha)
	e.c_dist = lerpf(e.c_dist, e.t_dist, alpha)
	e.c_loss = lerpf(e.c_loss, e.t_loss, alpha)
	e.c_cut = exp(lerpf(log(e.c_cut), log(e.t_cut), alpha))
	e.player.global_position = dst + e.c_dir * e.c_dist
	e.last_local = e.player.position
	e.player.volume_db = e.base_vol_db - e.c_loss
	var cut := minf(e.base_cut_hz, e.c_cut)
	e.player.attenuation_filter_cutoff_hz = cut
	var frac := clampf(
		log(maxf(e.base_cut_hz, Acoustics.MIN_CUTOFF_HZ) / maxf(cut, Acoustics.MIN_CUTOFF_HZ)) / (4.0 * Acoustics.LN2),
		0.0,
		1.0,
	)
	e.player.attenuation_filter_db = lerpf(e.base_filt_db, minf(e.base_filt_db, OCCLUDED_FILTER_DB), frac)
	if e.lpf != null:
		e.lpf.cutoff_hz = clampf(e.c_cut, Acoustics.MIN_CUTOFF_HZ, Acoustics.MAX_CUTOFF_HZ)
		var want := e.c_cut < LPF_BYPASS_HZ
		if want != e.lpf_enabled:
			var bi := AudioServer.get_bus_index(e.filter_bus)
			if bi > 0:
				AudioServer.set_bus_effect_enabled(bi, 0, want)
			e.lpf_enabled = want


static func _blend_dir(a: Vector3, b: Vector3, w: float) -> Vector3:
	if w <= 0.0:
		return a
	if w >= 1.0:
		return b
	var dot := clampf(a.dot(b), -1.0, 1.0)
	if dot > 0.9999:
		return a.lerp(b, w).normalized()
	if dot < -0.999:
		var axis := a.cross(Vector3.UP)
		return a.rotated((axis if axis.length_squared() >= 1e-6 else a.cross(Vector3.RIGHT)).normalized(), PI * w).normalized()
	var t := acos(dot)
	return ((sin((1.0 - w) * t) * a + sin(w * t) * b) / sin(t)).normalized()


func _draw_debug(dst: Vector3) -> void:
	if _debug_instance == null:
		_debug_mesh = ImmediateMesh.new()
		_debug_instance = MeshInstance3D.new()
		_debug_instance.name = "DebugPropagationWays"
		_debug_instance.top_level = true
		_debug_instance.mesh = _debug_mesh
		_debug_instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		var mat := StandardMaterial3D.new()
		mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		mat.vertex_color_use_as_albedo = true
		mat.no_depth_test = true
		_debug_instance.material_override = mat
		add_child(_debug_instance, false, Node.INTERNAL_MODE_BACK)
	_debug_instance.visible = true
	_debug_mesh.clear_surfaces()
	_debug_begun = false
	for pr in _portals:
		var c0 := pr.xf * Vector3(-pr.half.x, -pr.half.y, 0.0)
		var c1 := pr.xf * Vector3(pr.half.x, -pr.half.y, 0.0)
		var c2 := pr.xf * Vector3(pr.half.x, pr.half.y, 0.0)
		var c3 := pr.xf * Vector3(-pr.half.x, pr.half.y, 0.0)
		var col := Color(0.95, 0.25, 0.25).lerp(Color(0.85, 0.95, 0.85), pr.open)
		_seg(c0, c1, col)
		_seg(c1, c2, col)
		_seg(c2, c3, col)
		_seg(c3, c0, col)
	for e in _entries:
		if not e.init:
			continue
		if e.src_room == e.dst_room and e.walls == 0:
			_seg(e.world_pos, dst, Color(0.95, 0.90, 0.20))
			continue
		if e.walls > 0:
			_seg(e.world_pos, dst, Color(0.95, 0.45, 0.15))
		for i in maxi(e.n1 - 1, 0):
			_seg(e.path1[i], e.path1[i + 1], Color(0.20, 0.95, 0.35))
		for i in maxi(e.n2 - 1, 0):
			_seg(e.path2[i], e.path2[i + 1], Color(0.20, 0.85, 0.95))
	if _debug_begun:
		_debug_mesh.surface_end()
		_debug_begun = false


func _seg(a: Vector3, b: Vector3, col: Color) -> void:
	if not _debug_begun:
		_debug_mesh.surface_begin(Mesh.PRIMITIVE_LINES)
		_debug_begun = true
	_debug_mesh.surface_set_color(col)
	_debug_mesh.surface_add_vertex(a)
	_debug_mesh.surface_set_color(col)
	_debug_mesh.surface_add_vertex(b)
