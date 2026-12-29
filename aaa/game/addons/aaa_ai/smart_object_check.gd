extends SceneTree
## Headless verification and debug-view harness for `addons/aaa_ai/` (`tests/test_smart_objects.py`):
##
##     godot --headless --path game --script res://addons/aaa_ai/smart_object_check.gd
##     godot --path game --script res://addons/aaa_ai/smart_object_check.gd -- debug <out_dir>
##
## Prints one JSON line `BUILD SMARTOBJECTS {json}` (or `BUILD SMARTOBJECTS_DEBUG {json}` in `debug` mode).

const SmartObject := preload("res://addons/aaa_ai/smart_object.gd")
const SmartObjectIndex := preload("res://addons/aaa_ai/smart_object_index.gd")
const TAGS: PackedStringArray = ["sit", "hide", "search", "repair"]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() == 2 and args[0] == "debug":
		var dbg := await _run_debug_render(args[1])
		print("BUILD SMARTOBJECTS_DEBUG " + JSON.stringify(dbg))
		await process_frame
		quit(0)
		return
	var scale := _check_scale_5000()
	var report := {
		"cpu_ms": scale["cpu_ms"], "cpu_into_ms": scale["cpu_into_ms"],
		"cpu_nearest_ms": scale["cpu_nearest_ms"], "load_ms": scale["load_ms"],
		"memory_bytes": scale["memory_bytes"], "slots_and_poses": _check_slots_and_poses(),
		"exclusivity": _check_exclusivity(), "freed_agent": _check_freed_agent(),
		"timeout": _check_timeout(), "determinism": _check_determinism(),
		"moving_objects": _check_moving_objects(), "reentrancy": _check_reentrancy(),
		"ownership": _check_ownership(),
		"edge_queries": _check_large_nonfinite_and_cell_size(), "scale_5000": scale, "debug_view": _check_debug_view(),
	}
	print("BUILD SMARTOBJECTS " + JSON.stringify(report))
	await process_frame
	quit(0)


func _check_slots_and_poses() -> Dictionary:
	var holder := Node3D.new()
	root.add_child(holder)
	var bench := SmartObject.new()
	bench.name = "Bench"
	bench.tags = PackedStringArray([SmartObject.TAG_SIT])
	bench.position = Vector3(10.0, 2.0, -4.0)
	bench.rotation.y = PI * 0.5  # +90 deg around Y: (x, y, z) -> (z, y, -x)
	bench.add_slot(Transform3D(Basis.IDENTITY, Vector3(-0.6, 0.0, 0.0)), PackedStringArray(["rest"]),
			Transform3D(Basis.IDENTITY, Vector3(-0.6, 0.0, 1.0)), Transform3D(Basis.IDENTITY, Vector3(-0.6, 0.0, 1.5)))
	bench.add_slot(Transform3D(Basis.IDENTITY, Vector3(0.6, 0.0, 0.0)))
	holder.add_child(bench)

	var idle_processing := bench.is_processing() or bench.is_physics_processing()
	var idle_notify_before := bench.is_transform_notification_enabled() or bench.is_local_transform_notification_enabled()
	var idx := SmartObjectIndex.new(8.0, 10.0)
	var bh := idx.register(bench)
	var notify_reg := bench.is_transform_notification_enabled()
	var idem := idx.register(bench) == bh

	# Analytical world poses: seat (10, 2, -3.4), enter (11, 2, -3.4), exit (11.5, 2, -3.4), forward -Z -> (-1, 0, 0).
	var wp := idx.slot_world_pose(bh[0])
	var we := idx.slot_world_enter_pose(bh[0])
	var wx := idx.slot_world_exit_pose(bh[0])
	var sit_hits := idx.query(Vector3(10.0, 2.0, -4.0), 5.0, SmartObject.TAG_SIT)
	var rest_hits := idx.query_tags(Vector3(10.0, 2.0, -4.0), 5.0, PackedStringArray(["sit", "rest"]))
	var unknown_hits := idx.query(Vector3(10.0, 2.0, -4.0), 5.0, "nonexistent")

	var agent := Node.new()
	var claimed_ok := idx.claim(bh[0], agent)
	var reasons: Array[String] = []
	idx.slot_released.connect(func(_h: int, _o: Node3D, _i: int, r: StringName) -> void: reasons.append(String(r)))
	bench.set_slot_enabled(0, false)
	var dis_state := idx.slot_state(bh[0])
	var dis_hits := idx.query(Vector3(10.0, 2.0, -4.0), 5.0, SmartObject.TAG_SIT).size()
	var dis_claim := idx.claim(bh[0], agent)
	bench.set_slot_enabled(0, true)
	var re_state := idx.slot_state(bh[0])
	idx.unregister(bench)
	var notify_after := bench.is_transform_notification_enabled() or bench.is_local_transform_notification_enabled()
	var stale_valid := idx.is_valid_handle(bh[0])
	agent.free()
	holder.free()
	return {
		"idle_processing": idle_processing, "idle_notify_before": idle_notify_before,
		"notify_while_registered": notify_reg, "notify_after_unreg": notify_after, "idempotent_same": idem,
		"pose_err_m": wp.origin.distance_to(Vector3(10.0, 2.0, -3.4)),
		"enter_err_m": we.origin.distance_to(Vector3(11.0, 2.0, -3.4)),
		"exit_err_m": wx.origin.distance_to(Vector3(11.5, 2.0, -3.4)),
		"fwd_err": (-wp.basis.z).distance_to(Vector3(-1.0, 0.0, 0.0)),
		"sit_count": sit_hits.size(), "rest_count": rest_hits.size(),
		"rest_handle_matches": rest_hits.size() == 1 and rest_hits[0] == bh[0],
		"unknown_count": unknown_hits.size(), "claimed_ok": claimed_ok, "disabled_reason": reasons,
		"disabled_state": dis_state, "after_disable_count": dis_hits, "claim_while_disabled": dis_claim,
		"reenabled_state": re_state, "stale_handle_valid": stale_valid,
	}


func _check_exclusivity() -> Dictionary:
	var idx := SmartObjectIndex.new(8.0, 10.0)
	var obj := SmartObject.new()
	obj.tags = PackedStringArray([SmartObject.TAG_REPAIR])
	var h := idx.register(obj)[0]
	var a := Node.new()
	var b := Node.new()
	var out := {
		"a_claim": idx.claim(h, a), "b_claim_while_claimed": idx.claim(h, b), "a_double_claim": idx.claim(h, a),
		"b_use_refused": idx.begin_use(h, b), "b_release_refused": idx.release(h, b),
		"owner_still_a": idx.slot_claimer(h) == a and idx.slot_state(h) == SmartObjectIndex.STATE_CLAIMED,
		"a_use": idx.begin_use(h, a), "b_claim_while_used": idx.claim(h, b),
		"b_release_while_used": idx.release(h, b), "state_used": idx.slot_state(h) == SmartObjectIndex.STATE_USED,
		"a_release": idx.release(h, a), "b_claim_after_release": idx.claim(h, b),
		"owner_now_b": idx.slot_claimer(h) == b,
	}
	var stress := SmartObjectIndex.new(8.0, 10.0)
	var s_objs: Array[SmartObject] = []
	var s_hs: Array[int] = []
	for i in 10:
		var so := SmartObject.new()
		so.tags = PackedStringArray([SmartObject.TAG_HIDE])
		so.position = Vector3(float(i), 0.0, 0.0)
		s_objs.append(so)
		s_hs.append(stress.register(so)[0])
	var agents: Array[Node] = []
	for i in 50:
		agents.append(Node.new())
	var rng := RandomNumberGenerator.new()
	rng.seed = 424242
	var double_holds := 0
	var held_by := {}
	for _r in 40:
		for ag_i in agents.size():
			var sh := s_hs[rng.randi_range(0, 9)]
			var act := rng.randi_range(0, 2)
			if act == 0 and stress.claim(sh, agents[ag_i]):
				if held_by.has(sh):
					double_holds += 1
				held_by[sh] = ag_i
			elif act == 1 and stress.begin_use(sh, agents[ag_i]):
				if int(held_by.get(sh, -1)) != ag_i:
					double_holds += 1
			elif act == 2 and stress.release(sh, agents[ag_i]):
				if int(held_by.get(sh, -1)) != ag_i:
					double_holds += 1
				held_by.erase(sh)
		var st := stress.stats()
		if int(st["claimed"]) + int(st["used"]) != held_by.size() or int(st["free"]) + held_by.size() != 10:
			double_holds += 1
	out["stress_double_holds"] = double_holds
	for ag in agents:
		ag.free()
	for so in s_objs:
		so.free()
	a.free()
	b.free()
	obj.free()
	return out


func _claim_with_ephemeral_ref(idx: SmartObjectIndex, handle: int) -> bool:
	var temp := RefCounted.new()
	return idx.claim(handle, temp, 0.0)


func _check_freed_agent() -> Dictionary:
	var idx := SmartObjectIndex.new(8.0, 0.0)
	var reasons: Array[String] = []
	idx.slot_released.connect(func(_h: int, _o: Node3D, _i: int, r: StringName) -> void: reasons.append(String(r)))
	var obj := SmartObject.new()
	obj.tags = PackedStringArray([SmartObject.TAG_SEARCH])
	for x: float in [0.0, 1.0, 2.0]:
		obj.add_slot(Transform3D(Basis.IDENTITY, Vector3(x, 0.0, 0.0)))
	var hs := idx.register(obj)
	var a1 := Node.new()
	var c1 := idx.claim(hs[0], a1, 0.0)
	var held_cnt := idx.query(Vector3.ZERO, 0.5, SmartObject.TAG_SEARCH).size()
	a1.free()
	var after_free := idx.query(Vector3.ZERO, 0.5, SmartObject.TAG_SEARCH)
	var b1 := Node.new()
	var rec1 := idx.claim(hs[0], b1, 0.0)
	idx.release(hs[0], b1)
	var a2 := Node.new()
	var c2 := idx.claim(hs[1], a2, 0.0) and idx.begin_use(hs[1], a2)
	a2.free()
	var pruned_used := idx.prune()
	var st_used := idx.slot_state(hs[1])
	var c3 := _claim_with_ephemeral_ref(idx, hs[2])
	var st_ref := idx.slot_state(hs[2])
	var rec3 := idx.claim(hs[2], b1, 0.0)
	b1.free()
	obj.free()
	return {
		"c1": c1, "found_while_held": held_cnt,
		"found_after_free_ok": after_free.size() == 1 and after_free[0] == hs[0], "reclaimed_1": rec1,
		"c2": c2, "pruned_used": pruned_used, "state_after_used_free": st_used,
		"c3": c3, "state_after_ref_drop": st_ref, "reclaimed_3": rec3,
		"freed_reason_count": reasons.count("freed"),
	}


func _check_timeout() -> Dictionary:
	var idx := SmartObjectIndex.new(8.0, 5.0)
	var reasons: Array[String] = []
	idx.slot_released.connect(func(_h: int, _o: Node3D, _i: int, r: StringName) -> void: reasons.append(String(r)))
	var obj := SmartObject.new()
	obj.tags = PackedStringArray([SmartObject.TAG_SIT])
	obj.add_slot(Transform3D.IDENTITY)
	obj.add_slot(Transform3D(Basis.IDENTITY, Vector3(2.0, 0.0, 0.0)))
	var hs := idx.register(obj)
	var a := Node.new()
	var b := Node.new()
	idx.claim(hs[0], a, 5.0)
	var exp_before := idx.advance(4.5)
	var st_45 := idx.slot_state(hs[0])
	var b_blk := not idx.claim(hs[0], b)
	var exp_after := idx.advance(0.6)
	var st_51 := idx.slot_state(hs[0])
	var b_ok := idx.claim(hs[0], b, 4.0)
	idx.advance(3.0)
	var renewed := idx.renew_claim(hs[0], b, 4.0)
	idx.advance(2.5)
	var held_rn := idx.slot_state(hs[0]) == SmartObjectIndex.STATE_CLAIMED
	idx.advance(2.0)
	var exp_rn := idx.slot_state(hs[0]) == SmartObjectIndex.STATE_FREE
	idx.claim(hs[1], a, 2.0)
	idx.begin_use(hs[1], a, 0.0)
	idx.advance(100.0)
	var used_100 := idx.slot_state(hs[1]) == SmartObjectIndex.STATE_USED
	idx.release(hs[1], a)
	idx.claim(hs[1], a, 2.0)
	idx.begin_use(hs[1], a, 3.0)
	idx.advance(3.5)
	var use_exp := idx.slot_state(hs[1]) == SmartObjectIndex.STATE_FREE
	a.free()
	b.free()
	obj.free()
	return {
		"exp_before": exp_before, "state_at_4_5": st_45, "b_blocked_at_4_5": b_blk, "exp_after": exp_after,
		"state_at_5_1": st_51, "b_claimed_after": b_ok, "renewed": renewed, "still_held_after_renew": held_rn,
		"expired_after_renew": exp_rn, "used_survives_100s": used_100, "use_timeout_expired": use_exp,
		"timeout_reason_count": reasons.count("timeout"),
	}


func _check_determinism() -> Dictionary:
	var run_orders: Array = []
	for _r in 2:
		var idx := SmartObjectIndex.new(4.0)
		var objs: Array[SmartObject] = []
		var pts: Array[Vector3] = [Vector3(5, 0, 0), Vector3(-5, 0, 0), Vector3(0, 0, 5), Vector3(0, 0, -5)]
		for i in pts.size():
			var o := SmartObject.new()
			o.name = "Tie_%d" % i
			o.tags = PackedStringArray([SmartObject.TAG_HIDE])
			o.position = pts[i]
			objs.append(o)
			idx.register(o)
		var names: Array[String] = []
		for h in idx.query(Vector3.ZERO, 5.001, SmartObject.TAG_HIDE):
			names.append(String(idx.slot_object(h).name))
		run_orders.append(names)
		for o in objs:
			o.free()

	var idx_a := SmartObjectIndex.new(7.5)
	var idx_b := SmartObjectIndex.new(7.5)
	var rng := RandomNumberGenerator.new()
	rng.seed = 20261223
	var objs_a: Array[SmartObject] = []
	var objs_b: Array[SmartObject] = []
	var ground: Array[Dictionary] = []
	for i in 300:
		var pos := Vector3(rng.randf_range(-60.0, 60.0), rng.randf_range(-6.0, 6.0), rng.randf_range(-60.0, 60.0))
		var tag := TAGS[i % TAGS.size()]
		var oa := SmartObject.new()
		oa.name = "O_%03d" % i
		oa.tags = PackedStringArray([tag])
		oa.position = pos
		objs_a.append(oa)
		var ha := idx_a.register(oa)[0]
		var ob := SmartObject.new()
		ob.name = "O_%03d" % i
		ob.tags = PackedStringArray([tag])
		ob.position = pos
		objs_b.append(ob)
		idx_b.register(ob)
		ground.append({"pos": pos, "tag": tag, "id": i, "handle": ha})
	var brute_err := 0
	var cross_err := 0
	for q_i in 40:
		var o := Vector3(rng.randf_range(-55.0, 55.0), rng.randf_range(-4.0, 4.0), rng.randf_range(-55.0, 55.0))
		var r := rng.randf_range(4.0, 18.0)
		var tag := "" if (q_i % 5 == 0) else TAGS[q_i % TAGS.size()]
		var ra := idx_a.query(o, r, tag)
		var rb := idx_b.query(o, r, tag)
		if ra.size() != rb.size():
			cross_err += 1
		else:
			for k in ra.size():
				if idx_a.slot_object(ra[k]).name != idx_b.slot_object(rb[k]).name:
					cross_err += 1
					break
		if ra != _brute_force_handles(ground, o, r, tag, 0):
			brute_err += 1
	for o in objs_a:
		o.free()
	for o in objs_b:
		o.free()
	return {"tie_order_run1": run_orders[0], "tie_order_run2": run_orders[1],
			"cross_run_mismatches": cross_err, "brute_mismatches": brute_err}


func _check_moving_objects() -> Dictionary:
	var holder := Node3D.new()
	root.add_child(holder)
	var idx := SmartObjectIndex.new(8.0)
	var crate := SmartObject.new()
	crate.tags = PackedStringArray([SmartObject.TAG_SEARCH])
	holder.add_child(crate)
	var ch := idx.register(crate)[0]
	var at_start := idx.query(Vector3.ZERO, 2.0, SmartObject.TAG_SEARCH)
	crate.position = Vector3(120.0, 0.0, -85.0)
	var old1 := idx.query(Vector3.ZERO, 2.0, SmartObject.TAG_SEARCH)
	var new1 := idx.query(Vector3(120.0, 0.0, -85.0), 2.0, SmartObject.TAG_SEARCH)
	crate.position = Vector3(-42.0, 1.0, 33.0)
	var mid2 := idx.query(Vector3(120.0, 0.0, -85.0), 2.0, SmartObject.TAG_SEARCH)
	var new2 := idx.query(Vector3(-42.0, 1.0, 33.0), 2.0, SmartObject.TAG_SEARCH)

	# Parent translated to (-60, 0, 40) and rotated +90 deg around Y -> local (2, 0, 1) becomes (-59, 0, 38).
	var train := Node3D.new()
	holder.add_child(train)
	var veh := Node3D.new()
	train.add_child(veh)
	var seat := SmartObject.new()
	seat.tags = PackedStringArray([SmartObject.TAG_SIT])
	seat.position = Vector3(2.0, 0.0, 1.0)
	veh.add_child(seat)
	var sh := idx.register(seat)[0]
	veh.position = Vector3(-60.0, 0.0, 40.0)
	veh.rotation.y = PI * 0.5
	var veh_old := idx.query(Vector3(2.0, 0.0, 1.0), 2.0, SmartObject.TAG_SIT)
	var veh_new := idx.query(Vector3(-59.0, 0.0, 38.0), 1.0, SmartObject.TAG_SIT)
	var veh_err := idx.slot_world_pose(sh).origin.distance_to(Vector3(-59.0, 0.0, 38.0))
	# Grandparent move in the same frame: train shifts by (+10, 0, -5) -> (-49, 0, 33).
	train.position = Vector3(10.0, 0.0, -5.0)
	var gp_old := idx.query(Vector3(-59.0, 0.0, 38.0), 1.0, SmartObject.TAG_SIT)
	var gp_new := idx.query(Vector3(-49.0, 0.0, 33.0), 1.0, SmartObject.TAG_SIT)
	veh.remove_child(seat)
	var veh_exit_old := idx.query(Vector3(-49.0, 0.0, 33.0), 1.0, SmartObject.TAG_SIT)
	var veh_exit_local := idx.query(Vector3(2.0, 0.0, 1.0), 1.0, SmartObject.TAG_SIT)
	seat.free()

	# Packed-place move in the same frame.
	var pk := SmartObject.Kind.new()
	pk.tags = PackedStringArray([SmartObject.TAG_HIDE])
	var pk_id := idx.define_kind(pk)
	var ph := idx.register_place(pk_id, Transform3D(Basis.IDENTITY, Vector3(10.0, 0.0, 10.0)))[0]
	var pid := idx.place_id_of(ph)
	idx.move_place(pid, Transform3D(Basis.IDENTITY, Vector3(-30.0, 0.0, -30.0)))
	var place_old := idx.query(Vector3(10.0, 0.0, 10.0), 2.0, SmartObject.TAG_HIDE)
	var place_new := idx.query(Vector3(-30.0, 0.0, -30.0), 2.0, SmartObject.TAG_HIDE)
	idx.unregister_place(pid)

	var loose := SmartObject.new()
	loose.tags = PackedStringArray([SmartObject.TAG_REPAIR])
	loose.position = Vector3(5.0, 0.0, 5.0)
	var lh := idx.register(loose)[0]
	loose.position = Vector3(75.0, 0.0, 75.0)
	var loose_old := idx.query(Vector3(5.0, 0.0, 5.0), 2.0, SmartObject.TAG_REPAIR)
	var loose_new := idx.query(Vector3(75.0, 0.0, 75.0), 2.0, SmartObject.TAG_REPAIR)

	var ag := Node.new()
	idx.claim(lh, ag)
	loose.free()
	var after_valid := idx.is_valid_handle(lh)
	var after_hits := idx.query(Vector3(75.0, 0.0, 75.0), 2.0, SmartObject.TAG_REPAIR).size()
	var after_act := idx.active_claim_count()
	ag.free()
	holder.free()
	return {
		"found_at_start": at_start.size() == 1 and at_start[0] == ch, "old_empty_move1": old1.is_empty(),
		"new_found_move1": new1.size() == 1 and new1[0] == ch, "mid_empty_move2": mid2.is_empty(),
		"new_found_move2": new2.size() == 1 and new2[0] == ch, "veh_old_empty": veh_old.is_empty(),
		"veh_new_found": veh_new.size() == 1 and veh_new[0] == sh, "veh_pose_err_m": veh_err,
		"gp_old_empty": gp_old.is_empty(), "gp_new_found": gp_new.size() == 1 and gp_new[0] == sh,
		"veh_exit_old_empty": veh_exit_old.is_empty(),
		"veh_exit_local_found": veh_exit_local.size() == 1 and veh_exit_local[0] == sh,
		"place_old_empty": place_old.is_empty(), "place_new_found": place_new.size() == 1 and place_new[0] == ph,
		"loose_old_empty": loose_old.is_empty(), "loose_new_found": loose_new.size() == 1 and loose_new[0] == lh,
		"after_obj_free_valid": after_valid, "after_obj_free_hits": after_hits, "active_after_obj_free": after_act,
	}


func _check_ownership() -> Dictionary:
	var idx := SmartObjectIndex.new()
	var kind := SmartObject.Kind.new()
	kind.tags = PackedStringArray(["original"])
	kind.add_slot()
	var kid := idx.define_kind(kind)
	var old := idx.register_place(kid, Transform3D.IDENTITY)
	var token := idx.place_id_of(old[0])
	idx.unregister_place(token)
	var current := idx.register_place(kid, Transform3D.IDENTITY)
	var h := current[0]
	var unique := idx.place_id_of(h) != token
	var rejected := not idx.move_place(token, Transform3D(Basis.IDENTITY, Vector3.RIGHT))
	var stayed := idx.slot_world_pose(h).origin == Vector3.ZERO
	var agents_ok := true
	for op in ["release", "begin_use", "renew_claim"]:
		var old_agent := Node.new()
		var other := Node.new()
		idx.claim(h, old_agent)
		old_agent.free()
		var replace := func(slot: int, _o: Node3D, _i: int, reason: StringName) -> void:
			if reason == &"freed":
				idx.claim(slot, other)
		idx.slot_released.connect(replace)
		var result: bool = idx.release(h) if op == "release" else idx.call(op, h, other)
		idx.slot_released.disconnect(replace)
		agents_ok = agents_ok and not result and idx.slot_claimer(h) == other and idx.slot_state(h) == SmartObjectIndex.STATE_CLAIMED
		idx.release(h, other)
		other.free()
	var kept := not idx.unregister_place(token) and idx.is_valid_handle(h)
	kind.tags[0] = "changed"
	kind.add_slot()
	var extra := idx.register_place(kid, Transform3D.IDENTITY)
	var frozen := extra.size() == 1 and idx.slot_tags(extra[0]) == PackedStringArray(["original"])
	var recycler := SmartObjectIndex.new()
	var single := recycler.define_kind(SmartObject.Kind.new())
	var stale := recycler.register_place(single, Transform3D.IDENTITY)[0]
	var live := stale
	for i in 2047:
		recycler.unregister_place(recycler.place_id_of(live))
		live = recycler.register_place(single, Transform3D.IDENTITY)[0]
	var owner := Node.new()
	recycler.claim(live, owner)
	var retired := not recycler.is_valid_handle(stale) and recycler.place_id_of(stale) == -1
	var isolated := not recycler.release(stale) and recycler.slot_claimer(live) == owner
	recycler.release(live, owner)
	owner.free()
	return {"retired": retired, "isolated": isolated, "unique": unique, "stayed": stayed and rejected, "kept": kept,
		"agents": agents_ok, "frozen": frozen}


func _check_reentrancy() -> Dictionary:
	# 1. Listener runs inner query AND claims freshly-released slot during outer query().
	var idx := SmartObjectIndex.new(8.0, 5.0)
	var o0 := SmartObject.new()
	o0.tags = PackedStringArray([SmartObject.TAG_SIT])
	o0.position = Vector3(1.0, 0.0, 0.0)
	var o1 := SmartObject.new()
	o1.tags = PackedStringArray([SmartObject.TAG_SIT])
	o1.position = Vector3(3.0, 0.0, 0.0)
	var o_far := SmartObject.new()
	o_far.tags = PackedStringArray([SmartObject.TAG_REPAIR])
	o_far.position = Vector3(50.0, 0.0, 0.0)
	var h0 := idx.register(o0)[0]
	var h1 := idx.register(o1)[0]
	var h_far := idx.register(o_far)[0]
	var ag_dead := Node.new()
	var ag_grab := Node.new()
	idx.claim(h0, ag_dead, 0.0)
	ag_dead.free()
	var cap := {"inner": PackedInt32Array(), "grab_ok": false}
	idx.slot_released.connect(func(h: int, _o: Node3D, _i: int, _r: StringName) -> void:
		if h == h0 and not bool(cap["grab_ok"]):
			cap["inner"] = idx.query(Vector3(50.0, 0.0, 0.0), 5.0, SmartObject.TAG_REPAIR)
			cap["grab_ok"] = idx.claim(h0, ag_grab, 0.0))
	var outer_res := idx.query(Vector3.ZERO, 6.0, SmartObject.TAG_SIT)
	var inner_res: PackedInt32Array = cap["inner"]
	var query_reent_ok := (
		bool(cap["grab_ok"]) and inner_res.size() == 1 and inner_res[0] == h_far
		and outer_res.size() == 1 and outer_res[0] == h1
		and idx.slot_claimer(h0) == ag_grab
	)
	idx.release(h0, ag_grab)

	# 2. Listener calls unregister(obj) re-entrantly during unregister() and NOTIFICATION_PREDELETE.
	var idx2 := SmartObjectIndex.new(8.0, 5.0)
	var uo1 := SmartObject.new()
	uo1.tags = PackedStringArray([SmartObject.TAG_HIDE])
	var uh1 := idx2.register(uo1)[0]
	var uo2 := SmartObject.new()
	uo2.tags = PackedStringArray([SmartObject.TAG_HIDE])
	var uh2 := idx2.register(uo2)[0]
	idx2.claim(uh1, ag_grab, 0.0)
	idx2.claim(uh2, ag_grab, 0.0)
	var unreg_emits: Array[int] = []
	idx2.slot_released.connect(func(_h: int, o: Node3D, _i: int, r: StringName) -> void:
		if r == &"unregistered":
			unreg_emits.append(1)
			if o != null and is_instance_valid(o):
				idx2.unregister(o as SmartObject))
	idx2.unregister(uo1)
	uo2.free()
	var unreg_reent_ok := (
		unreg_emits.size() == 2 and idx2.object_count() == 0
		and idx2.slot_count() == 0 and idx2.active_claim_count() == 0
	)

	# 3. Listener releases another agent's slots during prune() and release_all_for_agent().
	var idx3 := SmartObjectIndex.new(8.0, 5.0)
	var p_objs: Array[SmartObject] = []
	var p_hs: Array[int] = []
	for i in 4:
		var po := SmartObject.new()
		po.tags = PackedStringArray([SmartObject.TAG_SEARCH])
		po.position = Vector3(float(i) * 2.0, 0.0, 0.0)
		p_objs.append(po)
		p_hs.append(idx3.register(po)[0])
	var ag_a := Node.new()
	var ag_b := Node.new()
	idx3.claim(p_hs[0], ag_a, 2.0)
	idx3.claim(p_hs[1], ag_b, 20.0)
	idx3.claim(p_hs[2], ag_a, 2.0)
	idx3.claim(p_hs[3], ag_b, 20.0)
	idx3.slot_released.connect(func(_h: int, _o: Node3D, _i: int, r: StringName) -> void:
		if r == &"timeout" or r == &"released":
			idx3.release_all_for_agent(ag_b))
	idx3.advance(3.0)
	var prune_reent_ok: bool = idx3.active_claim_count() == 0 and int(idx3.stats()["free"]) == 4
	idx3.claim(p_hs[0], ag_a, 0.0)
	idx3.claim(p_hs[1], ag_b, 0.0)
	idx3.claim(p_hs[2], ag_a, 0.0)
	idx3.claim(p_hs[3], ag_b, 0.0)
	idx3.release_all_for_agent(ag_a)
	var rel_all_reent_ok: bool = idx3.active_claim_count() == 0 and int(idx3.stats()["free"]) == 4

	# 4. Listener unregisters object during _check_slot_stale inside claim().
	var idx4 := SmartObjectIndex.new(8.0, 5.0)
	var co := SmartObject.new()
	co.tags = PackedStringArray([SmartObject.TAG_SIT])
	var ch := idx4.register(co)[0]
	var ag_dead2 := Node.new()
	idx4.claim(ch, ag_dead2, 0.0)
	ag_dead2.free()
	idx4.slot_released.connect(func(_h: int, o: Node3D, _i: int, _r: StringName) -> void:
		if o != null and is_instance_valid(o):
			idx4.unregister(o as SmartObject))
	var claim_after_unreg := idx4.claim(ch, ag_grab, 0.0)
	var stale_unreg_ok := not claim_after_unreg and idx4.slot_count() == 0

	# 5. Dropping a RefCounted AaaSmartObjectIndex while objects are registered detaches them cleanly on PREDELETE.
	var drop_obj := SmartObject.new()
	drop_obj.tags = PackedStringArray([SmartObject.TAG_SIT])
	_register_into_ephemeral_index(drop_obj)
	var predelete_detached: bool = not drop_obj.is_transform_notification_enabled() and not drop_obj.is_local_transform_notification_enabled()
	var idx5 := SmartObjectIndex.new(8.0, 5.0)
	var rereg_after_drop: bool = idx5.register(drop_obj).size() == 1
	idx5.unregister(drop_obj)
	drop_obj.free()

	for po in p_objs:
		po.free()
	ag_a.free()
	ag_b.free()
	ag_grab.free()
	co.free()
	uo1.free()
	o0.free()
	o1.free()
	o_far.free()
	return {
		"query_reent_ok": query_reent_ok, "unreg_reent_ok": unreg_reent_ok,
		"prune_reent_ok": prune_reent_ok, "rel_all_reent_ok": rel_all_reent_ok,
		"stale_unreg_ok": stale_unreg_ok,
		"predelete_detached": predelete_detached, "rereg_after_drop": rereg_after_drop,
	}


func _register_into_ephemeral_index(obj: SmartObject) -> void:
	var tmp_idx := SmartObjectIndex.new(8.0, 5.0)
	tmp_idx.register(obj)


func _check_large_nonfinite_and_cell_size() -> Dictionary:
	var idx := SmartObjectIndex.new(12.0, 5.0)
	var objs: Array[SmartObject] = []
	var ground: Array[Dictionary] = []
	var rng := RandomNumberGenerator.new()
	rng.seed = 98765
	for i in 24:
		var o := SmartObject.new()
		var pos := Vector3(rng.randf_range(-50.0, 50.0), 0.0, rng.randf_range(-50.0, 50.0))
		o.tags = PackedStringArray([SmartObject.TAG_REPAIR])
		o.position = pos
		objs.append(o)
		var h := idx.register(o)[0]
		ground.append({"pos": pos, "tag": SmartObject.TAG_REPAIR, "id": i, "handle": h})
	var ag := Node.new()
	var nan_claim := idx.claim(int(ground[0]["handle"]), ag, NAN)
	var inf_claim := idx.claim(int(ground[0]["handle"]), ag, INF)
	var inf_r := idx.query(Vector3.ZERO, INF, SmartObject.TAG_REPAIR).size()
	var nan_r := idx.query(Vector3.ZERO, NAN, SmartObject.TAG_REPAIR).size()
	var nan_o := idx.query(Vector3(NAN, 0.0, 0.0), 10.0, SmartObject.TAG_REPAIR).size()
	var inf_o := idx.query(Vector3(INF, 0.0, 0.0), 10.0, SmartObject.TAG_REPAIR).size()

	var t0 := Time.get_ticks_usec()
	var huge_res := idx.query(Vector3.ZERO, 1.0e6, SmartObject.TAG_REPAIR)
	var huge_ms := (Time.get_ticks_usec() - t0) / 1000.0
	var huge_exp := _brute_force_handles(ground, Vector3.ZERO, 1.0e6, SmartObject.TAG_REPAIR, 0)

	# Mutating cell_size after registration must update _inv_cell_size and rehash all slots cleanly.
	idx.cell_size = 4.0
	var rehash_mismatches := 0
	for q_i in 10:
		var qp := Vector3(rng.randf_range(-40.0, 40.0), 0.0, rng.randf_range(-40.0, 40.0))
		if idx.query(qp, 15.0, SmartObject.TAG_REPAIR) != _brute_force_handles(ground, qp, 15.0, SmartObject.TAG_REPAIR, 0):
			rehash_mismatches += 1

	ag.free()
	for o in objs:
		o.free()
	return {
		"nan_claim": nan_claim, "inf_claim": inf_claim,
		"nonfinite_all_empty": inf_r == 0 and nan_r == 0 and nan_o == 0 and inf_o == 0,
		"huge_radius_matches": huge_res == huge_exp and huge_res.size() == 24,
		"huge_radius_ms": snappedf(huge_ms, 0.001),
		"rehash_mismatches": rehash_mismatches,
	}


func _check_scale_5000() -> Dictionary:
	const OBJ_COUNT := 5000
	const QUERY_COUNT := 200
	var rng := RandomNumberGenerator.new()
	rng.seed = 202605000
	var positions := PackedVector3Array()
	positions.resize(OBJ_COUNT)
	var ground: Array[Dictionary] = []
	ground.resize(OBJ_COUNT)
	for i in OBJ_COUNT:
		var pos := Vector3(rng.randf_range(-200.0, 200.0), 0.0, rng.randf_range(-200.0, 200.0))
		positions[i] = pos
		ground[i] = {"pos": pos, "tag": TAGS[i % TAGS.size()], "id": i, "handle": -1}

	# 1. Shared Kind records + packed places (5,000 places total memory from zero: kinds + places + spatial hash).
	var mem0 := OS.get_static_memory_usage()
	var t_load0 := Time.get_ticks_usec()
	var idx := SmartObjectIndex.new(12.0, 10.0)
	var kind_ids := PackedInt32Array()
	var shared_kinds: Array[SmartObject.Kind] = []
	for tag in TAGS:
		var k := SmartObject.Kind.new()
		k.tags = PackedStringArray([tag])
		k.add_slot(Transform3D.IDENTITY, PackedStringArray(),
				Transform3D(Basis.IDENTITY, Vector3(0.0, 0.0, 1.0)), Transform3D(Basis.IDENTITY, Vector3(0.4, 0.0, 1.0)))
		shared_kinds.append(k)
		kind_ids.append(idx.define_kind(k))
	for i in OBJ_COUNT:
		ground[i]["handle"] = idx.register_place(kind_ids[i % TAGS.size()], Transform3D(Basis.IDENTITY, positions[i]))[0]
	var load_ms := (Time.get_ticks_usec() - t_load0) / 1000.0
	var memory_bytes := maxi(OS.get_static_memory_usage() - mem0, 0)

	var q_pos: Array[Vector3] = []
	var q_tag: Array[String] = []
	q_pos.resize(QUERY_COUNT)
	q_tag.resize(QUERY_COUNT)
	for i in QUERY_COUNT:
		q_pos[i] = Vector3(rng.randf_range(-200.0, 200.0), 0.0, rng.randf_range(-200.0, 200.0))
		q_tag[i] = TAGS[i % TAGS.size()]

	# Keep all pass times alongside the original best-of-five regression metric.
	# Reserve storage outside all three timing and allocation windows.
	var query_ms := PackedFloat64Array()
	var into_ms := PackedFloat64Array()
	var nearest_ms := PackedFloat64Array()
	query_ms.resize(5)
	into_ms.resize(5)
	nearest_ms.resize(5)
	var total_hits := 0
	var cpu_ms := INF
	for pass_idx in 5:
		total_hits = 0
		var t0 := Time.get_ticks_usec()
		for i in QUERY_COUNT:
			total_hits += idx.query(q_pos[i], 12.0, q_tag[i], 8).size()
		query_ms[pass_idx] = (Time.get_ticks_usec() - t0) / 1000.0
		cpu_ms = minf(cpu_ms, query_ms[pass_idx])

	var reusable: Array[int] = []
	idx.query_into(q_pos[0], 12.0, reusable, q_tag[0], 8)
	var mem_i0 := OS.get_static_memory_usage()
	var into_hits := 0
	var cpu_into_ms := INF
	for pass_idx in 5:
		into_hits = 0
		var ti0 := Time.get_ticks_usec()
		for i in QUERY_COUNT:
			into_hits += idx.query_into(q_pos[i], 12.0, reusable, q_tag[i], 8)
		into_ms[pass_idx] = (Time.get_ticks_usec() - ti0) / 1000.0
		cpu_into_ms = minf(cpu_into_ms, into_ms[pass_idx])
	var alloc_into := maxi(OS.get_static_memory_usage() - mem_i0, 0)

	var mem_n0 := OS.get_static_memory_usage()
	var near_hits := 0
	var cpu_nearest_ms := INF
	for pass_idx in 5:
		near_hits = 0
		var tn0 := Time.get_ticks_usec()
		for i in QUERY_COUNT:
			if idx.query_nearest(q_pos[i], 12.0, q_tag[i]) != SmartObjectIndex.INVALID_HANDLE:
				near_hits += 1
		nearest_ms[pass_idx] = (Time.get_ticks_usec() - tn0) / 1000.0
		cpu_nearest_ms = minf(cpu_nearest_ms, nearest_ms[pass_idx])
	var alloc_near := maxi(OS.get_static_memory_usage() - mem_n0, 0)

	var brute_err := 0
	for i in 20:
		var exp := _brute_force_handles(ground, q_pos[i], 12.0, q_tag[i], 8)
		if idx.query(q_pos[i], 12.0, q_tag[i], 8) != exp:
			brute_err += 1
		var near_exp := exp[0] if not exp.is_empty() else SmartObjectIndex.INVALID_HANDLE
		if idx.query_nearest(q_pos[i], 12.0, q_tag[i]) != near_exp:
			brute_err += 1

	# 2. Also measure indexing 5,000 AaaSmartObject Node3Ds sharing the same 4 Kind records.
	var objs: Array[SmartObject] = []
	objs.resize(OBJ_COUNT)
	for i in OBJ_COUNT:
		var o := SmartObject.new()
		o.kind = shared_kinds[i % TAGS.size()]
		o.position = positions[i]
		objs[i] = o
	var node_mem0 := OS.get_static_memory_usage()
	var node_idx := SmartObjectIndex.new(12.0, 10.0)
	for i in OBJ_COUNT:
		node_idx.register(objs[i])
	var node_index_memory_bytes := maxi(OS.get_static_memory_usage() - node_mem0, 0)
	var node_count_ok: bool = node_idx.object_count() == OBJ_COUNT and node_idx.slot_count() == OBJ_COUNT
	for o in objs:
		o.free()
	return {
		"objects": OBJ_COUNT, "queries": QUERY_COUNT,
		"passes_ms": {"cpu_ms": Array(query_ms), "cpu_into_ms": Array(into_ms), "cpu_nearest_ms": Array(nearest_ms)},
		"cpu_ms": snappedf(cpu_ms, 0.001), "cpu_into_ms": snappedf(cpu_into_ms, 0.001),
		"cpu_nearest_ms": snappedf(cpu_nearest_ms, 0.001), "load_ms": snappedf(load_ms, 0.01),
		"memory_bytes": memory_bytes, "node_index_memory_bytes": node_index_memory_bytes,
		"node_count_ok": node_count_ok, "alloc_into_bytes": alloc_into, "alloc_nearest_bytes": alloc_near,
		"total_hits": total_hits, "into_hits": into_hits, "near_hits": near_hits, "brute_mismatches": brute_err,
	}


func _check_debug_view() -> Dictionary:
	var idx := SmartObjectIndex.new(8.0, 10.0)
	var objs: Array[SmartObject] = []
	var hs: Array[int] = []
	for i in 4:
		var o := SmartObject.new()
		o.tags = PackedStringArray([TAGS[i]])
		o.position = Vector3(float(i) * 3.0, 0.0, 0.0)
		o.add_slot(Transform3D.IDENTITY, PackedStringArray(),
				Transform3D(Basis.IDENTITY, Vector3(0.0, 0.0, 1.0)), Transform3D(Basis.IDENTITY, Vector3(0.8, 0.0, 1.0)))
		objs.append(o)
		hs.append(idx.register(o)[0])
	var ag_c := Node.new()
	var ag_u := Node.new()
	idx.claim(hs[1], ag_c)
	idx.claim(hs[2], ag_u)
	idx.begin_use(hs[2], ag_u)
	objs[3].enabled = false
	var mi := idx.build_debug_mesh()
	var cols: PackedColorArray = (mi.mesh as ArrayMesh).surface_get_arrays(0)[Mesh.ARRAY_COLOR]
	var out := {
		"has_free": _has_color(cols, SmartObjectIndex.COLOR_FREE),
		"has_claimed": _has_color(cols, SmartObjectIndex.COLOR_CLAIMED),
		"has_used": _has_color(cols, SmartObjectIndex.COLOR_USED),
		"has_disabled": _has_color(cols, SmartObjectIndex.COLOR_DISABLED),
		"has_enter": _has_color(cols, SmartObjectIndex.COLOR_ENTER),
		"has_exit": _has_color(cols, SmartObjectIndex.COLOR_EXIT),
	}
	idx.release(hs[2], ag_u)
	out["updated_counts"] = idx.update_debug_mesh(mi)
	var cols_after: PackedColorArray = (mi.mesh as ArrayMesh).surface_get_arrays(0)[Mesh.ARRAY_COLOR]
	out["used_gone_after_release"] = not _has_color(cols_after, SmartObjectIndex.COLOR_USED)
	mi.free()
	ag_c.free()
	ag_u.free()
	for o in objs:
		o.free()
	return out


func _run_debug_render(out_dir: String) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var vp := SubViewport.new()
	vp.size = Vector2i(1280, 720)
	vp.own_world_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(vp)
	var env_node := WorldEnvironment.new()
	env_node.environment = Environment.new()
	env_node.environment.background_mode = Environment.BG_COLOR
	env_node.environment.background_color = Color(0.08, 0.09, 0.11, 1.0)
	env_node.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env_node.environment.ambient_light_color = Color(0.35, 0.38, 0.42, 1.0)
	vp.add_child(env_node)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-48.0, 32.0, 0.0)
	sun.light_energy = 1.2
	vp.add_child(sun)
	var floor_mesh := BoxMesh.new()
	floor_mesh.size = Vector3(18.0, 0.1, 14.0)
	var floor_mat := StandardMaterial3D.new()
	floor_mat.albedo_color = Color(0.14, 0.15, 0.18, 1.0)
	var floor_node := MeshInstance3D.new()
	floor_node.mesh = floor_mesh
	floor_node.material_override = floor_mat
	floor_node.position = Vector3(0.0, -0.05, 0.0)
	vp.add_child(floor_node)

	var idx := SmartObjectIndex.new(8.0, 10.0)
	var prop_mat := StandardMaterial3D.new()
	prop_mat.albedo_color = Color(0.28, 0.30, 0.34, 1.0)
	var specs: Array = [
		["Bench_Sit", SmartObject.TAG_SIT, Vector3(-4.0, 0.0, -2.0), Vector3(2.4, 0.5, 0.7)],
		["Wall_Hide", SmartObject.TAG_HIDE, Vector3(4.0, 0.0, -2.0), Vector3(2.6, 1.1, 0.4)],
		["Crate_Search", SmartObject.TAG_SEARCH, Vector3(-4.0, 0.0, 2.5), Vector3(2.2, 0.8, 0.9)],
		["Bench_Repair", SmartObject.TAG_REPAIR, Vector3(4.0, 0.0, 2.5), Vector3(2.4, 0.9, 0.8)],
	]
	var all_hs: Array[int] = []
	for spec: Array in specs:
		var prop := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = spec[3]
		prop.mesh = bm
		prop.material_override = prop_mat
		prop.position = (spec[2] as Vector3) + Vector3(0.0, (spec[3] as Vector3).y * 0.5, -0.65)
		vp.add_child(prop)
		var so := SmartObject.new()
		so.name = spec[0]
		so.tags = PackedStringArray([spec[1]])
		so.position = spec[2]
		for ox: float in [-0.9, 0.0, 0.9]:
			so.add_slot(Transform3D(Basis.IDENTITY, Vector3(ox, 0.0, 0.0)), PackedStringArray(),
					Transform3D(Basis.IDENTITY, Vector3(ox, 0.0, 1.0)), Transform3D(Basis.IDENTITY, Vector3(ox + 0.35, 0.0, 1.35)))
		vp.add_child(so)
		for h in idx.register(so):
			all_hs.append(h)
	var agents: Array[Node] = []
	for i in all_hs.size():
		if i % 3 == 1:
			var a := Node.new()
			agents.append(a)
			idx.claim(all_hs[i], a)
		elif i % 3 == 2:
			var a := Node.new()
			agents.append(a)
			idx.claim(all_hs[i], a)
			idx.begin_use(all_hs[i], a)
	var debug_mesh := idx.build_debug_mesh()
	vp.add_child(debug_mesh)
	var counts := idx.update_debug_mesh(debug_mesh)
	var cam := Camera3D.new()
	cam.fov = 50.0
	cam.position = Vector3(0.0, 7.5, 9.8)
	vp.add_child(cam)
	cam.look_at(Vector3(0.0, 0.2, 0.4), Vector3.UP)
	cam.current = true
	for _f in 4:
		await RenderingServer.frame_post_draw
	var out_path := out_dir.path_join("smart_objects_debug.png")
	vp.get_texture().get_image().save_png(out_path)
	for a in agents:
		a.free()
	vp.queue_free()
	return {"image": out_path, "counts": counts}


static func _brute_force_handles(
	ground: Array[Dictionary], origin: Vector3, radius: float, tag: String, max_results: int
) -> PackedInt32Array:
	var r2 := radius * radius
	var matches: Array[Dictionary] = []
	for e in ground:
		if not tag.is_empty() and String(e["tag"]) != tag:
			continue
		var p: Vector3 = e["pos"]
		var dx := p.x - origin.x
		var dy := p.y - origin.y
		var dz := p.z - origin.z
		var d2 := dx * dx + dy * dy + dz * dz
		if d2 <= r2:
			matches.append({"d2": d2, "id": int(e["id"]), "handle": int(e["handle"])})
	matches.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return a["d2"] < b["d2"] if a["d2"] != b["d2"] else int(a["id"]) < int(b["id"]))
	if max_results > 0 and matches.size() > max_results:
		matches.resize(max_results)
	var out := PackedInt32Array()
	out.resize(matches.size())
	for i in matches.size():
		out[i] = int(matches[i]["handle"])
	return out


static func _has_color(cols: PackedColorArray, target: Color) -> bool:
	# RenderingServer stores Mesh.ARRAY_COLOR as uint8_t(clamp(channel * 255.0, 0.0, 255.0)).
	var tr: int = floori(clampf(target.r * 255.0, 0.0, 255.0))
	var tg: int = floori(clampf(target.g * 255.0, 0.0, 255.0))
	var tb: int = floori(clampf(target.b * 255.0, 0.0, 255.0))
	for c in cols:
		if roundi(c.r * 255.0) == tr and roundi(c.g * 255.0) == tg and roundi(c.b * 255.0) == tb:
			return true
	return false
