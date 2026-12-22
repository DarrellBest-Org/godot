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
