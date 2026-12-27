extends SceneTree
## Headless / rendered runner and self-check for `addons/aaa_harness/ui_audit.gd` (`tests/test_ui_audit.py`
## and `aaa ui-audit <scene>`):
##
##     godot --headless --path game --script res://addons/aaa_harness/ui_audit_check.gd -- self <out_dir>
##     godot --headless --path game --script res://addons/aaa_harness/ui_audit_check.gd -- scene <res://...> <out_dir> [expansion]
##
## Prints one JSON line "BUILD UIAUDIT {json}".

const UiAudit := preload("res://addons/aaa_harness/ui_audit.gd")
const VIEWPORT_SIZE := Vector2i(1280, 720)


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	root.size = VIEWPORT_SIZE
	root.gui_embed_subwindows = true
	var args := OS.get_cmdline_user_args()
	var mode := args[0] if args.size() >= 1 else "self"
	var report: Dictionary = {}
	if mode == "scene":
		if args.size() < 3:
			push_error("usage: ui_audit_check.gd -- scene <res://scene.tscn> <out_dir> [expansion]")
			quit(1)
			return
		var exp := float(args[3]) if args.size() >= 4 else UiAudit.DEFAULT_EXPANSION
		report = await _run_scene(args[1], args[2], exp)
	else:
		var out_dir := args[1] if args.size() >= 2 else OS.get_user_data_dir().path_join("ui_audit_self")
		report = await _run_self_checks(out_dir)
	print("BUILD UIAUDIT " + JSON.stringify(report))
	await process_frame
	quit(0 if bool(report.get("runner_ok", true)) else 1)


func _run_scene(scene_path: String, out_dir: String, expansion: float) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var packed := ResourceLoader.load(scene_path) as PackedScene
	if packed == null:
		return {"runner_ok": false, "error": "cannot load scene: %s" % scene_path}
	var inst := packed.instantiate()
	if inst == null:
		return {"runner_ok": false, "error": "cannot instantiate scene: %s" % scene_path}
	root.add_child(inst)
	var report: Dictionary = await UiAudit.audit(inst, {"expansion": expansion})
	report["scene"] = scene_path
	report["runner_ok"] = true
	if DisplayServer.get_name() != "headless":
		await RenderingServer.frame_post_draw
		var base_img := root.get_texture().get_image()
		if base_img != null and not base_img.is_empty() and base_img.save_png(out_dir.path_join("menu.png")) == OK:
			report["menu_image"] = out_dir.path_join("menu.png")
		var layer := CanvasLayer.new()
		layer.layer = 128
		layer.add_child(UiAudit.create_overlay(report))
		root.add_child(layer)
		await RenderingServer.frame_post_draw
		var ov_img := root.get_texture().get_image()
		if ov_img != null and not ov_img.is_empty() and ov_img.save_png(out_dir.path_join("focus_map_rendered.png")) == OK:
			report["rendered_overlay_image"] = out_dir.path_join("focus_map_rendered.png")
		layer.free()
	inst.free()
	await process_frame
	return report


func _run_self_checks(out_dir: String) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var orphans_start := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))

	var cases := {
		"clean": await _run_case(_build_clean_menu()),
		"option_and_quit": await _run_option_and_quit_case(),
		"unsafe_popup": await _run_unsafe_popup_case(false),
		"mouse_popup": await _run_unsafe_popup_case(true),
		"unreachable_button": await _run_case(_build_unreachable_menu()),
		"focus_trap": await _run_case(_build_trap_menu()),
		"popup_focus_lost": await _run_case(_build_popup_lost_menu()),
		"popup_window_focus_lost": await _run_case(_build_popup_window_lost_menu()),
		"popup_contents": await _run_case(_build_popup_contents_fault_menu()),
		"clipped_label": await _run_case(_build_clipped_menu()),
		"missing_screen_reader_name": await _run_case(_build_missing_sr_menu()),
		"missing_initial_focus": await _run_case(_build_missing_initial_focus_menu()),
	}

	var scale_menu := _build_scale_50_menu()
	root.add_child(scale_menu)
	var scale_a: Dictionary = await UiAudit.audit(scale_menu)
	var overlay := UiAudit.create_overlay(scale_a)
	scale_menu.add_child(overlay)
	var overlay_idle := not overlay.is_processing() and not overlay.is_physics_processing()
	scale_menu.free()
	await process_frame

	var scale_b := await _run_case(_build_scale_50_menu())
	cases["scale_50"] = scale_a
	var deterministic := (
		JSON.stringify(scale_a["faults"]) == JSON.stringify(scale_b["faults"])
		and JSON.stringify(scale_a["edges"]) == JSON.stringify(scale_b["edges"])
		and JSON.stringify(scale_a["controls"]) == JSON.stringify(scale_b["controls"])
	)
	var scale_stats: Dictionary = scale_a["stats"]
	var orphans_end := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	return {
		"runner_ok": true, "cpu_ms": float(scale_stats["cpu_ms"]),
		"memory_bytes": int(scale_stats["memory_bytes"]), "peak_memory_bytes": int(scale_stats["peak_memory_bytes"]),
		"limit_ms": UiAudit.BUDGET_50_CONTROLS_MS, "orphan_nodes": maxi(0, orphans_end - orphans_start),
		"overlay_idle": overlay_idle, "deterministic": deterministic, "cases": cases,
	}


func _run_case(menu: Control) -> Dictionary:
	root.add_child(menu)
	var result: Dictionary = await UiAudit.audit(menu)
	var title := menu.get_node_or_null("VBox/TitleLabel") as Label
	if title != null:
		result["title_after_audit"] = title.text
	var slider := menu.get_node_or_null("VBox/VolumeSlider") as HSlider
	if slider != null:
		result["slider_value_after"] = slider.value
	menu.free()
	await process_frame
	return result


func _run_unsafe_popup_case(mouse_only: bool) -> Dictionary:
	var panel := _base_menu()
	var opener := panel.get_node("VBox/OptionsButton") as Button
	var popup := VBoxContainer.new()
	popup.name = "Confirm"
	popup.visible = false
	panel.add_child(popup)
	var hit := [false]
	var leave := _add_btn(popup, "QuitButton", "Exit Game")
	var ignored := _add_btn(popup, "CloseButton", "Close")
	ignored.set_meta(&"aaa_audit_skip", true)
	var apply := _add_btn(popup, "Apply", "Apply")
	for button: Button in [leave, ignored, apply]:
		button.pressed.connect(func() -> void: hit[0] = true)
		if mouse_only:
			button.focus_mode = Control.FOCUS_NONE if button == leave else Control.FOCUS_CLICK
	opener.pressed.connect(func() -> void:
		popup.visible = true
		if not mouse_only:
			leave.grab_focus()
	)
	var result := await _run_case(panel)
	result["unsafe_triggered"] = hit[0]
	return result


func _run_option_and_quit_case() -> Dictionary:
	var panel := _base_menu()
	var vbox := panel.get_node("VBox") as VBoxContainer
	var opt_btn := vbox.get_node("OptionsButton") as Button

	# Place OptionButton BEFORE OptionsButton so leaving its internal PopupMenu open would swallow OptionsButton.
	var quality := OptionButton.new()
	quality.name = "QualityOption"
	quality.add_item("Low")
	quality.add_item("Medium")
	quality.add_item("High")
	quality.custom_minimum_size = Vector2(240.0, 36.0)
	vbox.add_child(quality)
	vbox.move_child(quality, opt_btn.get_index())

	_attach_modal_popup(panel, true)

	# Real-world quit/exit buttons whose names and labels are not exact "quit"/"exit".
	var quit_hit := [false]
	var quit_btn := _add_btn(vbox, "QuitButton", "Quit Game")
	quit_btn.pressed.connect(func() -> void: quit_hit[0] = true)
	var exit_btn := _add_btn(vbox, "ExitButton", "Exit to Desktop")
	exit_btn.pressed.connect(func() -> void: quit_hit[0] = true)

	root.add_child(panel)
	var result: Dictionary = await UiAudit.audit(panel)
	result["quit_triggered"] = quit_hit[0]
	result["option_popup_visible"] = quality.get_popup().visible
	panel.free()
	await process_frame
	return result


# --- synthetic test menus (game-agnostic, zero external assets) ----------------------------------------------

func _add_btn(parent: Node, node_name: String, text: String, min_size := Vector2(240.0, 36.0)) -> Button:
	var btn := Button.new()
	btn.name = node_name
	btn.text = text
	btn.custom_minimum_size = min_size
	parent.add_child(btn)
	return btn


func _add_lbl(parent: Node, node_name: String, text: String, min_size := Vector2(360.0, 28.0)) -> Label:
	var lbl := Label.new()
	lbl.name = node_name
	lbl.text = text
	lbl.custom_minimum_size = min_size
	parent.add_child(lbl)
	return lbl


func _base_menu() -> Control:
	var panel := Control.new()
	panel.name = "MenuRoot"
	panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	panel.size = Vector2(VIEWPORT_SIZE)

	var vbox := VBoxContainer.new()
	vbox.name = "VBox"
	vbox.position = Vector2(80.0, 60.0)
	vbox.custom_minimum_size = Vector2(380.0, 0.0)
	vbox.add_theme_constant_override(&"separation", 10)
	panel.add_child(vbox)

	_add_lbl(vbox, "TitleLabel", "Main Menu")
	var play_btn := _add_btn(vbox, "PlayButton", "Play")
	_add_btn(vbox, "OptionsButton", "Options")

	var slider := HSlider.new()
	slider.name = "VolumeSlider"
	slider.value = 0.0
	slider.custom_minimum_size = Vector2(240.0, 24.0)
	slider.accessibility_name = "Master Volume"
	vbox.add_child(slider)

	var edit := LineEdit.new()
	edit.name = "NameEdit"
	edit.placeholder_text = "Player Name"
	edit.custom_minimum_size = Vector2(240.0, 34.0)
	vbox.add_child(edit)

	var check := CheckBox.new()
	check.name = "SubtitlesCheck"
	check.text = "Subtitles"
	check.custom_minimum_size = Vector2(240.0, 32.0)
	vbox.add_child(check)

	play_btn.ready.connect(play_btn.grab_focus)
	return panel


func _attach_modal_popup(panel: Control, restore_focus: bool) -> void:
	var opt_btn := panel.get_node("VBox/OptionsButton") as Button
	var modal := PanelContainer.new()
	modal.name = "OptionsPopup"
	modal.position = Vector2(520.0, 120.0)
	modal.custom_minimum_size = Vector2(320.0, 140.0)
	modal.visible = false
	panel.add_child(modal)

	var box := VBoxContainer.new()
	box.name = "PopupVBox"
	modal.add_child(box)
	_add_lbl(box, "PopupTitle", "Options", Vector2(200.0, 28.0))
	var close_btn := _add_btn(box, "CloseButton", "Close", Vector2(180.0, 34.0))

	opt_btn.pressed.connect(func() -> void:
		modal.visible = true
		close_btn.grab_focus()
	)
	close_btn.pressed.connect(func() -> void:
		modal.visible = false
		if restore_focus:
			opt_btn.grab_focus()
	)


func _build_clean_menu() -> Control:
	var panel := _base_menu()
	_attach_modal_popup(panel, true)
	# Wrapped label with AUTOWRAP_WORD_SMART and a long unspaced word: must wrap cleanly, not false-positive.
	var wrapped := _add_lbl(panel, "SmartWrapLabel", "Superlongpseudoword", Vector2.ZERO)
	wrapped.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	wrapped.position = Vector2(560.0, 60.0)
	wrapped.size = Vector2(160.0, 120.0)
	return panel


func _build_popup_contents_fault_menu() -> Control:
	var panel := _base_menu()
	_attach_modal_popup(panel, true)
	var popup_box := panel.get_node("OptionsPopup/PopupVBox") as VBoxContainer
	# Fault 1 inside hidden popup: clipped label.
	var tight := _add_lbl(popup_box, "PopupTightLabel", "Settings", Vector2(68.0, 26.0))
	tight.clip_text = true
	tight.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	# Fault 2 inside hidden popup: icon-only button with no screen-reader name.
	_add_btn(popup_box, "PopupIconButton", "", Vector2(48.0, 34.0))
	return panel


func _build_missing_initial_focus_menu() -> Control:
	var panel := _base_menu()
	# Disconnect startup grab_focus so opening the menu leaves no focus owner (dead to a real pad).
	var play_btn := panel.get_node("VBox/PlayButton") as Button
	play_btn.ready.disconnect(play_btn.grab_focus)
	return panel


func _build_unreachable_menu() -> Control:
	var panel := _base_menu()
	var vbox := panel.get_node("VBox") as VBoxContainer
	var mouse_only := _add_btn(vbox, "MouseOnlyButton", "Mouse Only")
	mouse_only.focus_mode = Control.FOCUS_NONE

	var island := _add_btn(panel, "IsolatedButton", "Hidden Tab")
	island.position = Vector2(720.0, 180.0)
	island.size = Vector2(240.0, 36.0)

	var col: Array[Control] = [
		vbox.get_node("PlayButton") as Control, vbox.get_node("OptionsButton") as Control,
		vbox.get_node("VolumeSlider") as Control, vbox.get_node("NameEdit") as Control,
		vbox.get_node("SubtitlesCheck") as Control,
	]
	for ctrl in col:
		ctrl.focus_neighbor_left = ctrl.get_path_to(ctrl)
		ctrl.focus_neighbor_right = ctrl.get_path_to(ctrl)
	col[0].focus_neighbor_top = col[0].get_path_to(col[0])
	col[-1].focus_neighbor_bottom = col[-1].get_path_to(col[-1])
	return panel


func _build_trap_menu() -> Control:
	var panel := _base_menu()
	var vbox := panel.get_node("VBox") as VBoxContainer
	var trap := _add_btn(vbox, "TrapButton", "Trap")
	var trap_a := _add_btn(panel, "TrapCycleA", "Cycle A", Vector2(200.0, 36.0))
	trap_a.position = Vector2(560.0, 120.0)
	trap_a.size = Vector2(200.0, 36.0)
	var trap_b := _add_btn(panel, "TrapCycleB", "Cycle B", Vector2(200.0, 36.0))
	trap_b.position = Vector2(560.0, 180.0)
	trap_b.size = Vector2(200.0, 36.0)

	for side in [&"focus_neighbor_top", &"focus_neighbor_bottom", &"focus_neighbor_left", &"focus_neighbor_right"]:
		trap.set(side, trap.get_path_to(trap))
	var opt_btn := vbox.get_node("OptionsButton") as Button
	opt_btn.focus_neighbor_right = opt_btn.get_path_to(trap_a)
	trap_a.focus_neighbor_top = trap_a.get_path_to(trap_b)
	trap_a.focus_neighbor_bottom = trap_a.get_path_to(trap_b)
	trap_a.focus_neighbor_left = trap_a.get_path_to(trap_a)
	trap_a.focus_neighbor_right = trap_a.get_path_to(trap_a)
	trap_b.focus_neighbor_top = trap_b.get_path_to(trap_a)
	trap_b.focus_neighbor_bottom = trap_b.get_path_to(trap_a)
	trap_b.focus_neighbor_left = trap_b.get_path_to(trap_b)
	trap_b.focus_neighbor_right = trap_b.get_path_to(trap_b)
	return panel


func _build_popup_lost_menu() -> Control:
	var panel := _base_menu()
	_attach_modal_popup(panel, false)
	return panel


func _build_popup_window_lost_menu() -> Control:
	var panel := _base_menu()
	var opt_btn := panel.get_node("VBox/OptionsButton") as Button
	var win := PopupPanel.new()
	win.name = "ConfirmPopupWindow"
	win.size = Vector2i(260, 120)
	panel.add_child(win)
	_add_lbl(win, "ConfirmLabel", "Confirm?", Vector2(180.0, 28.0))
	opt_btn.pressed.connect(func() -> void:
		opt_btn.release_focus()
		win.popup_centered()
	)
	return panel


func _build_clipped_menu() -> Control:
	var panel := _base_menu()
	var vbox := panel.get_node("VBox") as VBoxContainer

	# Fault 1: fixed narrow Label with clip_text=true.
	var tight := _add_lbl(panel, "TightLabel", "Settings", Vector2.ZERO)
	tight.clip_text = true
	tight.position = Vector2(560.0, 80.0)
	tight.size = Vector2(76.0, 26.0)

	# Fault 2: Label inside a narrow clip_contents Panel.
	var clip_box := Panel.new()
	clip_box.name = "NarrowPanel"
	clip_box.clip_contents = true
	clip_box.position = Vector2(560.0, 140.0)
	clip_box.size = Vector2(78.0, 30.0)
	panel.add_child(clip_box)
	var inner := _add_lbl(clip_box, "OverflowLabel", "Volume", Vector2.ZERO)
	inner.position = Vector2(4.0, 4.0)

	# Fault 3: default RichTextLabel (scroll_active=true) overflowing horizontally.
	var rtl := RichTextLabel.new()
	rtl.name = "ScrollRichText"
	rtl.autowrap_mode = TextServer.AUTOWRAP_OFF
	rtl.text = "Horizontal overflow notice"
	rtl.position = Vector2(560.0, 200.0)
	rtl.size = Vector2(96.0, 60.0)
	panel.add_child(rtl)

	# Fault 4: LinkButton overflowing its fixed box (focus_mode=FOCUS_ALL so it stays pad-reachable).
	var tight_link := LinkButton.new()
	tight_link.name = "TightLink"
	tight_link.text = "Details"
	tight_link.focus_mode = Control.FOCUS_ALL
	tight_link.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	tight_link.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	tight_link.custom_minimum_size = Vector2(68.0, 26.0)
	vbox.add_child(tight_link)

	# Fault 5: 2-line Label with autowrap + clip_text (so Label::get_minimum_size() lets height stay fixed instead
	# of expanding to fit) sized to 2 * int(font_h): fits 2 lines without line_spacing, clips line 2 once default
	# line_spacing (3 px) is applied.
	var ml := _add_lbl(panel, "TightMultiLineLabel", "Line One\nLine Two", Vector2.ZERO)
	ml.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	ml.clip_text = true
	ml.position = Vector2(560.0, 290.0)
	var line_h := float(int(ThemeDB.fallback_font.get_height(ThemeDB.fallback_font_size)))
	ml.size = Vector2(320.0, line_h * 2.0)
	return panel


func _build_missing_sr_menu() -> Control:
	var panel := _base_menu()
	var vbox := panel.get_node("VBox") as VBoxContainer
	var bare_edit := LineEdit.new()
	bare_edit.name = "UnnamedLineEdit"
	bare_edit.text = "Hero"
	bare_edit.custom_minimum_size = Vector2(240.0, 34.0)
	vbox.add_child(bare_edit)

	var focus_lbl := _add_lbl(vbox, "UnnamedFocusLabel", "Status Hint", Vector2(240.0, 28.0))
	focus_lbl.focus_mode = Control.FOCUS_ALL
	_add_btn(vbox, "IconOnlyButton", "", Vector2(48.0, 36.0))
	return panel


func _build_scale_50_menu() -> Control:
	var panel := Control.new()
	panel.name = "Scale50Menu"
	panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	panel.size = Vector2(VIEWPORT_SIZE)

	var grid := GridContainer.new()
	grid.name = "Grid"
	grid.columns = 5
	grid.position = Vector2(40.0, 48.0)
	grid.add_theme_constant_override(&"h_separation", 12)
	grid.add_theme_constant_override(&"v_separation", 8)
	panel.add_child(grid)

	# 50 controls (40 interactive + 10 labels); HSliders alternate vertically with CheckBoxes in col 1 so D-pad
	# up/down enters and leaves cleanly without trapping focus.
	var first_btn: Button = null
	for row in range(10):
		for col in range(5):
			var idx := row * 5 + col
			if col == 4:
				_add_lbl(grid, "Lbl_%02d" % idx, "Info %02d" % idx, Vector2(180.0, 40.0))
			elif col == 0 or (col == 2 and row % 2 == 1) or (col == 3 and row % 2 == 0):
				var btn := _add_btn(grid, "Btn_%02d" % idx, "Act %02d" % idx, Vector2(220.0, 40.0))
				if first_btn == null:
					first_btn = btn
			elif col == 1 and row % 2 == 1:
				var sl := HSlider.new()
				sl.name = "Sld_%02d" % idx
				sl.accessibility_name = "Setting %02d" % idx
				sl.custom_minimum_size = Vector2(220.0, 40.0)
				grid.add_child(sl)
			elif col == 2 and row % 2 == 0:
				var ed := LineEdit.new()
				ed.name = "Edt_%02d" % idx
				ed.placeholder_text = "Field %02d" % idx
				ed.custom_minimum_size = Vector2(220.0, 40.0)
				grid.add_child(ed)
			else:
				var chk := CheckBox.new()
				chk.name = "Chk_%02d" % idx
				chk.text = "Opt %02d" % idx
				chk.custom_minimum_size = Vector2(220.0, 40.0)
				grid.add_child(chk)
	if first_btn != null:
		first_btn.ready.connect(first_btn.grab_focus)
	return panel
