@tool
class_name AaaCoverData
extends Resource
## What AaaGroundCover.bake() placed: one MultiMesh buffer per plant part, and the moss film's mesh. Saved next to
## the scene (compressed), so loading costs no rays.

## Parallel lists: what to draw ("kind|scene|mesh@chunk") and its instances (20 floats each: transform, colour,
## custom data). Split into chunks a few metres wide: baked light probes light a node as a whole, from its middle.
@export var keys: PackedStringArray
@export var buffers: Array[PackedFloat32Array]
## The moss film, one mesh per chunk.
@export var film: Array[ArrayMesh]

const STRIDE := 20
## Steps of the golden ratio land evenly at any count, so a share of a buffer thins all of it alike, and a lower share
## is always a part of a higher one.
const GOLDEN := 0.6180339887


## Buffer `i` with about `density` (0..1) of its instances, each `grow` times its size. All of it, untouched, at 1.
func thinned(i: int, density: float, grow := 1.0) -> PackedFloat32Array:
	if density >= 1.0:
		return buffers[i]
	var out := PackedFloat32Array()
	for k in buffers[i].size() / STRIDE:
		if fposmod((k + 1) * GOLDEN, 1.0) >= density:
			continue
		var instance := buffers[i].slice(k * STRIDE, (k + 1) * STRIDE)
		for j in 12:
			if j % 4 != 3:  # the basis; every fourth number is the position
				instance[j] *= grow
		out.append_array(instance)
	return out
