class_name AaaBitStream
extends RefCounted
## Bit-level packer/unpacker and deterministic field quantisers for `addons/aaa_net` (G19).
##
## Packs fields LSB-first into a pre-allocated `PackedByteArray` with zero per-packet heap
## allocations during writes. Reads are bounds-checked against the packet's bit length and set
## `overflow = true` instead of reading out of bounds on truncated or malformed input.
##
## Quantisation error bounds (for values inside the declared range):
##   - `KIND_BOOL`: 1 bit, exact (0 error).
##   - `KIND_INT`: `ceil(log2(max_val - min_val + 1))` bits, exact (0 error).
##   - `KIND_POS3`: per-axis `ceil(log2(ceil((max - min) / step_m) + 1))` bits,
##     max axis error `step_m / 2`, max 3D Euclidean error `(sqrt(3) / 2) * step_m`.
##   - `KIND_QUAT` (smallest-three): `2 + 3 * comp_bits` bits,
##     max angular error `2 * sqrt(6) / ((1 << comp_bits) - 1)` rad.

const KIND_BOOL := 0
const KIND_INT := 1
const KIND_POS3 := 2
const KIND_QUAT := 3

const INV_SQRT2 := 0.7071067811865475

var overflow := false

var _buf := PackedByteArray()
var _cap_bits := 0
var _bit_pos := 0
var _bit_len := 0


func _init(capacity_bytes: int = 1500) -> void:
	_buf.resize(maxi(capacity_bytes, 16))
	_cap_bits = _buf.size() * 8


## Rewinds for writing into the pre-allocated buffer (zero allocation).
func reset_write(max_bytes: int = -1) -> void:
	if max_bytes > _buf.size():
		_buf.resize(max_bytes)
		_cap_bits = _buf.size() * 8
	_bit_pos = 0
	_bit_len = _cap_bits if max_bytes <= 0 else mini(max_bytes * 8, _cap_bits)
	overflow = false


## Loads `bytes` for bounds-checked reading.
func reset_read(bytes: PackedByteArray) -> void:
	_buf = bytes
	_cap_bits = bytes.size() * 8
	_bit_pos = 0
	_bit_len = _cap_bits
	overflow = false


func bits_used() -> int:
	return _bit_pos


func bytes_used() -> int:
	return (_bit_pos + 7) >> 3


func bits_remaining() -> int:
	return maxi(0, _bit_len - _bit_pos)


## Returns a trimmed copy of the bytes written so far (unused trailing bits are zero).
func to_bytes() -> PackedByteArray:
	return _buf.slice(0, bytes_used())


## Writes the low `bit_count` bits (0..56) of non-negative `value`, LSB-first.
func write_bits(value: int, bit_count: int) -> void:
	if bit_count <= 0:
		return
	if _bit_pos + bit_count > _bit_len:
		overflow = true
		return
	var v := value
	var rem := bit_count
	while rem > 0:
		var byte_idx := _bit_pos >> 3
		var bit_off := _bit_pos & 7
		var take := mini(rem, 8 - bit_off)
		var mask := (1 << take) - 1
		if bit_off == 0:
			_buf[byte_idx] = v & mask
		else:
			_buf[byte_idx] = _buf[byte_idx] | ((v & mask) << bit_off)
		v >>= take
		_bit_pos += take
		rem -= take


## Reads `bit_count` bits (0..56), LSB-first. Sets `overflow = true` and returns 0 if past end.
func read_bits(bit_count: int) -> int:
	if bit_count <= 0:
		return 0
	if _bit_pos + bit_count > _bit_len:
		overflow = true
		return 0
	var out := 0
	var shift := 0
	var rem := bit_count
	while rem > 0:
		var byte_idx := _bit_pos >> 3
		var bit_off := _bit_pos & 7
		var take := mini(rem, 8 - bit_off)
		var mask := (1 << take) - 1
		var chunk := (_buf[byte_idx] >> bit_off) & mask
		out |= chunk << shift
		shift += take
		_bit_pos += take
		rem -= take
	return out


func write_bool(value: bool) -> void:
	write_bits(1 if value else 0, 1)


func read_bool() -> bool:
	return read_bits(1) != 0


# --- Exact bit counts, error bounds, and quantisers -----------------------------------------------------------------


## Minimum unsigned bit width able to represent every integer in `0..span` inclusive.
static func bits_for_range(span: int) -> int:
	if span <= 0:
		return 0
	var bits := 0
	var v := span
	while v > 0:
		bits += 1
		v >>= 1
	return bits


static func quantize_int(value: int, min_val: int, max_val: int) -> int:
	return clampi(value, min_val, max_val) - min_val


static func dequantize_int(q: int, min_val: int, max_val: int = 9223372036854775807) -> int:
	if max_val < min_val:
		return min_val
	return clampi(min_val + maxi(0, q), min_val, max_val)


## Bit counts `(bx, by, bz)` for a 3D grid covering `[bounds_min, bounds_max]` at `step_m` metres.
static func pos3_bits(bounds_min: Vector3, bounds_max: Vector3, step_m: float) -> Vector3i:
	var inv := 1.0 / maxf(step_m, 1e-6)
	var mx := maxi(0, ceili((bounds_max.x - bounds_min.x) * inv))
	var my := maxi(0, ceili((bounds_max.y - bounds_min.y) * inv))
	var mz := maxi(0, ceili((bounds_max.z - bounds_min.z) * inv))
	return Vector3i(bits_for_range(mx), bits_for_range(my), bits_for_range(mz))


static func quantize_pos3(pos: Vector3, bounds_min: Vector3, bounds_max: Vector3, step_m: float) -> Vector3i:
	var inv := 1.0 / maxf(step_m, 1e-6)
	var mx := maxi(0, ceili((bounds_max.x - bounds_min.x) * inv))
	var my := maxi(0, ceili((bounds_max.y - bounds_min.y) * inv))
	var mz := maxi(0, ceili((bounds_max.z - bounds_min.z) * inv))
	return Vector3i(
		clampi(roundi((pos.x - bounds_min.x) * inv), 0, mx),
		clampi(roundi((pos.y - bounds_min.y) * inv), 0, my),
		clampi(roundi((pos.z - bounds_min.z) * inv), 0, mz),
	)


static func dequantize_pos3(
	q: Vector3i, bounds_min: Vector3, step_m: float, bounds_max: Vector3 = Vector3(INF, INF, INF)
) -> Vector3:
	return Vector3(
		clampf(bounds_min.x + float(maxi(0, q.x)) * step_m, bounds_min.x, bounds_max.x),
		clampf(bounds_min.y + float(maxi(0, q.y)) * step_m, bounds_min.y, bounds_max.y),
		clampf(bounds_min.z + float(maxi(0, q.z)) * step_m, bounds_min.z, bounds_max.z),
	)


## Tight Euclidean 3D error bound in metres for grid quantisation with cell `step_m`.
static func pos3_max_error_m(step_m: float) -> float:
	return sqrt(3.0) * 0.5 * step_m


## Packs a unit quaternion with smallest-three encoding into `2 + 3 * comp_bits` bits of one int.
static func quantize_quat(q: Quaternion, comp_bits: int = 10) -> int:
	var n := Quaternion.IDENTITY if q.length_squared() < 1e-12 else q.normalized()
	var ax := absf(n.x)
	var ay := absf(n.y)
	var az := absf(n.z)
	var aw := absf(n.w)
	var largest := 3
	var max_v := aw
	if ax > max_v:
		largest = 0
		max_v = ax
	if ay > max_v:
		largest = 1
		max_v = ay
	if az > max_v:
		largest = 2
		max_v = az
	var s := 1.0
	var c0 := 0.0
	var c1 := 0.0
	var c2 := 0.0
	match largest:
		0:
			s = -1.0 if n.x < 0.0 else 1.0
			c0 = n.y * s
			c1 = n.z * s
			c2 = n.w * s
		1:
			s = -1.0 if n.y < 0.0 else 1.0
			c0 = n.x * s
			c1 = n.z * s
			c2 = n.w * s
		2:
			s = -1.0 if n.z < 0.0 else 1.0
			c0 = n.x * s
			c1 = n.y * s
			c2 = n.w * s
		_:
			s = -1.0 if n.w < 0.0 else 1.0
			c0 = n.x * s
			c1 = n.y * s
			c2 = n.z * s
	var max_q := (1 << comp_bits) - 1
	var scale := float(max_q) / (2.0 * INV_SQRT2)
	var q0 := clampi(roundi((c0 + INV_SQRT2) * scale), 0, max_q)
	var q1 := clampi(roundi((c1 + INV_SQRT2) * scale), 0, max_q)
	var q2 := clampi(roundi((c2 + INV_SQRT2) * scale), 0, max_q)
	return largest | (q0 << 2) | (q1 << (2 + comp_bits)) | (q2 << (2 + 2 * comp_bits))


static func dequantize_quat(packed: int, comp_bits: int = 10) -> Quaternion:
	var largest := packed & 3
	var max_q := (1 << comp_bits) - 1
	var inv_scale := (2.0 * INV_SQRT2) / float(max_q)
	var c0 := float((packed >> 2) & max_q) * inv_scale - INV_SQRT2
	var c1 := float((packed >> (2 + comp_bits)) & max_q) * inv_scale - INV_SQRT2
	var c2 := float((packed >> (2 + 2 * comp_bits)) & max_q) * inv_scale - INV_SQRT2
	var missing := sqrt(maxf(0.0, 1.0 - (c0 * c0 + c1 * c1 + c2 * c2)))
	var q: Quaternion
	match largest:
		0:
			q = Quaternion(missing, c0, c1, c2)
		1:
			q = Quaternion(c0, missing, c1, c2)
		2:
			q = Quaternion(c0, c1, missing, c2)
		_:
			q = Quaternion(c0, c1, c2, missing)
	return q.normalized()


## Worst-case angular error in radians for smallest-three quantisation with `comp_bits` per component.
static func quat_max_error_rad(comp_bits: int = 10) -> float:
	return 2.0 * sqrt(6.0) / float((1 << comp_bits) - 1)


# --- Schema field descriptors (declared once per replicated object type) --------------------------------------------


static func field_pos3(
	field_name: StringName,
	bounds_min: Vector3,
	bounds_max: Vector3,
	step_m: float = 0.01,
	interpolated: bool = true,
) -> Dictionary:
	var inv := 1.0 / maxf(step_m, 1e-6)
	var max_q := Vector3i(
		maxi(0, ceili((bounds_max.x - bounds_min.x) * inv)),
		maxi(0, ceili((bounds_max.y - bounds_min.y) * inv)),
		maxi(0, ceili((bounds_max.z - bounds_min.z) * inv)),
	)
	var b := Vector3i(bits_for_range(max_q.x), bits_for_range(max_q.y), bits_for_range(max_q.z))
	return {
		"name": field_name,
		"kind": KIND_POS3,
		"bounds_min": bounds_min,
		"bounds_max": bounds_max,
		"step_m": step_m,
		"inv_step": inv,
		"max_q": max_q,
		"bits_xyz": b,
		"bits": b.x + b.y + b.z,
		"slots": 3,
		"interpolated": interpolated,
	}


static func field_quat(field_name: StringName, comp_bits: int = 10, interpolated: bool = true) -> Dictionary:
	var cb := clampi(comp_bits, 4, 16)
	return {
		"name": field_name,
		"kind": KIND_QUAT,
		"comp_bits": cb,
		"bits": 2 + 3 * cb,
		"slots": 1,
		"interpolated": interpolated,
	}


static func field_int(field_name: StringName, min_val: int, max_val: int) -> Dictionary:
	var span := maxi(0, max_val - min_val)
	return {
		"name": field_name,
		"kind": KIND_INT,
		"min_val": min_val,
		"max_val": max_val,
		"bits": bits_for_range(span),
		"slots": 1,
		"interpolated": false,
	}


static func field_bool(field_name: StringName) -> Dictionary:
	return {
		"name": field_name,
		"kind": KIND_BOOL,
		"bits": 1,
		"slots": 1,
		"interpolated": false,
	}
