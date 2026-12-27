class_name AaaUiAudit
extends RefCounted
## Gamepad focus navigation, popup focus restoration, pseudo-localization clipping and screen-reader name
## auditor for Godot UI scenes (G22, G23).
##
## Zero cost when unused: not an autoload, allocates nothing until `audit()` is called, and its optional
## `FocusOverlay` debug view disables `_process` and `_physics_process` (0 ms/frame and 0 B/frame when idle).
##
## Fault kinds reported in `result["faults"]`:
## - `unreachable_control`: visible interactive Control unreachable by D-pad from initial focus.
## - `focus_trap`: terminal strongly-connected component strictly smaller than the reachable set (dead end or trap cycle).
## - `popup_focus_lost`: closing a popup (Window/Popup or Control modal) left the viewport without a valid focus owner.
## - `clipped_label`: Label, Button or RichTextLabel overflows its box, a `clip_contents` ancestor, or the viewport
##   after deterministic pseudo-localization (accented, expanded text).
## - `missing_screen_reader_name`: focusable or interactive Control with an empty AccessKit screen-reader name.

const FAULT_UNREACHABLE := "unreachable_control"
const FAULT_TRAP := "focus_trap"
const FAULT_POPUP_FOCUS_LOST := "popup_focus_lost"
const FAULT_POPUP_NOT_CLOSED := "popup_not_closed"
const FAULT_CLIPPED := "clipped_label"
const FAULT_NO_SR_NAME := "missing_screen_reader_name"
const FAULT_NO_INITIAL_FOCUS := "missing_initial_focus"

const DEFAULT_EXPANSION := 0.4
const BUDGET_50_CONTROLS_MS := 60000.0
const OVERFLOW_EPSILON_PX := 2.0

const _DIRECTIONS: Array[Dictionary] = [
	{"name": "up", "button": JOY_BUTTON_DPAD_UP},
	{"name": "down", "button": JOY_BUTTON_DPAD_DOWN},
	{"name": "left", "button": JOY_BUTTON_DPAD_LEFT},
	{"name": "right", "button": JOY_BUTTON_DPAD_RIGHT},
]
## Latin-1 Supplement accents present in Godot's built-in fallback font so glyph widths are real in headless runs.
const _ACCENT_MAP := {
	"a": "á", "c": "ç", "d": "ð", "e": "é", "i": "î", "n": "ñ", "o": "ö", "p": "þ", "s": "ß", "u": "û", "y": "ÿ",
	"A": "Á", "C": "Ç", "D": "Ð", "E": "É", "I": "Î", "N": "Ñ", "O": "Ö", "P": "Þ", "U": "Û", "Y": "Ý",
}
const _PAD_CYCLE := "áéîöûñçÿ"


## Deterministically produces accented, expanded pseudo-localized text wrapped in `[...]`. Preserves printf
## (`%s`, `%0.1f`) and brace (`{0}`) placeholders, plus BBCode tags when `preserve_bbcode` is true.
static func pseudo_localize(text: String, expansion: float = DEFAULT_EXPANSION, preserve_bbcode: bool = false) -> String:
	if text.strip_edges().is_empty():
		return text
	var out := ""
	var visible := 0
	var i := 0
	var n := text.length()
	while i < n:
		var ch := text.substr(i, 1)
		if preserve_bbcode and ch == "[":
			var end_bb := text.find("]", i + 1)
			if end_bb > i:
				out += text.substr(i, end_bb - i + 1)
				i = end_bb + 1
				continue
		if ch == "{":
			var end_br := text.find("}", i + 1)
			if end_br > i:
				out += text.substr(i, end_br - i + 1)
				i = end_br + 1
				continue
		if ch == "%" and i + 1 < n:
			if text.substr(i + 1, 1) == "%":
				out += "%%"
				i += 2
				continue
			var j := i + 1
			while j < n and text.substr(j, 1) in "+-0123456789.*":
				j += 1
			if j < n and text.substr(j, 1) in "sdifouxXegc":
				out += text.substr(i, j - i + 1)
				i = j + 1
				continue
		out += str(_ACCENT_MAP.get(ch, ch))
		visible += 1
		i += 1
	var pad := ""
	if expansion > 0.0:
		var pad_len := maxi(4, int(ceil(float(maxi(visible, 1)) * expansion)))
		pad = " "
		var clen := _PAD_CYCLE.length()
		for k in range(pad_len):
			pad += _PAD_CYCLE.substr(k % clen, 1)
	return "[%s%s]" % [out, pad]


## Runs the full UI audit on `root`: D-pad focus walk, trap detection, screen-reader names, popup close focus
## restoration, and pseudo-localized clipping checks. Returns a JSON-safe report Dictionary.
static func audit(root: Node, options: Dictionary = {}) -> Dictionary:
	var t0 := Time.get_ticks_usec()
	var mem_before := OS.get_static_memory_usage()
	var peak_before := OS.get_static_memory_peak_usage()

	var expansion := float(options.get("expansion", DEFAULT_EXPANSION))
	var test_popups := bool(options.get("test_popups", true))
	var keep_pseudo := bool(options.get("keep_pseudo_loc", false))
	var skip_names: Array[String] = ["quit", "exit"]
	if options.has("skip_button_names"):
		var raw_skip: Array = options["skip_button_names"]
		for item: Variant in raw_skip:
			skip_names.append(str(item).to_lower())

	var tree := root.get_tree()
	var viewport := root.get_viewport()
	var vp_rect := viewport.get_visible_rect() if viewport != null else Rect2(Vector2.ZERO, Vector2(1280, 720))
	if tree != null:
		await tree.process_frame
		await tree.process_frame

	var all_controls: Array[Control] = []
	_collect_visible_controls(root, all_controls)
	var interactive: Array[Control] = []
	var focusable_all: Array[Control] = []
	for ctrl in all_controls:
		if _is_interactive_control(ctrl):
			interactive.append(ctrl)
		if _can_pad_focus(ctrl):
			focusable_all.append(ctrl)

	var faults: Array[Dictionary] = []
	var edges: Array[Dictionary] = []
	var reachable: Dictionary[Control, bool] = {}
	var initial_focus: Control = null
	var initial_focus_missing := false
	if viewport != null and not focusable_all.is_empty():
		var init_res := _resolve_initial_focus(root, viewport, focusable_all)
		initial_focus = init_res["control"] as Control
		initial_focus_missing = bool(init_res["missing"])
		if initial_focus_missing and initial_focus != null:
			faults.append(_make_fault(
				FAULT_NO_INITIAL_FOCUS,
				root,
				initial_focus,
				"menu has no initial focus and did not focus any control on D-pad input"
			))
		if initial_focus != null:
			var saved_state := _snapshot_interactive_state(all_controls)
			_walk_focus_bfs(root, root, viewport, initial_focus, reachable, edges)
			_restore_interactive_state(saved_state)
			_detect_focus_traps(root, reachable, edges, faults)

	for ctrl in interactive:
		if not reachable.has(ctrl):
			var mode := ctrl.get_focus_mode_with_override()
			var reason := "no D-pad path from initial focus '%s'" % _rel_path(root, initial_focus)
			if mode == Control.FOCUS_NONE:
				reason = "focus_mode is FOCUS_NONE (cannot receive gamepad focus)"
			elif mode == Control.FOCUS_CLICK:
				reason = "focus_mode is FOCUS_CLICK (mouse-only, unreachable by gamepad)"
			elif mode == Control.FOCUS_ACCESSIBILITY:
				reason = "focus_mode is FOCUS_ACCESSIBILITY (screen-reader only, unreachable by gamepad)"
			elif initial_focus == null:
				reason = "no focusable control found to start pad navigation"
			faults.append(_make_fault(FAULT_UNREACHABLE, root, ctrl, reason))

	var sr_names: Dictionary[Control, String] = {}
	for ctrl in all_controls:
		var sr := effective_screen_reader_name(ctrl)
		sr_names[ctrl] = sr
		if _requires_screen_reader_name(ctrl) and sr.strip_edges().is_empty():
			faults.append(_make_fault(FAULT_NO_SR_NAME, root, ctrl, "%s has no screen-reader name" % ctrl.get_class()))

	var popups_tested: Array[Dictionary] = []
	if test_popups and viewport != null and tree != null:
		await _audit_popups(root, viewport, tree, reachable, skip_names, expansion, popups_tested, faults)
		if initial_focus != null and is_instance_valid(initial_focus) and initial_focus.is_visible_in_tree():
			initial_focus.grab_focus()

	var pseudo_records: Dictionary[Control, Dictionary] = {}
	var originals := _apply_pseudo_localization(all_controls, expansion, pseudo_records)
	if tree != null and not originals.is_empty():
		await tree.process_frame
		await tree.process_frame

	for ctrl in all_controls:
		if not is_instance_valid(ctrl) or not ctrl.is_visible_in_tree():
			continue
		var clip := _check_text_clipping(root, ctrl, vp_rect)
		if not clip.is_empty():
			var fault := _make_fault(FAULT_CLIPPED, root, ctrl, str(clip["message"]))
			fault["measured_px"] = clip["measured_px"]
			fault["available_px"] = clip["available_px"]
			fault["text"] = clip["text"]
			if clip.has("clipped_by"):
				fault["clipped_by"] = clip["clipped_by"]
			faults.append(fault)

	if not keep_pseudo:
		for entry in originals:
			var c: Control = entry["ctrl"] as Control
			if is_instance_valid(c):
				c.set(&"text", str(entry["value"]))
		if tree != null and not originals.is_empty():
			await tree.process_frame

	var control_entries: Array[Dictionary] = []
	for ctrl in all_controls:
		if not is_instance_valid(ctrl):
			continue
		var rec: Dictionary = pseudo_records.get(ctrl, {})
		control_entries.append({
			"path": _rel_path(root, ctrl), "type": ctrl.get_class(), "rect": _rect_array(ctrl.get_global_rect()),
			"interactive": ctrl in interactive, "focusable": ctrl in focusable_all, "reachable": reachable.has(ctrl),
			"screen_reader_name": str(sr_names.get(ctrl, "")),
			"text": str(rec.get("original", "")), "pseudo_text": str(rec.get("pseudo", "")),
		})

	var counts := {
		FAULT_UNREACHABLE: 0, FAULT_TRAP: 0, FAULT_POPUP_FOCUS_LOST: 0, FAULT_POPUP_NOT_CLOSED: 0,
		FAULT_CLIPPED: 0, FAULT_NO_SR_NAME: 0, FAULT_NO_INITIAL_FOCUS: 0,
	}
	for f in faults:
		var k := str(f["kind"])
		counts[k] = int(counts.get(k, 0)) + 1

	var cpu_ms := (Time.get_ticks_usec() - t0) / 1000.0
	return {
		"ok": faults.is_empty(),
		"viewport": [int(round(vp_rect.size.x)), int(round(vp_rect.size.y))],
		"initial_focus": _rel_path(root, initial_focus) if initial_focus != null else "",
		"initial_focus_missing": initial_focus_missing,
		"controls": control_entries, "edges": edges, "popups": popups_tested,
		"faults": faults, "fault_counts": counts,
		"stats": {
			"controls_total": control_entries.size(), "interactive_total": interactive.size(),
			"reachable_total": reachable.size(), "edges_total": edges.size(),
			"popups_tested": popups_tested.size(), "pseudo_loc_checked": originals.size(),
			"cpu_ms": snappedf(cpu_ms, 0.01),
			"memory_bytes": maxi(0, OS.get_static_memory_usage() - mem_before),
			"peak_memory_bytes": maxi(0, OS.get_static_memory_peak_usage() - peak_before),
		},
	}


## Creates a zero-overhead live debug overlay that draws the focus graph and faults over the UI.
static func create_overlay(report: Dictionary) -> FocusOverlay:
	var overlay := FocusOverlay.new()
	overlay.set_report(report)
	return overlay


## Effective screen-reader name matching Godot 4.7's AccessKit resolution plus `accessibility_labeled_by_nodes`.
static func effective_screen_reader_name(ctrl: Control) -> String:
	if not ctrl.accessibility_name.strip_edges().is_empty():
		return ctrl.accessibility_name.strip_edges()
	for target_path: NodePath in ctrl.accessibility_labeled_by_nodes:
		var target := ctrl.get_node_or_null(target_path)
		if target is Control:
			var tc := target as Control
			if not tc.accessibility_name.strip_edges().is_empty():
				return tc.accessibility_name.strip_edges()
			if tc is Label and not (tc as Label).text.strip_edges().is_empty():
				return (tc as Label).text.strip_edges()
			if tc is RichTextLabel and not (tc as RichTextLabel).get_parsed_text().strip_edges().is_empty():
				return (tc as RichTextLabel).get_parsed_text().strip_edges()
	if ctrl is Button:
		var btn := ctrl as Button
		return btn.text.strip_edges() if not btn.text.strip_edges().is_empty() else btn.tooltip_text.strip_edges()
	if ctrl is LinkButton:
		return (ctrl as LinkButton).text.strip_edges()
	if ctrl is LineEdit:
		return (ctrl as LineEdit).placeholder_text.strip_edges()
	if ctrl is TextEdit:
		return (ctrl as TextEdit).placeholder_text.strip_edges()
	return ""


# --- focus traversal and Tarjan SCC trap detection -----------------------------------------------------------

static func _resolve_initial_focus(root: Node, viewport: Viewport, focusable: Array[Control]) -> Dictionary:
	var cur := viewport.gui_get_focus_owner()
	if cur != null and _is_descendant_or_self(root, cur) and cur.is_visible_in_tree():
		return {"control": cur, "missing": false}
	_send_pad_button(JOY_BUTTON_DPAD_DOWN)
	cur = viewport.gui_get_focus_owner()
	if cur != null and _is_descendant_or_self(root, cur) and cur.is_visible_in_tree():
		return {"control": cur, "missing": false}
	focusable[0].grab_focus()
	var fallback := viewport.gui_get_focus_owner() if viewport.gui_get_focus_owner() != null else focusable[0]
	return {"control": fallback, "missing": true}


static func _snapshot_interactive_state(controls: Array[Control]) -> Dictionary:
	var ranges: Dictionary[Range, float] = {}
	var tabs: Dictionary[TabBar, int] = {}
	for ctrl in controls:
		if ctrl is Range:
			ranges[ctrl as Range] = (ctrl as Range).value
		elif ctrl is TabBar:
			tabs[ctrl as TabBar] = (ctrl as TabBar).current_tab
	return {"ranges": ranges, "tabs": tabs}


static func _restore_interactive_state(saved: Dictionary) -> void:
	var ranges: Dictionary = saved["ranges"]
	for r_var: Variant in ranges:
		var r := r_var as Range
		if is_instance_valid(r):
			r.set_value_no_signal(float(ranges[r_var]))
	var tabs: Dictionary = saved["tabs"]
	for t_var: Variant in tabs:
		var t := t_var as TabBar
		if is_instance_valid(t) and t.current_tab != int(tabs[t_var]):
			t.current_tab = int(tabs[t_var])


static func _walk_focus_bfs(
	path_root: Node, scope_root: Node, viewport: Viewport, start: Control,
	reachable: Dictionary[Control, bool], edges: Array[Dictionary],
) -> void:
	var queue: Array[Control] = [start]
	reachable[start] = true
	var idx := 0
	while idx < queue.size():
		var u := queue[idx]
		idx += 1
		if not is_instance_valid(u) or not u.is_visible_in_tree():
			continue
		var u_path := _rel_path(path_root, u)
		for dir_spec in _DIRECTIONS:
			if viewport.gui_get_focus_owner() != u:
				u.grab_focus()
			if u is LineEdit and (u as LineEdit).is_editing():
				(u as LineEdit).unedit()
			_send_pad_button(dir_spec["button"] as JoyButton)
			var v := viewport.gui_get_focus_owner()
			if v != null and is_instance_valid(v) and v != u and _is_descendant_or_self(scope_root, v) and v.is_visible_in_tree():
				edges.append({"from": u_path, "to": _rel_path(path_root, v), "direction": str(dir_spec["name"])})
				if not reachable.has(v):
					reachable[v] = true
					queue.append(v)


static func _detect_focus_traps(
	root: Node, reachable: Dictionary[Control, bool], edges: Array[Dictionary], faults: Array[Dictionary],
) -> void:
	if reachable.size() <= 1:
		return
	var path_to_ctrl: Dictionary[String, Control] = {}
	var nodes: Array[String] = []
	var adj: Dictionary[String, Array] = {}
	for ctrl: Control in reachable:
		var p := _rel_path(root, ctrl)
		path_to_ctrl[p] = ctrl
		nodes.append(p)
		adj[p] = []
	nodes.sort()
	for edge in edges:
		var u := str(edge["from"])
		var v := str(edge["to"])
		if adj.has(u) and adj.has(v) and not (v in adj[u]):
			adj[u].append(v)

	var state := {"idx": 0}
	var indices: Dictionary[String, int] = {}
	var lowlink: Dictionary[String, int] = {}
	var on_stack: Dictionary[String, bool] = {}
	var stack: Array[String] = []
	var sccs: Array = []
	for node_path in nodes:
		if not indices.has(node_path):
			_tarjan(node_path, adj, state, indices, lowlink, on_stack, stack, sccs)

	var comp_id: Dictionary[String, int] = {}
	for cid in range(sccs.size()):
		var comp_items: Array = sccs[cid]
		for member: Variant in comp_items:
			comp_id[str(member)] = cid
	for cid in range(sccs.size()):
		var comp: Array = sccs[cid]
		if comp.size() >= nodes.size():
			continue
		var has_exit := false
		for member: Variant in comp:
			for nxt: Variant in adj[str(member)]:
				if int(comp_id[str(nxt)]) != cid:
					has_exit = true
					break
			if has_exit:
				break
		if not has_exit:
			var trapped: Array[String] = []
			for member: Variant in comp:
				trapped.append(str(member))
			trapped.sort()
			for tp in trapped:
				var msg := (
					"gamepad focus cannot leave '%s' (dead end)" % tp
					if trapped.size() == 1
					else "gamepad focus is trapped in cycle %s" % JSON.stringify(trapped)
				)
				var fault := _make_fault(FAULT_TRAP, root, path_to_ctrl[tp], msg)
				fault["trap_nodes"] = trapped
				faults.append(fault)


static func _tarjan(
	v: String, adj: Dictionary[String, Array], state: Dictionary, indices: Dictionary[String, int],
	lowlink: Dictionary[String, int], on_stack: Dictionary[String, bool], stack: Array[String], sccs: Array,
) -> void:
	var cur := int(state["idx"])
	state["idx"] = cur + 1
	indices[v] = cur
	lowlink[v] = cur
	stack.append(v)
	on_stack[v] = true
	for w_var: Variant in adj[v]:
		var w := str(w_var)
		if not indices.has(w):
			_tarjan(w, adj, state, indices, lowlink, on_stack, stack, sccs)
			lowlink[v] = mini(lowlink[v], lowlink[w])
		elif on_stack.get(w, false):
			lowlink[v] = mini(lowlink[v], indices[w])
	if lowlink[v] == indices[v]:
		var comp: Array[String] = []
		while true:
			var popped: String = stack.pop_back()
			on_stack[popped] = false
			comp.append(popped)
			if popped == v:
				break
		sccs.append(comp)


# --- popup open / close focus restoration --------------------------------------------------------------------

static func _audit_popups(
	root: Node, viewport: Viewport, tree: SceneTree, reachable: Dictionary[Control, bool],
	skip_names: Array[String], expansion: float, popups_tested: Array[Dictionary], faults: Array[Dictionary],
) -> void:
	var buttons: Array[BaseButton] = []
	for ctrl: Control in reachable:
		if ctrl is BaseButton and not (ctrl as BaseButton).disabled and not _should_skip_popup(ctrl, skip_names):
			buttons.append(ctrl as BaseButton)
	for btn in buttons:
		if not is_instance_valid(btn) or not btn.is_visible_in_tree():
			continue
		var before_wins: Dictionary[Window, bool] = {}
		_collect_visible_windows(root, before_wins)
		var before_ctrls := _visible_control_set(root)
		var prev_pressed := btn.button_pressed

		btn.grab_focus()
		if not btn.has_focus():
			continue
		_send_ui_action(&"ui_accept")
		await tree.process_frame

		var opened_win := _find_new_window(root, before_wins)
		var new_ctrls := _find_new_controls(root, before_ctrls)
		if opened_win == null and new_ctrls.is_empty():
			if btn.toggle_mode and btn.button_pressed != prev_pressed:
				btn.set_pressed_no_signal(prev_pressed)
			continue

		var popup_node: Node = opened_win if opened_win != null else _popup_root(root, new_ctrls[0], before_ctrls)
		var popup_path := _rel_path(root, popup_node)
		var opener_path := _rel_path(root, btn)

		# Audit newly revealed popup controls (screen-reader names, focus traps, clipping) while open.
		await _audit_popup_contents(root, popup_node, popup_path, opened_win, new_ctrls, viewport, tree, expansion, faults)

		var closed_by := "ui_cancel"
		_send_ui_action(&"ui_cancel")
		await tree.process_frame
		if _is_popup_open(opened_win, new_ctrls):
			var close_btn := _find_close_button(opened_win, new_ctrls, skip_names)
			if close_btn != null:
				close_btn.grab_focus()
				if close_btn.has_focus():
					closed_by = "button:" + _rel_path(root, close_btn)
					_send_ui_action(&"ui_accept")
					await tree.process_frame
		if _is_popup_open(opened_win, new_ctrls) and opened_win != null and is_instance_valid(opened_win):
			opened_win.hide()
			closed_by = "forced_hide"
			await tree.process_frame
		await tree.process_frame

		var after := viewport.gui_get_focus_owner()
		if _is_popup_open(opened_win, new_ctrls):
			var stuck := _make_fault(FAULT_POPUP_NOT_CLOSED, root, btn, "no safe dismissal for popup '%s'" % popup_path)
			stuck["popup"] = popup_path
			faults.append(stuck)
			popups_tested.append({
				"opener": opener_path, "popup": popup_path, "closed_by": "none",
				"focus_restored": false, "focus_after": "",
			})
			return # Further accept events could reach a button in the still-open popup.
		var ok := after != null and is_instance_valid(after) and after.is_visible_in_tree() and _is_descendant_or_self(root, after)
		popups_tested.append({
			"opener": opener_path, "popup": popup_path, "closed_by": closed_by,
			"focus_restored": ok, "focus_after": _rel_path(root, after) if ok else "",
		})
		if not ok:
			var fault := _make_fault(FAULT_POPUP_FOCUS_LOST, root, btn, "focus lost when popup '%s' closed" % popup_path)
			fault["popup"] = popup_path
			fault["closed_by"] = closed_by
			faults.append(fault)
			if is_instance_valid(btn) and btn.is_visible_in_tree():
				btn.grab_focus()


static func _audit_popup_contents(
	root: Node, popup_node: Node, popup_path: String, opened_win: Window, new_ctrls: Array[Control],
	parent_viewport: Viewport, tree: SceneTree, expansion: float, faults: Array[Dictionary],
) -> void:
	var popup_vp: Viewport = opened_win if opened_win != null else parent_viewport
	var popup_ctrls: Array[Control] = []
	if opened_win != null:
		_collect_visible_controls(opened_win, popup_ctrls)
	else:
		popup_ctrls = new_ctrls
	if popup_ctrls.is_empty():
		return

	var focus_before := popup_vp.gui_get_focus_owner()
	for ctrl in popup_ctrls:
		if _requires_screen_reader_name(ctrl) and effective_screen_reader_name(ctrl).strip_edges().is_empty():
			var sr_fault := _make_fault(FAULT_NO_SR_NAME, root, ctrl, "%s has no screen-reader name" % ctrl.get_class())
			sr_fault["popup"] = popup_path
			faults.append(sr_fault)

	var p_interactive: Array[Control] = []
	var p_focusable: Array[Control] = []
	for ctrl in popup_ctrls:
		if _is_interactive_control(ctrl):
			p_interactive.append(ctrl)
		if _can_pad_focus(ctrl):
			p_focusable.append(ctrl)

	var p_reach: Dictionary[Control, bool] = {}
	if not p_focusable.is_empty():
		var p_start := focus_before if focus_before in p_focusable else p_focusable[0]
		var p_edges: Array[Dictionary] = []
		var saved_state := _snapshot_interactive_state(popup_ctrls)
		_walk_focus_bfs(root, popup_node, popup_vp, p_start, p_reach, p_edges)
		_restore_interactive_state(saved_state)
		var traps_before := faults.size()
		_detect_focus_traps(root, p_reach, p_edges, faults)
		for ti in range(traps_before, faults.size()):
			faults[ti]["popup"] = popup_path
	for ctrl in p_interactive:
		if not p_reach.has(ctrl):
			var uf := _make_fault(FAULT_UNREACHABLE, root, ctrl, "unreachable control inside popup '%s'" % popup_path)
			uf["popup"] = popup_path
			faults.append(uf)

	var p_records: Dictionary[Control, Dictionary] = {}
	var p_originals := _apply_pseudo_localization(popup_ctrls, expansion, p_records)
	if not p_originals.is_empty():
		await tree.process_frame
		await tree.process_frame
		var p_vp_rect := popup_vp.get_visible_rect()
		for ctrl in popup_ctrls:
			if not is_instance_valid(ctrl) or not ctrl.is_visible_in_tree():
				continue
			var clip := _check_text_clipping(root, ctrl, p_vp_rect)
			if not clip.is_empty():
				var cf := _make_fault(FAULT_CLIPPED, root, ctrl, str(clip["message"]))
				cf["measured_px"] = clip["measured_px"]
				cf["available_px"] = clip["available_px"]
				cf["text"] = clip["text"]
				cf["popup"] = popup_path
				if clip.has("clipped_by"):
					cf["clipped_by"] = clip["clipped_by"]
				faults.append(cf)
		for entry in p_originals:
			var c: Control = entry["ctrl"] as Control
			if is_instance_valid(c):
				c.set(&"text", str(entry["value"]))
		await tree.process_frame

	if focus_before != null and is_instance_valid(focus_before) and focus_before.is_visible_in_tree():
		focus_before.grab_focus()
	elif focus_before == null:
		popup_vp.gui_release_focus()


static func _should_skip_popup(ctrl: Control, skip_names: Array[String]) -> bool:
	if ctrl.has_meta(&"aaa_audit_skip"):
		return true
	var nm := String(ctrl.name).to_lower()
	var txt := (ctrl as Button).text.strip_edges().to_lower() if ctrl is Button else ""
	for token in skip_names:
		if not token.is_empty() and (nm.contains(token) or txt.contains(token)):
			return true
	return false


static func _collect_visible_windows(node: Node, out: Dictionary[Window, bool]) -> void:
	# Include internal children (true) so OptionButton/MenuButton/ColorPickerButton internal popups are detected.
	for child in node.get_children(true):
		if child is Window and (child as Window).visible:
			out[child as Window] = true
		_collect_visible_windows(child, out)


static func _find_new_window(root: Node, before: Dictionary[Window, bool]) -> Window:
	var now: Dictionary[Window, bool] = {}
	_collect_visible_windows(root, now)
	for win: Window in now:
		if not before.has(win):
			return win
	return null


static func _visible_control_set(root: Node) -> Dictionary[Control, bool]:
	var list: Array[Control] = []
	_collect_visible_controls(root, list)
	var out: Dictionary[Control, bool] = {}
	for c in list:
		out[c] = true
	return out


static func _find_new_controls(root: Node, before: Dictionary[Control, bool]) -> Array[Control]:
	var list: Array[Control] = []
	_collect_visible_controls(root, list)
	var added: Array[Control] = []
	for c in list:
		if not before.has(c):
			added.append(c)
	return added


static func _popup_root(root: Node, first_new: Control, before: Dictionary[Control, bool]) -> Node:
	var best: Node = first_new
	while best != null and best != root:
		var parent := best.get_parent()
		if parent == null or parent == root or (parent is Control and before.has(parent as Control)):
			return best
		best = parent
	return first_new


static func _is_popup_open(win: Window, new_ctrls: Array[Control]) -> bool:
	if win != null:
		return is_instance_valid(win) and win.visible
	for c in new_ctrls:
		if is_instance_valid(c) and c.is_visible_in_tree():
			return true
	return false


static func _find_close_button(win: Window, new_ctrls: Array[Control], skip_names: Array[String]) -> BaseButton:
	var candidates: Array[Control] = []
	if win != null:
		_collect_visible_controls(win, candidates, true)
	else:
		candidates = new_ctrls
	for c in candidates:
		if not is_instance_valid(c) or not c is BaseButton or not c.is_visible_in_tree():
			continue
		if not _can_pad_focus(c) or _should_skip_popup(c, skip_names):
			continue
		# A dialog's confirmation button can delete data even if its label just says OK.
		if win is AcceptDialog and c == (win as AcceptDialog).get_ok_button():
			continue
		var txt := (c as Button).text.strip_edges().to_lower() if c is Button else ""
		var nm := String(c.name).to_snake_case().trim_suffix("_button")
		if txt in ["close", "cancel", "back"] or (txt.is_empty() and nm in ["close", "cancel", "back"]):
			return c as BaseButton
	return null


# --- pseudo-localization and clipping detection --------------------------------------------------------------

static func _apply_pseudo_localization(
	controls: Array[Control], expansion: float, records: Dictionary[Control, Dictionary],
) -> Array[Dictionary]:
	var originals: Array[Dictionary] = []
	for ctrl in controls:
		if not (ctrl is Label or ctrl is Button or ctrl is LinkButton or ctrl is RichTextLabel):
			continue
		var orig := str(ctrl.get(&"text"))
		if orig.strip_edges().is_empty():
			continue
		var bb := ctrl is RichTextLabel and (ctrl as RichTextLabel).bbcode_enabled
		var pseudo := pseudo_localize(orig, expansion, bb)
		ctrl.set(&"text", pseudo)
		originals.append({"ctrl": ctrl, "value": orig})
		records[ctrl] = {"original": orig, "pseudo": pseudo}
	return originals


static func _check_text_clipping(root: Node, ctrl: Control, vp_rect: Rect2) -> Dictionary:
	var text := ""
	var measured := Vector2.ZERO
	var avail := ctrl.size
	var clipped := false
	var reason := ""

	if ctrl is Label:
		var lbl := ctrl as Label
		if lbl.text.strip_edges().is_empty():
			return {}
		text = lbl.text
		var font := lbl.label_settings.font if (lbl.label_settings != null and lbl.label_settings.font != null) else lbl.get_theme_font(&"font")
		if font == null:
			font = ThemeDB.fallback_font
		var font_size := lbl.label_settings.font_size if lbl.label_settings != null else lbl.get_theme_font_size(&"font_size")
		var line_spacing := (
			lbl.label_settings.line_spacing
			if lbl.label_settings != null
			else (float(lbl.get_theme_constant(&"line_spacing")) if lbl.has_theme_constant(&"line_spacing") else 3.0)
		)
		var para_spacing := (
			lbl.label_settings.paragraph_spacing
			if lbl.label_settings != null
			else (float(lbl.get_theme_constant(&"paragraph_spacing")) if lbl.has_theme_constant(&"paragraph_spacing") else 0.0)
		)
		var pad := _stylebox_min_size(lbl, &"normal")
		avail = Vector2(maxf(0.0, lbl.size.x - pad.x), maxf(0.0, lbl.size.y - pad.y))
		var disp := text.to_upper() if lbl.uppercase else text
		var wrap_w := -1.0 if lbl.autowrap_mode == TextServer.AUTOWRAP_OFF else maxf(avail.x, 1.0)
		var brk := _autowrap_break_flags(lbl.autowrap_mode)
		measured = font.get_multiline_string_size(disp, lbl.horizontal_alignment, wrap_w, font_size, -1, brk)
		# Match Label::_update_visible() (scene/gui/label.cpp): sum per-line height (clamped up to int(font_h))
		# plus inter-line spacing and inter-paragraph spacing.
		var line_count := lbl.get_line_count()
		var exact_h := 0.0
		for li in range(line_count):
			exact_h += float(lbl.get_line_height(li))
		if line_count > 1:
			exact_h += float(line_count - 1) * line_spacing
		var para_count := disp.count(lbl.paragraph_separator) + 1 if not lbl.paragraph_separator.is_empty() else 1
		if para_count > 1 and para_spacing > 0.0:
			exact_h += float(para_count - 1) * para_spacing
		measured.y = maxf(measured.y, exact_h)
		var line_clip := lbl.get_visible_line_count() < line_count
		if line_clip or measured.x > avail.x + OVERFLOW_EPSILON_PX or measured.y > avail.y + OVERFLOW_EPSILON_PX:
			clipped = true
			reason = "label text (%.0fx%.0f px, %d/%d lines) overflows box (%.0fx%.0f px)" % [
				measured.x, measured.y, lbl.get_visible_line_count(), line_count, avail.x, avail.y]
	elif ctrl is Button:
		var btn := ctrl as Button
		if btn.text.strip_edges().is_empty():
			return {}
		text = btn.text
		var font := btn.get_theme_font(&"font")
		if font == null:
			font = ThemeDB.fallback_font
		var pad := _stylebox_min_size(btn, &"normal")
		avail = Vector2(maxf(0.0, btn.size.x - pad.x - _button_chrome_width(btn)), maxf(0.0, btn.size.y - pad.y))
		var wrap_w := -1.0 if btn.autowrap_mode == TextServer.AUTOWRAP_OFF else maxf(avail.x, 1.0)
		var brk := _autowrap_break_flags(btn.autowrap_mode)
		measured = font.get_multiline_string_size(text, btn.alignment, wrap_w, btn.get_theme_font_size(&"font_size"), -1, brk)
		if measured.x > avail.x + OVERFLOW_EPSILON_PX or measured.y > avail.y + OVERFLOW_EPSILON_PX:
			clipped = true
			reason = "button text (%.0fx%.0f px) overflows box (%.0fx%.0f px)" % [measured.x, measured.y, avail.x, avail.y]
	elif ctrl is LinkButton:
		var link := ctrl as LinkButton
		if link.text.strip_edges().is_empty():
			return {}
		text = link.text
		var font := link.get_theme_font(&"font")
		if font == null:
			font = ThemeDB.fallback_font
		var font_size := link.get_theme_font_size(&"font_size")
		measured = font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1.0, font_size)
		if measured.x > avail.x + OVERFLOW_EPSILON_PX or measured.y > avail.y + OVERFLOW_EPSILON_PX:
			clipped = true
			reason = "link text (%.0fx%.0f px) overflows box (%.0fx%.0f px)" % [measured.x, measured.y, avail.x, avail.y]
	elif ctrl is RichTextLabel:
		var rtl := ctrl as RichTextLabel
		if rtl.text.strip_edges().is_empty():
			return {}
		text = rtl.get_parsed_text()
		var pad := _stylebox_min_size(rtl, &"normal")
		avail = Vector2(maxf(0.0, rtl.size.x - pad.x), maxf(0.0, rtl.size.y - pad.y))
		measured = Vector2(float(rtl.get_content_width()), float(rtl.get_content_height()))
		var horiz_clip := measured.x > avail.x + OVERFLOW_EPSILON_PX
		var vert_clip := not rtl.scroll_active and (
			measured.y > avail.y + OVERFLOW_EPSILON_PX or rtl.get_visible_line_count() < rtl.get_line_count()
		)
		if horiz_clip or vert_clip:
			clipped = true
			reason = "rich text (%.0fx%.0f px) overflows box (%.0fx%.0f px)" % [measured.x, measured.y, avail.x, avail.y]
	else:
		return {}

	if clipped:
		return {
			"message": reason, "text": text,
			"measured_px": [snappedf(measured.x, 0.1), snappedf(measured.y, 0.1)],
			"available_px": [snappedf(avail.x, 0.1), snappedf(avail.y, 0.1)],
		}

	var gr := ctrl.get_global_rect()
	var anc_node := ctrl.get_parent()
	while anc_node != null and anc_node is Control:
		var anc := anc_node as Control
		if anc.clip_contents and not (anc is ScrollContainer):
			var ar := anc.get_global_rect()
			if _rect_overflows(gr, ar):
				return {
					"message": "text control (%.0fx%.0f px) clipped by '%s' (%.0fx%.0f px)" % [
						gr.size.x, gr.size.y, _rel_path(root, anc), ar.size.x, ar.size.y],
					"text": text, "clipped_by": _rel_path(root, anc),
					"measured_px": [snappedf(gr.size.x, 0.1), snappedf(gr.size.y, 0.1)],
					"available_px": [snappedf(ar.size.x, 0.1), snappedf(ar.size.y, 0.1)],
				}
		if anc == root:
			break
		anc_node = anc.get_parent()

	if vp_rect.size.x > 0.0 and vp_rect.size.y > 0.0 and _rect_overflows(gr, vp_rect):
		return {
			"message": "text control overflows viewport (%.0fx%.0f px)" % [vp_rect.size.x, vp_rect.size.y],
			"text": text, "clipped_by": "<viewport>",
			"measured_px": [snappedf(gr.size.x, 0.1), snappedf(gr.size.y, 0.1)],
			"available_px": [snappedf(vp_rect.size.x, 0.1), snappedf(vp_rect.size.y, 0.1)],
		}
	return {}


static func _autowrap_break_flags(mode: TextServer.AutowrapMode) -> int:
	match mode:
		TextServer.AUTOWRAP_WORD_SMART:
			return TextServer.BREAK_WORD_BOUND | TextServer.BREAK_ADAPTIVE | TextServer.BREAK_MANDATORY
		TextServer.AUTOWRAP_WORD:
			return TextServer.BREAK_WORD_BOUND | TextServer.BREAK_MANDATORY
		TextServer.AUTOWRAP_ARBITRARY:
			return TextServer.BREAK_GRAPHEME_BOUND | TextServer.BREAK_MANDATORY
	return TextServer.BREAK_MANDATORY


static func _rect_overflows(inner: Rect2, outer: Rect2) -> bool:
	return (
		inner.position.x < outer.position.x - OVERFLOW_EPSILON_PX
		or inner.position.y < outer.position.y - OVERFLOW_EPSILON_PX
		or inner.end.x > outer.end.x + OVERFLOW_EPSILON_PX
		or inner.end.y > outer.end.y + OVERFLOW_EPSILON_PX
	)


static func _stylebox_min_size(ctrl: Control, name: StringName) -> Vector2:
	if not ctrl.has_theme_stylebox(name):
		return Vector2.ZERO
	var sb := ctrl.get_theme_stylebox(name)
	return sb.get_minimum_size() if sb != null else Vector2.ZERO


static func _button_chrome_width(btn: Button) -> float:
	var h_sep := float(btn.get_theme_constant(&"h_separation")) if btn.has_theme_constant(&"h_separation") else 4.0
	var w := 0.0
	if btn.icon != null and not btn.expand_icon:
		w += float(btn.icon.get_width()) + h_sep
	var icon_name := &"checked" if (btn is CheckBox or btn is CheckButton) else (&"arrow" if btn is OptionButton else &"")
	if icon_name != &"" and btn.has_theme_icon(icon_name):
		var tex := btn.get_theme_icon(icon_name)
		if tex != null:
			w += float(tex.get_width()) + h_sep
	return w


# --- input helpers and node classification -------------------------------------------------------------------

static func _send_pad_button(button: JoyButton) -> void:
	for pressed in [true, false]:
		var ev := InputEventJoypadButton.new()
		ev.device = 0
		ev.button_index = button
		ev.pressed = pressed
		ev.pressure = 1.0 if pressed else 0.0
		Input.parse_input_event(ev)
		Input.flush_buffered_events()


static func _send_ui_action(action: StringName) -> void:
	if InputMap.has_action(action):
		for ev in InputMap.action_get_events(action):
			if ev is InputEventJoypadButton:
				_send_pad_button((ev as InputEventJoypadButton).button_index)
				return
	for pressed in [true, false]:
		var act := InputEventAction.new()
		act.action = action
		act.pressed = pressed
		act.strength = 1.0 if pressed else 0.0
		Input.parse_input_event(act)
		Input.flush_buffered_events()


static func _collect_visible_controls(node: Node, out: Array[Control], include_internal: bool = false) -> void:
	if node is FocusOverlay:
		return
	if node is CanvasLayer and not (node as CanvasLayer).visible:
		return
	var tree := node.get_tree()
	if node is Window and (tree == null or node != tree.root) and not (node as Window).visible:
		return
	if node is Control:
		if not (node as Control).is_visible_in_tree():
			return
		out.append(node as Control)
	for child in node.get_children(include_internal):
		_collect_visible_controls(child, out, include_internal)


static func _is_interactive_control(ctrl: Control) -> bool:
	if ctrl is ScrollBar or ctrl is ProgressBar:
		return false
	if ctrl is BaseButton:
		return not (ctrl as BaseButton).disabled
	if ctrl is Slider:
		return (ctrl as Slider).editable
	if ctrl is LineEdit:
		return (ctrl as LineEdit).editable
	if ctrl is TextEdit:
		return (ctrl as TextEdit).editable
	if ctrl is TabBar or ctrl is ItemList or ctrl is Tree:
		return true
	return ctrl.get_focus_mode_with_override() == Control.FOCUS_ALL


static func _can_pad_focus(ctrl: Control) -> bool:
	if ctrl is ScrollBar or ctrl is ProgressBar or (ctrl is BaseButton and (ctrl as BaseButton).disabled):
		return false
	return ctrl.get_focus_mode_with_override() == Control.FOCUS_ALL


static func _requires_screen_reader_name(ctrl: Control) -> bool:
	if ctrl is ScrollBar or ctrl is ProgressBar:
		return false
	return ctrl.get_focus_mode_with_override() != Control.FOCUS_NONE or _is_interactive_control(ctrl)


static func _is_descendant_or_self(root: Node, target: Node) -> bool:
	return target == root or root.is_ancestor_of(target)


static func _rel_path(root: Node, node: Node) -> String:
	return "" if node == null else ("." if node == root else str(root.get_path_to(node)))


static func _rect_array(r: Rect2) -> Array[float]:
	return [snappedf(r.position.x, 0.5), snappedf(r.position.y, 0.5), snappedf(r.size.x, 0.5), snappedf(r.size.y, 0.5)]


static func _make_fault(kind: String, root: Node, ctrl: Control, message: String) -> Dictionary:
	return {
		"kind": kind, "node": _rel_path(root, ctrl), "type": ctrl.get_class(),
		"rect": _rect_array(ctrl.get_global_rect()), "message": message,
	}


## Live debug overlay drawing the focus graph and faults directly over a rendered menu.
## Zero idle cost: `_process` and `_physics_process` are disabled; `_draw()` runs only on report change.
class FocusOverlay extends Control:
	const _COLOR_OK := Color(0.16, 0.84, 0.42, 0.92)
	const _COLOR_START := Color(0.18, 0.88, 0.95, 0.98)
	const _COLOR_ERR := Color(0.95, 0.22, 0.22, 0.96)
	const _COLOR_WARN := Color(0.98, 0.68, 0.14, 0.96)
	const _FOCUS_ERR_KINDS := ["unreachable_control", "focus_trap", "popup_focus_lost", "missing_initial_focus"]
	const _DIR_COLORS := {
		"up": Color(0.28, 0.72, 1.0, 0.9), "down": Color(0.24, 0.92, 0.56, 0.9),
		"left": Color(0.96, 0.76, 0.22, 0.9), "right": Color(0.84, 0.46, 1.0, 0.9),
	}

	var _report: Dictionary = {}

	func _init() -> void:
		name = "AaaUiAuditOverlay"
		mouse_filter = Control.MOUSE_FILTER_IGNORE
		focus_mode = Control.FOCUS_NONE
		set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		set_process(false)
		set_physics_process(false)

	func set_report(report: Dictionary) -> void:
		_report = report
		queue_redraw()

	func _draw() -> void:
		if _report.is_empty():
			return
		var font := ThemeDB.fallback_font
		var controls: Array = _report.get("controls", [])
		var edges: Array = _report.get("edges", [])
		var faults: Array = _report.get("faults", [])
		var initial_focus := str(_report.get("initial_focus", ""))
		var centers: Dictionary[String, Vector2] = {}
		var fault_by_node: Dictionary[String, Array] = {}
		for f_var: Variant in faults:
			var f: Dictionary = f_var
			var nk := str(f.get("node", ""))
			if not fault_by_node.has(nk):
				fault_by_node[nk] = []
			fault_by_node[nk].append(str(f.get("kind", "")))

		for c_var: Variant in controls:
			var c: Dictionary = c_var
			var r_arr: Array = c.get("rect", [0.0, 0.0, 0.0, 0.0])
			var rect := Rect2(float(r_arr[0]), float(r_arr[1]), float(r_arr[2]), float(r_arr[3]))
			var path := str(c.get("path", ""))
			centers[path] = rect.get_center()
			var nf: Array = fault_by_node.get(path, [])
			var has_fault := not nf.is_empty()
			if not bool(c.get("interactive", false)) and not has_fault:
				continue
			var col := _COLOR_OK
			if has_fault:
				var focus_err := false
				for k_var: Variant in nf:
					if str(k_var) in _FOCUS_ERR_KINDS:
						focus_err = true
				col = _COLOR_ERR if focus_err else _COLOR_WARN
			draw_rect(rect, Color(col.r, col.g, col.b, 0.14), true)
			draw_rect(rect, col, false, 3.0 if has_fault else 2.0)
			if path == initial_focus:
				draw_rect(rect.grow(4.0), _COLOR_START, false, 2.0)
				draw_string(font, rect.position + Vector2(2.0, -6.0), "START", HORIZONTAL_ALIGNMENT_LEFT, -1, 12, _COLOR_START)
			if has_fault:
				var tags := PackedStringArray()
				for k_var: Variant in nf:
					tags.append(str(k_var).to_upper())
				draw_rect(Rect2(rect.position + Vector2(0.0, rect.size.y + 1.0), Vector2(maxf(rect.size.x, 120.0), 16.0)), Color(0.08, 0.08, 0.1, 0.85), true)
				draw_string(font, rect.position + Vector2(4.0, rect.size.y + 13.0), ", ".join(tags), HORIZONTAL_ALIGNMENT_LEFT, -1, 11, col)

		for e_var: Variant in edges:
			var e: Dictionary = e_var
			var from_p := str(e.get("from", ""))
			var to_p := str(e.get("to", ""))
			if not centers.has(from_p) or not centers.has(to_p):
				continue
			var delta := centers[to_p] - centers[from_p]
			if delta.length() < 4.0:
				continue
			var u := delta.normalized()
			var perp := Vector2(-u.y, u.x) * 5.0
			var p0 := centers[from_p] + u * 10.0 + perp
			var p1 := centers[to_p] - u * 10.0 + perp
			var col: Color = _DIR_COLORS.get(str(e.get("direction", "down")), _COLOR_OK)
			draw_line(p0, p1, col, 2.0, true)
			draw_colored_polygon(PackedVector2Array([p1, p1 - u * 9.0 + Vector2(-u.y, u.x) * 4.5, p1 - u * 9.0 - Vector2(-u.y, u.x) * 4.5]), col)

		var st: Dictionary = _report.get("stats", {})
		var summary := "UI AUDIT  controls=%d  reachable=%d/%d  edges=%d  faults=%d" % [
			int(st.get("controls_total", 0)), int(st.get("reachable_total", 0)),
			int(st.get("interactive_total", 0)), int(st.get("edges_total", 0)), faults.size(),
		]
		draw_rect(Rect2(8.0, 8.0, 520.0, 24.0), Color(0.06, 0.07, 0.09, 0.86), true)
		draw_string(font, Vector2(16.0, 24.0), summary, HORIZONTAL_ALIGNMENT_LEFT, -1, 13, _COLOR_OK if faults.is_empty() else _COLOR_ERR)
