class_name AaaVoiceTimeline
extends Control
## Debug voice-timeline overlay and headless image renderer for AaaVoicePool (G17).
##
## Top panel: per-voice horizontal bars coloured by state (cyan = intro, green = physical body/loop,
## amber = outro, violet = virtual voice, white tick = promoted rejoin).
## Bottom panel: active physical/total voice counts against the red max_voices limit line and the
## orange ducking attenuation curve (0 dB down to -24 dB).
##
## Idle-free: does not run `_process` while hidden, unassigned, or while the voice pool is idle.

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

var voice_pool: Node = null
var _capacity: int = 360
var _last_revision: int = -1


func _ready() -> void:
	set_process(false)
	visibility_changed.connect(_on_visibility_changed)
	_on_visibility_changed()


func _exit_tree() -> void:
	set_process(false)


## Binds this debug view to an AaaVoicePool and enables timeline capture when visible.
func bind_pool(pool: Node, capacity: int = 360) -> void:
	voice_pool = pool
	_capacity = maxi(capacity, 0)
	_last_revision = -1
	_on_visibility_changed()


func _on_visibility_changed() -> void:
	var active: bool = is_inside_tree() and visible and is_instance_valid(voice_pool)
	if active and voice_pool.has_method(&"enable_timeline") and _capacity > 0:
		var snap: Dictionary = voice_pool.call(&"get_timeline_snapshot") as Dictionary
		var times: PackedFloat32Array = snap.get("times", PackedFloat32Array()) as PackedFloat32Array
		if times.is_empty():
			voice_pool.call(&"enable_timeline", _capacity)
	set_process(active)
	if active:
		queue_redraw()


func _process(_delta: float) -> void:
	if not is_instance_valid(voice_pool):
		voice_pool = null
		set_process(false)
		return
	var rev: int = int(voice_pool.call(&"get_timeline_revision"))
	if rev != _last_revision:
		_last_revision = rev
		queue_redraw()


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
	var t_span: float = maxf(times[times.size() - 1] - t_min, 0.001)
	var split_y: float = h * 0.68
	draw_line(Vector2(0.0, split_y), Vector2(w, split_y), BORDER_COLOR, 1.0)
	var lanes: Dictionary = snap.get("lanes", {}) as Dictionary
	var keys: Array = lanes.keys()
	keys.sort()
	var lane_count: int = mini(keys.size(), 24)
	if lane_count > 0:
		var row_h: float = maxf((split_y - 8.0) / float(lane_count), 3.0)
		for row: int in range(lane_count):
			var lane: Dictionary = lanes[keys[row]] as Dictionary
			var segs: Array = lane["segments"] as Array
			var y0: float = 4.0 + float(row) * row_h
			for seg_v: Variant in segs:
				var seg: PackedFloat32Array = seg_v as PackedFloat32Array
				var x0: float = ((seg[0] - t_min) / t_span) * w
				var x1: float = maxf(((seg[1] - t_min) / t_span) * w, x0 + 2.0)
				draw_rect(Rect2(x0, y0, x1 - x0, maxf(row_h - 1.5, 2.0)), _state_color(int(seg[2])), true)
			var rejoins: PackedFloat32Array = lane["rejoins"] as PackedFloat32Array
			for rt: float in rejoins:
				var rx: float = ((rt - t_min) / t_span) * w
				draw_line(Vector2(rx, y0), Vector2(rx, y0 + row_h - 1.0), REJOIN_COLOR, 2.0)
	var duck: PackedFloat32Array = snap.get("duck_db", PackedFloat32Array()) as PackedFloat32Array
	var bot_h: float = h - split_y - 8.0
	for i: int in range(1, times.size()):
		var x_a: float = ((times[i - 1] - t_min) / t_span) * w
		var x_b: float = ((times[i] - t_min) / t_span) * w
		var y_a: float = split_y + 4.0 + clampf(-duck[i - 1] / 24.0, 0.0, 1.0) * bot_h
		var y_b: float = split_y + 4.0 + clampf(-duck[i] / 24.0, 0.0, 1.0) * bot_h
		draw_line(Vector2(x_a, y_a), Vector2(x_b, y_b), DUCK_COLOR, 2.0)


## Renders a voice timeline snapshot into a standalone RGBA8 Image (works headless, no GPU needed).
static func render_image(snapshot: Dictionary, width: int = 960, height: int = 360) -> Image:
	var w: int = clampi(width, 64, 4096)
	var h: int = clampi(height, 64, 2048)
	var img := Image.create_empty(w, h, false, Image.FORMAT_RGBA8)
	img.fill(BG_COLOR)
	var times: PackedFloat32Array = snapshot.get("times", PackedFloat32Array()) as PackedFloat32Array
	if times.size() < 2:
		return img
	var t_min: float = times[0]
	var t_max: float = times[times.size() - 1]
	var t_span: float = maxf(t_max - t_min, 0.001)
	var pad: int = 12
	var plot_w: int = w - pad * 2
	var split_y: int = int(float(h) * 0.66)

	# Vertical 1-second grid lines.
	var sec_mark: float = ceil(t_min)
	while sec_mark < t_max:
		var gx: int = pad + int(((sec_mark - t_min) / t_span) * float(plot_w))
		img.fill_rect(Rect2i(gx, pad, 1, h - pad * 2), GRID_COLOR)
		sec_mark += 1.0
	img.fill_rect(Rect2i(pad, split_y, plot_w, 2), BORDER_COLOR)

	# Top panel: voice lanes.
	var lanes: Dictionary = snapshot.get("lanes", {}) as Dictionary
	var keys: Array = lanes.keys()
	keys.sort()
	var lane_count: int = mini(keys.size(), 28)
	if lane_count > 0:
		var usable_h: int = split_y - pad - 8
		var row_step: float = float(usable_h) / float(lane_count)
		var bar_h: int = maxi(int(floor(row_step)) - 2, 2)
		for row: int in range(lane_count):
			var lane: Dictionary = lanes[keys[row]] as Dictionary
			var segs: Array = lane["segments"] as Array
			var y0: int = pad + int(float(row) * row_step)
			for seg_v: Variant in segs:
				var seg: PackedFloat32Array = seg_v as PackedFloat32Array
				var x0: int = pad + int(((seg[0] - t_min) / t_span) * float(plot_w))
				var x1: int = pad + int(((seg[1] - t_min) / t_span) * float(plot_w))
				var bw: int = maxi(x1 - x0, 2)
				img.fill_rect(Rect2i(x0, y0, mini(bw, w - pad - x0), bar_h), _state_color(int(seg[2])))
			var rejoins: PackedFloat32Array = lane["rejoins"] as PackedFloat32Array
			for rt: float in rejoins:
				var rx: int = clampi(pad + int(((rt - t_min) / t_span) * float(plot_w)), pad, w - pad - 2)
				img.fill_rect(Rect2i(rx, y0, 2, bar_h), REJOIN_COLOR)

	# Bottom panel: voice count bars, max_voices red limit line, and orange ducking curve.
	var bot_top: int = split_y + 10
	var bot_h: int = h - bot_top - pad
	var phys: PackedInt32Array = snapshot.get("physical", PackedInt32Array()) as PackedInt32Array
	var active: PackedInt32Array = snapshot.get("active", PackedInt32Array()) as PackedInt32Array
	var duck: PackedFloat32Array = snapshot.get("duck_db", PackedFloat32Array()) as PackedFloat32Array
	var max_v: int = maxi(int(snapshot.get("max_voices", 16)), 1)
	var peak_count: int = max_v
	for i: int in range(active.size()):
		if active[i] > peak_count:
			peak_count = active[i]
	var limit_y: int = bot_top + bot_h - int((float(max_v) / float(peak_count)) * float(bot_h))
	for i: int in range(times.size()):
		var x: int = clampi(pad + int(((times[i] - t_min) / t_span) * float(plot_w)), pad, w - pad - 1)
		var act_h: int = int((float(active[i]) / float(peak_count)) * float(bot_h))
		var phy_h: int = int((float(phys[i]) / float(peak_count)) * float(bot_h))
		if act_h > 0:
			img.fill_rect(Rect2i(x, bot_top + bot_h - act_h, 2, act_h), Color(0.45, 0.24, 0.62, 1.0))
		if phy_h > 0:
			img.fill_rect(Rect2i(x, bot_top + bot_h - phy_h, 2, phy_h), Color(0.20, 0.62, 0.36, 1.0))
	img.fill_rect(Rect2i(pad, clampi(limit_y, bot_top, bot_top + bot_h - 1), plot_w, 2), LIMIT_COLOR)
	for i: int in range(1, times.size()):
		var x0: int = pad + int(((times[i - 1] - t_min) / t_span) * float(plot_w))
		var x1: int = pad + int(((times[i] - t_min) / t_span) * float(plot_w))
		var y0: int = bot_top + int(clampf(-duck[i - 1] / 24.0, 0.0, 1.0) * float(bot_h - 3))
		var y1: int = bot_top + int(clampf(-duck[i] / 24.0, 0.0, 1.0) * float(bot_h - 3))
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
