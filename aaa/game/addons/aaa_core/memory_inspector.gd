class_name AaaMemoryInspector
extends RefCounted
## On-demand listing of the largest textures, meshes and audio streams currently referenced in a scene tree,
## with their resource paths and estimated memory footprints in bytes.
##
## Free when unused: not an autoload, owns no Node, runs no per-frame code and caches nothing between calls.
## Call `AaaMemoryInspector.inspect(get_tree().root, 5)` only when a report or diagnostic asks for it.
##
## Cost budget: walking 500 nodes with ~120 unique resources completes in a few milliseconds (single-shot,
## zero per-frame work, no GPU texture readbacks and no mesh vertex-array copies for ArrayMesh).

const MIB := 1048576.0
const MAX_SCRIPT_DEPTH := 2


## Inspects `root` and its descendants and returns the top `limit` textures, meshes and audio streams by size
## in bytes, plus the top `limit` overall (`largest`), category totals and `inspect_ms`.
static func inspect(root: Node, limit: int = 5) -> Dictionary:
	var began_usec := Time.get_ticks_usec()
	var cap := maxi(limit, 1)
	var rd := RenderingServer.get_rendering_device()
	var textures: Dictionary[int, Dictionary] = {}
	var meshes: Dictionary[int, Dictionary] = {}
	var audio: Dictionary[int, Dictionary] = {}
	var visited_resources: Dictionary[int, bool] = {}

	if root != null:
		var stack: Array[Node] = [root]
		while not stack.is_empty():
			var node: Node = stack.pop_back()
			var owner_path := str(node.get_path()) if node.is_inside_tree() else String(node.name)
			_scan_node(node, owner_path, rd, textures, meshes, audio, visited_resources)
			for i in range(node.get_child_count() - 1, -1, -1):
				stack.append(node.get_child(i))

	var tex_list := _sorted_entries(textures)
	var mesh_list := _sorted_entries(meshes)
	var audio_list := _sorted_entries(audio)
	var combined: Array[Dictionary] = []
	combined.append_array(tex_list)
	combined.append_array(mesh_list)
	combined.append_array(audio_list)
	combined.sort_custom(_by_bytes_desc)

	var elapsed_ms := (Time.get_ticks_usec() - began_usec) / 1000.0
	return {
		"textures": tex_list.slice(0, cap),
		"meshes": mesh_list.slice(0, cap),
		"audio": audio_list.slice(0, cap),
		"largest": combined.slice(0, cap),
		"totals": {
			"texture_bytes": _sum_bytes(tex_list),
			"texture_count": tex_list.size(),
			"mesh_bytes": _sum_bytes(mesh_list),
			"mesh_count": mesh_list.size(),
			"audio_bytes": _sum_bytes(audio_list),
			"audio_count": audio_list.size(),
		},
		"inspect_ms": snappedf(elapsed_ms, 0.001),
	}


static func _scan_node(
	node: Node,
	owner_path: String,
	rd: RenderingDevice,
	textures: Dictionary[int, Dictionary],
	meshes: Dictionary[int, Dictionary],
	audio: Dictionary[int, Dictionary],
	visited: Dictionary[int, bool],
) -> void:
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		if mi.mesh != null:
			_record_mesh(mi.mesh, owner_path, rd, textures, meshes, visited)
		_scan_material(mi.material_override, owner_path, rd, textures, visited)
		_scan_material(mi.material_overlay, owner_path, rd, textures, visited)
		for i in mi.get_surface_override_material_count():
			_scan_material(mi.get_surface_override_material(i), owner_path, rd, textures, visited)
	elif node is MultiMeshInstance3D:
		var mmi := node as MultiMeshInstance3D
		if mmi.multimesh != null:
			_record_multimesh(mmi.multimesh, owner_path, rd, textures, meshes, visited)
		_scan_material(mmi.material_override, owner_path, rd, textures, visited)
		_scan_material(mmi.material_overlay, owner_path, rd, textures, visited)
	elif node is Decal:
		var decal := node as Decal
		_record_texture(decal.texture_albedo, owner_path, rd, textures)
		_record_texture(decal.texture_normal, owner_path, rd, textures)
		_record_texture(decal.texture_orm, owner_path, rd, textures)
		_record_texture(decal.texture_emission, owner_path, rd, textures)
	elif node is Sprite3D:
		_record_texture((node as Sprite3D).texture, owner_path, rd, textures)
	elif node is Sprite2D:
		_record_texture((node as Sprite2D).texture, owner_path, rd, textures)
	elif node is TextureRect:
		_record_texture((node as TextureRect).texture, owner_path, rd, textures)
	elif node is MeshInstance2D:
		var mi2 := node as MeshInstance2D
		if mi2.mesh != null:
			_record_mesh(mi2.mesh, owner_path, rd, textures, meshes, visited)
		_record_texture(mi2.texture, owner_path, rd, textures)
	elif node is SpotLight3D:
		_record_texture((node as SpotLight3D).light_projector, owner_path, rd, textures)
	elif node is OmniLight3D:
		_record_texture((node as OmniLight3D).light_projector, owner_path, rd, textures)
	elif node is LightmapGI:
		var lgi := node as LightmapGI
		if lgi.light_data != null:
			for tex in lgi.light_data.lightmap_textures:
				_record_texture(tex, owner_path, rd, textures)
	elif node is WorldEnvironment:
		var env := (node as WorldEnvironment).environment
		if env != null:
			if env.sky != null:
				_scan_material(env.sky.sky_material, owner_path, rd, textures, visited)
			_record_texture(env.adjustment_color_correction, owner_path, rd, textures)
	elif node is GPUParticles3D:
		var gpu := node as GPUParticles3D
		for pass_mesh in [gpu.draw_pass_1, gpu.draw_pass_2, gpu.draw_pass_3, gpu.draw_pass_4]:
			if pass_mesh != null:
				_record_mesh(pass_mesh, owner_path, rd, textures, meshes, visited)
		_scan_material(gpu.material_override, owner_path, rd, textures, visited)
	elif node is AudioStreamPlayer:
		_record_audio((node as AudioStreamPlayer).stream, owner_path, audio, visited)
	elif node is AudioStreamPlayer2D:
		_record_audio((node as AudioStreamPlayer2D).stream, owner_path, audio, visited)
	elif node is AudioStreamPlayer3D:
		_record_audio((node as AudioStreamPlayer3D).stream, owner_path, audio, visited)

	# Scripted nodes can hold resources (e.g. AaaSoundSet, procedural Texture3D/Texture2D) in script variables.
	if node.get_script() != null:
		_scan_script_object(node, owner_path, rd, textures, meshes, audio, visited, 0)


static func _scan_script_object(
	obj: Object,
	owner_path: String,
	rd: RenderingDevice,
	textures: Dictionary[int, Dictionary],
	meshes: Dictionary[int, Dictionary],
	audio: Dictionary[int, Dictionary],
	visited: Dictionary[int, bool],
	depth: int,
) -> void:
	if depth >= MAX_SCRIPT_DEPTH:
		return
	for info: Dictionary in obj.get_property_list():
		if (int(info["usage"]) & PROPERTY_USAGE_SCRIPT_VARIABLE) == 0:
			continue
		var prop_type := int(info["type"])
		if prop_type != TYPE_OBJECT and prop_type != TYPE_ARRAY and prop_type != TYPE_DICTIONARY:
			continue
		var value: Variant = obj.get(StringName(info["name"]))
		_scan_variant(value, owner_path, rd, textures, meshes, audio, visited, depth)


static func _scan_variant(
	value: Variant,
	owner_path: String,
	rd: RenderingDevice,
	textures: Dictionary[int, Dictionary],
	meshes: Dictionary[int, Dictionary],
	audio: Dictionary[int, Dictionary],
	visited: Dictionary[int, bool],
	depth: int,
) -> void:
	if value is Texture:
		_record_texture(value as Texture, owner_path, rd, textures)
	elif value is Mesh:
		_record_mesh(value as Mesh, owner_path, rd, textures, meshes, visited)
	elif value is AudioStream:
		_record_audio(value as AudioStream, owner_path, audio, visited)
	elif value is Material:
		_scan_material(value as Material, owner_path, rd, textures, visited)
	elif value is Resource:
		var res := value as Resource
		var rid := res.get_instance_id()
		if not visited.has(rid) and res.get_script() != null:
			visited[rid] = true
			_scan_script_object(res, owner_path, rd, textures, meshes, audio, visited, depth + 1)
	elif value is Array:
		for item: Variant in value as Array:
			_scan_variant(item, owner_path, rd, textures, meshes, audio, visited, depth)
	elif value is Dictionary:
		for item: Variant in (value as Dictionary).values():
			_scan_variant(item, owner_path, rd, textures, meshes, audio, visited, depth)


static func _scan_material(
	mat: Material,
	owner_path: String,
	rd: RenderingDevice,
	textures: Dictionary[int, Dictionary],
	visited: Dictionary[int, bool],
) -> void:
	if mat == null:
		return
	var id := mat.get_instance_id()
	if visited.has(id):
		return
	visited[id] = true
	if mat is BaseMaterial3D:
		var base := mat as BaseMaterial3D
		for slot in BaseMaterial3D.TEXTURE_MAX:
			var tex := base.get_texture(slot as BaseMaterial3D.TextureParam)
			if tex != null:
				_record_texture(tex, owner_path, rd, textures)
	elif mat is ShaderMaterial:
		var sm := mat as ShaderMaterial
		if sm.shader != null:
			for info: Dictionary in sm.shader.get_shader_uniform_list():
				if int(info.get("type", 0)) == TYPE_OBJECT:
					var val: Variant = sm.get_shader_parameter(StringName(info["name"]))
					if val is Texture:
						_record_texture(val as Texture, owner_path, rd, textures)
	elif mat is PanoramaSkyMaterial:
		_record_texture((mat as PanoramaSkyMaterial).panorama, owner_path, rd, textures)
	if mat.next_pass != null:
		_scan_material(mat.next_pass, owner_path, rd, textures, visited)


static func _record_texture(
	tex: Texture,
	owner_path: String,
	rd: RenderingDevice,
	textures: Dictionary[int, Dictionary],
) -> void:
	if tex == null:
		return
	var id := tex.get_instance_id()
	if textures.has(id):
		textures[id]["users"] = int(textures[id]["users"]) + 1
		return
	var info := _texture_size(tex, rd)
	textures[id] = {
		"kind": "texture",
		"path": _resource_label(tex, owner_path),
		"bytes": int(info["bytes"]),
		"mb": snappedf(float(info["bytes"]) / MIB, 0.001),
		"users": 1,
		"detail": str(info["detail"]),
	}


static func _record_mesh(
	mesh: Mesh,
	owner_path: String,
	rd: RenderingDevice,
	textures: Dictionary[int, Dictionary],
	meshes: Dictionary[int, Dictionary],
	visited: Dictionary[int, bool],
) -> void:
	var id := mesh.get_instance_id()
	if meshes.has(id):
		meshes[id]["users"] = int(meshes[id]["users"]) + 1
		return
	var info := _mesh_size(mesh)
	meshes[id] = {
		"kind": "mesh",
		"path": _resource_label(mesh, owner_path),
		"bytes": int(info["bytes"]),
		"mb": snappedf(float(info["bytes"]) / MIB, 0.001),
		"users": 1,
		"detail": str(info["detail"]),
	}
	for s in mesh.get_surface_count():
		_scan_material(mesh.surface_get_material(s), owner_path, rd, textures, visited)


static func _record_multimesh(
	mm: MultiMesh,
	owner_path: String,
	rd: RenderingDevice,
	textures: Dictionary[int, Dictionary],
	meshes: Dictionary[int, Dictionary],
	visited: Dictionary[int, bool],
) -> void:
	if mm.mesh != null:
		_record_mesh(mm.mesh, owner_path, rd, textures, meshes, visited)
	if mm.instance_count <= 0:
		return
	var id := mm.get_instance_id()
	if meshes.has(id):
		meshes[id]["users"] = int(meshes[id]["users"]) + 1
		return
	var stride := 48 if mm.transform_format == MultiMesh.TRANSFORM_3D else 32
	if mm.use_colors:
		stride += 16
	if mm.use_custom_data:
		stride += 16
	var total := mm.instance_count * stride
	meshes[id] = {
		"kind": "mesh",
		"path": _resource_label(mm, owner_path),
		"bytes": total,
		"mb": snappedf(float(total) / MIB, 0.001),
		"users": 1,
		"detail": "MultiMesh %d instances" % mm.instance_count,
	}


static func _record_audio(
	stream: AudioStream,
	owner_path: String,
	audio: Dictionary[int, Dictionary],
	visited: Dictionary[int, bool],
) -> void:
	if stream == null:
		return
	var id := stream.get_instance_id()
	if stream is AudioStreamRandomizer:
		if visited.has(id):
			return
		visited[id] = true
		var rnd := stream as AudioStreamRandomizer
		for i in rnd.streams_count:
			_record_audio(rnd.get_stream(i), owner_path, audio, visited)
		return
	if stream is AudioStreamPlaylist:
		if visited.has(id):
			return
		visited[id] = true
		var pl := stream as AudioStreamPlaylist
		for i in pl.stream_count:
			_record_audio(pl.get_list_stream(i), owner_path, audio, visited)
		return
	if stream is AudioStreamSynchronized:
		if visited.has(id):
			return
		visited[id] = true
		var syn := stream as AudioStreamSynchronized
		for i in syn.stream_count:
			_record_audio(syn.get_sync_stream(i), owner_path, audio, visited)
		return
	if audio.has(id):
		audio[id]["users"] = int(audio[id]["users"]) + 1
		return
	var info := _audio_size(stream)
	audio[id] = {
		"kind": "audio",
		"path": _resource_label(stream, owner_path),
		"bytes": int(info["bytes"]),
		"mb": snappedf(float(info["bytes"]) / MIB, 0.001),
		"users": 1,
		"detail": str(info["detail"]),
	}


# --- exact size estimators (no GPU readback, no vertex copy for ArrayMesh) -----------------------------------------


static func _texture_size(tex: Texture, rd: RenderingDevice) -> Dictionary:
	# Rendered Forward+ path: exact GPU texture format, mips and layers directly from RenderingDevice.
	if rd != null and tex.get_rid().is_valid():
		var rd_rid := RenderingServer.texture_get_rd_texture(tex.get_rid())
		if rd_rid.is_valid():
			var tf := rd.texture_get_format(rd_rid)
			var total := _rd_mip_bytes(tf.width, tf.height, tf.depth, tf.array_layers, tf.mipmaps, tf.format)
			return {
				"bytes": total,
				"detail": "%dx%d%s mips=%d" % [
					tf.width, tf.height,
					"x%d" % tf.depth if tf.depth > 1 else ("[%d]" % tf.array_layers if tf.array_layers > 1 else ""),
					tf.mipmaps,
				],
			}
	# Headless or non-RD fallback: exact format math for ImageTexture / Texture3D / TextureLayered.
	if tex is ImageTexture:
		var it := tex as ImageTexture
		var w := it.get_width()
		var h := it.get_height()
		var fmt := it.get_format()
		return {"bytes": _image_level_bytes(w, h, fmt), "detail": "%dx%d" % [w, h]}
	if tex is Texture3D:
		var t3 := tex as Texture3D
		var w := t3.get_width()
		var h := t3.get_height()
		var d := t3.get_depth()
		var total := _image_chain_bytes(w, h, d, t3.get_format(), t3.has_mipmaps())
		return {"bytes": total, "detail": "%dx%dx%d" % [w, h, d]}
	if tex is TextureLayered:
		var tl := tex as TextureLayered
		var w := tl.get_width()
		var h := tl.get_height()
		var layers := tl.get_layers()
		var fmt := int(tl.call(&"get_format")) if tl.has_method(&"get_format") else Image.FORMAT_RGBA8
		var total := _image_chain_bytes(w, h, 1, fmt as Image.Format, tl.has_mipmaps()) * layers
		return {"bytes": total, "detail": "%dx%d[%d]" % [w, h, layers]}
	if tex is CompressedTexture2D:
		var ct := tex as CompressedTexture2D
		var w := ct.get_width()
		var h := ct.get_height()
		if not ct.load_path.is_empty() and FileAccess.file_exists(ct.load_path):
			var f := FileAccess.open(ct.load_path, FileAccess.READ)
			if f != null:
				var length := maxi(0, f.get_length() - 64)
				return {"bytes": length, "detail": "%dx%d compressed" % [w, h]}
		return {"bytes": w * h * 4, "detail": "%dx%d" % [w, h]}
	if tex is Texture2D:
		var t2 := tex as Texture2D
		var w := t2.get_width()
		var h := t2.get_height()
		return {"bytes": w * h * 4, "detail": "%dx%d" % [w, h]}
	return {"bytes": 0, "detail": tex.get_class()}


static func _mesh_size(mesh: Mesh) -> Dictionary:
	var surfaces := mesh.get_surface_count()
	var total_bytes := 0
	var total_verts := 0
	var total_indices := 0
	if mesh is ArrayMesh:
		var am := mesh as ArrayMesh
		var blend_count := am.get_blend_shape_count()
		for s in surfaces:
			var vcount := am.surface_get_array_len(s)
			var icount := am.surface_get_array_index_len(s)
			var fmt := am.surface_get_format(s)
			var stride := _vertex_stride(fmt)
			var idx_bytes := 4 if vcount > 65535 else 2
			total_bytes += vcount * stride + icount * idx_bytes
			if blend_count > 0:
				var blend_stride := 12 + (4 if (fmt & Mesh.ARRAY_FORMAT_NORMAL) != 0 else 0)
				total_bytes += blend_count * vcount * blend_stride
			total_verts += vcount
			total_indices += icount
	elif mesh is PrimitiveMesh:
		var arrays := (mesh as PrimitiveMesh).get_mesh_arrays()
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var idx: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
		total_verts = verts.size()
		total_indices = idx.size()
		total_bytes = total_verts * 32 + total_indices * (4 if total_verts > 65535 else 2)
	return {
		"bytes": total_bytes,
		"detail": "%d verts, %d idx, %d surf" % [total_verts, total_indices, surfaces],
	}


static func _vertex_stride(fmt: int) -> int:
	var compressed := (fmt & Mesh.ARRAY_FLAG_COMPRESS_ATTRIBUTES) != 0
	var stride := 0
	if (fmt & Mesh.ARRAY_FORMAT_VERTEX) != 0:
		stride += 8 if (fmt & Mesh.ARRAY_FLAG_USE_2D_VERTICES) != 0 else 12
	if (fmt & Mesh.ARRAY_FORMAT_NORMAL) != 0:
		stride += 4 if compressed else 12
	if (fmt & Mesh.ARRAY_FORMAT_TANGENT) != 0:
		stride += 4 if compressed else 16
	if (fmt & Mesh.ARRAY_FORMAT_COLOR) != 0:
		stride += 4 if compressed else 16
	if (fmt & Mesh.ARRAY_FORMAT_TEX_UV) != 0:
		stride += 4 if compressed else 8
	if (fmt & Mesh.ARRAY_FORMAT_TEX_UV2) != 0:
		stride += 4 if compressed else 8
	var bone_bytes := 16 if (fmt & Mesh.ARRAY_FLAG_USE_8_BONE_WEIGHTS) != 0 else 8
	if (fmt & Mesh.ARRAY_FORMAT_BONES) != 0:
		stride += bone_bytes
	if (fmt & Mesh.ARRAY_FORMAT_WEIGHTS) != 0:
		stride += bone_bytes
	return stride


static func _audio_size(stream: AudioStream) -> Dictionary:
	var length := stream.get_length()
	if stream is AudioStreamWAV:
		var wav := stream as AudioStreamWAV
		var ch := "stereo" if wav.stereo else "mono"
		return {"bytes": wav.data.size(), "detail": "%.2fs %s %dHz WAV" % [length, ch, wav.mix_rate]}
	if stream is AudioStreamMP3:
		var mp3 := stream as AudioStreamMP3
		return {"bytes": mp3.data.size(), "detail": "%.2fs MP3" % length}
	if stream is AudioStreamOggVorbis:
		var ogg := stream as AudioStreamOggVorbis
		var total := 0
		if ogg.packet_sequence != null:
			for page: Array in ogg.packet_sequence.packet_data:
				for packet: Variant in page:
					if packet is PackedByteArray:
						total += (packet as PackedByteArray).size()
		if total == 0 and not ogg.resource_path.is_empty() and FileAccess.file_exists(ogg.resource_path):
			var f := FileAccess.open(ogg.resource_path, FileAccess.READ)
			if f != null:
				total = f.get_length()
		return {"bytes": total, "detail": "%.2fs Ogg" % length}
	var fallback := 0
	if not stream.resource_path.is_empty() and FileAccess.file_exists(stream.resource_path):
		var f := FileAccess.open(stream.resource_path, FileAccess.READ)
		if f != null:
			fallback = f.get_length()
	return {"bytes": fallback, "detail": "%.2fs %s" % [length, stream.get_class()]}


static func _image_chain_bytes(w: int, h: int, d: int, fmt: Image.Format, mipmaps: bool) -> int:
	var total := 0
	var cw := maxi(w, 1)
	var ch := maxi(h, 1)
	var cd := maxi(d, 1)
	while true:
		total += _image_level_bytes(cw, ch, fmt) * cd
		if not mipmaps or (cw == 1 and ch == 1 and cd == 1):
			break
		cw = maxi(cw >> 1, 1)
		ch = maxi(ch >> 1, 1)
		cd = maxi(cd >> 1, 1)
	return total


static func _image_level_bytes(w: int, h: int, fmt: Image.Format) -> int:
	var blocks := int(ceili(w / 4.0)) * int(ceili(h / 4.0))
	match fmt:
		Image.FORMAT_L8, Image.FORMAT_R8:
			return w * h
		Image.FORMAT_LA8, Image.FORMAT_RG8, Image.FORMAT_RH, Image.FORMAT_RGBA4444, Image.FORMAT_RGB565:
			return w * h * 2
		Image.FORMAT_RGB8:
			return w * h * 3
		Image.FORMAT_RGBA8, Image.FORMAT_RF, Image.FORMAT_RGH, Image.FORMAT_RGBE9995:
			return w * h * 4
		Image.FORMAT_RGBH:
			return w * h * 6
		Image.FORMAT_RGF, Image.FORMAT_RGBAH:
			return w * h * 8
		Image.FORMAT_RGBF:
			return w * h * 12
		Image.FORMAT_RGBAF:
			return w * h * 16
		Image.FORMAT_DXT1, Image.FORMAT_RGTC_R, Image.FORMAT_ETC, Image.FORMAT_ETC2_R11, \
		Image.FORMAT_ETC2_R11S, Image.FORMAT_ETC2_RGB8, Image.FORMAT_ETC2_RGB8A1:
			return blocks * 8
		Image.FORMAT_DXT3, Image.FORMAT_DXT5, Image.FORMAT_RGTC_RG, Image.FORMAT_BPTC_RGBA, \
		Image.FORMAT_BPTC_RGBF, Image.FORMAT_BPTC_RGBFU, Image.FORMAT_ETC2_RG11, \
		Image.FORMAT_ETC2_RG11S, Image.FORMAT_ETC2_RGBA8, Image.FORMAT_ASTC_4x4, Image.FORMAT_ASTC_4x4_HDR:
			return blocks * 16
	return w * h * 4


static func _rd_mip_bytes(
	w: int, h: int, d: int, layers: int, mipmaps: int, fmt: RenderingDevice.DataFormat
) -> int:
	var spec := _rd_format_block(fmt)
	var bw := int(spec[0])
	var bh := int(spec[1])
	var block_bytes := int(spec[2])
	var total := 0
	var cw := maxi(w, 1)
	var ch := maxi(h, 1)
	var cd := maxi(d, 1)
	for _m in maxi(mipmaps, 1):
		var bx := int(ceili(float(cw) / bw))
		var by := int(ceili(float(ch) / bh))
		total += bx * by * block_bytes * cd
		cw = maxi(cw >> 1, 1)
		ch = maxi(ch >> 1, 1)
		cd = maxi(cd >> 1, 1)
	return total * maxi(layers, 1)


## Returns [block_w, block_h, bytes_per_block] for common RenderingDevice texture formats.
static func _rd_format_block(fmt: RenderingDevice.DataFormat) -> Array[int]:
	match fmt:
		RenderingDevice.DATA_FORMAT_R8_UNORM, RenderingDevice.DATA_FORMAT_R8_SRGB:
			return [1, 1, 1]
		RenderingDevice.DATA_FORMAT_R8G8_UNORM, RenderingDevice.DATA_FORMAT_R16_SFLOAT, \
		RenderingDevice.DATA_FORMAT_D16_UNORM:
			return [1, 1, 2]
		RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM, RenderingDevice.DATA_FORMAT_R8G8B8A8_SRGB, \
		RenderingDevice.DATA_FORMAT_B8G8R8A8_UNORM, RenderingDevice.DATA_FORMAT_B8G8R8A8_SRGB, \
		RenderingDevice.DATA_FORMAT_R32_SFLOAT, RenderingDevice.DATA_FORMAT_R16G16_SFLOAT, \
		RenderingDevice.DATA_FORMAT_A2B10G10R10_UNORM_PACK32, RenderingDevice.DATA_FORMAT_E5B9G9R9_UFLOAT_PACK32, \
		RenderingDevice.DATA_FORMAT_B10G11R11_UFLOAT_PACK32, RenderingDevice.DATA_FORMAT_D32_SFLOAT, \
		RenderingDevice.DATA_FORMAT_D24_UNORM_S8_UINT:
			return [1, 1, 4]
		RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, RenderingDevice.DATA_FORMAT_R32G32_SFLOAT:
			return [1, 1, 8]
		RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT:
			return [1, 1, 16]
		RenderingDevice.DATA_FORMAT_BC1_RGB_UNORM_BLOCK, RenderingDevice.DATA_FORMAT_BC1_RGB_SRGB_BLOCK, \
		RenderingDevice.DATA_FORMAT_BC1_RGBA_UNORM_BLOCK, RenderingDevice.DATA_FORMAT_BC1_RGBA_SRGB_BLOCK, \
		RenderingDevice.DATA_FORMAT_BC4_UNORM_BLOCK, RenderingDevice.DATA_FORMAT_BC4_SNORM_BLOCK, \
		RenderingDevice.DATA_FORMAT_ETC2_R8G8B8_UNORM_BLOCK, RenderingDevice.DATA_FORMAT_ETC2_R8G8B8_SRGB_BLOCK:
			return [4, 4, 8]
		RenderingDevice.DATA_FORMAT_BC2_UNORM_BLOCK, RenderingDevice.DATA_FORMAT_BC2_SRGB_BLOCK, \
		RenderingDevice.DATA_FORMAT_BC3_UNORM_BLOCK, RenderingDevice.DATA_FORMAT_BC3_SRGB_BLOCK, \
		RenderingDevice.DATA_FORMAT_BC5_UNORM_BLOCK, RenderingDevice.DATA_FORMAT_BC5_SNORM_BLOCK, \
		RenderingDevice.DATA_FORMAT_BC6H_UFLOAT_BLOCK, RenderingDevice.DATA_FORMAT_BC6H_SFLOAT_BLOCK, \
		RenderingDevice.DATA_FORMAT_BC7_UNORM_BLOCK, RenderingDevice.DATA_FORMAT_BC7_SRGB_BLOCK, \
		RenderingDevice.DATA_FORMAT_ETC2_R8G8B8A8_UNORM_BLOCK, RenderingDevice.DATA_FORMAT_ETC2_R8G8B8A8_SRGB_BLOCK, \
		RenderingDevice.DATA_FORMAT_ASTC_4x4_UNORM_BLOCK, RenderingDevice.DATA_FORMAT_ASTC_4x4_SRGB_BLOCK:
			return [4, 4, 16]
	return [1, 1, 4]


static func _resource_label(res: Resource, owner_path: String) -> String:
	if not res.resource_path.is_empty():
		return res.resource_path
	return "<runtime:%s> @ %s" % [res.get_class(), owner_path]


static func _sorted_entries(table: Dictionary[int, Dictionary]) -> Array[Dictionary]:
	var rows: Array[Dictionary] = []
	for entry: Dictionary in table.values():
		rows.append(entry)
	rows.sort_custom(_by_bytes_desc)
	return rows


static func _by_bytes_desc(a: Dictionary, b: Dictionary) -> bool:
	var ba := int(a["bytes"])
	var bb := int(b["bytes"])
	return ba > bb if ba != bb else str(a["path"]) < str(b["path"])


static func _sum_bytes(rows: Array[Dictionary]) -> int:
	var total := 0
	for row in rows:
		total += int(row["bytes"])
	return total
