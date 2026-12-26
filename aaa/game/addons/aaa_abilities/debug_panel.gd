class_name AaaAbilityDebugPanel
extends PanelContainer
## Event-driven debug overlay for an `AaaAbilityOwner` (attributes, tags, effects, cooldowns, events).
##
## Zero idle cost: `_process` stays disabled whenever the panel is hidden, outside the tree,
## unbound, or watching an owner with no active timers. Discrete changes refresh via the owner's
## `state_changed` signal; live timer readouts refresh at `refresh_interval` only while visible
## and timers are running.

const AbilityOwner := preload("res://addons/aaa_abilities/ability_owner.gd")

@export_range(0.02, 2.0, 0.02, "suffix:s") var refresh_interval: float = 0.1
@export_range(1, 50, 1) var max_event_lines: int = 10

var _owner_ref: WeakRef = null
var _event_source: Array = []
var _use_event_source: bool = false
var _accum: float = 0.0
var _ui_ready: bool = false
var _header_label: Label
var _body_label: Label
var _last_snapshot: String = ""


func _init() -> void:
	set_process(false)
	set_physics_process(false)


func _ready() -> void:
	set_physics_process(false)
	_ensure_ui()
	_sync_processing()
	if is_visible_in_tree():
		refresh()


func _enter_tree() -> void:
	_ensure_ui()
	_sync_processing()
	if is_visible_in_tree():
		refresh()


func _exit_tree() -> void:
	set_process(false)


func _notification(what: int) -> void:
	if what == NOTIFICATION_VISIBILITY_CHANGED:
		_sync_processing()
		if is_inside_tree() and is_visible_in_tree():
			refresh()


func _process(delta: float) -> void:
	var owner_node := _get_owner()
	if owner_node == null or not is_visible_in_tree() or not owner_node.has_active_timers():
		set_process(false)
		return
	_accum += delta
	if _accum >= refresh_interval:
		_accum = 0.0
		refresh()


## Binds this panel to `owner_node` (or unbinds when `null`). Safe across freed owners.
func bind(owner_node: Variant, shared_events: Variant = null) -> void:
	var prev := _get_owner()
	if prev != null and prev.state_changed.is_connected(_on_owner_state_changed):
		prev.state_changed.disconnect(_on_owner_state_changed)
	_owner_ref = null
	_use_event_source = shared_events is Array
	_event_source = shared_events as Array if _use_event_source else []
	if typeof(owner_node) != TYPE_NIL and is_instance_valid(owner_node) and owner_node is AbilityOwner:
		var resolved := owner_node as AbilityOwner
		_owner_ref = weakref(resolved)
		if not resolved.state_changed.is_connected(_on_owner_state_changed):
			resolved.state_changed.connect(_on_owner_state_changed)
	_accum = 0.0
	_ensure_ui()
	_sync_processing()
	refresh()


func unbind() -> void:
	bind(null)


## Rebuilds the displayed text immediately (usable headless or before capturing a proof frame).
func refresh() -> void:
	_ensure_ui()
	var owner_node := _get_owner()
	if owner_node == null:
		_header_label.text = "Abilities: (no owner)"
		_body_label.text = "Bind an AaaAbilityOwner to inspect attributes, effects, tags and events."
		_last_snapshot = _header_label.text + "\n" + _body_label.text
		set_process(false)
		return
	var oid := String(owner_node.owner_id)
	if oid.is_empty():
		oid = String(owner_node.name)
	_header_label.text = "Abilities: %s   t=%.2fs" % [oid, owner_node.get_sim_time()]

	var lines: PackedStringArray = PackedStringArray()
	lines.append("[Attributes]")
	var names := owner_node.attributes.attribute_names()
	if names.is_empty():
		lines.append("  (none)")
	else:
		for attr_name: StringName in names:
			var cur := owner_node.attributes.get_value(attr_name)
			var base_v := owner_node.attributes.get_base(attr_name)
			lines.append("  %s: %.2f (base %.2f)" % [String(attr_name), cur, base_v])

	lines.append("[Tags]")
	var tags := owner_node.get_tags()
	if tags.is_empty():
		lines.append("  (none)")
	else:
		var tag_strs: PackedStringArray = PackedStringArray()
		for t: StringName in tags:
			tag_strs.append(String(t))
		lines.append("  " + ", ".join(tag_strs))

	lines.append("[Active Effects]")
	var effs := owner_node.get_active_effects_summary()
	if effs.is_empty():
		lines.append("  (none)")
	else:
		for e: Dictionary in effs:
			var rem_v: Variant = e["remaining"]
			var rem_s := "inf" if rem_v == null else "%.2fs" % float(rem_v)
			var per_f := float(e["period"])
			var per_s := " every %.2fs" % per_f if per_f > 0.0 else ""
			lines.append("  #%d %s x%d (%s%s)" % [int(e["handle"]), String(e["effect_id"]), int(e["stacks"]), rem_s, per_s])

	lines.append("[Abilities]")
	var abs_list := owner_node.get_abilities_summary()
	if abs_list.is_empty():
		lines.append("  (none)")
	else:
		for a: Dictionary in abs_list:
			var status := "ready"
			if bool(a["active"]):
				status = "ACTIVE %.2fs" % float(a["active_remaining"])
			elif float(a["cooldown_remaining"]) > 0.0:
				status = "CD %.2fs" % float(a["cooldown_remaining"])
			lines.append("  %s: %s" % [String(a["ability_id"]), status])

	lines.append("[Events]")
	var evs: Array = _event_source if _use_event_source else owner_node.get_recent_events(max_event_lines)
	if evs.is_empty():
		lines.append("  (none)")
	else:
		var start_idx := maxi(0, evs.size() - max_event_lines)
		for idx in range(start_idx, evs.size()):
			var ev := evs[idx] as Dictionary
			lines.append("  #%d t=%.2f %s %s" % [
				int(ev.get("seq", idx + 1)),
				float(ev.get("time", 0.0)),
				String(ev.get("owner_id", "")),
				String(ev.get("kind", "")),
			])

	_body_label.text = "\n".join(lines)
	_last_snapshot = _header_label.text + "\n" + _body_label.text
	_sync_processing()


func snapshot_text() -> String:
	return _last_snapshot


func _on_owner_state_changed() -> void:
	_sync_processing()
	if is_inside_tree() and is_visible_in_tree():
		refresh()


func _get_owner() -> AbilityOwner:
	if _owner_ref == null:
		return null
	var obj: Variant = _owner_ref.get_ref()
	if typeof(obj) == TYPE_NIL or not is_instance_valid(obj):
		_owner_ref = null
		return null
	return obj as AbilityOwner


func _sync_processing() -> void:
	var owner_node := _get_owner()
	var want := (
		owner_node != null
		and is_inside_tree()
		and is_visible_in_tree()
		and owner_node.has_active_timers()
	)
	if is_processing() != want:
		set_process(want)


func _ensure_ui() -> void:
	if _ui_ready:
		return
	_ui_ready = true
	custom_minimum_size = Vector2(360.0, 220.0)
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.08, 0.09, 0.12, 0.88)
	style.border_color = Color(0.32, 0.42, 0.56, 0.95)
	style.set_border_width_all(1)
	style.set_corner_radius_all(6)
	style.set_content_margin_all(10)
	add_theme_stylebox_override(&"panel", style)
	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override(&"separation", 6)
	add_child(vbox)
	_header_label = Label.new()
	_header_label.add_theme_font_size_override(&"font_size", 16)
	_header_label.add_theme_color_override(&"font_color", Color(0.92, 0.96, 1.0))
	vbox.add_child(_header_label)
	vbox.add_child(HSeparator.new())
	_body_label = Label.new()
	_body_label.add_theme_font_size_override(&"font_size", 13)
	_body_label.add_theme_color_override(&"font_color", Color(0.84, 0.89, 0.95))
	vbox.add_child(_body_label)
