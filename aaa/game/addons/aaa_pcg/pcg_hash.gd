class_name AaaPcgHash
extends RefCounted
## Stateless 64-bit hashing for deterministic procedural placement. Every random draw is a pure function of
## `(graph_seed, node_name, point_id, channel)`, never of call order or region bounds, so adding a node or
## evaluating cell by cell never shifts another node's points.

const MIX_A := -4658895280553007687  # 0xbf58476d1ce4e5b9 (SplitMix64)
const MIX_B := -7723592293110705685  # 0x94d049bb133111eb (SplitMix64)
const GOLDEN := 0x517cc1b727220a95
const FNV_PRIME := 0x100000001b3
const INV_2_53 := 1.0 / 9007199254740992.0


## SplitMix64 finaliser with unsigned-equivalent shifts on GDScript's signed 64-bit int.
static func mix64(x: int) -> int:
	x = (x ^ ((x >> 30) & 0x3ffffffff)) * MIX_A
	x = (x ^ ((x >> 27) & 0x1fffffffff)) * MIX_B
	return x ^ ((x >> 31) & 0x1ffffffff)


## Stable 64-bit hash of a node name (UTF-8 FNV-1a followed by SplitMix64).
static func hash_name(label: StringName) -> int:
	var h := 0x4bf29ce484222325
	for b in String(label).to_utf8_buffer():
		h = (h ^ b) * FNV_PRIME
	return mix64(h)


## Combines a graph seed and a node's name once per node evaluation.
static func node_seed(graph_seed: int, label: StringName) -> int:
	return mix64(graph_seed ^ hash_name(label))


## Stable positive 63-bit point id derived from a source node's name and integer coordinates (never graph_seed,
## so manual edits keyed by id survive parameter tweaks).
static func point_id(node_hash: int, a: int, b: int, c: int = 0) -> int:
	var h := mix64(node_hash ^ mix64(a) ^ mix64(b * GOLDEN) ^ mix64(c * FNV_PRIME))
	return h & 0x7fffffffffffffff


## Deterministic uniform float in [0.0, 1.0) from `(seed_node, point_id, channel)`.
static func draw(seed_node: int, id: int, channel: int = 0) -> float:
	var h := mix64(seed_node ^ mix64(id) ^ (channel * GOLDEN))
	return float((h >> 11) & 0x1fffffffffffff) * INV_2_53


## Packs two 32-bit cell indices into one 64-bit Dictionary key for intrusive spatial hashing.
static func spatial_key(cx: int, cz: int) -> int:
	return ((cx & 0xffffffff) << 32) | (cz & 0xffffffff)


## Picks an index from a normalized cumulative weight table for `u` in [0.0, 1.0).
static func weighted_pick(cdf: PackedFloat32Array, u: float) -> int:
	var last := cdf.size() - 1
	for i in last:
		if u < cdf[i]:
			return i
	return last


## Builds a normalized cumulative distribution from `weights` (equal weights when empty).
static func build_cdf(count: int, weights: PackedFloat32Array) -> PackedFloat32Array:
	var cdf := PackedFloat32Array()
	if count <= 0:
		return cdf
	cdf.resize(count)
	var total := 0.0
	for i in count:
		total += weights[i] if i < weights.size() else 1.0
	if total <= 0.0:
		return PackedFloat32Array()
	var run := 0.0
	for i in count:
		run += (weights[i] if i < weights.size() else 1.0) / total
		cdf[i] = run
	cdf[count - 1] = 1.0
	return cdf


## Validates an optional `weights` array against `count` output assets.
static func validate_weights(label: StringName, count: int, weights: PackedFloat32Array) -> Array[String]:
	var errs: Array[String] = []
	if weights.is_empty():
		return errs
	if weights.size() != count:
		errs.append("Node '%s': weights length (%d) must match assets length (%d)." % [label, weights.size(), count])
	var total := 0.0
	for w in weights:
		if w < 0.0:
			errs.append("Node '%s': weights must be >= 0 (got %s)." % [label, w])
		total += w
	if total <= 0.0:
		errs.append("Node '%s': weights must sum to > 0." % label)
	return errs
