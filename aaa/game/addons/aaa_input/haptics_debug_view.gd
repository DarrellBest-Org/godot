class_name AaaHapticsDebugView
extends Control
## Live oscilloscope and motor bar overlay for `AaaHapticsPlayer`. Costs nothing when hidden or detached
## (`set_process(false)`); ring buffers allocate once in `_ready` with zero per-frame heap allocation.

const HapticsPlayer := preload("res://addons/aaa_input/haptics_player.gd")

const COL_BG := Color(0.08, 0.09, 0.11, 0.86)
const COL_GRID := Color(0.24, 0.27, 0.32, 0.7)
const COL_WEAK := Color(0.95, 0.56, 0.18, 1.0)
const COL_STRONG := Color(0.22, 0.74, 0.96, 1.0)
const COL_TEXT := Color(0.92, 0.94, 0.97, 1.0)
const COL_DIM := Color(0.65, 0.70, 0.78, 1.0)

@export var player: HapticsPlayer = null:
	set(value):
		player = value
		_sync_processing()
@export_range(0, 7) var device := 0
@export_range(32, 600) var history_samples := 180

var _weak_ring := PackedFloat32Array()
var _strong_ring := PackedFloat32Array()
var _weak_pts := PackedVector2Array()
var _strong_pts := PackedVector2Array()
var _head := 0


func _init() -> void:
	custom_minimum_size = Vector2(360.0, 148.0)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	set_process(false)
	set_physics_process(false)


func _ready() -> void:
	_allocate_buffers()
	_sync_processing()


func _notification(what: int) -> void:
	if what == NOTIFICATION_VISIBILITY_CHANGED:
		_sync_processing()
	elif what == NOTIFICATION_EXIT_TREE:
		set_process(false)


func _allocate_buffers() -> void:
	var n := maxi(history_samples, 32)
	_weak_ring.resize(n)
	_strong_ring.resize(n)
	_weak_pts.resize(n)
	_strong_pts.resize(n)
	_weak_ring.fill(0.0)
	_strong_ring.fill(0.0)
	_head = 0


func _sync_processing() -> void:
	set_process(player != null and is_visible_in_tree())


func _process(_delta: float) -> void:
	if player == null or not is_instance_valid(player):
		set_process(false)
		return
	if _weak_ring.is_empty():
		_allocate_buffers()
	var state := player.get_motor_state(device)
	_weak_ring[_head] = state.x
	_strong_ring[_head] = state.y
	_head = (_head + 1) % _weak_ring.size()
	queue_redraw()


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), COL_BG, true)
	draw_rect(Rect2(Vector2.ZERO, size), COL_GRID, false, 1.0)
	var pad := 10.0
	var graph := Rect2(Vector2(pad, 26.0), Vector2(maxf(size.x - 72.0, 40.0), maxf(size.y - 52.0, 24.0)))
	draw_rect(graph, Color(0.04, 0.05, 0.07, 0.9), true)
	for s in range(1, 4):
		var gy := graph.position.y + graph.size.y * (float(s) / 4.0)
		draw_line(Vector2(graph.position.x, gy), Vector2(graph.end.x, gy), COL_GRID, 1.0)
	var n := _weak_ring.size()
	if n >= 2:
		var dx := graph.size.x / float(n - 1)
		for i in n:
			var idx := (_head + i) % n
			var x := graph.position.x + float(i) * dx
			_weak_pts[i] = Vector2(x, graph.end.y - _weak_ring[idx] * graph.size.y)
			_strong_pts[i] = Vector2(x, graph.end.y - _strong_ring[idx] * graph.size.y)
		draw_polyline(_strong_pts, COL_STRONG, 2.0, true)
		draw_polyline(_weak_pts, COL_WEAK, 2.0, true)
	var valid := player != null and is_instance_valid(player)
	var motor := player.get_motor_state(device) if valid else Vector2.ZERO
	_draw_bar(Rect2(Vector2(graph.end.x + 12.0, graph.position.y), Vector2(14.0, graph.size.y)), motor.x, COL_WEAK)
	_draw_bar(Rect2(Vector2(graph.end.x + 34.0, graph.position.y), Vector2(14.0, graph.size.y)), motor.y, COL_STRONG)
	var font := ThemeDB.fallback_font
	if font != null:
		var tag := " [PAUSED]" if (valid and player.is_haptics_paused()) else ""
		var top := "Haptics dev %d | voices %d | strength %.0f%%%s" % [
			device, player.active_voice_count() if valid else 0, (player.strength if valid else 0.0) * 100.0, tag]
		draw_string(font, Vector2(pad, 17.0), top, HORIZONTAL_ALIGNMENT_LEFT, -1.0, 12, COL_TEXT)
		var bot := "Weak %.2f (HF)   Strong %.2f (LF)   Triggers: unsupported" % [motor.x, motor.y]
		draw_string(font, Vector2(pad, size.y - 6.0), bot, HORIZONTAL_ALIGNMENT_LEFT, -1.0, 11, COL_DIM)


func _draw_bar(r: Rect2, value: float, color: Color) -> void:
	draw_rect(r, Color(0.14, 0.16, 0.20, 1.0), true)
	var h := clampf(value, 0.0, 1.0) * r.size.y
	if h > 0.5:
		draw_rect(Rect2(Vector2(r.position.x, r.end.y - h), Vector2(r.size.x, h)), color, true)
	draw_rect(r, COL_GRID, false, 1.0)
