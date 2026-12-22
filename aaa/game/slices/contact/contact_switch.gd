extends Node
## Adds AaaContactShadows for the sun to the compositor of the scene it sits in, and lets a live run turn it on and off
## (`set` its `strength`), so before and after are the same frame of the same run. pool_contact.tscn is the pool with
## one of these; the pool's own scene and build script stay as they are.

@export var sun: NodePath
@export var world: NodePath
## Light on the pool's surfaces from everything but the sun: the bake, read off shaded white tile.
@export var fill_color := Color(0.92, 0.95, 1.0)
@export var fill_energy := 0.1
@export_range(0.0, 1.0, 0.01) var strength := 0.0:
	set(value):
		strength = value
		_contact.strength = value
@export var show_shadow := false:
	set(value):
		show_shadow = value
		_contact.show_shadow = value
## AaaShadowTuning on the sun.
@export var tight := false:
	set(value):
		if value and not tight and is_inside_tree():
			AaaShadowTuning.tighten(get_node(sun))
		tight = value
## Parts of the scene to leave out, for a machine without the memory for all of it (the whole pool takes about 13 GB on a
## software renderer).
@export var leave_out: Array[NodePath] = []

var _contact := AaaContactShadows.new()


func _ready() -> void:
	for path in leave_out:
		get_node(path).queue_free()
	_contact.follow(get_node(sun))
	_contact.fill_color = fill_color
	_contact.fill_energy = fill_energy
	_contact.strength = strength
	var target := get_node(world) as WorldEnvironment
	# A copy: the scene's own compositor resource is left alone.
	var compositor := target.compositor.duplicate() as Compositor
	var effects := compositor.compositor_effects
	for effect in effects:
		# Held still, so nothing but the shadows differs between two frames.
		if effect is AaaLens:
			(effect as AaaLens).grain_animated = false
	effects.push_front(_contact)
	compositor.compositor_effects = effects
	target.compositor = compositor
