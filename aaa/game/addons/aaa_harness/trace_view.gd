class_name AaaTraceView
extends Control
## On-demand frame timeline debug panel for `AaaTrace`.
##
## Displays a frame-duration bar chart against the target FPS budget, a per-thread nested scope flamegraph
## for the selected (default: worst) frame, counter readouts and any unclosed-scope warnings.
##
## Zero idle cost: runs no `_process` or `_physics_process`, allocates nothing while idle or hidden, and
## redraws only when `set_trace()`, `refresh()`, `select_frame()`, `resized`, `visibility_changed` (to visible)
## or a click on a frame bar changes what is shown. Cleanly detaches its trace listener when leaving the tree.

const Trace := preload("res://addons/aaa_harness/trace.gd")

const BG_COLOR := Color(0.07, 0.08, 0.10, 0.92)
const PANEL_COLOR := Color(0.11, 0.13, 0.16, 0.95)
const GRID_COLOR := Color(0.24, 0.27, 0.32, 0.8)
const BUDGET_COLOR := Color(0.95, 0.72, 0.22, 0.95)
const OK_BAR_COLOR := Color(0.28, 0.72, 0.56, 0.9)
const OVER_BAR_COLOR := Color(0.90, 0.30, 0.28, 0.95)
const SELECTED_COLOR := Color(0.98, 0.98, 1.0, 1.0)
const TEXT_COLOR := Color(0.92, 0.94, 0.97, 1.0)
const MUTED_COLOR := Color(0.64, 0.68, 0.74, 1.0)
const WARN_COLOR := Color(0.98, 0.42, 0.34, 1.0)

var target_fps := 60.0:
	set(value):
		if is_finite(value) and value > 0.0:
			target_fps = value
			_mark_dirty()

var _trace: Trace = null
var _listener_attached := false
var _dirty := false
var _summary: Dictionary = {}
var _selected_frame := -1
var _selected_spans_by_tid: Dictionary = {}
var _bars_rect := Rect2()
var _draw_count := 0


func _init() -> void:
	set_process(false)
	set_physics_process(false)


func _ready() -> void:
	set_process(false)
	set_physics_process(false)
	if not resized.is_connected(_on_resized):
		resized.connect(_on_resized)
	if not visibility_changed.is_connected(_on_visibility_changed):
		visibility_changed.connect(_on_visibility_changed)
	if is_visible_in_tree() and _dirty:
		refresh()


func _enter_tree() -> void:
	set_process(false)
	set_physics_process(false)
	_attach_listener()
	if _trace != null:
		_dirty = true
	if _dirty and is_visible_in_tree():
		refresh()


func _exit_tree() -> void:
	_detach_listener()


## Attaches this view to `trace` (or null to detach). Recomputes once if visible, else marks dirty until shown.
func set_trace(trace: Trace) -> void:
	if _trace == trace:
		return
	_detach_listener()
	_trace = trace
	_selected_frame = -1
	_selected_spans_by_tid = {}
	_summary = {}
	if is_inside_tree():
		_attach_listener()
	_mark_dirty()


## Rebuilds the cached timeline summary from the bound trace (when not actively recording) and schedules one redraw.
## Only materializes spans for the currently selected frame (never all frames at once).
func refresh() -> void:
	_dirty = false
	if _trace == null:
		_summary = {}
		_selected_frame = -1
		_selected_spans_by_tid = {}
		queue_redraw()
		return
	if _trace.is_recording():
		return
	_summary = _trace.summarize(target_fps, 10, 12, false)
	var frames: Array = _summary.get("frames", [])
	if frames.is_empty():
		_selected_frame = -1
		_selected_spans_by_tid = {}
	else:
		if _selected_frame < 0 or _selected_frame >= frames.size():
			var worst: Array = _summary.get("worst_frames", [])
			_selected_frame = int((worst[0] as Dictionary)["frame"]) if not worst.is_empty() else 0
		_load_selected_spans()
	queue_redraw()


## Selects a specific frame index to inspect in the flamegraph lanes.
func select_frame(frame_index: int) -> void:
	var frames: Array = _summary.get("frames", [])
	if frames.is_empty():
		return
	var clamped := clampi(frame_index, 0, frames.size() - 1)
	if clamped != _selected_frame:
		_selected_frame = clamped
		_load_selected_spans()
		queue_redraw()


func _load_selected_spans() -> void:
	if _trace == null or _selected_frame < 0:
		_selected_spans_by_tid = {}
		return
	var fs: Dictionary = _trace.frame_spans(_selected_frame, target_fps)
	_selected_spans_by_tid = fs.get("spans_by_tid", {})


func selected_frame() -> int:
	return _selected_frame


func draw_count() -> int:
	return _draw_count


func _gui_input(event: InputEvent) -> void:
	if not visible or not (event is InputEventMouseButton):
		return
	_handle_mouse_button(event as InputEventMouseButton)


func _handle_mouse_button(mb: InputEventMouseButton) -> void:
	if not mb.pressed or mb.button_index != MOUSE_BUTTON_LEFT:
		return
	if not _bars_rect.has_point(mb.position):
		return
	var frames: Array = _summary.get("frames", [])
	if frames.is_empty() or _bars_rect.size.x <= 0.0:
		return
	var frac := clampf((mb.position.x - _bars_rect.position.x) / _bars_rect.size.x, 0.0, 0.9999)
	select_frame(int(floor(frac * float(frames.size()))))


func _draw() -> void:
	_draw_count += 1
	if size.x < 16.0 or size.y < 16.0:
		return
	var font := get_theme_default_font()
	draw_rect(Rect2(Vector2.ZERO, size), BG_COLOR, true)
	draw_rect(Rect2(Vector2.ZERO, size), GRID_COLOR, false, 1.0)

	var pad := 10.0
	var header_h := 26.0
	if _summary.is_empty() or int(_summary.get("frame_count", 0)) == 0:
		_bars_rect = Rect2()
		if font != null:
			draw_string(font, Vector2(pad, pad + 16.0), "AaaTraceView: no completed trace",
					HORIZONTAL_ALIGNMENT_LEFT, size.x - pad * 2.0, 14, MUTED_COLOR)
		return

	var frame_stats: Dictionary = _summary.get("frame_ms", {})
	var unclosed: Array = _summary.get("unclosed_scopes", [])
	var budget_ms: float = _summary.get("budget_ms", 1000.0 / target_fps)
	var header := "Trace: %d frames | med %.2f ms | p95 %.2f ms | max %.2f ms | budget %.2f ms (%.0f fps)" % [
		int(_summary.get("frame_count", 0)),
		float(frame_stats.get("median", 0.0)),
		float(frame_stats.get("p95", 0.0)),
		float(frame_stats.get("max", 0.0)),
		budget_ms,
		target_fps,
	]
	if not unclosed.is_empty():
		header += " | UNCLOSED: %d" % unclosed.size()
	if font != null:
		draw_string(font, Vector2(pad, pad + 15.0), header, HORIZONTAL_ALIGNMENT_LEFT,
				size.x - pad * 2.0, 13, WARN_COLOR if not unclosed.is_empty() else TEXT_COLOR)

	# 1. Frame duration bar graph.
	var bars_top := pad + header_h
	var bars_h := clampf(size.y * 0.22, 40.0, 120.0)
	_bars_rect = Rect2(pad, bars_top, maxf(1.0, size.x - pad * 2.0), bars_h)
	draw_rect(_bars_rect, PANEL_COLOR, true)
	var frames: Array = _summary.get("frames", [])
	var max_ms := maxf(budget_ms * 1.25, float(frame_stats.get("max", budget_ms)))
	var bar_w := _bars_rect.size.x / float(maxi(frames.size(), 1))
	for i in frames.size():
		var fr: Dictionary = frames[i]
		var dur_ms: float = fr["duration_ms"]
		var h := clampf((dur_ms / maxf(max_ms, 0.001)) * (_bars_rect.size.y - 4.0), 1.0, _bars_rect.size.y - 4.0)
		var rect := Rect2(_bars_rect.position.x + float(i) * bar_w, _bars_rect.end.y - h, maxf(1.0, bar_w - 1.0), h)
		var col := OVER_BAR_COLOR if dur_ms > budget_ms else OK_BAR_COLOR
		draw_rect(rect, col, true)
		if i == _selected_frame:
			draw_rect(Rect2(rect.position.x, _bars_rect.position.y, rect.size.x, _bars_rect.size.y), SELECTED_COLOR, false, 1.5)
	var budget_y := _bars_rect.end.y - clampf((budget_ms / maxf(max_ms, 0.001)) * (_bars_rect.size.y - 4.0), 0.0, _bars_rect.size.y)
	draw_line(Vector2(_bars_rect.position.x, budget_y), Vector2(_bars_rect.end.x, budget_y), BUDGET_COLOR, 1.0)

	# 2. Per-thread flamegraph for the selected frame.
	var flame_top := _bars_rect.end.y + pad
	var footer_h := 24.0
	var flame_h := maxf(24.0, size.y - flame_top - footer_h - pad)
	var flame_rect := Rect2(pad, flame_top, _bars_rect.size.x, flame_h)
	draw_rect(flame_rect, PANEL_COLOR, true)

	if _selected_frame >= 0 and _selected_frame < frames.size():
		var sel: Dictionary = frames[_selected_frame]
		var f_start_us: int = int(sel.get("start_active_us", sel.get("start_rel_us", 0)))
		var f_dur_us := maxf(1.0, float(sel["duration_ms"]) * 1000.0)
		var threads: Array = _summary.get("threads", [])
		var lane_h := flame_rect.size.y / float(maxi(threads.size(), 1))
		var row_h := 16.0
		for ti in threads.size():
			var th: Dictionary = threads[ti]
			var tid: int = th["tid"]
			var lane_y := flame_rect.position.y + float(ti) * lane_h
			draw_line(Vector2(flame_rect.position.x, lane_y), Vector2(flame_rect.end.x, lane_y), GRID_COLOR, 1.0)
			if font != null:
				draw_string(font, Vector2(flame_rect.position.x + 4.0, lane_y + 13.0), String(th["name"]),
						HORIZONTAL_ALIGNMENT_LEFT, 140.0, 11, MUTED_COLOR)
			var tid_spans: Array = _selected_spans_by_tid.get(tid, [])
			for sp_var: Variant in tid_spans:
				var sp: Dictionary = sp_var
				var rel_start := float(int(sp["start_us"]) - f_start_us)
				var x0 := flame_rect.position.x + clampf(rel_start / f_dur_us, 0.0, 1.0) * flame_rect.size.x
				var w := maxf(2.0, (float(sp["dur_us"]) / f_dur_us) * flame_rect.size.x)
				var y0 := lane_y + 16.0 + float(int(sp["depth"])) * (row_h + 2.0)
				if y0 + row_h > lane_y + lane_h:
					continue
				var box := Rect2(x0, y0, minf(w, flame_rect.end.x - x0), row_h)
				var sname: String = sp["name"]
				draw_rect(box, _scope_color(sname), true)
				if font != null and box.size.x >= 38.0:
					draw_string(font, Vector2(box.position.x + 3.0, box.position.y + 12.0), sname,
							HORIZONTAL_ALIGNMENT_LEFT, box.size.x - 6.0, 11, Color(0.05, 0.06, 0.08, 1.0))

	# 3. Footer: top slow function.
	var top_scopes: Array = _summary.get("top_scopes", [])
	if font != null and not top_scopes.is_empty():
		var top0: Dictionary = top_scopes[0]
		var footer := "Top self: %s (self %.2f ms, total %.2f ms, %d calls)" % [
			String(top0["name"]), float(top0["self_ms"]), float(top0["total_ms"]), int(top0["calls"])]
		draw_string(font, Vector2(pad, size.y - 7.0), footer, HORIZONTAL_ALIGNMENT_LEFT,
				size.x - pad * 2.0, 12, TEXT_COLOR)


func _attach_listener() -> void:
	if _trace != null and not _listener_attached:
		_trace.add_listener(_on_trace_state)
		_listener_attached = true


func _detach_listener() -> void:
	if _trace != null and _listener_attached:
		_trace.remove_listener(_on_trace_state)
		_listener_attached = false


func _on_trace_state(state: String) -> void:
	if state == "stopped" or state == "cleared":
		_selected_frame = -1
		_selected_spans_by_tid = {}
		_mark_dirty()


func _on_resized() -> void:
	if is_visible_in_tree():
		queue_redraw()


func _on_visibility_changed() -> void:
	if is_visible_in_tree() and _dirty:
		refresh()


func _mark_dirty() -> void:
	_dirty = true
	if is_inside_tree() and is_visible_in_tree():
		refresh()


static func _scope_color(scope_name: String) -> Color:
	var h := float(absi(scope_name.hash()) % 360) / 360.0
	return Color.from_hsv(h, 0.55, 0.85, 0.92)
