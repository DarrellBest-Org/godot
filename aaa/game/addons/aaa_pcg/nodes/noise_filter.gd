class_name AaaPcgNoiseFilter
extends "res://addons/aaa_pcg/pcg_node.gd"
## Keeps points where a deterministic 2D XZ noise field passes `threshold` (`>= threshold` when `keep_above` is
## true, `<= threshold` otherwise). When `noise` is null, uses a FastNoiseLite seeded from `(graph_seed, node_name)`.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")

@export var input: StringName = &""
## Spatial frequency in cycles per metre (used when `noise` is null).
@export var frequency := 0.05
## Fractal octaves (used when `noise` is null).
@export_range(1, 8) var octaves := 3
## Cut-off against the noise value (typically in [-1, 1]).
@export_range(-1.0, 1.0) var threshold := 0.0
## True keeps values >= threshold; false keeps values <= threshold.
@export var keep_above := true
## Optional Noise resource override (sampled at world x, z without mutating the source resource).
@export var noise: Noise


func input_specs() -> Dictionary:
	return {"input": [input, &"points"]}


func evaluate(region: Rect2, ctx: Dictionary, eval_input: Callable) -> PcgPoints:
	var pts: PcgPoints = eval_input.call(input, region)
	var sampler: Noise = noise
	if sampler == null:
		var fnl := FastNoiseLite.new()
		fnl.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
		fnl.seed = int(PcgHash.node_seed(int(ctx["seed"]), node_name) & 0x7fffffff)
		fnl.frequency = frequency
		fnl.fractal_octaves = octaves
		sampler = fnl
	var keep := PackedInt32Array()
	for i in pts.size():
		var p := pts.positions[i]
		var v := sampler.get_noise_2d(p.x, p.z)
		if (v >= threshold) if keep_above else (v <= threshold):
			keep.append(i)
	return pts.subset(keep)
