extends SceneTree
## Headless verification harness for `addons/aaa_abilities/` (`tests/test_abilities.py`):
##
##     godot --headless --path game --script res://addons/aaa_abilities/abilities_check.gd
##     godot --path game --script res://addons/aaa_abilities/abilities_check.gd -- --capture <png_path>
##
## Prints one JSON line `BUILD ABILITIES {json}` covering exact add/remove reversibility across
## 1,000 mixed effects, order independence, stacking rules, ability costs/cooldowns/tags,
## 30/60/144 fps and multi-tick chronological parity, freed owners mid-effect, pause/stop/tree
## re-entry, re-entrancy, malformed save/replay inputs, idle cost, debug panel, co-op save/load
## and full event-list replay, and 1,000-owner performance.

const AttributeSet := preload("res://addons/aaa_abilities/attribute_set.gd")
const Effect := preload("res://addons/aaa_abilities/effect.gd")
const Ability := preload("res://addons/aaa_abilities/ability.gd")
const AbilityOwner := preload("res://addons/aaa_abilities/ability_owner.gd")
const DebugPanel := preload("res://addons/aaa_abilities/debug_panel.gd")


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() >= 2 and args[0] == "--capture":
		quit(await _capture_debug_panel(args[1]))
		return
	var perf := _check_performance_1000_owners()
	var report := {
		"thousand_effects": _check_1000_effects_reversibility(),
		"order_independence": _check_order_independence(),
		"stacking": _check_stacking_rules(),
		"abilities": _check_abilities_cost_cooldown_tags(),
		"clocks": _check_clocks_and_chronology(),
		"freed_owner": _check_freed_owner_mid_effect(),
		"lifecycle": await _check_lifecycle_pause_reenter_two_instances(),
		"reentrancy": _check_reentrancy(),
		"edges": _check_callback_and_clock_edges(),
		"invalid_inputs": _check_invalid_inputs(),
		"idle_and_debug": _check_idle_and_debug_panel(),
		"coop_save_replay": _check_coop_save_load_replay(),
		"perf": perf,
		"cpu_ms": perf["cpu_ms"],
		"cpu_ms_p95": perf["cpu_ms_p95"],
		"cpu_ms_p99": perf["cpu_ms_p99"],
		"cpu_ms_max": perf["cpu_ms_max"],
		"memory_bytes": perf["memory_bytes"],
	}
	print("BUILD ABILITIES " + JSON.stringify(report))
	await process_frame
	quit(0)


func _capture_debug_panel(out_path: String) -> int:
	var shared_events: Array = []
	var hero := _make_owner(&"hero")
	var boss := _make_owner(&"boss")
	_register_coop_catalog(hero)
	_register_coop_catalog(boss)
	hero.record_events = true
	boss.record_events = true
	hero.set_event_sink(shared_events)
	boss.set_event_sink(shared_events)
	var panel := DebugPanel.new()
	panel.position = Vector2(24.0, 24.0)
	root.add_child(hero)
	root.add_child(boss)
	root.add_child(panel)
	panel.bind(hero, shared_events)
	hero.activate_ability(&"rally", hero)
	hero.activate_ability(&"fireball", boss)
	hero.step(1.5)
	boss.step(1.5)
	hero.activate_ability(&"fireball", boss)
	hero.step(0.5)
	boss.step(0.5)
	panel.refresh()
	await process_frame
	await process_frame
	var img := root.get_texture().get_image()
	var err := img.save_png(out_path) if img != null else ERR_UNAVAILABLE
	root.remove_child(panel)
	root.remove_child(boss)
	root.remove_child(hero)
	panel.free()
	boss.free()
	hero.free()
	return 0 if err == OK else 1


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
	for k: String in start:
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


# --- 3. Stacking rules, tag gates, overflow no-side-effects, periodic on apply ----------------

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
	owner.step(2.0)
	var after_single_exp := {
		"stacks_a": owner.get_effect_stacks(hs1),
		"rem_a": owner.get_effect_remaining(hs1),
		"stacks_b": owner.get_effect_stacks(hs2),
		"speed": owner.attributes.get_value(&"speed"),
	}
	owner.clear_all()

	# C. AGGREGATE_BY_TARGET + EXTEND_ON_STACK + REJECT overflow + cancel_effects_with_tags safety
	var shield := Effect.new()
	shield.effect_id = &"frost_shield"
	shield.duration_policy = Effect.DurationPolicy.INFINITE
	shield.granted_tags.assign([&"shielded"])
	var e_tgt := Effect.new()
	e_tgt.effect_id = &"chill"
	e_tgt.duration_policy = Effect.DurationPolicy.TIMED
	e_tgt.duration = 3.0
	e_tgt.max_stacks = 2
	e_tgt.stacking_policy = Effect.StackingPolicy.AGGREGATE_BY_TARGET
	e_tgt.stack_duration_policy = Effect.StackDurationPolicy.EXTEND_ON_STACK
	e_tgt.stack_overflow_policy = Effect.StackOverflowPolicy.REJECT
	e_tgt.cancel_effects_with_tags.assign([&"shielded"])
	e_tgt.add_modifier(&"speed", AttributeSet.ModifierOp.MULTIPLY, 0.8)
	owner.apply_effect(shield)
	var ht1 := owner.apply_effect(e_tgt, null, &"src_1")  # cancels shield on valid apply
	var shield_canceled_on_apply := not owner.has_tag(&"shielded")
	owner.step(1.0)  # remaining 2.0
	var ht2 := owner.apply_effect(e_tgt, null, &"src_2")  # stacks=2, remaining 5.0
	var rem_extended := owner.get_effect_remaining(ht1)
	var speed_2_stacks := owner.attributes.get_value(&"speed")
	# Re-apply shield; overflow REJECT must NOT cancel shield!
	owner.apply_effect(shield)
	var ht_overflow := owner.apply_effect(e_tgt, null, &"src_3")
	var shield_kept_on_reject := owner.has_tag(&"shielded")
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

	# E. Effect tag gates (required_tags, blocked_tags) + execute_periodic_on_apply
	var gated := Effect.new()
	gated.effect_id = &"gated_dot"
	gated.duration_policy = Effect.DurationPolicy.TIMED
	gated.duration = 1.0
	gated.period = 0.5
	gated.execute_periodic_on_apply = true
	gated.required_tags.assign([&"marked"])
	gated.blocked_tags.assign([&"immune"])
	gated.add_periodic_modifier(&"health", AttributeSet.ModifierOp.ADD, -3.0)
	var blocked_missing_req := owner.apply_effect(gated) == AbilityOwner.INVALID_HANDLE
	owner.add_tag(&"marked")
	owner.add_tag(&"immune")
	var blocked_by_immune := owner.apply_effect(gated) == AbilityOwner.INVALID_HANDLE
	owner.remove_tag(&"immune")
	var h_gated := owner.apply_effect(gated)
	var hp_on_apply := owner.attributes.get_value(&"health")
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
			"shield_canceled_on_apply": shield_canceled_on_apply,
			"rem_extended": rem_extended,
			"speed_2_stacks": speed_2_stacks,
			"overflow_handle": ht_overflow,
			"shield_kept_on_reject": shield_kept_on_reject,
			"rem_after_reject": rem_after_reject,
		},
		"never_refresh_clear_all": {
			"stacks": nr_stacks,
			"remaining": nr_rem,
			"active_after_exp": nr_after_exp,
		},
		"gates_and_on_apply": {
			"blocked_missing_req": blocked_missing_req,
			"blocked_by_immune": blocked_by_immune,
			"applied_ok": h_gated > 0,
			"hp_on_apply": hp_on_apply,
		},
	}


# --- 4. Abilities: cost (incl. buffed base & duplicates), cooldown, tags, re-grant, end -------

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
	channel.activation_required_tags.assign([&"focused"])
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

	var double_cost := Ability.new()
	double_cost.ability_id = &"double_mana"
	double_cost.add_cost(&"mana", 60.0)
	double_cost.add_cost(&"mana", 60.0)

	owner.grant_ability(channel)
	owner.grant_ability(dash)
	owner.grant_ability(interrupt)
	owner.grant_ability(double_cost)

	# Duplicate cost entries must sum (120 > 100 mana -> refused).
	var dup_cost_res := owner.activate_ability(&"double_mana")

	# Required tag missing -> refused.
	var missing_req := owner.activate_ability(&"channel_beam")
	owner.add_tag(&"focused")

	# Blocked by stunned tag.
	owner.add_tag(&"stunned")
	var blocked_stun := owner.activate_ability(&"channel_beam")
	owner.remove_tag(&"stunned")

	# Activate channeled beam -> deducts 30 mana (100 -> 70), starts 4s CD, blocks movement.
	var act_beam := owner.activate_ability(&"channel_beam")
	var blocked_move := owner.activate_ability(&"dash")
	var has_cd_tag := owner.has_tag(&"cd.beam")
	var on_cd_retry := owner.activate_ability(&"channel_beam")

	# Re-grant channel_beam with DIFFERENT tags while active & on CD -> must not leak old tags!
	var channel_v2 := Ability.new()
	channel_v2.ability_id = &"channel_beam"
	channel_v2.add_cost(&"mana", 30.0)
	channel_v2.cooldown = 4.0
	channel_v2.cooldown_tag = &"cd.beam_v2"
	channel_v2.active_duration = 1.0
	channel_v2.ability_tags.assign([&"spell_v2"])
	channel_v2.block_abilities_with_tags.assign([&"movement_v2"])
	owner.grant_ability(channel_v2)

	# Activate counter_stance -> cancels old channeled beam (using snapshotted tags!), 70 -> 55 mana, -20 hp.
	var act_int := owner.activate_ability(&"counter_stance")
	var beam_active_after_cancel := owner.is_ability_active(&"channel_beam")
	var dash_after_cancel := owner.activate_ability(&"dash")  # unblocked: 55 -> 45 mana

	# Buffed mana (base=0, +50 ADD buff -> current=50) must NOT allow free 10-mana casts!
	var mana_buff := Effect.new()
	mana_buff.effect_id = &"mana_mirage"
	mana_buff.duration_policy = Effect.DurationPolicy.INFINITE
	mana_buff.add_modifier(&"mana", AttributeSet.ModifierOp.ADD, 50.0)
	var h_mb := owner.apply_effect(mana_buff)
	owner.set_attribute_base(&"mana", 0.0)
	var buffed_free_cast := owner.activate_ability(&"dash")
	owner.remove_effect(h_mb)

	# Natural timed-ability end (`ability_ended`) + cooldown expiry.
	owner.step(4.0)
	var cd_after := owner.get_cooldown_remaining(&"channel_beam")
	var cd_tag_after := owner.has_tag(&"cd.beam")
	var ended_list: Array[String] = []
	owner.ability_ended.connect(func(aid: StringName) -> void: ended_list.append(String(aid)))
	owner.set_attribute_base(&"mana", 50.0)
	owner.activate_ability(&"channel_beam")  # channel_v2: active_duration = 1.0
	owner.step(1.0)
	var natural_end_ok := ended_list == ["channel_beam"] and not owner.is_ability_active(&"channel_beam")
	var revoked_ok := owner.revoke_ability(&"dash") and not owner.has_ability(&"dash")
	var final_hp := owner.attributes.get_value(&"health")
	var final_mana := owner.attributes.get_value(&"mana")
	owner.free()
	return {
		"dup_cost_code": dup_cost_res.get("code", ""),
		"missing_req_code": missing_req.get("code", ""),
		"blocked_stun_code": blocked_stun.get("code", ""),
		"act_beam_ok": act_beam["ok"],
		"blocked_move_code": blocked_move.get("code", ""),
		"has_cd_tag": has_cd_tag,
		"on_cd_code": on_cd_retry.get("code", ""),
		"act_int_ok": act_int["ok"],
		"beam_active_after_cancel": beam_active_after_cancel,
		"dash_after_cancel_ok": dash_after_cancel["ok"],
		"buffed_free_cast_code": buffed_free_cast.get("code", ""),
		"cd_after": cd_after,
		"cd_tag_after": cd_tag_after,
		"natural_end_ok": natural_end_ok,
		"revoked_ok": revoked_ok,
		"final_hp": final_hp,
		"final_mana": final_mana,
	}


# --- 5. Clocks: 30 / 60 / 144 fps, single big-step chronology, REMOVE_SINGLE periodic ---------

func _run_clock_sim(steps: int, total_sec: float) -> Dictionary:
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
	var dt := total_sec / float(steps)
	for _f in range(steps):
		owner.step(dt)
	var out := {
		"steps": steps,
		"poison_ticks": tick_counts["poison"],
		"regen_ticks": tick_counts["regen"],
		"health": owner.attributes.get_value(&"health"),
		"speed": owner.attributes.get_value(&"speed"),
		"active_effects": owner.active_effect_count(),
		"processing": owner.is_processing(),
	}
	owner.free()
	return out


func _check_clocks_and_chronology() -> Dictionary:
	# REMOVE_SINGLE + periodic across a single 2.0s jump:
	# duration=1.0, period=0.5, stacks=2, -5.0/stack -> t=0.5 (-10), t=1.0 (-10), decay 2->1,
	# t=1.5 (-5), t=2.0 (-5), expire -> health = 70.0, 4 ticks total.
	var o_rs := _make_owner(&"rs_per")
	var e_rs := Effect.new()
	e_rs.effect_id = &"decay_dot"
	e_rs.duration_policy = Effect.DurationPolicy.TIMED
	e_rs.duration = 1.0
	e_rs.period = 0.5
	e_rs.max_stacks = 2
	e_rs.stacking_policy = Effect.StackingPolicy.AGGREGATE_BY_TARGET
	e_rs.stack_expiration_policy = Effect.StackExpirationPolicy.REMOVE_SINGLE
	e_rs.add_periodic_modifier(&"health", AttributeSet.ModifierOp.ADD, -5.0)
	var rs_ticks := {"n": 0}
	o_rs.effect_ticked.connect(func(_h: int, _eid: StringName, _c: int) -> void:
		rs_ticks["n"] = int(rs_ticks["n"]) + 1
	)
	o_rs.apply_effect(e_rs)
	o_rs.apply_effect(e_rs)
	o_rs.step(2.0)
	var rs_res := {
		"ticks": rs_ticks["n"],
		"health": o_rs.attributes.get_value(&"health"),
		"active": o_rs.active_effect_count(),
	}
	o_rs.free()
	return {
		"fps_30": _run_clock_sim(90, 3.0),
		"fps_60": _run_clock_sim(180, 3.0),
		"fps_144": _run_clock_sim(432, 3.0),
		"jump_1s": _run_clock_sim(1, 1.0),
		"fps_60_1s": _run_clock_sim(60, 1.0),
		"remove_single_periodic": rs_res,
	}


# --- 6. Owner freed mid-effect (freed source + freed target) ----------------------------------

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
	victim.step(0.5)
	caster.free()
	var source_after_free := victim.get_effect_source_node(h) == null
	# Applying a new effect with the freed caster as source must return INVALID_HANDLE (0).
	var freed_source_handle := victim.apply_effect(burn, caster)
	victim.step(1.5)
	var victim_hp := victim.attributes.get_value(&"health")
	var victim_active := victim.active_effect_count()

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
	var caster2_active := caster2.active_effect_count()
	caster2.free()
	victim.free()
	return {
		"source_null_after_free": source_after_free,
		"freed_source_handle": freed_source_handle,
		"victim_hp": victim_hp,
		"victim_active": victim_active,
		"freed_target_code": res_freed_target.get("code", ""),
		"mana_untouched": mana_untouched,
		"caster2_active": caster2_active,
	}


# --- 7. Lifecycle: pause, resume, stop, tree leave/re-enter, two instances at once ------------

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
	root.remove_child(o1)
	var proc_out_tree := o1.is_processing()
	root.add_child(o1)
	var proc_reentered := o1.is_processing()
	var speed_preserved := o1.attributes.get_value(&"speed") == 14.0
	var t_before_pause := o1.get_sim_time()
	paused = true
	await process_frame
	await process_frame
	var t_during_pause := o1.get_sim_time()
	paused = false
	await process_frame
	await process_frame
	var t_after_unpause := o1.get_sim_time()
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


# --- 8. Re-entrancy & exact listener timestamp ------------------------------------------------

func _check_reentrancy() -> Dictionary:
	var owner := _make_owner(&"reent")
	var e_tick := Effect.new()
	e_tick.effect_id = &"self_removing_dot"
	e_tick.duration_policy = Effect.DurationPolicy.TIMED
	e_tick.duration = 2.0
	e_tick.period = 0.5
	e_tick.add_periodic_modifier(&"health", AttributeSet.ModifierOp.ADD, -5.0)

	var e_follow := Effect.new()
	e_follow.effect_id = &"followup_timed"
	e_follow.duration_policy = Effect.DurationPolicy.TIMED
	e_follow.duration = 2.0
	e_follow.add_modifier(&"armor", AttributeSet.ModifierOp.ADD, 10.0)

	var state := {"ticks": 0, "followup_handle": 0, "removed_seen": 0, "tick_sim_time": -1.0}
	owner.effect_ticked.connect(func(h: int, eid: StringName, _n: int) -> void:
		if eid == &"self_removing_dot":
			state["ticks"] = int(state["ticks"]) + 1
			state["tick_sim_time"] = owner.get_sim_time()
			owner.remove_effect(h)
			state["followup_handle"] = owner.apply_effect(e_follow)
	)
	owner.effect_removed.connect(func(_h: int, _eid: StringName, _exp: bool) -> void:
		state["removed_seen"] = int(state["removed_seen"]) + 1
	)
	owner.apply_effect(e_tick)
	owner.step(1.5)  # ticks at 0.5, removes itself, applies followup_timed (expires at 2.5 -> rem 1.0)
	var out := {
		"ticks": state["ticks"],
		"tick_sim_time": state["tick_sim_time"],
		"followup_remaining": owner.get_effect_remaining(int(state["followup_handle"])),
		"removed_seen": state["removed_seen"],
		"health": owner.attributes.get_value(&"health"),
		"armor": owner.attributes.get_value(&"armor"),
		"active_effects": owner.active_effect_count(),
	}
	owner.free()
	return out


# --- 9. Invalid & hostile inputs: NaN, INF, tiny period, malformed save/replay ----------------

func _check_invalid_inputs() -> Dictionary:
	var owner := _make_owner(&"invalid")
	var inst_eff := Effect.new()
	inst_eff.effect_id = &"inst_only"
	inst_eff.duration_policy = Effect.DurationPolicy.INSTANT
	owner.register_effect(inst_eff)
	var ab_ok := Ability.new()
	ab_ok.ability_id = &"ab_ok"
	owner.grant_ability(ab_ok)
	owner.add_tag(&"keep_me")
	var live_before := JSON.stringify(owner.save_state())

	var bad_eff_empty := Effect.new()
	var bad_eff_nan := Effect.new()
	bad_eff_nan.effect_id = &"nan_dur"
	bad_eff_nan.duration_policy = Effect.DurationPolicy.TIMED
	bad_eff_nan.duration = NAN
	var bad_eff_inf := Effect.new()
	bad_eff_inf.effect_id = &"inf_per"
	bad_eff_inf.duration_policy = Effect.DurationPolicy.INFINITE
	bad_eff_inf.period = INF
	var bad_eff_tiny_per := Effect.new()
	bad_eff_tiny_per.effect_id = &"tiny_per"
	bad_eff_tiny_per.duration_policy = Effect.DurationPolicy.INFINITE
	bad_eff_tiny_per.period = 1.0e-300
	var bad_ab := Ability.new()
	bad_ab.ability_id = &"bad_cd"
	bad_ab.cooldown = -1.0

	var base_save := owner.save_state()
	var bad_saves: Array[Dictionary] = [
		{"schema": null},
		{"schema": 99},
	]
	var s_oid := base_save.duplicate(true)
	s_oid["owner_id"] = null
	bad_saves.append(s_oid)
	var s_lt := base_save.duplicate(true)
	s_lt["loose_tags"] = {"a": null}
	bad_saves.append(s_lt)
	var s_cd := base_save.duplicate(true)
	s_cd["cooldowns"] = {1: 2.0}
	bad_saves.append(s_cd)
	var s_eff_inst := base_save.duplicate(true)
	s_eff_inst["active_effects"] = [{"handle": 1, "effect_id": "inst_only", "stacks": 1}]
	bad_saves.append(s_eff_inst)
	var s_eff_null := base_save.duplicate(true)
	s_eff_null["active_effects"] = [{"handle": null, "effect_id": 123, "source_id": null, "stacks": 1}]
	bad_saves.append(s_eff_null)
	var s_dup_ab := base_save.duplicate(true)
	s_dup_ab["active_abilities"] = [{"ability_id": "ab_ok", "end_at": 2.0}, {"ability_id": "ab_ok", "end_at": 3.0}]
	bad_saves.append(s_dup_ab)
	var s_attr_ma := base_save.duplicate(true)
	(s_attr_ma["attributes"] as Dictionary)["health"]["max_attr"] = null
	bad_saves.append(s_attr_ma)
	var s_attr_cb := base_save.duplicate(true)
	(s_attr_cb["attributes"] as Dictionary)["health"]["clamp_base"] = "true"
	bad_saves.append(s_attr_cb)

	var all_bad_saves_rejected := true
	for bs: Dictionary in bad_saves:
		if bool(owner.load_state(bs)["ok"]):
			all_bad_saves_rejected = false
	var live_untouched := JSON.stringify(owner.save_state()) == live_before

	var bad_replays: Array[Array] = [
		[{"time": NAN, "owner_id": "invalid", "kind": "add_tag"}],
		[{"time": 0.0, "owner_id": null, "kind": 123}],
		[{"time": 0.0, "owner_id": "invalid", "kind": "activate_ability", "ability_id": "nonexistent"}],
	]
	var all_bad_replays_rejected := true
	for br: Array in bad_replays:
		if bool(AbilityOwner.replay_events({"invalid": owner}, br)["ok"]):
			all_bad_replays_rejected = false

	var res := {
		"empty_attr": not owner.attributes.define(&"", 1.0),
		"nan_base": not owner.attributes.define(&"x", NAN),
		"inf_base": not owner.attributes.set_base(&"speed", INF),
		"nan_mod": owner.attributes.add_modifier(&"speed", AttributeSet.ModifierOp.ADD, NAN) == AttributeSet.INVALID_HANDLE,
		"empty_effect": owner.apply_effect(bad_eff_empty) == AbilityOwner.INVALID_HANDLE,
		"nan_duration": owner.apply_effect(bad_eff_nan) == AbilityOwner.INVALID_HANDLE,
		"inf_period": owner.apply_effect(bad_eff_inf) == AbilityOwner.INVALID_HANDLE,
		"tiny_period": owner.apply_effect(bad_eff_tiny_per) == AbilityOwner.INVALID_HANDLE,
		"bad_ability": not owner.grant_ability(bad_ab),
		"empty_tag": not owner.add_tag(&""),
		"all_bad_saves_rejected": all_bad_saves_rejected,
		"live_untouched": live_untouched,
		"all_bad_replays_rejected": all_bad_replays_rejected,
	}
	owner.step(NAN)
	owner.step(INF)
	owner.step(-1.0)
	res["sim_time_clean"] = owner.get_sim_time() == 0.0
	owner.free()
	return res


# --- 10. Idle cost, empty shared_events binding, get_recent_events, debug panel ---------------

func _check_idle_and_debug_panel() -> Dictionary:
	var owner := _make_owner(&"dbg_hero")
	owner.record_events = true
	var shared: Array = []
	owner.set_event_sink(shared)
	var panel := DebugPanel.new()
	root.add_child(owner)
	root.add_child(panel)
	var panel_idle_unbound := not panel.is_processing()
	var owner_idle_init := not owner.is_processing()
	# Bind with an initially EMPTY shared array -> must still track later events!
	panel.bind(owner, shared)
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

	# Also verify get_recent_events returns only the requested tail.
	owner.clear_event_sink()
	for k in range(25):
		owner.add_tag(StringName("ev_%d" % k))
	var recent5 := owner.get_recent_events(5)
	var recent_tail_ok := recent5.size() == 5 and String(recent5[4].get("tag", "")) == "ev_24"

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
		"shared_events_shown": snap.contains("apply_effect"),
		"recent_tail_ok": recent_tail_ok,
		"freed_snapshot_ok": freed_snap.contains("(no owner)"),
	}


# --- 11. Co-op save/load (incl. buffed max_health, chains, WorldState) & full replay ----------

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

	var fortify := Effect.new()
	fortify.effect_id = &"fortify_max_hp"
	fortify.duration_policy = Effect.DurationPolicy.INFINITE
	fortify.add_modifier(&"max_health", AttributeSet.ModifierOp.ADD, 50.0)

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

	var guard := Ability.new()
	guard.ability_id = &"guard_stance"
	guard.active_duration = 5.0
	guard.ability_tags.assign([&"defensive"])

	owner.register_effect(burn)
	owner.register_effect(haste)
	owner.register_effect(fortify)
	owner.grant_ability(fireball)
	owner.grant_ability(rally)
	owner.grant_ability(guard)


func _check_coop_save_load_replay() -> Dictionary:
	var baseline := _coop_at_rate(0)
	var rates := {}
	for fps in [30, 60, 144]:
		rates[str(fps)] = _coop_at_rate(fps)
	baseline["rates"] = rates
	return baseline


func _step_pair(hero: AbilityOwner, boss: AbilityOwner, seconds: float, fps: int) -> void:
	var frames := maxi(1, roundi(seconds * fps))
	var delta := seconds / frames
	for _frame in frames:
		hero.step(delta)
		boss.step(delta)


func _coop_at_rate(fps: int) -> Dictionary:
	var shared_events: Array = []
	var hero := _make_owner(&"hero")
	var boss := _make_owner(&"boss")
	_register_coop_catalog(hero)
	_register_coop_catalog(boss)
	hero.record_events = true
	boss.record_events = true
	hero.set_event_sink(shared_events)
	boss.set_event_sink(shared_events)

	# Timeline exercises buffed max_health, active timed ability, loose tag, cancel, revoke, etc.
	hero.activate_ability(&"rally", hero)  # t=0.0: mana 85, speed 12.5
	hero.activate_ability(&"fireball", boss)  # t=0.0: mana 65, boss burn x1
	hero.activate_ability(&"guard_stance", hero)  # t=0.0: active timed ability
	hero.add_tag(&"party_leader")
	hero.apply_effect(hero._effect_catalog[&"fortify_max_hp"] as Effect)  # max_health -> 150
	hero.set_attribute_base(&"health", 140.0)  # healed above unbuffed 100!
	_step_pair(hero, boss, 1.0, fps)  # t=1.0: boss burn tick 1 -> hp 94
	hero.cancel_abilities_with_tags([&"defensive"])
	_step_pair(hero, boss, 0.5, fps)  # t=1.5: fireball off cooldown
	hero.activate_ability(&"fireball", boss)  # t=1.5: mana 45, boss burn x2
	_step_pair(hero, boss, 1.0, fps)  # t=2.5: boss burn tick 2 at x2 stacks (-12 -> 82 hp)

	var live_hero_json := JSON.stringify(hero.aaa_save_state())
	var live_boss_json := JSON.stringify(boss.aaa_save_state())

	# 1. Save / load via JSON round-trip (must preserve healed health 140.0 under buffed max_health 150.0!).
	var loaded_hero := _make_owner(&"hero")
	var loaded_boss := _make_owner(&"boss")
	_register_coop_catalog(loaded_hero)
	_register_coop_catalog(loaded_boss)
	var lh_res := loaded_hero.load_state(JSON.parse_string(live_hero_json) as Dictionary)
	var lb_res := loaded_boss.load_state(JSON.parse_string(live_boss_json) as Dictionary)
	var save_load_exact: bool = (
		bool(lh_res["ok"])
		and bool(lb_res["ok"])
		and JSON.stringify(loaded_hero.save_state()) == live_hero_json
		and JSON.stringify(loaded_boss.save_state()) == live_boss_json
		and loaded_hero.attributes.get_base(&"health") == 140.0
		and loaded_hero.attributes.get_value(&"health") == 140.0
	)

	# 2. Chained max_attribute topological clamp check (a -> b -> c: 80 -> 100 -> 50 => all 50).
	var chain_set := AttributeSet.new()
	var chain_res := chain_set.load_state({
		"a": {"base": 80.0, "min": 0.0, "max": null, "max_attr": "b", "clamp_base": true},
		"b": {"base": 100.0, "min": 0.0, "max": null, "max_attr": "c", "clamp_base": true},
		"c": {"base": 50.0, "min": 0.0, "max": 200.0, "max_attr": "", "clamp_base": true},
	})
	var chain_ok: bool = (
		bool(chain_res["ok"])
		and chain_set.get_base(&"a") == 50.0
		and chain_set.get_value(&"a") == 50.0
		and chain_set.get_base(&"b") == 50.0
	)

	# 3. Replay from recorded co-op event list on fresh owners.
	var rep_hero := _make_owner(&"hero")
	var rep_boss := _make_owner(&"boss")
	_register_coop_catalog(rep_hero)
	_register_coop_catalog(rep_boss)
	var rep_res := AbilityOwner.replay_events({"hero": rep_hero, "boss": rep_boss}, shared_events, 2.5)
	var replay_exact: bool = (
		bool(rep_res["ok"])
		and rep_hero.attributes.get_value(&"mana") == hero.attributes.get_value(&"mana")
		and rep_hero.attributes.get_value(&"health") == hero.attributes.get_value(&"health")
		and rep_hero.attributes.get_value(&"speed") == hero.attributes.get_value(&"speed")
		and rep_boss.attributes.get_value(&"health") == boss.attributes.get_value(&"health")
		and rep_boss.attributes.get_value(&"armor") == boss.attributes.get_value(&"armor")
		and rep_boss.get_tags() == boss.get_tags()
		and rep_hero.get_tags() == hero.get_tags()
		and rep_boss.active_effect_count() == boss.active_effect_count()
		and absf(rep_hero.get_cooldown_remaining(&"fireball") - hero.get_cooldown_remaining(&"fireball")) < 1.0e-6
	)

	# 4. Also verify stop_all_abilities, clear_all, and revoke_ability record & replay cleanly.
	var extra_events: Array = []
	var solo := _make_owner(&"solo")
	_register_coop_catalog(solo)
	solo.record_events = true
	solo.set_event_sink(extra_events)
	solo.activate_ability(&"guard_stance")
	solo.stop_all_abilities()
	solo.add_tag(&"tmp_tag")
	solo.clear_all()
	solo.revoke_ability(&"guard_stance")
	var solo_rep := _make_owner(&"solo")
	_register_coop_catalog(solo_rep)
	var solo_rep_res := AbilityOwner.replay_events({"solo": solo_rep}, extra_events, 0.0)
	var extra_replay_ok: bool = (
		bool(solo_rep_res["ok"])
		and not solo_rep.has_ability(&"guard_stance")
		and solo_rep.get_tags().is_empty()
		and solo_rep.active_effect_count() == 0
	)
	solo.free()
	solo_rep.free()

	var boss_tag_strs: Array[String] = []
	for bt: StringName in boss.get_tags():
		boss_tag_strs.append(String(bt))
	var summary := {
		"save_load_exact": save_load_exact,
		"chain_ok": chain_ok,
		"replay_ok": bool(rep_res["ok"]),
		"replay_exact": replay_exact,
		"extra_replay_ok": extra_replay_ok,
		"hero_mana": hero.attributes.get_value(&"mana"),
		"hero_health": hero.attributes.get_value(&"health"),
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


# --- 12. Performance: 1,000 owners x 5 effects (with health mod recalc + expirations) ---------

func _check_performance_1000_owners() -> Dictionary:
	var mem_before := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var owners: Array[AbilityOwner] = []
	var effects: Array[Effect] = []
	# 5 effects per owner: ongoing health modifier (so periodic ticks exercise full recalc),
	# speed percent buff, armor multiplier, staggered expiring armor buff (1.5s), and repeating DoT.
	var e0 := Effect.new()
	e0.effect_id = &"perf_hp_mod"
	e0.duration_policy = Effect.DurationPolicy.TIMED
	e0.duration = 6.0
	e0.add_modifier(&"health", AttributeSet.ModifierOp.ADD, 10.0)
	effects.append(e0)

	var e1 := Effect.new()
	e1.effect_id = &"perf_spd"
	e1.duration_policy = Effect.DurationPolicy.TIMED
	e1.duration = 7.0
	e1.add_modifier(&"speed", AttributeSet.ModifierOp.PERCENT_ADD, 0.1)
	effects.append(e1)

	var e2 := Effect.new()
	e2.effect_id = &"perf_arm_mul"
	e2.duration_policy = Effect.DurationPolicy.TIMED
	e2.duration = 8.0
	e2.add_modifier(&"armor", AttributeSet.ModifierOp.MULTIPLY, 1.05)
	effects.append(e2)

	var e3 := Effect.new()
	e3.effect_id = &"perf_expiring"
	e3.duration_policy = Effect.DurationPolicy.TIMED
	e3.duration = 1.5
	e3.add_modifier(&"armor", AttributeSet.ModifierOp.ADD, 5.0)
	effects.append(e3)

	var e4 := Effect.new()
	e4.effect_id = &"perf_dot"
	e4.duration_policy = Effect.DurationPolicy.TIMED
	e4.duration = 10.0
	e4.period = 0.5
	e4.add_periodic_modifier(&"health", AttributeSet.ModifierOp.ADD, -1.0)
	effects.append(e4)

	for i in range(1000):
		var o := _make_owner(StringName("p_%d" % i))
		for eff_item: Effect in effects:
			o.apply_effect(eff_item)
		o.step(float(i % 30) * (1.0 / 60.0))
		owners.append(o)
	var mem_after := int(Performance.get_monitor(Performance.MEMORY_STATIC))

	var dt := 1.0 / 60.0
	# Warm up caches and allocator pools for 10 frames before timing.
	for _warm in range(10):
		for o_warm: AbilityOwner in owners:
			o_warm.step(dt)

	var tick_times_ms: Array[float] = []
	tick_times_ms.resize(120)
	var max_ms := -1.0
	var max_frame_idx := 0
	var max_frame_wakes := 0
	var max_wakes_any_frame := 0
	for frame_idx in range(120):
		var wakes := 0
		for o_chk: AbilityOwner in owners:
			if o_chk.get_sim_time() + dt + AbilityOwner.TIME_EPS >= o_chk._next_wake_time:
				wakes += 1
		if wakes > max_wakes_any_frame:
			max_wakes_any_frame = wakes
		var t0 := Time.get_ticks_usec()
		for o_node: AbilityOwner in owners:
			o_node.step(dt)
		var elapsed_ms := float(Time.get_ticks_usec() - t0) / 1000.0
		tick_times_ms[frame_idx] = elapsed_ms
		if elapsed_ms > max_ms:
			max_ms = elapsed_ms
			max_frame_idx = frame_idx
			max_frame_wakes = wakes

	var sorted_ms: Array[float] = []
	sorted_ms.resize(120)
	var sum_ms := 0.0
	for idx_m in range(120):
		var ms := tick_times_ms[idx_m]
		sorted_ms[idx_m] = ms
		sum_ms += ms
	sorted_ms.sort()
	var mean_ms := sum_ms / float(sorted_ms.size())
	var p50_ms := sorted_ms[int(float(sorted_ms.size() - 1) * 0.50)]
	var p95_ms := sorted_ms[int(float(sorted_ms.size() - 1) * 0.95)]
	var p99_ms := sorted_ms[sorted_ms.size() - 2]
	var top5_ms: Array[float] = []
	for t_i in range(sorted_ms.size() - 5, sorted_ms.size()):
		top5_ms.append(sorted_ms[t_i])

	# Live static memory stability check over 60 further frames (leak guard).
	var mem_steady_0 := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	for _s in range(60):
		for o_node2: AbilityOwner in owners:
			o_node2.step(dt)
	var mem_steady_1 := int(Performance.get_monitor(Performance.MEMORY_STATIC))

	# owners[0]: 190 frames (3.167s): perf_expiring (1.5s) expired -> 4 active; 6 ticks -> health base=94, cur=100.
	var active_after_bench := owners[0].active_effect_count()
	var health_base_after_bench := owners[0].attributes.get_base(&"health")
	var health_cur_after_bench := owners[0].attributes.get_value(&"health")
	for o_free: AbilityOwner in owners:
		o_free.free()
	return {
		"owners": 1000,
		"effects_per_owner": 5,
		"ticks": 120,
		"cpu_ms": mean_ms,
		"cpu_ms_p50": p50_ms,
		"cpu_ms_p95": p95_ms,
		"cpu_ms_p99": p99_ms,
		"cpu_ms_max": max_ms,
		"max_frame_idx": max_frame_idx,
		"max_frame_wakes": max_frame_wakes,
		"max_wakes_any_frame": max_wakes_any_frame,
		"top5_ms": top5_ms,
		"memory_bytes": maxi(0, mem_after - mem_before),
		"steady_mem_delta_bytes": maxi(0, mem_steady_1 - mem_steady_0),
		"active_after_bench": active_after_bench,
		"health_base_after_bench": health_base_after_bench,
		"health_cur_after_bench": health_cur_after_bench,
	}


func _check_callback_and_clock_edges() -> Dictionary:
	var o := _make_owner(&"edges")
	var buff := Effect.new()
	buff.effect_id = &"speed_boost"
	buff.duration_policy = Effect.DurationPolicy.TIMED
	buff.duration = 2.0
	buff.add_modifier(&"speed", AttributeSet.ModifierOp.ADD, 10.0)
	buff.granted_tags.assign([&"boost"])
	o.attributes.attribute_changed.connect(func(_a: StringName, _old: float, _new: float) -> void:
		o.clear_all(), CONNECT_ONE_SHOT)
	o.apply_effect(buff)
	var after_clear := o.attributes.get_value(&"speed")
	var no_boost := not o.has_tag(&"boost") and o.active_effect_count() == 0
	o.free()

	var actor := _make_owner(&"actor")
	var channel := Ability.new()
	channel.ability_id = &"channel"
	channel.active_duration = 1.0
	channel.ability_tags.assign([&"first", &"shared", &"last"])
	actor.grant_ability(channel)
	actor.add_tag(&"shared")
	actor.tag_changed.connect(func(tag: StringName, count: int) -> void:
		if tag == &"first" and count == 1:
			actor.cancel_ability(&"channel"), CONNECT_ONE_SHOT)
	actor.activate_ability(&"channel")
	var tags_ok := not actor.is_ability_active(&"channel") and actor.has_tag(&"shared") and not actor.has_tag(&"last")
	actor.remove_tag(&"shared")
	tags_ok = tags_ok and not actor.has_tag(&"shared") and not actor.has_tag(&"first")
	actor.free()

	var live := _make_owner(&"cap")
	var restored := _make_owner(&"cap")
	var debuff := Effect.new()
	debuff.effect_id = &"cap_reduction"
	debuff.duration_policy = Effect.DurationPolicy.TIMED
	debuff.duration = 1.0
	debuff.add_modifier(&"max_health", AttributeSet.ModifierOp.ADD, -50.0)
	live.register_effect(debuff)
	restored.register_effect(debuff)
	live.apply_effect(debuff)
	var loaded := restored.load_state(live.save_state())
	var capped := restored.attributes.get_value(&"health")
	live.step(1.0)
	restored.step(1.0)
	var recovered := restored.attributes.get_value(&"health")
	var expected := live.attributes.get_value(&"health")
	live.free()
	restored.free()

	var clock := _make_owner(&"clock")
	var timeline := [
		{"time": 1.0, "kind": "add_tag", "owner_id": "clock", "tag": "now"},
		{"time": 2.0, "kind": "add_tag", "owner_id": "clock", "tag": "later"},
	]
	var cut := AbilityOwner.replay_events({"clock": clock}, timeline, 1.0)
	var cutoff_ok := bool(cut["ok"]) and clock.get_sim_time() == 1.0 and clock.has_tag(&"now") and not clock.has_tag(&"later")
	clock.free()

	var burst := _make_owner(&"burst")
	var pulse := Effect.new()
	pulse.effect_id = &"pulse"
	pulse.period = 0.001
	pulse.duration_policy = Effect.DurationPolicy.TIMED
	pulse.duration = 1.1
	var ticks := [0]
	burst.effect_ticked.connect(func(_h: int, _id: StringName, _n: int) -> void:
		ticks[0] += 1)
	burst.apply_effect(pulse)
	burst.step(1.1)
	var finished := burst.active_effect_count() == 0
	burst.free()

	var backlog := _make_owner(&"backlog")
	var resume := _make_owner(&"backlog")
	pulse.duration = 4.5
	backlog.register_effect(pulse)
	resume.register_effect(pulse)
	var total := [0]
	var on_tick := func(_h: int, _id: StringName, _n: int) -> void:
		total[0] += 1
	backlog.effect_ticked.connect(on_tick)
	resume.effect_ticked.connect(on_tick)
	backlog.apply_effect(pulse)
	backlog.step(4.5)
	var deferred: bool = total[0] == 4096 and is_equal_approx(backlog.get_sim_time(), 4.096)
	var resumed := resume.load_state(backlog.save_state())
	resume.step(0.1)
	var caught_up: bool = bool(resumed["ok"]) and total[0] == 4500 and is_equal_approx(resume.get_sim_time(), 4.6) and resume.active_effect_count() == 0
	var replay := _make_owner(&"backlog")
	replay.register_effect(pulse)
	var replay_loaded := replay.load_state(backlog.save_state())
	var replayed := replay.replay_events_on_self([], 4.5)
	var exact: bool = replay_loaded["ok"] and replayed["ok"] and is_equal_approx(replay.get_sim_time(), 4.5) and replay.active_effect_count() == 0
	replay.free()
	backlog.free()
	resume.free()

	var boundary := _make_owner(&"boundary")
	pulse.duration = 4.096
	boundary.apply_effect(pulse)
	var first_try := boundary.replay_events_on_self([], 4.096)
	var retry := boundary.replay_events_on_self([], 4.096)
	var drained: bool = not first_try["ok"] and retry["ok"] and boundary.active_effect_count() == 0
	boundary.free()

	var idle := _make_owner(&"idle")
	root.add_child(idle)
	pulse.duration = 4.095
	idle.apply_effect(pulse)
	idle.step(4.5)
	var idle_after_limit := not idle.is_processing() and is_equal_approx(idle.get_sim_time(), 4.5)
	idle.free()
	var definitions := AttributeSet.new()
	var cycle_rejected := definitions.define(&"a", 1.0, 0, INF, &"b") and not definitions.define(&"b", 1.0, 0, INF, &"a")
	return {"after_clear": after_clear, "no_boost": no_boost, "tags_ok": tags_ok,
		"loaded": loaded["ok"], "capped": capped, "recovered": recovered, "expected": expected,
		"cutoff_ok": cutoff_ok, "ticks": ticks[0], "finished": finished, "cycle_rejected": cycle_rejected,
		"deferred": deferred, "caught_up": caught_up, "exact": exact,
		"drained": drained, "idle": idle_after_limit}
