extends SceneTree
## Headless verification harness for `addons/aaa_abilities/` (`tests/test_abilities.py`):
##
##     godot --headless --path game --script res://addons/aaa_abilities/abilities_check.gd
##
## Prints one JSON line `BUILD ABILITIES {json}` covering exact add/remove reversibility across
## 1,000 mixed effects, order independence, stacking rules, ability costs/cooldowns/tags,
## 30 vs 144 fps clocks, freed owners mid-effect, pause/stop/tree re-entry, re-entrancy,
## invalid inputs, idle cost, debug panel, co-op save/load/replay, and 1,000-owner performance.

const AttributeSet := preload("res://addons/aaa_abilities/attribute_set.gd")
const Effect := preload("res://addons/aaa_abilities/effect.gd")
const Ability := preload("res://addons/aaa_abilities/ability.gd")
const AbilityOwner := preload("res://addons/aaa_abilities/ability_owner.gd")
const DebugPanel := preload("res://addons/aaa_abilities/debug_panel.gd")


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var perf := _check_performance_1000_owners()
	var report := {
		"thousand_effects": _check_1000_effects_reversibility(),
		"order_independence": _check_order_independence(),
		"stacking": _check_stacking_rules(),
		"abilities": _check_abilities_cost_cooldown_tags(),
		"clocks": _check_clocks_30_and_144_fps(),
		"freed_owner": _check_freed_owner_mid_effect(),
		"lifecycle": await _check_lifecycle_pause_reenter_two_instances(),
		"reentrancy": _check_reentrancy(),
		"invalid_inputs": _check_invalid_inputs(),
		"idle_and_debug": _check_idle_and_debug_panel(),
		"coop_save_replay": _check_coop_save_load_replay(),
		"perf": perf,
		"cpu_ms": perf["cpu_ms"],
		"cpu_ms_max": perf["cpu_ms_max"],
		"memory_bytes": perf["memory_bytes"],
	}
	print("BUILD ABILITIES " + JSON.stringify(report))
	await process_frame
	quit(0)


func _make_owner(oid: StringName) -> AbilityOwner:
	var o := AbilityOwner.new()
	o.name = String(oid)
	o.owner_id = oid
	o.attributes.define(&"max_health", 100.0, 1.0, 10000.0)
	o.attributes.define(&"health", 100.0, 0.0, INF, &"max_health")
	o.attributes.define(&"mana", 100.0, 0.0, 500.0)
	o.attributes.define(&"speed", 10.0, 0.0, 1000.0)
	o.attributes.define(&"armor", 25.0, -100.0, 500.0)
	return o


# --- 1. Add and remove 1,000 mixed effects -> exact start values ------------------------------

func _check_1000_effects_reversibility() -> Dictionary:
	var owner := _make_owner(&"rev_owner")
	var start := {
		"max_health": owner.attributes.get_value(&"max_health"),
		"health": owner.attributes.get_value(&"health"),
		"mana": owner.attributes.get_value(&"mana"),
		"speed": owner.attributes.get_value(&"speed"),
		"armor": owner.attributes.get_value(&"armor"),
	}
	var rng := RandomNumberGenerator.new()
	rng.seed = 20261223
	var attr_pool: Array[StringName] = [&"max_health", &"health", &"mana", &"speed", &"armor"]
	var handles: Array[int] = []
	for i in range(1000):
		var eff := Effect.new()
		eff.effect_id = StringName("mix_%d" % i)
		eff.duration_policy = Effect.DurationPolicy.TIMED if (i % 2 == 0) else Effect.DurationPolicy.INFINITE
		eff.duration = 5.0 + float(i % 17) if eff.duration_policy == Effect.DurationPolicy.TIMED else 0.0
		var attr := attr_pool[i % attr_pool.size()]
		var op_choice := i % 4
		match op_choice:
			0:
				eff.add_modifier(attr, AttributeSet.ModifierOp.ADD, float(rng.randi_range(-20, 40)) * 0.125)
			1:
				eff.add_modifier(attr, AttributeSet.ModifierOp.PERCENT_ADD, float(rng.randi_range(-5, 10)) * 0.01)
			2:
				eff.add_modifier(attr, AttributeSet.ModifierOp.MULTIPLY, 0.995 if (i % 8 == 2) else 1.005)
			3:
				if i % 40 == 3:
					eff.add_modifier(attr, AttributeSet.ModifierOp.OVERRIDE, 42.0 + float(i % 5), i % 3)
				else:
					eff.add_modifier(attr, AttributeSet.ModifierOp.ADD, 0.25)
		eff.granted_tags.assign([StringName("tag_%d" % (i % 13))])
		var h := owner.apply_effect(eff)
		if h > 0:
			handles.append(h)
	var peak_active := owner.active_effect_count()
	var peak_speed := owner.attributes.get_value(&"speed")
	# Remove in pseudo-random order using Fisher-Yates.
	for j in range(handles.size() - 1, 0, -1):
		var swap_idx := rng.randi_range(0, j)
		var tmp := handles[j]
		handles[j] = handles[swap_idx]
		handles[swap_idx] = tmp
	for h_rm: int in handles:
		owner.remove_effect(h_rm)
	var after := {
		"max_health": owner.attributes.get_value(&"max_health"),
		"health": owner.attributes.get_value(&"health"),
		"mana": owner.attributes.get_value(&"mana"),
		"speed": owner.attributes.get_value(&"speed"),
		"armor": owner.attributes.get_value(&"armor"),
	}
	var exact := true
	for k: String in start.keys():
		if after[k] != start[k]:
			exact = false
	var mods_left := owner.attributes.active_modifier_count()
	var tags_left := owner.get_tags().size()
	var effects_left := owner.active_effect_count()
	var processing_after := owner.is_processing()
	owner.free()
	return {
		"applied": handles.size(),
		"peak_active": peak_active,
		"peak_speed": peak_speed,
		"exact_match": exact,
		"start": start,
		"after": after,
		"mods_left": mods_left,
		"tags_left": tags_left,
		"effects_left": effects_left,
		"processing_after": processing_after,
	}


# --- 2. Order independence across permutations ------------------------------------------------

func _check_order_independence() -> Dictionary:
	var specs: Array[Array] = [
		["add_a", AttributeSet.ModifierOp.ADD, 3.1, 0],
		["add_b", AttributeSet.ModifierOp.ADD, -1.7, 0],
		["add_c", AttributeSet.ModifierOp.ADD, 0.3, 0],
		["pct_a", AttributeSet.ModifierOp.PERCENT_ADD, 0.25, 0],
		["pct_b", AttributeSet.ModifierOp.PERCENT_ADD, -0.10, 0],
		["mul_a", AttributeSet.ModifierOp.MULTIPLY, 1.2, 0],
		["mul_b", AttributeSet.ModifierOp.MULTIPLY, 0.75, 0],
		["mul_c", AttributeSet.ModifierOp.MULTIPLY, 1.1, 0],
	]
	var override_specs: Array[Array] = [
		["ov_low", AttributeSet.ModifierOp.OVERRIDE, 99.0, 1],
		["ov_hi_a", AttributeSet.ModifierOp.OVERRIDE, 33.0, 5],
		["ov_hi_b", AttributeSet.ModifierOp.OVERRIDE, 47.5, 5],
		["add_x", AttributeSet.ModifierOp.ADD, 12.0, 0],
	]
	var rng := RandomNumberGenerator.new()
	rng.seed = 9001
	var normal_vals: Array[float] = []
	var override_vals: Array[float] = []
	for p in range(6):
		var o1 := _make_owner(&"ord_a")
		var idxs: Array[int] = []
		for idx in range(specs.size()):
			idxs.append(idx)
		if p > 0:
			for s_i in range(idxs.size() - 1, 0, -1):
				var sw := rng.randi_range(0, s_i)
				var t := idxs[s_i]
				idxs[s_i] = idxs[sw]
				idxs[sw] = t
		for idx_a: int in idxs:
			var sp: Array = specs[idx_a]
			var eff := Effect.new()
			eff.effect_id = StringName(String(sp[0]))
			eff.duration_policy = Effect.DurationPolicy.INFINITE
			eff.add_modifier(&"speed", int(sp[1]), float(sp[2]), int(sp[3]))
			o1.apply_effect(eff)
		normal_vals.append(o1.attributes.get_value(&"speed"))
		o1.free()

		var o2 := _make_owner(&"ord_b")
		var o_idxs: Array[int] = [0, 1, 2, 3]
		if p > 0:
			for s_j in range(o_idxs.size() - 1, 0, -1):
				var sw2 := rng.randi_range(0, s_j)
				var t2 := o_idxs[s_j]
				o_idxs[s_j] = o_idxs[sw2]
				o_idxs[sw2] = t2
		for idx_b: int in o_idxs:
			var sp2: Array = override_specs[idx_b]
			var eff2 := Effect.new()
			eff2.effect_id = StringName(String(sp2[0]))
			eff2.duration_policy = Effect.DurationPolicy.INFINITE
			eff2.add_modifier(&"speed", int(sp2[1]), float(sp2[2]), int(sp2[3]))
			o2.apply_effect(eff2)
		override_vals.append(o2.attributes.get_value(&"speed"))
		o2.free()
	var all_normal_exact := true
	for v1: float in normal_vals:
		if v1 != normal_vals[0]:
			all_normal_exact = false
	var all_override_exact := true
	for v2: float in override_vals:
		if v2 != override_vals[0]:
			all_override_exact = false
	return {
		"normal_value": normal_vals[0],
		"all_normal_exact": all_normal_exact,
		"override_value": override_vals[0],
		"all_override_exact": all_override_exact,
	}


# --- 3. Stacking rules ------------------------------------------------------------------------

func _check_stacking_rules() -> Dictionary:
	var owner := _make_owner(&"stack_owner")
	# A. NONE: independent instances
	var e_none := Effect.new()
	e_none.effect_id = &"indep"
	e_none.duration_policy = Effect.DurationPolicy.TIMED
	e_none.duration = 4.0
	e_none.stacking_policy = Effect.StackingPolicy.NONE
	e_none.add_modifier(&"armor", AttributeSet.ModifierOp.ADD, 5.0)
	var h_n1 := owner.apply_effect(e_none, null, &"s1")
	var h_n2 := owner.apply_effect(e_none, null, &"s1")
	var none_res := {
		"distinct_handles": h_n1 != h_n2 and h_n1 > 0 and h_n2 > 0,
		"active": owner.active_effect_count(),
		"armor": owner.attributes.get_value(&"armor"),
	}
	owner.clear_all()

	# B. AGGREGATE_BY_SOURCE + REFRESH_ON_STACK + REMOVE_SINGLE
	var e_src := Effect.new()
	e_src.effect_id = &"fury"
	e_src.duration_policy = Effect.DurationPolicy.TIMED
	e_src.duration = 2.0
	e_src.max_stacks = 3
	e_src.stacking_policy = Effect.StackingPolicy.AGGREGATE_BY_SOURCE
	e_src.stack_duration_policy = Effect.StackDurationPolicy.REFRESH_ON_STACK
	e_src.stack_expiration_policy = Effect.StackExpirationPolicy.REMOVE_SINGLE
	e_src.add_modifier(&"speed", AttributeSet.ModifierOp.ADD, 2.0)
	var hs1 := owner.apply_effect(e_src, null, &"caster_a")
	owner.step(1.0)
	var hs1_again := owner.apply_effect(e_src, null, &"caster_a")
	var rem_after_refresh := owner.get_effect_remaining(hs1)
	var hs2 := owner.apply_effect(e_src, null, &"caster_b")
	var stacks_a := owner.get_effect_stacks(hs1)
	var stacks_b := owner.get_effect_stacks(hs2)
	var speed_with_both := owner.attributes.get_value(&"speed")
	# Step 2.0s: caster_a drops from 2 stacks to 1 (REMOVE_SINGLE), caster_b drops from 1 to removed.
	owner.step(2.0)
	var after_single_exp := {
		"stacks_a": owner.get_effect_stacks(hs1),
		"rem_a": owner.get_effect_remaining(hs1),
		"stacks_b": owner.get_effect_stacks(hs2),
		"speed": owner.attributes.get_value(&"speed"),
	}
	owner.clear_all()

	# C. AGGREGATE_BY_TARGET + EXTEND_ON_STACK + REJECT overflow
	var e_tgt := Effect.new()
	e_tgt.effect_id = &"chill"
	e_tgt.duration_policy = Effect.DurationPolicy.TIMED
	e_tgt.duration = 3.0
	e_tgt.max_stacks = 2
	e_tgt.stacking_policy = Effect.StackingPolicy.AGGREGATE_BY_TARGET
	e_tgt.stack_duration_policy = Effect.StackDurationPolicy.EXTEND_ON_STACK
	e_tgt.stack_overflow_policy = Effect.StackOverflowPolicy.REJECT
	e_tgt.add_modifier(&"speed", AttributeSet.ModifierOp.MULTIPLY, 0.8)
	var ht1 := owner.apply_effect(e_tgt, null, &"src_1")
	owner.step(1.0)  # remaining 2.0
	var ht2 := owner.apply_effect(e_tgt, null, &"src_2")  # stacks=2, remaining 2.0 + 3.0 = 5.0
	var rem_extended := owner.get_effect_remaining(ht1)
	var speed_2_stacks := owner.attributes.get_value(&"speed")
	var ht_overflow := owner.apply_effect(e_tgt, null, &"src_3")  # REJECT -> 0, remaining stays 5.0
	var rem_after_reject := owner.get_effect_remaining(ht1)
	owner.clear_all()

	# D. NEVER_REFRESH + KEEP_MAX + CLEAR_ALL
	var e_nr := Effect.new()
	e_nr.effect_id = &"bleed"
	e_nr.duration_policy = Effect.DurationPolicy.TIMED
	e_nr.duration = 4.0
	e_nr.max_stacks = 2
	e_nr.stacking_policy = Effect.StackingPolicy.AGGREGATE_BY_TARGET
	e_nr.stack_duration_policy = Effect.StackDurationPolicy.NEVER_REFRESH
	e_nr.stack_expiration_policy = Effect.StackExpirationPolicy.CLEAR_ALL
	e_nr.stack_overflow_policy = Effect.StackOverflowPolicy.KEEP_MAX
	e_nr.add_modifier(&"armor", AttributeSet.ModifierOp.ADD, -5.0)
	var hnr := owner.apply_effect(e_nr)
	owner.step(1.5)
	owner.apply_effect(e_nr)
	owner.apply_effect(e_nr)
	var nr_stacks := owner.get_effect_stacks(hnr)
	var nr_rem := owner.get_effect_remaining(hnr)
	owner.step(2.5)
	var nr_after_exp := owner.active_effect_count()
	owner.free()
	return {
		"none": none_res,
		"by_source": {
			"same_handle": hs1 == hs1_again,
			"distinct_sources": hs1 != hs2,
			"stacks_a": stacks_a,
			"stacks_b": stacks_b,
			"rem_after_refresh": rem_after_refresh,
			"speed_with_both": speed_with_both,
			"after_single_exp": after_single_exp,
		},
		"by_target_extend_reject": {
			"same_handle": ht1 == ht2,
			"rem_extended": rem_extended,
			"speed_2_stacks": speed_2_stacks,
			"overflow_handle": ht_overflow,
			"rem_after_reject": rem_after_reject,
		},
		"never_refresh_clear_all": {
			"stacks": nr_stacks,
			"remaining": nr_rem,
			"active_after_exp": nr_after_exp,
		},
	}


# --- 4. Abilities: cost, cooldown, blocking and canceling tags --------------------------------

func _check_abilities_cost_cooldown_tags() -> Dictionary:
	var owner := _make_owner(&"mage")
	var dmg := Effect.new()
	dmg.effect_id = &"arcane_hit"
	dmg.duration_policy = Effect.DurationPolicy.INSTANT
	dmg.add_modifier(&"health", AttributeSet.ModifierOp.ADD, -20.0)

	var channel := Ability.new()
	channel.ability_id = &"channel_beam"
	channel.add_cost(&"mana", 30.0)
	channel.cooldown = 4.0
	channel.cooldown_tag = &"cd.beam"
	channel.active_duration = 3.0
	channel.ability_tags.assign([&"spell", &"channeled"])
	channel.activation_blocked_tags.assign([&"stunned"])
	channel.block_abilities_with_tags.assign([&"movement"])

	var dash := Ability.new()
	dash.ability_id = &"dash"
	dash.add_cost(&"mana", 10.0)
	dash.ability_tags.assign([&"movement"])

	var interrupt := Ability.new()
	interrupt.ability_id = &"counter_stance"
	interrupt.add_cost(&"mana", 15.0)
	interrupt.ability_tags.assign([&"stance"])
	interrupt.cancel_abilities_with_tags.assign([&"channeled"])
	interrupt.add_effect(dmg)

	owner.grant_ability(channel)
	owner.grant_ability(dash)
	owner.grant_ability(interrupt)

	# Blocked by stunned tag
	owner.add_tag(&"stunned")
	var blocked_stun := owner.activate_ability(&"channel_beam")
	owner.remove_tag(&"stunned")

	# Activate channeled beam -> deducts 30 mana (100 -> 70), starts 4s CD, blocks movement
	var act_beam := owner.activate_ability(&"channel_beam")
	var blocked_move := owner.activate_ability(&"dash")
	var has_cd_tag := owner.has_tag(&"cd.beam")
	var on_cd_retry := owner.activate_ability(&"channel_beam")

	# Activate counter_stance -> cancels channeled beam, deducts 15 mana (70 -> 55), applies -20 hp
	var act_int := owner.activate_ability(&"counter_stance")
	var beam_active_after_cancel := owner.is_ability_active(&"channel_beam")
	var dash_after_cancel := owner.activate_ability(&"dash")  # now unblocked: 55 -> 45 mana

	# Insufficient cost check
	owner.set_attribute_base(&"mana", 5.0)
	var no_mana := owner.activate_ability(&"dash")

	# Cooldown expiry
	owner.step(4.0)
	var cd_after := owner.get_cooldown_remaining(&"channel_beam")
	var cd_tag_after := owner.has_tag(&"cd.beam")
	var final_hp := owner.attributes.get_value(&"health")
	var final_mana := owner.attributes.get_value(&"mana")
	owner.free()
	return {
		"blocked_stun_code": blocked_stun.get("code", ""),
		"act_beam_ok": act_beam["ok"],
		"blocked_move_code": blocked_move.get("code", ""),
		"has_cd_tag": has_cd_tag,
		"on_cd_code": on_cd_retry.get("code", ""),
		"act_int_ok": act_int["ok"],
		"beam_active_after_cancel": beam_active_after_cancel,
		"dash_after_cancel_ok": dash_after_cancel["ok"],
		"no_mana_code": no_mana.get("code", ""),
		"cd_after": cd_after,
		"cd_tag_after": cd_tag_after,
		"final_hp": final_hp,
		"final_mana": final_mana,
	}


# --- 5. Clocks: 30 fps vs 144 fps parity ------------------------------------------------------

func _run_clock_sim(fps: int) -> Dictionary:
	var owner := _make_owner(&"clock_owner")
	var dot := Effect.new()
	dot.effect_id = &"poison_clock"
	dot.duration_policy = Effect.DurationPolicy.TIMED
	dot.duration = 3.0
	dot.period = 0.5
	dot.add_modifier(&"speed", AttributeSet.ModifierOp.MULTIPLY, 0.8)
	dot.add_periodic_modifier(&"health", AttributeSet.ModifierOp.ADD, -4.0)

	var hot := Effect.new()
	hot.effect_id = &"regen_clock"
	hot.duration_policy = Effect.DurationPolicy.TIMED
	hot.duration = 2.0
	hot.period = 0.25
	hot.add_periodic_modifier(&"health", AttributeSet.ModifierOp.ADD, 1.5)

	var tick_counts := {"poison": 0, "regen": 0}
	owner.effect_ticked.connect(func(_h: int, eid: StringName, _n: int) -> void:
		if eid == &"poison_clock":
			tick_counts["poison"] = int(tick_counts["poison"]) + 1
		elif eid == &"regen_clock":
			tick_counts["regen"] = int(tick_counts["regen"]) + 1
	)
	owner.apply_effect(dot)
	owner.apply_effect(hot)
	var dt := 1.0 / float(fps)
	var total_frames := fps * 3
	for _f in range(total_frames):
		owner.step(dt)
	var out := {
		"fps": fps,
		"poison_ticks": tick_counts["poison"],
		"regen_ticks": tick_counts["regen"],
		"health": owner.attributes.get_value(&"health"),
		"speed": owner.attributes.get_value(&"speed"),
		"active_effects": owner.active_effect_count(),
		"processing": owner.is_processing(),
	}
	owner.free()
	return out


func _check_clocks_30_and_144_fps() -> Dictionary:
	return {"fps_30": _run_clock_sim(30), "fps_144": _run_clock_sim(144)}


# --- 6. Owner freed mid-effect ----------------------------------------------------------------

func _check_freed_owner_mid_effect() -> Dictionary:
	var caster := _make_owner(&"caster")
	var victim := _make_owner(&"victim")
	var burn := Effect.new()
	burn.effect_id = &"burn_freed"
	burn.duration_policy = Effect.DurationPolicy.TIMED
	burn.duration = 2.0
	burn.period = 0.5
	burn.add_periodic_modifier(&"health", AttributeSet.ModifierOp.ADD, -5.0)
	var h := victim.apply_effect(burn, caster)
	victim.step(0.5)  # 1st tick while caster alive
	# Free the source mid-effect; victim's effect must keep ticking safely and report null source.
	caster.free()
	var source_after_free := victim.get_effect_source_node(h) == null
	victim.step(1.5)  # remaining 3 ticks and expire
	var victim_hp := victim.attributes.get_value(&"health")
	var victim_active := victim.active_effect_count()

	# Also verify activating an ability on a freed target is refused cleanly without spending mana.
	var caster2 := _make_owner(&"caster2")
	var strike := Ability.new()
	strike.ability_id = &"strike"
	strike.add_cost(&"mana", 25.0)
	strike.add_effect(burn)
	caster2.grant_ability(strike)
	var doomed := _make_owner(&"doomed")
	doomed.apply_effect(burn, caster2)
	doomed.step(0.5)
	doomed.free()
	var res_freed_target := caster2.activate_ability(&"strike", doomed)
	var mana_untouched := caster2.attributes.get_value(&"mana") == 100.0
	caster2.free()
	victim.free()
	return {
		"source_null_after_free": source_after_free,
		"victim_hp": victim_hp,
		"victim_active": victim_active,
		"freed_target_code": res_freed_target.get("code", ""),
		"mana_untouched": mana_untouched,
	}


# --- 7. Lifecycle: pause, stop, tree leave/re-enter, two instances at once --------------------

func _check_lifecycle_pause_reenter_two_instances() -> Dictionary:
	var o1 := _make_owner(&"life_a")
	var o2 := _make_owner(&"life_b")
	root.add_child(o1)
	root.add_child(o2)
	var buff := Effect.new()
	buff.effect_id = &"haste_life"
	buff.duration_policy = Effect.DurationPolicy.TIMED
	buff.duration = 5.0
	buff.add_modifier(&"speed", AttributeSet.ModifierOp.ADD, 4.0)
	var h1 := o1.apply_effect(buff)
	var proc_in_tree := o1.is_processing()
	var o2_idle := not o2.is_processing()
	# Leave tree -> processing stops; re-enter -> processing resumes with state intact.
	root.remove_child(o1)
	var proc_out_tree := o1.is_processing()
	root.add_child(o1)
	var proc_reentered := o1.is_processing()
	var speed_preserved := o1.attributes.get_value(&"speed") == 14.0
	# Pause tree -> time does not advance across process frames while paused, then resumes.
	var t_before_pause := o1.get_sim_time()
	paused = true
	await process_frame
	await process_frame
	var t_during_pause := o1.get_sim_time()
	paused = false
	await process_frame
	await process_frame
	var t_after_unpause := o1.get_sim_time()
	# Stop / clear_all -> restores base, drops processing, leaves o2 untouched.
	o2.set_attribute_base(&"armor", 40.0)
	o1.clear_all()
	var after_clear := {
		"o1_active": o1.active_effect_count(),
		"o1_speed": o1.attributes.get_value(&"speed"),
		"o1_processing": o1.is_processing(),
		"o2_armor": o2.attributes.get_value(&"armor"),
		"h1_valid": h1 > 0,
	}
	root.remove_child(o1)
	root.remove_child(o2)
	o1.free()
	o2.free()
	return {
		"proc_in_tree": proc_in_tree,
		"o2_idle": o2_idle,
		"proc_out_tree": proc_out_tree,
		"proc_reentered": proc_reentered,
		"speed_preserved": speed_preserved,
		"paused_frozen": t_during_pause == t_before_pause,
		"resumed_after_unpause": t_after_unpause > t_during_pause,
		"after_clear": after_clear,
	}


# --- 8. Re-entrancy: listeners mutating lists mid-signal --------------------------------------

func _check_reentrancy() -> Dictionary:
	var owner := _make_owner(&"reent")
	var e_tick := Effect.new()
	e_tick.effect_id = &"self_removing_dot"
	e_tick.duration_policy = Effect.DurationPolicy.TIMED
	e_tick.duration = 2.0
	e_tick.period = 0.5
	e_tick.add_periodic_modifier(&"health", AttributeSet.ModifierOp.ADD, -5.0)

	var e_follow := Effect.new()
	e_follow.effect_id = &"followup_buff"
	e_follow.duration_policy = Effect.DurationPolicy.INFINITE
	e_follow.add_modifier(&"armor", AttributeSet.ModifierOp.ADD, 10.0)

	var state := {"ticks": 0, "followup_applied": false, "removed_seen": 0}
	owner.effect_ticked.connect(func(h: int, eid: StringName, _n: int) -> void:
		if eid == &"self_removing_dot":
			state["ticks"] = int(state["ticks"]) + 1
			owner.remove_effect(h)
			owner.apply_effect(e_follow)
			state["followup_applied"] = true
	)
	owner.effect_removed.connect(func(_h: int, _eid: StringName, _exp: bool) -> void:
		state["removed_seen"] = int(state["removed_seen"]) + 1
	)
	owner.apply_effect(e_tick)
	owner.step(1.5)  # should fire only once, remove itself, and apply followup_buff cleanly
	var out := {
		"ticks": state["ticks"],
		"followup_applied": state["followup_applied"],
		"removed_seen": state["removed_seen"],
		"health": owner.attributes.get_value(&"health"),
		"armor": owner.attributes.get_value(&"armor"),
		"active_effects": owner.active_effect_count(),
	}
	owner.free()
	return out


# --- 9. Invalid inputs: NaN, INF, empty -------------------------------------------------------

func _check_invalid_inputs() -> Dictionary:
	var owner := _make_owner(&"invalid")
	var bad_eff_empty := Effect.new()
	var bad_eff_nan := Effect.new()
	bad_eff_nan.effect_id = &"nan_dur"
	bad_eff_nan.duration_policy = Effect.DurationPolicy.TIMED
	bad_eff_nan.duration = NAN
	var bad_eff_inf := Effect.new()
	bad_eff_inf.effect_id = &"inf_per"
	bad_eff_inf.duration_policy = Effect.DurationPolicy.INFINITE
	bad_eff_inf.period = INF

	var bad_ab := Ability.new()
	bad_ab.ability_id = &"bad_cd"
	bad_ab.cooldown = -1.0

	var res := {
		"empty_attr": not owner.attributes.define(&"", 1.0),
		"nan_base": not owner.attributes.define(&"x", NAN),
		"inf_base": not owner.attributes.set_base(&"speed", INF),
		"nan_mod": owner.attributes.add_modifier(&"speed", AttributeSet.ModifierOp.ADD, NAN) == AttributeSet.INVALID_HANDLE,
		"empty_effect": owner.apply_effect(bad_eff_empty) == AbilityOwner.INVALID_HANDLE,
		"nan_duration": owner.apply_effect(bad_eff_nan) == AbilityOwner.INVALID_HANDLE,
		"inf_period": owner.apply_effect(bad_eff_inf) == AbilityOwner.INVALID_HANDLE,
		"bad_ability": not owner.grant_ability(bad_ab),
		"empty_tag": not owner.add_tag(&""),
		"bad_load": not owner.load_state({"schema": 99})["ok"],
		"bad_replay": not AbilityOwner.replay_events({"invalid": owner}, [{"time": NAN, "owner_id": "invalid", "kind": "add_tag"}])["ok"],
	}
	# Step with NaN, INF, negative delta must not corrupt sim_time.
	owner.step(NAN)
	owner.step(INF)
	owner.step(-1.0)
	res["sim_time_clean"] = owner.get_sim_time() == 0.0
	owner.free()
	return res


# --- 10. Idle cost and debug panel ------------------------------------------------------------

func _check_idle_and_debug_panel() -> Dictionary:
	var owner := _make_owner(&"dbg_hero")
	owner.record_events = true
	var panel := DebugPanel.new()
	root.add_child(owner)
	root.add_child(panel)
	var panel_idle_unbound := not panel.is_processing()
	var owner_idle_init := not owner.is_processing()
	panel.bind(owner)
	var panel_idle_bound := not panel.is_processing()

	var inf_buff := Effect.new()
	inf_buff.effect_id = &"aura_armor"
	inf_buff.duration_policy = Effect.DurationPolicy.INFINITE
	inf_buff.add_modifier(&"armor", AttributeSet.ModifierOp.ADD, 15.0)
	inf_buff.granted_tags.assign([&"armored"])
	owner.apply_effect(inf_buff)
	var owner_idle_infinite := not owner.is_processing()
	var panel_idle_infinite := not panel.is_processing()

	var timed := Effect.new()
	timed.effect_id = &"sprint"
	timed.duration_policy = Effect.DurationPolicy.TIMED
	timed.duration = 2.0
	timed.add_modifier(&"speed", AttributeSet.ModifierOp.ADD, 5.0)
	owner.apply_effect(timed)
	var owner_active_timed := owner.is_processing()
	var panel_active_timed := panel.is_processing()
	panel.visible = false
	var panel_idle_hidden := not panel.is_processing()
	panel.visible = true
	panel.refresh()
	var snap := panel.snapshot_text()

	owner.step(2.0)
	var owner_idle_after_exp := not owner.is_processing()
	var panel_idle_after_exp := not panel.is_processing()

	# Free owner while bound -> panel handles freed owner gracefully.
	root.remove_child(owner)
	owner.free()
	panel.refresh()
	var freed_snap := panel.snapshot_text()
	root.remove_child(panel)
	panel.free()
	return {
		"panel_idle_unbound": panel_idle_unbound,
		"owner_idle_init": owner_idle_init,
		"panel_idle_bound": panel_idle_bound,
		"owner_idle_infinite": owner_idle_infinite,
		"panel_idle_infinite": panel_idle_infinite,
		"owner_active_timed": owner_active_timed,
		"panel_active_timed": panel_active_timed,
		"panel_idle_hidden": panel_idle_hidden,
		"owner_idle_after_exp": owner_idle_after_exp,
		"panel_idle_after_exp": panel_idle_after_exp,
		"snapshot": snap,
		"freed_snapshot_ok": freed_snap.contains("(no owner)"),
	}


# --- 11. Co-op save, load and event-list replay -----------------------------------------------

func _register_coop_catalog(owner: AbilityOwner) -> void:
	var burn := Effect.new()
	burn.effect_id = &"fire_burn"
	burn.duration_policy = Effect.DurationPolicy.TIMED
	burn.duration = 3.0
	burn.period = 1.0
	burn.max_stacks = 3
	burn.stacking_policy = Effect.StackingPolicy.AGGREGATE_BY_TARGET
	burn.add_modifier(&"armor", AttributeSet.ModifierOp.ADD, -5.0)
	burn.add_periodic_modifier(&"health", AttributeSet.ModifierOp.ADD, -6.0)
	burn.granted_tags.assign([&"burning"])

	var haste := Effect.new()
	haste.effect_id = &"team_haste"
	haste.duration_policy = Effect.DurationPolicy.TIMED
	haste.duration = 4.0
	haste.add_modifier(&"speed", AttributeSet.ModifierOp.PERCENT_ADD, 0.25)
	haste.granted_tags.assign([&"hasted"])

	var fireball := Ability.new()
	fireball.ability_id = &"fireball"
	fireball.add_cost(&"mana", 20.0)
	fireball.cooldown = 1.5
	fireball.ability_tags.assign([&"fire"])
	fireball.add_effect(burn)

	var rally := Ability.new()
	rally.ability_id = &"rally"
	rally.add_cost(&"mana", 15.0)
	rally.cooldown = 2.0
	rally.add_effect(haste)

	owner.register_effect(burn)
	owner.register_effect(haste)
	owner.grant_ability(fireball)
	owner.grant_ability(rally)


func _check_coop_save_load_replay() -> Dictionary:
	var shared_events: Array = []
	var hero := _make_owner(&"hero")
	var boss := _make_owner(&"boss")
	_register_coop_catalog(hero)
	_register_coop_catalog(boss)
	hero.record_events = true
	boss.record_events = true
	hero.set_event_sink(shared_events)
	boss.set_event_sink(shared_events)

	# Run scripted co-op timeline up to t = 2.5 s.
	hero.activate_ability(&"rally", hero)  # t=0.0: hero mana 85, speed 12.5, hasted
	hero.activate_ability(&"fireball", boss)  # t=0.0: hero mana 65, boss burn x1
	hero.step(1.0)
	boss.step(1.0)  # t=1.0: boss burn tick 1 -> hp 94
	hero.step(0.5)
	boss.step(0.5)  # t=1.5: fireball off cooldown
	hero.activate_ability(&"fireball", boss)  # t=1.5: hero mana 45, boss burn x2 (refreshed to 4.5s)
	hero.step(1.0)
	boss.step(1.0)  # t=2.5: boss burn tick 2 at x2 stacks (-12 hp -> 82 hp)

	var live_hero_state := hero.save_state()
	var live_boss_state := boss.save_state()
	var live_hero_json := JSON.stringify(live_hero_state)
	var live_boss_json := JSON.stringify(live_boss_state)

	# 1. Save / load via JSON round-trip.
	var loaded_hero := _make_owner(&"hero")
	var loaded_boss := _make_owner(&"boss")
	_register_coop_catalog(loaded_hero)
	_register_coop_catalog(loaded_boss)
	var lh_res := loaded_hero.load_state(JSON.parse_string(live_hero_json) as Dictionary)
	var lb_res := loaded_boss.load_state(JSON.parse_string(live_boss_json) as Dictionary)
	var save_load_exact := (
		lh_res["ok"] and lb_res["ok"]
		and JSON.stringify(loaded_hero.save_state()) == live_hero_json
		and JSON.stringify(loaded_boss.save_state()) == live_boss_json
	)

	# 2. Replay from the recorded co-op event list on fresh owners.
	var rep_hero := _make_owner(&"hero")
	var rep_boss := _make_owner(&"boss")
	_register_coop_catalog(rep_hero)
	_register_coop_catalog(rep_boss)
	var rep_res := AbilityOwner.replay_events({"hero": rep_hero, "boss": rep_boss}, shared_events, 2.5)
	var replay_exact := (
		rep_res["ok"]
		and rep_hero.attributes.get_value(&"mana") == hero.attributes.get_value(&"mana")
		and rep_hero.attributes.get_value(&"speed") == hero.attributes.get_value(&"speed")
		and rep_boss.attributes.get_value(&"health") == boss.attributes.get_value(&"health")
		and rep_boss.attributes.get_value(&"armor") == boss.attributes.get_value(&"armor")
		and rep_boss.get_tags() == boss.get_tags()
		and rep_hero.get_tags() == hero.get_tags()
		and rep_boss.active_effect_count() == boss.active_effect_count()
		and absf(rep_hero.get_cooldown_remaining(&"fireball") - hero.get_cooldown_remaining(&"fireball")) < 1.0e-6
	)

	var boss_tag_strs: Array[String] = []
	for bt: StringName in boss.get_tags():
		boss_tag_strs.append(String(bt))
	var summary := {
		"save_load_exact": save_load_exact,
		"replay_ok": rep_res["ok"],
		"replay_exact": replay_exact,
		"hero_mana": hero.attributes.get_value(&"mana"),
		"hero_speed": hero.attributes.get_value(&"speed"),
		"boss_health": boss.attributes.get_value(&"health"),
		"boss_armor": boss.attributes.get_value(&"armor"),
		"boss_tags": boss_tag_strs,
		"event_list": shared_events,
	}
	hero.free()
	boss.free()
	loaded_hero.free()
	loaded_boss.free()
	rep_hero.free()
	rep_boss.free()
	return summary


# --- 12. Performance: 1,000 owners x 5 effects each within 1 ms -------------------------------

func _check_performance_1000_owners() -> Dictionary:
	var mem_before := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var owners: Array[AbilityOwner] = []
	var effects: Array[Effect] = []
	for e_idx in range(5):
		var eff := Effect.new()
		eff.effect_id = StringName("perf_%d" % e_idx)
		eff.duration_policy = Effect.DurationPolicy.TIMED
		eff.duration = 4.0 + float(e_idx) * 1.5
		if e_idx == 4:
			eff.period = 0.5
			eff.add_periodic_modifier(&"health", AttributeSet.ModifierOp.ADD, -1.0)
		else:
			eff.add_modifier(&"speed", AttributeSet.ModifierOp.ADD, 0.5 * float(e_idx + 1))
		effects.append(eff)

	for i in range(1000):
		var o := _make_owner(StringName("p_%d" % i))
		for eff_item: Effect in effects:
			o.apply_effect(eff_item)
		# Stagger phase after applying so periodic ticks distribute naturally across 60 Hz frames.
		o.step(float(i % 30) * (1.0 / 60.0))
		owners.append(o)
	var mem_after := int(Performance.get_monitor(Performance.MEMORY_STATIC))

	var dt := 1.0 / 60.0
	var tick_times_ms: Array[float] = []
	for _frame in range(120):
		var t0 := Time.get_ticks_usec()
		for o_node: AbilityOwner in owners:
			o_node.step(dt)
		var elapsed_ms := float(Time.get_ticks_usec() - t0) / 1000.0
		tick_times_ms.append(elapsed_ms)

	var sorted_ms: Array[float] = []
	var sum_ms := 0.0
	for ms: float in tick_times_ms:
		sorted_ms.append(ms)
		sum_ms += ms
	sorted_ms.sort()
	var mean_ms := sum_ms / float(sorted_ms.size())
	var p95_ms := sorted_ms[int(float(sorted_ms.size() - 1) * 0.95)]
	var max_ms := sorted_ms[sorted_ms.size() - 1]

	# Measure memory delta across 60 steady frames (no per-frame allocation check).
	var mem_steady_0 := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	for _s in range(60):
		for o_node2: AbilityOwner in owners:
			o_node2.step(dt)
	var mem_steady_1 := int(Performance.get_monitor(Performance.MEMORY_STATIC))

	var active_after_bench := owners[0].active_effect_count()
	var health_after_bench := owners[0].attributes.get_value(&"health")
	for o_free: AbilityOwner in owners:
		o_free.free()
	return {
		"owners": 1000,
		"effects_per_owner": 5,
		"ticks": 120,
		"cpu_ms": mean_ms,
		"cpu_ms_p95": p95_ms,
		"cpu_ms_max": max_ms,
		"memory_bytes": maxi(0, mem_after - mem_before),
		"steady_mem_delta_bytes": maxi(0, mem_steady_1 - mem_steady_0),
		"active_after_bench": active_after_bench,
		"health_after_bench": health_after_bench,
	}
