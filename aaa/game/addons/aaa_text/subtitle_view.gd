class_name AaaSubtitleView
extends Control
## Game-agnostic subtitle and closed-caption overlay with speaker names and colours, size presets,
## background styling, reading-speed extension, overlapping-speaker stacking, RTL layout, and
## directional sound captions.
##
## Zero-cost idle contract: no autoload, `_process` is disabled whenever no audio player or timed
## sound caption is active, row widgets are pooled once up front, and steady active frames allocate
## zero bytes on the heap. Budget: <= 0.1 ms/frame with 4 lines shown, 0.0 ms when idle.

const SubtitleTrack := preload("res://addons/aaa_text/subtitle_track.gd")

enum TextSize { SMALL, DEFAULT, LARGE, EXTRA_LARGE }
enum BackgroundStyle { NONE, SHADOW_ONLY, TRANSLUCENT_BOX, SOLID_BOX }

const SIZE_FONT_PX: Array[int] = [20, 28, 36, 44]
const SIZE_MAX_CHARS: Array[int] = [42, 42, 36, 32]
const _DIRECTION_SYMBOLS: PackedStringArray = ["↑", "↗", "→", "↘", "↓", "↙", "←", "↖"]
const _AUTO_SPEAKER_PALETTE: Array[Color] = [
	Color(0.48, 0.86, 1.00, 1.0),  # sky cyan
	Color(1.00, 0.80, 0.38, 1.0),  # warm amber
	Color(0.58, 0.96, 0.64, 1.0),  # mint green
	Color(1.00, 0.62, 0.72, 1.0),  # coral rose
	Color(0.80, 0.70, 1.00, 1.0),  # soft lavender
	Color(1.00, 0.94, 0.52, 1.0),  # pale gold
	Color(0.52, 0.94, 0.90, 1.0),  # seafoam
	Color(1.00, 0.72, 0.50, 1.0),  # apricot
]
const _MAX_POOL_ROWS := 8
const _MAX_LIVE_CAPTIONS := 8

## Emitted when the set of visible rows changes.
signal subtitles_changed(active_count: int)

@export var text_size: TextSize = TextSize.DEFAULT:
	set(value):
		if text_size != value:
			text_size = value
			_apply_style()
			_rebuild_visible_rows()

@export var background_style: BackgroundStyle = BackgroundStyle.TRANSLUCENT_BOX:
	set(value):
		if background_style != value:
			background_style = value
			_apply_style()

@export var background_color: Color = Color(0.04, 0.04, 0.06, 1.0):
	set(value):
		background_color = value
		_apply_style()

@export_range(0.0, 1.0, 0.05) var background_opacity: float = 0.72:
	set(value):
		background_opacity = clampf(value, 0.0, 1.0)
		_apply_style()

@export var text_color: Color = Color(0.97, 0.97, 0.97, 1.0):
	set(value):
		text_color = value
		_apply_style()

@export var sound_caption_color: Color = Color(0.86, 0.93, 1.0, 1.0):
	set(value):
		sound_caption_color = value
		_rebuild_visible_rows()

@export var show_speaker_names: bool = true:
	set(value):
		if show_speaker_names != value:
			show_speaker_names = value
			_rebuild_visible_rows()

@export var show_sound_captions: bool = true:
	set(value):
		if show_sound_captions != value:
			show_sound_captions = value
			_invalidate_window()
			if _current_time >= 0.0:
				_sync_time(_current_time, true)
			else:
				_rebuild_visible_rows()

@export var show_direction_arrows: bool = true:
	set(value):
		if show_direction_arrows != value:
			show_direction_arrows = value
			_rebuild_visible_rows()

## Target reading speed in characters/second (0.0 disables reading-speed extension).
@export_range(0.0, 40.0, 0.5) var reading_speed_cps: float = 17.0:
	set(value):
		reading_speed_cps = maxf(0.0, value)
		_recompute_effective_ends()
		_invalidate_window()
		if _current_time >= 0.0:
			_sync_time(_current_time, true)

@export_range(0.0, 5.0, 0.1) var min_cue_duration_sec: float = 1.0:
	set(value):
		min_cue_duration_sec = maxf(0.0, value)
		_recompute_effective_ends()
		_invalidate_window()
		if _current_time >= 0.0:
			_sync_time(_current_time, true)

@export_range(0.0, 10.0, 0.25) var max_reading_extension_sec: float = 3.0:
	set(value):
		max_reading_extension_sec = maxf(0.0, value)
		_recompute_effective_ends()
		_invalidate_window()
		if _current_time >= 0.0:
			_sync_time(_current_time, true)

## Explicit max characters per line (0 uses the size preset: 42 at TextSize.DEFAULT).
@export_range(0, 80, 1) var max_chars_per_line: int = 0:
	set(value):
		max_chars_per_line = maxi(0, value)
		_rebuild_visible_rows()

@export_range(1, 8, 1) var max_visible_cues: int = 4:
	set(value):
		max_visible_cues = clampi(value, 1, _MAX_POOL_ROWS)
		_rebuild_visible_rows()

@export var reference_height_px: float = 720.0
@export var scale_with_viewport: bool = true
@export_range(0.02, 0.20, 0.01) var safe_margin_fraction: float = 0.05
@export var font: Font = null:
	set(value):
		font = value
		_apply_style()

## Draws title-safe margin lines, row bounds, and preset diagnostics when enabled (zero cost when false).
@export var debug_overlay: bool = false:
	set(value):
		if debug_overlay != value:
			debug_overlay = value
			queue_redraw()

var speaker_colors: Dictionary = {}
var track: SubtitleTrack = null:
	set(value):
		track = value
		_recompute_effective_ends()
		_invalidate_window()
		if track != null and _current_time >= 0.0:
			_sync_time(_current_time, true)
		else:
			_clear_displayed_rows()
		_update_processing_state()

var listener: Node3D = null

var _has_audio_player := false
var _audio_player: Node = null
var _player_1d: AudioStreamPlayer = null
var _player_2d: AudioStreamPlayer2D = null
var _player_3d: AudioStreamPlayer3D = null
var _stack: VBoxContainer = null
var _row_stylebox: StyleBoxFlat = null
var _rows: Array[_RowWidget] = []

# Pre-allocated hot-path buffers (zero per-frame heap allocation).
var _active_indices := PackedInt32Array()
var _prev_indices := PackedInt32Array()
var _active_count := 0
var _prev_count := 0
var _constancy_window := PackedFloat64Array()
var _effective_ends := PackedFloat64Array()
var _effective_prefix := PackedFloat64Array()
var _current_time := -1.0
var _last_viewport_size := Vector2.ZERO
var _process_call_count := 0

# Fixed-capacity pool for live gameplay sound captions (e.g. footsteps, distant alarms).
var _live_active := PackedByteArray()
var _live_remaining := PackedFloat64Array()
var _live_texts := PackedStringArray()
var _live_dirs := PackedFloat32Array()
var _live_nodes: Array[Node3D] = []
var _live_serials := PackedInt32Array()
var _live_count := 0
var _live_next_serial := 1


class _DirectionArrow extends Control:
	var bearing_deg: float = 0.0
	var arrow_color: Color = Color(0.95, 0.97, 1.0, 1.0)
	var outline_color: Color = Color(0.0, 0.0, 0.0, 0.92)
	var _poly := PackedVector2Array()
	var _ring := PackedVector2Array()

	func _init() -> void:
		mouse_filter = Control.MOUSE_FILTER_IGNORE
		size_flags_vertical = Control.SIZE_SHRINK_CENTER
		_poly.resize(4)
		_ring.resize(5)

	func configure(deg: float, size_px: float, color: Color) -> void:
		var changed := (
			absf(deg - bearing_deg) > 0.5
			or absf(size_px - custom_minimum_size.x) > 0.5
			or color != arrow_color
		)
		bearing_deg = deg
		arrow_color = color
		custom_minimum_size = Vector2(size_px, size_px)
		if changed:
			queue_redraw()

	func _draw() -> void:
		var center := size * 0.5
		var r := minf(size.x, size.y) * 0.44
		var rad := deg_to_rad(bearing_deg)
		var dir := Vector2(sin(rad), -cos(rad))
		var perp := Vector2(-dir.y, dir.x)
		_poly[0] = center + dir * r
		_poly[1] = center - dir * (0.68 * r) + perp * (0.72 * r)
		_poly[2] = center - dir * (0.24 * r)
		_poly[3] = center - dir * (0.68 * r) - perp * (0.72 * r)
		_ring[0] = _poly[0]
		_ring[1] = _poly[1]
		_ring[2] = _poly[2]
		_ring[3] = _poly[3]
		_ring[4] = _poly[0]
		draw_colored_polygon(_poly, arrow_color)
		draw_polyline(_ring, outline_color, maxf(1.5, size.x * 0.08), true)


class _RowWidget extends RefCounted:
	var panel: PanelContainer
	var hbox: HBoxContainer
	var arrow: _DirectionArrow
	var speaker_label: Label
	var body_label: Label
	var speaker_name := ""
	var raw_text := ""
	var wrapped_lines := PackedStringArray()
	var is_sound := false
	var is_rtl := false
	var direction_deg := NAN
	var source_node: Node3D = null


func _init() -> void:
	_active_indices.resize(_MAX_POOL_ROWS)
	_prev_indices.resize(_MAX_POOL_ROWS)
	_constancy_window.resize(2)
	_constancy_window[0] = INF
	_constancy_window[1] = -INF
	_live_active.resize(_MAX_LIVE_CAPTIONS)
	_live_remaining.resize(_MAX_LIVE_CAPTIONS)
	_live_texts.resize(_MAX_LIVE_CAPTIONS)
	_live_dirs.resize(_MAX_LIVE_CAPTIONS)
	_live_nodes.resize(_MAX_LIVE_CAPTIONS)
	_live_serials.resize(_MAX_LIVE_CAPTIONS)


func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	_build_ui_pool()
	_apply_style()
	if _active_count > 0 or _live_count > 0:
		_rebuild_visible_rows()
	resized.connect(_on_resized)
	_update_processing_state()


func _build_ui_pool() -> void:
	if _stack != null:
		return
	_row_stylebox = StyleBoxFlat.new()
	_row_stylebox.corner_radius_top_left = 6
	_row_stylebox.corner_radius_top_right = 6
	_row_stylebox.corner_radius_bottom_left = 6
	_row_stylebox.corner_radius_bottom_right = 6
	_row_stylebox.content_margin_left = 14.0
	_row_stylebox.content_margin_right = 14.0
	_row_stylebox.content_margin_top = 6.0
	_row_stylebox.content_margin_bottom = 6.0

	_stack = VBoxContainer.new()
	_stack.name = "SubtitleStack"
	_stack.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_stack.anchor_left = 0.0
	_stack.anchor_top = 0.0
	_stack.anchor_right = 1.0
	_stack.anchor_bottom = 1.0
	_stack.alignment = BoxContainer.ALIGNMENT_END
	_stack.add_theme_constant_override(&"separation", 8)
	_stack.visible = false
	add_child(_stack)

	for i in _MAX_POOL_ROWS:
		var row := _RowWidget.new()
		row.panel = PanelContainer.new()
		row.panel.name = "Row_%d" % i
		row.panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.panel.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		row.panel.add_theme_stylebox_override(&"panel", _row_stylebox)
		row.panel.visible = false

		row.hbox = HBoxContainer.new()
		row.hbox.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.hbox.alignment = BoxContainer.ALIGNMENT_CENTER
		row.hbox.add_theme_constant_override(&"separation", 8)
		row.panel.add_child(row.hbox)

		row.arrow = _DirectionArrow.new()
		row.arrow.visible = false
		row.hbox.add_child(row.arrow)

		row.speaker_label = Label.new()
		row.speaker_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.speaker_label.autowrap_mode = TextServer.AUTOWRAP_OFF
		row.speaker_label.vertical_alignment = VERTICAL_ALIGNMENT_TOP
		row.speaker_label.visible = false
		row.hbox.add_child(row.speaker_label)

		row.body_label = Label.new()
		row.body_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.body_label.autowrap_mode = TextServer.AUTOWRAP_OFF
		row.body_label.vertical_alignment = VERTICAL_ALIGNMENT_TOP
		row.hbox.add_child(row.body_label)

		_stack.add_child(row.panel)
		row.panel.item_rect_changed.connect(_on_row_rect_changed)
		_rows.append(row)


## Binds an AudioStreamPlayer / AudioStreamPlayer2D / AudioStreamPlayer3D and track.
## A stopped player stays idle unless there are live captions. Use play_audio() or
## call sync_audio() after starting the bound player externally to wake the view.
func bind_audio(player: Node, subtitle_track: SubtitleTrack = null) -> void:
	unbind_audio()
	if subtitle_track != null:
		track = subtitle_track
	if player == null or not player.has_method(&"get_playback_position") or not player.has_method(&"is_playing"):
		return
	_has_audio_player = true
	_audio_player = player
	_player_1d = player as AudioStreamPlayer
	_player_2d = player as AudioStreamPlayer2D
	_player_3d = player as AudioStreamPlayer3D
	if player.has_signal(&"finished"):
		var cb := Callable(self, &"_on_audio_finished")
		if not player.is_connected(&"finished", cb):
			player.connect(&"finished", cb)
	if _is_audio_live():
		set_process(true)
		_sync_time(_read_audio_pos(), true)
	else:
		_update_processing_state()


## Detaches the bound audio player, clears displayed cues, and turns `_process` off when idle.
func unbind_audio() -> void:
	if _has_audio_player and is_instance_valid(_audio_player):
		var cb := Callable(self, &"_on_audio_finished")
		if _audio_player.has_signal(&"finished") and _audio_player.is_connected(&"finished", cb):
			_audio_player.disconnect(&"finished", cb)
	_has_audio_player = false
	_audio_player = null
	_player_1d = null
	_player_2d = null
	_player_3d = null
	_current_time = -1.0
	_clear_displayed_rows()
	_update_processing_state()


## Starts bound audio playback from `from_position` seconds and activates subtitle tracking.
func play_audio(from_position := 0.0) -> void:
	if _has_audio_player and is_instance_valid(_audio_player):
		_audio_player.call(&"play", from_position)
		_audio_player.set(&"stream_paused", false)
		set_process(true)
		_sync_time(maxf(0.0, from_position), true)
	else:
		set_time(from_position)


## Pauses or resumes the bound audio player while keeping the cue at the paused position visible.
func pause_audio(paused := true) -> void:
	if not _has_audio_player or not is_instance_valid(_audio_player):
		return
	_audio_player.set(&"stream_paused", paused)
	_sync_time(_read_audio_pos(), true)
	_update_processing_state()


## Seeks the bound audio player to `to_position` seconds (works both while playing and while paused;
## while paused, stock Godot AudioStreamPlayer requires stop -> play(target) -> stream_paused = true).
func seek_audio(to_position: float) -> void:
	var target := maxf(0.0, to_position)
	if not _has_audio_player or not is_instance_valid(_audio_player):
		set_time(target)
		return
	var was_paused := bool(_audio_player.get(&"stream_paused"))
	if was_paused:
		# Stop first so the paused playback at slot 0 is cleared before starting at target, then re-pause.
		_audio_player.call(&"stop")
		_audio_player.call(&"play", target)
		_audio_player.set(&"stream_paused", true)
	elif bool(_audio_player.call(&"is_playing")):
		_audio_player.call(&"seek", target)
	else:
		_audio_player.call(&"play", target)
	set_process(true)
	_sync_time(target, true)


## Stops the bound audio player, hides track cues, and disables `_process` when no live captions remain.
func stop_audio() -> void:
	if _has_audio_player and is_instance_valid(_audio_player):
		_audio_player.set(&"stream_paused", false)
		_audio_player.call(&"stop")
	_current_time = -1.0
	_clear_displayed_rows()
	_update_processing_state()


## Syncs immediately to the bound audio player (useful if the game started `player.play()` directly).
func sync_audio() -> void:
	if _has_audio_player and is_instance_valid(_audio_player) and _is_audio_live():
		set_process(true)
		_sync_time(_read_audio_pos(), true)
	else:
		_current_time = -1.0
		_clear_displayed_rows()
		_update_processing_state()


## Manual/deterministic timeline sync (keeps `_process` disabled unless live sound captions are ticking).
func set_time(time_sec: float) -> void:
	_sync_time(time_sec, false)
	_update_processing_state()


## Pushes a timed non-speech sound caption with an optional static bearing (deg) or live 3D source node.
func push_sound_caption(
	caption_text: String,
	duration_sec := 2.0,
	direction_deg := NAN,
	source_node: Node3D = null,
) -> int:
	var slot := -1
	var oldest_serial := 2147483647
	var oldest_slot := 0
	for i in _MAX_LIVE_CAPTIONS:
		if _live_active[i] == 0:
			slot = i
			break
		if _live_serials[i] < oldest_serial:
			oldest_serial = _live_serials[i]
			oldest_slot = i
	if slot == -1:
		slot = oldest_slot
	else:
		_live_count += 1
	var serial := _live_next_serial
	_live_next_serial += 1
	_live_active[slot] = 1
	_live_remaining[slot] = maxf(0.05, duration_sec)
	_live_texts[slot] = caption_text
	_live_dirs[slot] = direction_deg
	_live_nodes[slot] = source_node
	_live_serials[slot] = serial
	_rebuild_visible_rows()
	_update_processing_state()
	return serial


func clear_sound_captions() -> void:
	for i in _MAX_LIVE_CAPTIONS:
		_live_active[i] = 0
		_live_nodes[i] = null
	_live_count = 0
	_rebuild_visible_rows()
	_update_processing_state()


func set_speaker_color(speaker: String, color: Color) -> void:
	speaker_colors[speaker] = color
	_rebuild_visible_rows()


## Returns the configured colour for `speaker`, or a deterministic high-contrast palette colour.
func get_speaker_color(speaker: String) -> Color:
	if speaker_colors.has(speaker):
		var configured: Color = speaker_colors[speaker]
		return configured
	var h: int = 2166136261  # FNV-1a 32-bit offset basis
	var utf8 := speaker.to_utf8_buffer()
	for b in utf8:
		h = ((h ^ int(b)) * 16777619) & 0x7FFFFFFF
	return _AUTO_SPEAKER_PALETTE[h % _AUTO_SPEAKER_PALETTE.size()]


## Effective max characters per line for the active `text_size` (42 at `TextSize.DEFAULT`).
func effective_max_chars() -> int:
	if max_chars_per_line > 0:
		return max_chars_per_line
	return SIZE_MAX_CHARS[int(text_size)]


## Current scaled font size in pixels for the viewport height.
func effective_font_px() -> int:
	var base := float(SIZE_FONT_PX[int(text_size)])
	if not scale_with_viewport:
		return roundi(base)
	var vh := _viewport_size().y
	var factor := clampf(vh / maxf(1.0, reference_height_px), 0.75, 3.0)
	return maxi(12, roundi(base * factor))


## Effective end time in seconds for cue `index`, including reading-speed extension and same-speaker clamping.
func effective_end_time(cue_index: int) -> float:
	if track == null or cue_index < 0 or cue_index >= track.cue_count():
		return 0.0
	if _effective_ends.size() == track.cue_count():
		return _effective_ends[cue_index]
	return track._ends[cue_index]


## Horizontal bearing in degrees [-180, +180] projected onto the world XZ plane from `listener_xform`
## to `source_pos` (0 = ahead, +90 = right, -90 = left, +-180 = behind). Safe for pitched cameras
## (including straight up/down) and non-uniformly scaled listener transforms.
static func compute_bearing_deg(listener_xform: Transform3D, source_pos: Vector3) -> float:
	var to_src := source_pos - listener_xform.origin
	var to_flat := Vector2(to_src.x, to_src.z)
	if to_flat.length_squared() < 1e-12:
		return 0.0
	var b := listener_xform.basis
	var fwd_v := -b.z
	var fwd_flat := Vector2(fwd_v.x, fwd_v.z)
	if fwd_flat.length_squared() < 1e-8:
		var up_v := b.y if fwd_v.y <= 0.0 else -b.y
		fwd_flat = Vector2(up_v.x, up_v.z)
	if fwd_flat.length_squared() < 1e-8:
		var right_v := Vector2(b.x.x, b.x.z)
		if right_v.length_squared() < 1e-8:
			return 0.0
		fwd_flat = Vector2(right_v.y, -right_v.x)
	fwd_flat = fwd_flat.normalized()
	var right_flat := Vector2(-fwd_flat.y, fwd_flat.x)
	var f := to_flat.dot(fwd_flat)
	var r := to_flat.dot(right_flat)
	return rad_to_deg(atan2(r, f))


## Maps bearing in degrees (0 = ahead, +90 = right, -90 = left, +-180 = behind) to an 8-way compass arrow.
static func direction_symbol(bearing_deg: float) -> String:
	if is_nan(bearing_deg):
		return ""
	var idx := floori(fposmod(bearing_deg + 22.5, 360.0) / 45.0) % 8
	return _DIRECTION_SYMBOLS[idx]


## Returns structured snapshots of currently visible rows (for accessibility inspection and tests).
func get_displayed_rows() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for row in _rows:
		if not row.panel.visible:
			continue
		var lines: Array[String] = []
		for ln in row.wrapped_lines:
			lines.append(ln)
		out.append({
			"speaker": row.speaker_name,
			"speaker_color": row.speaker_label.get_theme_color(&"font_color"),
			"text": row.body_label.text,
			"lines": lines,
			"is_sound": row.is_sound,
			"is_rtl": row.is_rtl,
			"layout_rtl": row.hbox.is_layout_rtl(),
			"text_direction": int(row.body_label.text_direction),
			"horizontal_alignment": int(row.body_label.horizontal_alignment),
			"direction_deg": row.direction_deg,
			"direction_symbol": direction_symbol(row.direction_deg),
			"arrow_visible": row.arrow.visible,
			"speaker_visible": row.speaker_label.visible,
			"speaker_x": row.speaker_label.position.x,
			"body_x": row.body_label.position.x,
			"panel_rect": row.panel.get_global_rect(),
			"max_line_chars": _row_max_visual_chars(row),
		})
	return out


func get_process_call_count() -> int:
	return _process_call_count


func reset_process_call_count() -> void:
	_process_call_count = 0


func _process(delta: float) -> void:
	_process_call_count += 1
	var live_changed := false
	if _live_count > 0:
		for i in _MAX_LIVE_CAPTIONS:
			if _live_active[i] == 1:
				_live_remaining[i] -= delta
				if _live_remaining[i] <= 0.0:
					_live_active[i] = 0
					_live_nodes[i] = null
					_live_count -= 1
					live_changed = true
	if _has_audio_player:
		if not is_instance_valid(_audio_player):
			unbind_audio()
			return
		if _is_audio_live():
			_sync_time(_read_audio_pos(), live_changed)
		else:
			if _current_time != -1.0 or _active_count > 0:
				_current_time = -1.0
				_clear_displayed_rows()
			elif live_changed:
				_rebuild_visible_rows()
			# Live sources still move while the bound player is stopped.
	elif live_changed:
		_rebuild_visible_rows()
	if _live_count > 0 and show_direction_arrows:
		_refresh_live_arrows()
	if _live_count == 0 and (not _has_audio_player or not _is_audio_live()):
		_update_processing_state()


func _sync_time(time_sec: float, force_rebuild: bool) -> void:
	if is_nan(time_sec):
		return
	_current_time = time_sec
	if track == null:
		if force_rebuild:
			_rebuild_visible_rows()
		return
	# Fast path: inside the precomputed constancy window -> zero searches, zero allocations.
	if not force_rebuild and time_sec >= _constancy_window[0] and time_sec < _constancy_window[1]:
		return
	var count := track.fill_active(time_sec, _active_indices, _effective_ends, _effective_prefix, not show_sound_captions)
	track.fill_constancy_window(time_sec, _active_indices, count, _constancy_window, _effective_ends, _effective_prefix)
	var same := (not force_rebuild) and (count == _prev_count)
	if same:
		for k in count:
			if _active_indices[k] != _prev_indices[k]:
				same = false
				break
	_active_count = count
	if same:
		return
	for k in count:
		_prev_indices[k] = _active_indices[k]
	_prev_count = count
	_rebuild_visible_rows()


func _rebuild_visible_rows() -> void:
	if _stack == null:
		return
	var font_px := effective_font_px()
	var arrow_px := float(maxi(16, roundi(float(font_px) * 0.92)))
	var max_chars := effective_max_chars()
	var shown := 0

	# 1. Track cues (most recent entries if more than max_visible_cues overlap).
	if track != null and _active_count > 0:
		var start_k := maxi(0, _active_count - max_visible_cues)
		for k in range(start_k, _active_count):
			if shown >= max_visible_cues:
				break
			var ci := _active_indices[k]
			var sp := track._speakers[ci]
			var body := track._texts[ci]
			var is_snd := track._is_sound[ci] != 0
			var is_rtl := track._rtl[ci] != 0
			var dir_deg := track._directions[ci]
			_populate_row(_rows[shown], sp, body, is_snd, is_rtl, dir_deg, null, max_chars, arrow_px)
			shown += 1

	# 2. Live gameplay sound captions (ordered by arrival serial).
	if show_sound_captions and _live_count > 0 and shown < max_visible_cues:
		var used_mask := 0
		for _step in _live_count:
			if shown >= max_visible_cues:
				break
			var best := -1
			var best_serial := 2147483647
			for i in _MAX_LIVE_CAPTIONS:
				if _live_active[i] == 1 and (used_mask & (1 << i)) == 0 and _live_serials[i] < best_serial:
					best_serial = _live_serials[i]
					best = i
			if best == -1:
				break
			used_mask |= (1 << best)
			var deg := _resolve_live_bearing(best)
			var txt := _live_texts[best]
			_populate_row(_rows[shown], "", txt, true, SubtitleTrack.is_rtl_text(txt), deg, _live_nodes[best], max_chars, arrow_px)
			shown += 1

	for i in range(shown, _rows.size()):
		_rows[i].panel.visible = false
		_rows[i].source_node = null

	_stack.visible = shown > 0
	if debug_overlay:
		queue_redraw()
	subtitles_changed.emit(shown)


func _populate_row(
	row: _RowWidget,
	speaker: String,
	raw_text: String,
	is_sound: bool,
	is_rtl: bool,
	direction_deg: float,
	source_node: Node3D,
	max_chars: int,
	arrow_px: float,
) -> void:
	var use_speaker := show_speaker_names and not speaker.is_empty()
	var use_arrow := is_sound and show_direction_arrows and not is_nan(direction_deg)
	var shown_speaker := speaker
	var arrow_chars := 2 if use_arrow else 0
	if use_speaker:
		var max_sp := maxi(4, max_chars - arrow_chars - 10)
		if shown_speaker.length() > max_sp:
			shown_speaker = shown_speaker.substr(0, max_sp)
	var prefix_chars := ((shown_speaker.length() + 2) if use_speaker else 0) + arrow_chars
	var body_limit := maxi(8, max_chars - prefix_chars)
	var wrapped := SubtitleTrack.wrap_lines(raw_text, body_limit)

	row.speaker_name = shown_speaker
	row.raw_text = raw_text
	row.wrapped_lines = wrapped
	row.is_sound = is_sound
	row.is_rtl = is_rtl
	row.direction_deg = direction_deg
	row.source_node = source_node

	row.hbox.layout_direction = Control.LAYOUT_DIRECTION_RTL if is_rtl else Control.LAYOUT_DIRECTION_LTR
	var tdir := Control.TEXT_DIRECTION_RTL if is_rtl else Control.TEXT_DIRECTION_LTR

	if use_arrow:
		row.arrow.configure(direction_deg, arrow_px, sound_caption_color)
		row.arrow.visible = true
	else:
		row.arrow.visible = false

	if use_speaker:
		row.speaker_label.text = "%s:" % shown_speaker
		row.speaker_label.text_direction = tdir
		row.speaker_label.add_theme_color_override(&"font_color", get_speaker_color(speaker))
		row.speaker_label.visible = true
	else:
		row.speaker_label.text = ""
		row.speaker_label.visible = false

	row.body_label.text = "\n".join(wrapped)
	row.body_label.text_direction = tdir
	row.body_label.horizontal_alignment = (
		HORIZONTAL_ALIGNMENT_RIGHT if is_rtl
		else (HORIZONTAL_ALIGNMENT_LEFT if (use_speaker or use_arrow) else HORIZONTAL_ALIGNMENT_CENTER)
	)
	row.body_label.add_theme_color_override(&"font_color", sound_caption_color if is_sound else text_color)
	row.panel.visible = true


func _refresh_live_arrows() -> void:
	var arrow_px := float(maxi(16, roundi(float(effective_font_px()) * 0.92)))
	var lx := _listener_transform()
	for row in _rows:
		if not row.panel.visible or row.source_node == null:
			continue
		if not is_instance_valid(row.source_node):
			row.source_node = null
			continue
		var deg := compute_bearing_deg(lx, row.source_node.global_position)
		row.direction_deg = deg
		row.arrow.configure(deg, arrow_px, sound_caption_color)


func _resolve_live_bearing(slot: int) -> float:
	var src := _live_nodes[slot]
	if src != null and is_instance_valid(src):
		return compute_bearing_deg(_listener_transform(), src.global_position)
	return _live_dirs[slot]


func _listener_transform() -> Transform3D:
	if listener != null and is_instance_valid(listener):
		return listener.global_transform
	var vp := get_viewport()
	if vp != null:
		var cam := vp.get_camera_3d()
		if cam != null:
			return cam.global_transform
	return Transform3D.IDENTITY


func _apply_style() -> void:
	if _stack == null or _row_stylebox == null:
		return
	var v_size := _viewport_size()
	_last_viewport_size = v_size
	var margin_x := roundf(v_size.x * safe_margin_fraction)
	var margin_y := roundf(v_size.y * safe_margin_fraction)
	_stack.offset_left = margin_x
	_stack.offset_top = margin_y
	_stack.offset_right = -margin_x
	_stack.offset_bottom = -margin_y

	var font_px := effective_font_px()
	var outline_px := maxi(2, roundi(float(font_px) * 0.12))
	var shadow_alpha := 0.0
	var bg := background_color
	match background_style:
		BackgroundStyle.NONE:
			bg.a = 0.0
			outline_px = 0
		BackgroundStyle.SHADOW_ONLY:
			bg.a = 0.0
			shadow_alpha = 0.85
		BackgroundStyle.TRANSLUCENT_BOX:
			bg.a = background_opacity
		BackgroundStyle.SOLID_BOX:
			bg.a = 1.0
	_row_stylebox.bg_color = bg
	var pad_x := maxf(10.0, roundf(float(font_px) * 0.5))
	var pad_y := maxf(4.0, roundf(float(font_px) * 0.22))
	_row_stylebox.content_margin_left = pad_x
	_row_stylebox.content_margin_right = pad_x
	_row_stylebox.content_margin_top = pad_y
	_row_stylebox.content_margin_bottom = pad_y
	_stack.add_theme_constant_override(&"separation", maxi(4, roundi(float(font_px) * 0.24)))

	for row in _rows:
		for lbl: Label in [row.speaker_label, row.body_label]:
			lbl.add_theme_font_size_override(&"font_size", font_px)
			lbl.add_theme_constant_override(&"outline_size", outline_px)
			lbl.add_theme_color_override(&"font_outline_color", Color(0.0, 0.0, 0.0, 0.92))
			lbl.add_theme_color_override(&"font_shadow_color", Color(0.0, 0.0, 0.0, shadow_alpha))
			lbl.add_theme_constant_override(&"shadow_offset_x", 2 if shadow_alpha > 0.0 else 0)
			lbl.add_theme_constant_override(&"shadow_offset_y", 2 if shadow_alpha > 0.0 else 0)
			if font != null:
				lbl.add_theme_font_override(&"font", font)
			else:
				lbl.remove_theme_font_override(&"font")
		if row.panel.visible and not row.is_sound:
			row.body_label.add_theme_color_override(&"font_color", text_color)
	if debug_overlay:
		queue_redraw()


func _recompute_effective_ends() -> void:
	if track == null:
		_effective_ends.clear()
		_effective_prefix.clear()
		return
	track.finalize()
	var n := track.cue_count()
	if reading_speed_cps <= 0.0 and min_cue_duration_sec <= 0.0:
		_effective_ends.clear()
		_effective_prefix.clear()
		return
	_effective_ends.resize(n)
	_effective_prefix.resize(n)
	for i in n:
		var s := track._starts[i]
		var e := track._ends[i]
		var eff := e
		var char_count := track._texts[i].length()
		var min_dur := min_cue_duration_sec
		if reading_speed_cps > 0.0:
			min_dur = maxf(min_dur, float(char_count) / reading_speed_cps)
		var wanted := s + min_dur
		if wanted > e:
			eff = minf(wanted, e + max_reading_extension_sec)
		# Never extend a speaker's line past that same speaker's next cue start, and never shrink below authored `e`.
		var sp := track._speakers[i]
		if eff > e and not sp.is_empty():
			for j in range(i + 1, n):
				if track._starts[j] >= eff:
					break
				if track._speakers[j] == sp and track._starts[j] > s:
					eff = maxf(e, minf(eff, track._starts[j]))
					break
		_effective_ends[i] = eff
	var running := -INF
	for i in n:
		if _effective_ends[i] > running:
			running = _effective_ends[i]
		_effective_prefix[i] = running


func _clear_displayed_rows() -> void:
	_active_count = 0
	_prev_count = 0
	_invalidate_window()
	_rebuild_visible_rows()


func _invalidate_window() -> void:
	_constancy_window[0] = INF
	_constancy_window[1] = -INF


func _is_audio_live() -> bool:
	if not _has_audio_player:
		return false
	if _player_1d != null:
		return is_instance_valid(_player_1d) and (_player_1d.playing or _player_1d.stream_paused)
	if _player_2d != null:
		return is_instance_valid(_player_2d) and (_player_2d.playing or _player_2d.stream_paused)
	if _player_3d != null:
		return is_instance_valid(_player_3d) and (_player_3d.playing or _player_3d.stream_paused)
	if not is_instance_valid(_audio_player):
		return false
	return bool(_audio_player.call(&"is_playing")) or bool(_audio_player.get(&"stream_paused"))


func _read_audio_pos() -> float:
	if _player_1d != null:
		return maxf(0.0, _player_1d.get_playback_position())
	if _player_2d != null:
		return maxf(0.0, _player_2d.get_playback_position())
	if _player_3d != null:
		return maxf(0.0, _player_3d.get_playback_position())
	return maxf(0.0, float(_audio_player.call(&"get_playback_position")))


func _row_max_visual_chars(row: _RowWidget) -> int:
	var prefix := (row.speaker_name.length() + 2) if row.speaker_label.visible else 0
	if row.arrow.visible:
		prefix += 2
	var worst := 0
	for ln in row.wrapped_lines:
		var total := prefix + ln.length()
		if total > worst:
			worst = total
	return worst


func _update_processing_state() -> void:
	var need_process := _live_count > 0 or _is_audio_live()
	set_process(need_process)
	set_physics_process(false)


func _on_audio_finished() -> void:
	_current_time = -1.0
	_clear_displayed_rows()
	_update_processing_state()


func _on_resized() -> void:
	var vs := _viewport_size()
	if vs != _last_viewport_size:
		_apply_style()
		_rebuild_visible_rows()


func _viewport_size() -> Vector2:
	if size.x > 0.0 and size.y > 0.0:
		return size
	var vp := get_viewport()
	if vp != null:
		return vp.get_visible_rect().size
	return Vector2(1280.0, 720.0)


func _on_row_rect_changed() -> void:
	# Containers finish layout after cue changes. Refresh the outlines at their final positions.
	if debug_overlay:
		queue_redraw()


func _draw() -> void:
	if not debug_overlay:
		return
	var vs := _viewport_size()
	var mx := roundf(vs.x * safe_margin_fraction)
	var my := roundf(vs.y * safe_margin_fraction)
	var safe_rect := Rect2(mx, my, vs.x - 2.0 * mx, vs.y - 2.0 * my)
	draw_rect(safe_rect, Color(0.25, 0.90, 0.55, 0.45), false, 1.5)
	for row in _rows:
		if row.panel.visible:
			var r := Rect2(row.panel.global_position - global_position, row.panel.size)
			draw_rect(r, Color(1.0, 0.78, 0.25, 0.60), false, 1.5)
