@tool
class_name AaaVatBake
extends Resource
## Vertex Animation Texture (VAT) baker and asset for instanced crowds (G20).
##
## Evaluates a skinned MeshInstance3D's animations from its Skeleton3D and AnimationPlayer at a fixed frame rate
## and packs every vertex's local-space position (metres) and unit normal per frame into two IEEE 754 half-float
## (Image.FORMAT_RGBAH) textures. Several clips share one texture via `clips`; vertices wrap into rows of width
## <= `max_texture_size` when wider than one row. Identical inputs always yield byte-identical textures and table.

const MAX_CLIPS := 64
const DEFAULT_MAX_VERTICES := 16384
const DEFAULT_MAX_TEXTURE_SIZE := 4096

## Half-float (FORMAT_RGBAH) local-space positions in metres (RGB = xyz, A = 1) and unit normals (RGB = xyz, A = 0).
@export var positions: Image
@export var normals: Image
## Clip table entries: {name, start_frame, frame_count, duration, fps, loop, stride_speed}.
@export var clips: Array[Dictionary] = []
@export var vertex_count := 0
@export var frame_count := 0
@export var texture_width := 0
@export var rows_per_frame := 1
## Target bake sample rate in Hz.
@export var fps := 30.0
@export var surface_offsets: PackedInt32Array = PackedInt32Array()

var _position_texture: ImageTexture
var _normal_texture: ImageTexture


## Checks vertex count, clip count and texture size budgets. Returns "" if valid, or a clear error message.
static func check_limits(verts: int, total_frames: int, clip_count: int,
		max_vertices: int = DEFAULT_MAX_VERTICES, max_texture_size: int = DEFAULT_MAX_TEXTURE_SIZE) -> String:
	if max_vertices < 1 or max_texture_size < 1:
		return "AaaVatBake: max_vertices (%d) and max_texture_size (%d) must be >= 1." % [max_vertices, max_texture_size]
	if verts < 1 or verts > max_vertices:
		return "AaaVatBake: vertex count %d must be in 1..%d." % [verts, max_vertices]
	if clip_count < 1 or clip_count > MAX_CLIPS:
		return "AaaVatBake: clip count %d must be in 1..%d." % [clip_count, MAX_CLIPS]
	if total_frames < 1:
		return "AaaVatBake: total baked frames (%d) must be >= 1." % total_frames
	var width := mini(verts, max_texture_size)
	var rows := ceili(float(verts) / float(width))
	var height := total_frames * rows
	if width > max_texture_size or height > max_texture_size:
		return "AaaVatBake: texture size %dx%d (%d frames x %d rows/frame) exceeds max_texture_size %d." % [
			width, height, total_frames, rows, max_texture_size]
	return ""


## Packs clip indices, normalized phase [0, 1), playback speed multiplier and cross-fade weight [0, 1] into
## MultiMesh INSTANCE_CUSTOM for crowd_vat.gdshader.
static func pack_custom(clip_a: int, phase: float, speed: float = 1.0, clip_b: int = 0, blend: float = 0.0) -> Color:
	var packed := float(clampi(clip_a, 0, MAX_CLIPS - 1) + clampi(clip_b, 0, MAX_CLIPS - 1) * 256)
	return Color(packed, phase, speed, clampf(blend, 0.0, 1.0))


## Bakes `clip_names` (or all non-RESET clips sorted alphabetically when empty) at `sample_fps` Hz.
## `stride_speeds` maps clip name -> nominal ground speed in m/s at 1.0x playback. Returns null on error.
static func bake(mesh_instance: MeshInstance3D, skeleton: Skeleton3D, animation_player: AnimationPlayer,
		sample_fps: float = 30.0, clip_names: PackedStringArray = PackedStringArray(), stride_speeds: Dictionary = {},
		max_vertices: int = DEFAULT_MAX_VERTICES, max_texture_size: int = DEFAULT_MAX_TEXTURE_SIZE) -> AaaVatBake:
	if mesh_instance == null or mesh_instance.mesh == null or skeleton == null or skeleton.get_bone_count() < 1:
		push_error("AaaVatBake: requires a MeshInstance3D with a mesh and a Skeleton3D with at least one bone.")
		return null
	if animation_player == null or not animation_player.is_inside_tree() or not is_finite(sample_fps) or sample_fps <= 0.0:
		push_error("AaaVatBake: requires an in-tree AnimationPlayer and finite sample_fps > 0 Hz.")
		return null

	var names := clip_names
	if names.is_empty():
		var listed := Array(animation_player.get_animation_list())
		listed.sort()
		for anim_name: String in listed:
			if anim_name != "RESET" or listed.size() == 1:
				names.append(anim_name)

	var surfaces := _collect_surfaces(mesh_instance.mesh)
	var total_verts: int = surfaces["vertex_count"]
	var clip_table: Array[Dictionary] = []
	var total_frames := 0
	for clip_name in names:
		if not animation_player.has_animation(clip_name):
			push_error("AaaVatBake: animation '%s' not found on AnimationPlayer." % clip_name)
			return null
		var anim := animation_player.get_animation(clip_name)
		var duration := maxf(anim.length, 0.0)
		var looping := anim.loop_mode != Animation.LOOP_NONE
		# Looping clips omit the duplicate end pose at t = duration so frame N-1 wraps cleanly into frame 0.
		var count := 1 if duration <= 0.0 else (maxi(1, roundi(duration * sample_fps)) if looping else maxi(2, roundi(duration * sample_fps) + 1))
		clip_table.append({
			"name": clip_name, "start_frame": total_frames, "frame_count": count, "duration": duration, "loop": looping,
			"fps": float(count if looping else count - 1) / duration if duration > 0.0 else sample_fps,
			"stride_speed": float(stride_speeds.get(clip_name, 0.0)),
		})
		total_frames += count

	var limit_err := check_limits(total_verts, total_frames, clip_table.size(), max_vertices, max_texture_size)
	if limit_err != "":
		push_error(limit_err)
		return null

	var width := mini(total_verts, max_texture_size)
	var rows := ceili(float(total_verts) / float(width))
	var pos_img := Image.create_empty(width, total_frames * rows, false, Image.FORMAT_RGBAH)
	var nrm_img := Image.create_empty(width, total_frames * rows, false, Image.FORMAT_RGBAH)
	var saved_poses: Array[Array] = []
	for b in skeleton.get_bone_count():
		saved_poses.append([skeleton.get_bone_pose_position(b), skeleton.get_bone_pose_rotation(b), skeleton.get_bone_pose_scale(b)])
	var saved_anim := animation_player.assigned_animation
	var binds := _bind_table(mesh_instance, skeleton)
	for entry in clip_table:
		var count: int = entry["frame_count"]
		var duration: float = entry["duration"]
		var denom := float(count) if entry["loop"] else float(maxi(count - 1, 1))
		for f in count:
			skeleton.reset_bone_poses()
			animation_player.assigned_animation = entry["name"]
			animation_player.seek((float(f) / denom) * duration if duration > 0.0 else 0.0, true, true)
			var xforms: Array[Transform3D] = []
			for bind in binds:
				var b: int = bind["bone"]
				xforms.append(skeleton.get_bone_global_pose(b) * (bind["inv_bind"] as Transform3D) if b >= 0 else Transform3D.IDENTITY)
			_bake_frame(pos_img, nrm_img, surfaces["surfaces"], xforms, width, (int(entry["start_frame"]) + f) * rows)

	for b in saved_poses.size():
		skeleton.set_bone_pose_position(b, saved_poses[b][0])
		skeleton.set_bone_pose_rotation(b, saved_poses[b][1])
		skeleton.set_bone_pose_scale(b, saved_poses[b][2])
	if saved_anim != "":
		animation_player.assigned_animation = saved_anim

	var vat := AaaVatBake.new()
	vat.positions = pos_img
	vat.normals = nrm_img
	vat.clips = clip_table
	vat.vertex_count = total_verts
	vat.frame_count = total_frames
	vat.texture_width = width
	vat.rows_per_frame = rows
	vat.fps = sample_fps
	vat.surface_offsets = surfaces["offsets"]
	return vat


## Evaluates `vertex_index` on `clip_index` at normalized `phase` with the exact same wrap/blend rule as the shader.
func sample_vertex(vertex_index: int, clip_index: int, phase: float) -> Dictionary:
	var meta: Dictionary = clips[clampi(clip_index, 0, clips.size() - 1)]
	var start: int = meta["start_frame"]
	var count: int = maxi(meta["frame_count"], 1)
	var f0 := 0
	var f1 := 0
	var w := 0.0
	if count > 1:
		var scaled := (fposmod(phase, 1.0) * float(count)) if meta["loop"] else (clampf(phase, 0.0, 1.0) * float(count - 1))
		f0 = int(floor(scaled)) % count if meta["loop"] else mini(int(floor(scaled)), count - 1)
		f1 = (f0 + 1) % count if meta["loop"] else mini(f0 + 1, count - 1)
		w = scaled - floor(scaled)
	var p0 := _read_texel(positions, vertex_index, start + f0)
	var n0 := _read_texel(normals, vertex_index, start + f0)
	if f0 == f1 or w <= 0.0:
		return {"position": p0, "normal": n0}
	var bn := n0.lerp(_read_texel(normals, vertex_index, start + f1), w)
	return {"position": p0.lerp(_read_texel(positions, vertex_index, start + f1), w), "normal": bn.normalized() if bn.length() > 1e-5 else n0}


## Evaluates `local_vertex` of `surface` on `clip_index` at normalized `phase`.
func sample_surface_vertex(surface: int, local_vertex: int, clip_index: int, phase: float) -> Dictionary:
	var offset := surface_offsets[surface] if surface >= 0 and surface < surface_offsets.size() else 0
	return sample_vertex(offset + local_vertex, clip_index, phase)


## Binds textures and clip table onto a ShaderMaterial using crowd_vat.gdshader.
func apply(material: ShaderMaterial, surface: int = 0) -> void:
	if _position_texture == null and positions != null:
		_position_texture = ImageTexture.create_from_image(positions)
	if _normal_texture == null and normals != null:
		_normal_texture = ImageTexture.create_from_image(normals)
	var packed := PackedVector4Array()
	packed.resize(MAX_CLIPS)
	for i in mini(clips.size(), MAX_CLIPS):
		var c := clips[i]
		packed[i] = Vector4(float(c["start_frame"]), float(c["frame_count"]), 1.0 if c["loop"] else 0.0, float(c["duration"]))
	material.set_shader_parameter(&"vat_positions", _position_texture)
	material.set_shader_parameter(&"vat_normals", _normal_texture)
	material.set_shader_parameter(&"vat_width", texture_width)
	material.set_shader_parameter(&"vat_rows_per_frame", rows_per_frame)
	material.set_shader_parameter(&"vat_vertex_offset", surface_offsets[surface] if surface < surface_offsets.size() else 0)
	material.set_shader_parameter(&"vat_clip_count", clips.size())
	material.set_shader_parameter(&"vat_clips", packed)


func _read_texel(img: Image, vid: int, frame: int) -> Vector3:
	var c := img.get_pixel(vid % texture_width, frame * rows_per_frame + vid / texture_width)
	return Vector3(c.r, c.g, c.b)


static func _collect_surfaces(mesh: Mesh) -> Dictionary:
	var list: Array = []
	var offsets := PackedInt32Array()
	var total := 0
	for s in mesh.get_surface_count():
		var a := mesh.surface_get_arrays(s)
		var verts: PackedVector3Array = a[Mesh.ARRAY_VERTEX]
		offsets.append(total)
		list.append({
			"offset": total, "verts": verts,
			"norms": a[Mesh.ARRAY_NORMAL] if a[Mesh.ARRAY_NORMAL] != null else PackedVector3Array(),
			"bones": a[Mesh.ARRAY_BONES] if a[Mesh.ARRAY_BONES] != null else PackedInt32Array(),
			"weights": a[Mesh.ARRAY_WEIGHTS] if a[Mesh.ARRAY_WEIGHTS] != null else PackedFloat32Array(),
			"influences": 8 if (mesh.surface_get_format(s) & Mesh.ARRAY_FLAG_USE_8_BONE_WEIGHTS) != 0 else 4,
		})
		total += verts.size()
	return {"surfaces": list, "offsets": offsets, "vertex_count": total}


static func _bind_table(mesh_instance: MeshInstance3D, skeleton: Skeleton3D) -> Array[Dictionary]:
	var table: Array[Dictionary] = []
	if mesh_instance.skin != null:
		for k in mesh_instance.skin.get_bind_count():
			var b := mesh_instance.skin.get_bind_bone(k)
			table.append({"bone": b if b >= 0 else skeleton.find_bone(mesh_instance.skin.get_bind_name(k)), "inv_bind": mesh_instance.skin.get_bind_pose(k)})
	else:
		for b in skeleton.get_bone_count():
			table.append({"bone": b, "inv_bind": skeleton.get_bone_global_rest(b).affine_inverse()})
	return table


static func _bake_frame(pos_img: Image, nrm_img: Image, surfaces: Array, xforms: Array[Transform3D], width: int, frame_row: int) -> void:
	for surf: Dictionary in surfaces:
		var offset: int = surf["offset"]
		var verts: PackedVector3Array = surf["verts"]
		var norms: PackedVector3Array = surf["norms"]
		var bones: PackedInt32Array = surf["bones"]
		var weights: PackedFloat32Array = surf["weights"]
		var infl: int = surf["influences"]
		var skinned := not bones.is_empty() and not weights.is_empty()
		for i in verts.size():
			var p := verts[i]
			var n := norms[i] if i < norms.size() else Vector3.UP
			if skinned:
				var bx := Vector3.ZERO
				var by := Vector3.ZERO
				var bz := Vector3.ZERO
				var bo := Vector3.ZERO
				var ws := 0.0
				for j in infl:
					var w := weights[i * infl + j]
					if w == 0.0:
						continue
					var xf: Transform3D = xforms[bones[i * infl + j]]
					bx += xf.basis.x * w
					by += xf.basis.y * w
					bz += xf.basis.z * w
					bo += xf.origin * w
					ws += w
				if ws > 1e-6:
					var inv_w := 1.0 / ws
					var basis := Basis(bx * inv_w, by * inv_w, bz * inv_w)
					p = basis * p + bo * inv_w
					var sn := (basis.inverse().transposed() if absf(basis.determinant()) > 1e-6 else basis) * n
					n = sn.normalized() if sn.length_squared() > 1e-10 else n
			var vid := offset + i
			pos_img.set_pixel(vid % width, frame_row + vid / width, Color(p.x, p.y, p.z, 1.0))
			nrm_img.set_pixel(vid % width, frame_row + vid / width, Color(n.x, n.y, n.z, 0.0))
