class_name AaaVoiceTimeline
extends Control
## Debug voice-timeline overlay and headless image renderer for AaaVoicePool (G17).
##
## Top panel: per-voice horizontal bars coloured by state (cyan = intro, green = physical body/loop,
## amber = outro, violet = virtual voice, white tick = promoted rejoin).
## Bottom panel: active physical/total voice counts against the red max_voices limit line and the
## orange ducking attenuation curve (0 dB down to -24 dB).
##
## Idle-free: disables `_process` and pool timeline capture while hidden, unassigned, or when the
## bound voice pool is idle, waking automatically via `pool_activity_changed`.

const BG_COLOR := Color(0.08, 0.09, 0.11, 1.0)
const GRID_COLOR := Color(0.18, 0.20, 0.25, 1.0)
const BORDER_COLOR := Color(0.28, 0.31, 0.38, 1.0)
const VIRTUAL_COLOR := Color(0.68, 0.34, 0.88, 1.0)
const INTRO_COLOR := Color(0.20, 0.78, 0.90, 1.0)
const BODY_COLOR := Color(0.24, 0.82, 0.44, 1.0)
const OUTRO_COLOR := Color(0.95, 0.72, 0.22, 1.0)
const REJOIN_COLOR := Color(1.0, 1.0, 1.0, 1.0)
const LIMIT_COLOR := Color(0.92, 0.28, 0.28, 1.0)
const DUCK_COLOR := Color(1.0, 0.58, 0.16, 1.0)
const ACTIVE_BAR_COLOR := Color(0.45, 0.24, 0.62, 1.0)
const PHYS_BAR_COLOR := Color(0.20, 0.62, 0.36, 1.0)

var voice_pool: Node = null
var _capacity: int = 360
var _owns_timeline: bool = false
var _last_revision: int = -1


func _ready() -> void:
	set_process(false)
	visibility_changed.connect(_on_visibility_changed)
	_on_visibility_changed()


func _enter_tree() -> void:
	_on_visibility_changed()


func _exit_tree() -> void:
	_release_owned_timeline()
	set_process(false)


## Binds this debug view to an AaaVoicePool. Timeline capture is enabled only while visible.
func bind_pool(pool: Node, capacity: int = 360) -> void:
	if is_instance_valid(voice_pool) and voice_pool != pool:
		_disconnect_pool(voice_pool)
		_release_owned_timeline()
	elif not is_instance_valid(voice_pool):
		_owns_timeline = false
	voice_pool = pool
	_capacity = maxi(capacity, 0)
	_last_revision = -1
	if is_instance_valid(voice_pool) and voice_pool.has_signal(&"pool_activity_changed"):
		if not voice_pool.is_connected(&"pool_activity_changed", _on_pool_activity_changed):
			voice_pool.connect(&"pool_activity_changed", _on_pool_activity_changed)
	_on_visibility_changed()


func _disconnect_pool(pool: Node) -> void:
	if pool.has_signal(&"pool_activity_changed") and pool.is_connected(&"pool_activity_changed", _on_pool_activity_changed):
		pool.disconnect(&"pool_activity_changed", _on_pool_activity_changed)


func _release_owned_timeline() -> void:
	if _owns_timeline and is_instance_valid(voice_pool) and voice_pool.has_method(&"enable_timeline"):
		voice_pool.call(&"enable_timeline", 0)
	_owns_timeline = false


func _on_pool_activity_changed(_active: bool) -> void:
	_sync_processing()


func _on_visibility_changed() -> void:
	var shown: bool = is_inside_tree() and visible and is_instance_valid(voice_pool)
	if shown:
		if not _owns_timeline and _capacity > 0 and voice_pool.has_method(&"enable_timeline"):
			var snap: Dictionary = voice_pool.call(&"get_timeline_snapshot") as Dictionary
			var times: PackedFloat32Array = snap.get("times", PackedFloat32Array()) as PackedFloat32Array
			if times.is_empty():
				voice_pool.call(&"enable_timeline", _capacity)
				_owns_timeline = true
	else:
		_release_owned_timeline()
	_sync_processing()


func _sync_processing() -> void:
	if not is_inside_tree() or not visible or not is_instance_valid(voice_pool):
		set_process(false)
		return
	var pool_active: bool = bool(voice_pool.call(&"is_active")) if voice_pool.has_method(&"is_active") else true
	set_process(pool_active)
	queue_redraw()


func _process(_delta: float) -> void:
	if not is_instance_valid(voice_pool):
		voice_pool = null
		_owns_timeline = false
		set_process(false)
		return
	var rev: int = int(voice_pool.call(&"get_timeline_revision"))
	if rev != _last_revision:
		_last_revision = rev
		queue_redraw()
	if voice_pool.has_method(&"is_active") and not bool(voice_pool.call(&"is_active")):
		set_process(false)


func _draw() -> void:
	var w: float = size.x
	var h: float = size.y
	if w < 16.0 or h < 16.0:
		return
	draw_rect(Rect2(Vector2.ZERO, size), BG_COLOR, true)
	if not is_instance_valid(voice_pool) or not voice_pool.has_method(&"get_timeline_snapshot"):
		return
	var snap: Dictionary = voice_pool.call(&"get_timeline_snapshot") as Dictionary
	var times: PackedFloat32Array = snap.get("times", PackedFloat32Array()) as PackedFloat32Array
	if times.size() < 2:
		return
	var t_min: float = times[0]
	var t_max: float = times[times.size() - 1]
	if not (is_finite(t_min) and is_finite(t_max) and t_max > t_min):
		return
	var t_span: float = maxf(t_max - t_min, 0.001)
	var split_y: float = h * 0.66
	draw_line(Vector2(0.0, split_y), Vector2(w, split_y), BORDER_COLOR, 1.0)
	var lanes: Dictionary = snap.get("lanes", {}) as Dictionary
	var keys: Array = lanes.keys()
	keys.sort()
	var lane_count: int = mini(keys.size(), 24)
	if lane_count > 0:
		var row_h: float = maxf((split_y - 8.0) / float(lane_count), 3.0)
		for row: int in range(lane_count):
			var lane_v: Variant = lanes[keys[row]]
			if not (lane_v is Dictionary):
				continue
			var lane: Dictionary = lane_v as Dictionary
			var segs_v: Variant = lane.get("segments", [])
			var y0: float = 4.0 + float(row) * row_h
			if segs_v is Array:
				for seg_v: Variant in segs_v as Array:
					if not (seg_v is PackedFloat32Array):
						continue
					var seg: PackedFloat32Array = seg_v as PackedFloat32Array
					if seg.size() < 3 or not (is_finite(seg[0]) and is_finite(seg[1])):
						continue
					var x0: float = clampf(((seg[0] - t_min) / t_span) * w, 0.0, w)
					var x1: float = clampf(maxf(((seg[1] - t_min) / t_span) * w, x0 + 2.0), 0.0, w)
					draw_rect(Rect2(x0, y0, x1 - x0, maxf(row_h - 1.5, 2.0)), _state_color(int(seg[2])), true)
			var rejoins_v: Variant = lane.get("rejoins", PackedFloat32Array())
			if rejoins_v is PackedFloat32Array:
				for rt: float in rejoins_v as PackedFloat32Array:
					if is_finite(rt) and rt >= t_min and rt <= t_max:
						var rx: float = ((rt - t_min) / t_span) * w
						draw_line(Vector2(rx, y0), Vector2(rx, y0 + row_h - 1.0), REJOIN_COLOR, 2.0)

	# Bottom panel: active/physical counts, max_voices limit line, and ducking curve.
	var bot_top: float = split_y + 4.0
	var bot_h: float = maxf(h - bot_top - 4.0, 1.0)
	var phys: PackedInt32Array = snap.get("physical", PackedInt32Array()) as PackedInt32Array
	var active: PackedInt32Array = snap.get("active", PackedInt32Array()) as PackedInt32Array
	var duck: PackedFloat32Array = snap.get("duck_db", PackedFloat32Array()) as PackedFloat32Array
	var mv_draw: Variant = snap.get("max_voices", 16)
	var max_v: int = maxi(int(mv_draw), 1) if (mv_draw is int or (mv_draw is float and is_finite(float(mv_draw)))) else 16
	var n_act: int = mini(times.size(), active.size())
	var n_phy: int = mini(times.size(), phys.size())
	var peak_count: int = max_v
	for i: int in range(n_act):
		if active[i] > peak_count:
			peak_count = active[i]
	for i: int in range(n_act):
		var x: float = ((times[i] - t_min) / t_span) * w
		var act_h: float = clampf(float(active[i]) / float(peak_count), 0.0, 1.0) * bot_h
		if act_h > 0.0:
			draw_rect(Rect2(x, bot_top + bot_h - act_h, 2.0, act_h), ACTIVE_BAR_COLOR, true)
	for i: int in range(n_phy):
		var x: float = ((times[i] - t_min) / t_span) * w
		var phy_h: float = clampf(float(phys[i]) / float(peak_count), 0.0, 1.0) * bot_h
		if phy_h > 0.0:
			draw_rect(Rect2(x, bot_top + bot_h - phy_h, 2.0, phy_h), PHYS_BAR_COLOR, true)
	var limit_y: float = clampf(bot_top + bot_h - (float(max_v) / float(peak_count)) * bot_h, bot_top, bot_top + bot_h)
	draw_line(Vector2(0.0, limit_y), Vector2(w, limit_y), LIMIT_COLOR, 2.0)
	var n_duck: int = mini(times.size(), duck.size())
	for i: int in range(1, n_duck):
		if not (is_finite(duck[i - 1]) and is_finite(duck[i])):
			continue
		var x_a: float = ((times[i - 1] - t_min) / t_span) * w
		var x_b: float = ((times[i] - t_min) / t_span) * w
		var y_a: float = bot_top + clampf(-duck[i - 1] / 24.0, 0.0, 1.0) * bot_h
		var y_b: float = bot_top + clampf(-duck[i] / 24.0, 0.0, 1.0) * bot_h
		draw_line(Vector2(x_a, y_a), Vector2(x_b, y_b), DUCK_COLOR, 2.0)


## Renders a voice timeline snapshot into a standalone RGBA8 Image (works headless, no GPU needed).
static func render_image(snapshot: Dictionary, width: int = 960, height: int = 360) -> Image:
	var w: int = clampi(width, 64, 4096)
	var h: int = clampi(height, 64, 2048)
	var img := Image.create_empty(w, h, false, Image.FORMAT_RGBA8)
	img.fill(BG_COLOR)
	var times_v: Variant = snapshot.get("times", PackedFloat32Array())
	if not (times_v is PackedFloat32Array):
		return img
	var times: PackedFloat32Array = times_v as PackedFloat32Array
	if times.size() < 2:
		return img
	var t_min: float = times[0]
	var t_max: float = times[times.size() - 1]
	if not (is_finite(t_min) and is_finite(t_max) and t_max > t_min):
		return img
	var t_span: float = maxf(t_max - t_min, 0.001)
	var pad: int = mini(12, mini(w / 8, h / 8))
	var plot_w: int = maxi(w - pad * 2, 1)
	var split_y: int = clampi(int(float(h) * 0.66), pad + 4, h - pad - 8)

	# Vertical time grid lines (bounded step so large spans never hang).
	var grid_step: float = maxf(1.0, ceil(t_span / 32.0))
	var sec_mark: float = ceil(t_min / grid_step) * grid_step
	var grid_guard: int = 0
	while sec_mark < t_max and grid_guard < 64:
		var gx: int = clampi(pad + int(((sec_mark - t_min) / t_span) * float(plot_w)), pad, w - pad - 1)
		img.fill_rect(Rect2i(gx, pad, 1, maxi(h - pad * 2, 1)), GRID_COLOR)
		sec_mark += grid_step
		grid_guard += 1
	img.fill_rect(Rect2i(pad, split_y, plot_w, 2), BORDER_COLOR)

	# Top panel: voice lanes.
	var lanes_v: Variant = snapshot.get("lanes", {})
	if lanes_v is Dictionary:
		var lanes: Dictionary = lanes_v as Dictionary
		var keys: Array = lanes.keys()
		keys.sort()
		var lane_count: int = mini(keys.size(), 28)
		if lane_count > 0:
			var usable_h: int = maxi(split_y - pad - 4, 2)
			var row_step: float = float(usable_h) / float(lane_count)
			var bar_h: int = maxi(int(floor(row_step)) - 2, 2)
			for row: int in range(lane_count):
				var lane_v: Variant = lanes[keys[row]]
				if not (lane_v is Dictionary):
					continue
				var lane: Dictionary = lane_v as Dictionary
				var y0: int = clampi(pad + int(float(row) * row_step), pad, split_y - bar_h)
				var segs_v: Variant = lane.get("segments", [])
				if segs_v is Array:
					for seg_v: Variant in segs_v as Array:
						if not (seg_v is PackedFloat32Array):
							continue
						var seg: PackedFloat32Array = seg_v as PackedFloat32Array
						if seg.size() < 3 or not (is_finite(seg[0]) and is_finite(seg[1])):
							continue
						var x0: int = clampi(pad + int(((seg[0] - t_min) / t_span) * float(plot_w)), pad, w - pad - 1)
						var x1: int = clampi(pad + int(((seg[1] - t_min) / t_span) * float(plot_w)), pad, w - pad)
						var bw: int = maxi(x1 - x0, 2)
						img.fill_rect(Rect2i(x0, y0, mini(bw, w - pad - x0), bar_h), _state_color(int(seg[2])))
				var rejoins_v: Variant = lane.get("rejoins", PackedFloat32Array())
				if rejoins_v is PackedFloat32Array:
					for rt: float in rejoins_v as PackedFloat32Array:
						if is_finite(rt) and rt >= t_min and rt <= t_max:
							var rx: int = clampi(pad + int(((rt - t_min) / t_span) * float(plot_w)), pad, w - pad - 2)
							img.fill_rect(Rect2i(rx, y0, 2, bar_h), REJOIN_COLOR)

	# Bottom panel: voice count bars, max_voices red limit line, and orange ducking curve.
	var bot_top: int = mini(split_y + 6, h - pad - 2)
	var bot_h: int = maxi(h - bot_top - pad, 2)
	var phys: PackedInt32Array = snapshot.get("physical", PackedInt32Array()) as PackedInt32Array if snapshot.get("physical", null) is PackedInt32Array else PackedInt32Array()
	var active: PackedInt32Array = snapshot.get("active", PackedInt32Array()) as PackedInt32Array if snapshot.get("active", null) is PackedInt32Array else PackedInt32Array()
	var duck: PackedFloat32Array = snapshot.get("duck_db", PackedFloat32Array()) as PackedFloat32Array if snapshot.get("duck_db", null) is PackedFloat32Array else PackedFloat32Array()
	var mv_img: Variant = snapshot.get("max_voices", 16)
	var max_v: int = maxi(int(mv_img), 1) if (mv_img is int or (mv_img is float and is_finite(float(mv_img)))) else 16
	var n_act: int = mini(times.size(), active.size())
	var n_phy: int = mini(times.size(), phys.size())
	var n_duck: int = mini(times.size(), duck.size())
	var peak_count: int = max_v
	for i: int in range(n_act):
		if active[i] > peak_count:
			peak_count = active[i]
	var limit_y: int = clampi(bot_top + bot_h - int((float(max_v) / float(peak_count)) * float(bot_h)), bot_top, bot_top + bot_h - 1)
	for i: int in range(n_act):
		if not is_finite(times[i]):
			continue
		var x: int = clampi(pad + int(((times[i] - t_min) / t_span) * float(plot_w)), pad, w - pad - 1)
		var act_h: int = clampi(int((float(active[i]) / float(peak_count)) * float(bot_h)), 0, bot_h)
		if act_h > 0:
			img.fill_rect(Rect2i(x, bot_top + bot_h - act_h, 2, act_h), ACTIVE_BAR_COLOR)
	for i: int in range(n_phy):
		if not is_finite(times[i]):
			continue
		var x: int = clampi(pad + int(((times[i] - t_min) / t_span) * float(plot_w)), pad, w - pad - 1)
		var phy_h: int = clampi(int((float(phys[i]) / float(peak_count)) * float(bot_h)), 0, bot_h)
		if phy_h > 0:
			img.fill_rect(Rect2i(x, bot_top + bot_h - phy_h, 2, phy_h), PHYS_BAR_COLOR)
	img.fill_rect(Rect2i(pad, limit_y, plot_w, 2), LIMIT_COLOR)
	for i: int in range(1, n_duck):
		if not (is_finite(times[i - 1]) and is_finite(times[i]) and is_finite(duck[i - 1]) and is_finite(duck[i])):
			continue
		var x0: int = clampi(pad + int(((times[i - 1] - t_min) / t_span) * float(plot_w)), pad, w - pad - 1)
		var x1: int = clampi(pad + int(((times[i] - t_min) / t_span) * float(plot_w)), pad, w - pad - 1)
		var y0: int = clampi(bot_top + int(clampf(-duck[i - 1] / 24.0, 0.0, 1.0) * float(bot_h - 2)), bot_top, bot_top + bot_h - 2)
		var y1: int = clampi(bot_top + int(clampf(-duck[i] / 24.0, 0.0, 1.0) * float(bot_h - 2)), bot_top, bot_top + bot_h - 2)
		_draw_thick_segment(img, x0, y0, x1, y1, DUCK_COLOR)
	return img


static func _state_color(state: int) -> Color:
	if state == 0:
		return VIRTUAL_COLOR
	if state == 1:
		return INTRO_COLOR
	if state == 2:
		return BODY_COLOR
	return OUTRO_COLOR


static func _draw_thick_segment(img: Image, x0: int, y0: int, x1: int, y1: int, col: Color) -> void:
	var steps: int = maxi(absi(x1 - x0), absi(y1 - y0))
	var w: int = img.get_width()
	var h: int = img.get_height()
	if steps <= 0:
		img.fill_rect(Rect2i(clampi(x0, 0, w - 2), clampi(y0, 0, h - 2), 2, 2), col)
		return
	for k: int in range(steps + 1):
		var t: float = float(k) / float(steps)
		var px: int = clampi(int(round(lerpf(float(x0), float(x1), t))), 0, w - 2)
		var py: int = clampi(int(round(lerpf(float(y0), float(y1), t))), 0, h - 2)
		img.fill_rect(Rect2i(px, py, 2, 2), col)
