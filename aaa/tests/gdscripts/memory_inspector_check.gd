## Headless check for AaaMemoryInspector (exact byte counts, deduplication, paths, zero retained memory)
## and PerfRecorder per-frame efficiency under a realistic 500-node load.
##     godot --headless --path game --script ../tests/gdscripts/memory_inspector_check.gd
extends SceneTree

const MemoryInspector := preload("res://addons/aaa_core/memory_inspector.gd")
const PerfRecorder := preload("res://addons/aaa_harness/perf_recorder.gd")


func _initialize() -> void:
	_run.call_deferred()


func _make_mesh(vertex_count: int, index_count: int) -> ArrayMesh:
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()
	verts.resize(vertex_count)
	normals.resize(vertex_count)
	uvs.resize(vertex_count)
	for i in vertex_count:
		verts[i] = Vector3(float(i % 16), float(i / 16), 0.0)
		normals[i] = Vector3.UP
		uvs[i] = Vector2(0.0, 0.0)
	var idx := PackedInt32Array()
	idx.resize(index_count)
	for i in index_count:
		idx[i] = i % vertex_count
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = idx
	var mesh := ArrayMesh.new()
	# Disable attribute compression so vertex stride is exact: 12 (pos) + 12 (normal) + 8 (uv) = 32 B/vert.
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {}, 0)
	return mesh


func _make_wav(byte_count: int) -> AudioStreamWAV:
	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = 44100
	wav.stereo = false
	var buf := PackedByteArray()
	buf.resize(byte_count)
	wav.data = buf
	return wav


func _run() -> void:
	# 1. Exact byte accounting and deduplication check.
	var exact_root := Node3D.new()
	exact_root.name = "ExactCheck"
	root.add_child(exact_root)

	var tex_big := ImageTexture.create_from_image(Image.create_empty(512, 512, false, Image.FORMAT_RGBA8))
	tex_big.resource_path = "res://synthetic/big_albedo.png"
	var tex_mid := ImageTexture.create_from_image(Image.create_empty(128, 128, false, Image.FORMAT_RGBAF))
	tex_mid.resource_path = "res://synthetic/hdr_mask.exr"
	var tex_small := ImageTexture.create_from_image(Image.create_empty(256, 256, false, Image.FORMAT_RG8))
	tex_small.resource_path = "res://synthetic/rg_detail.png"

	var mat := StandardMaterial3D.new()
	mat.albedo_texture = tex_big
	mat.emission_texture = tex_mid
	mat.normal_texture = tex_small

	var mesh_big := _make_mesh(4000, 6000)
	mesh_big.resource_path = "res://synthetic/big_mesh.res"
	mesh_big.surface_set_material(0, mat)

	var mesh_small := _make_mesh(100, 150)
	mesh_small.resource_path = "res://synthetic/small_mesh.res"

	# Share mesh_big + tex_big across 25 MeshInstance3D nodes: must count once with users == 25.
	for i in 25:
		var mi := MeshInstance3D.new()
		mi.name = "Shared_%d" % i
		mi.mesh = mesh_big
		exact_root.add_child(mi)
	var mi_small := MeshInstance3D.new()
	mi_small.name = "Small"
	mi_small.mesh = mesh_small
	exact_root.add_child(mi_small)

	# Also reference tex_big from a Sprite3D so texture deduplication reports users == 2.
	var sprite := Sprite3D.new()
	sprite.name = "SharedTexSprite"
	sprite.texture = tex_big
	exact_root.add_child(sprite)

	var wav_big := _make_wav(200000)
	wav_big.resource_path = "res://synthetic/ambience.wav"
	var wav_small := _make_wav(16000)
	wav_small.resource_path = "res://synthetic/click.wav"
	var ap1 := AudioStreamPlayer3D.new()
	ap1.stream = wav_big
	exact_root.add_child(ap1)
	var ap2 := AudioStreamPlayer.new()
	ap2.stream = wav_small
	exact_root.add_child(ap2)

	var exact_report: Dictionary = MemoryInspector.inspect(exact_root, 5)
	exact_root.free()

	# 2. Realistic load efficiency benchmark: 500 nodes, 50 textures, 50 meshes, 20 audio streams.
	var bench_root := Node3D.new()
	bench_root.name = "BenchLoad"
	root.add_child(bench_root)
	var bench_textures: Array[ImageTexture] = []
	var bench_meshes: Array[ArrayMesh] = []
	for i in 50:
		var t := ImageTexture.create_from_image(Image.create_empty(64, 64, false, Image.FORMAT_RGBA8))
		t.resource_path = "res://bench/tex_%02d.png" % i
		bench_textures.append(t)
		var m := _make_mesh(200, 300)
		m.resource_path = "res://bench/mesh_%02d.res" % i
		var sm := StandardMaterial3D.new()
		sm.albedo_texture = t
		m.surface_set_material(0, sm)
		bench_meshes.append(m)
	for i in 480:
		var mi := MeshInstance3D.new()
		mi.mesh = bench_meshes[i % 50]
		bench_root.add_child(mi)
	for i in 20:
		var ap := AudioStreamPlayer.new()
		var w := _make_wav(4096 * (i + 1))
		w.resource_path = "res://bench/sfx_%02d.wav" % i
		ap.stream = w
		bench_root.add_child(ap)

	# Warm one call, then measure static memory delta and median CPU time across 5 on-demand calls.
	var _warm: Dictionary = MemoryInspector.inspect(bench_root, 5)
	var mem_before := OS.get_static_memory_usage()
	var times_ms: Array[float] = []
	for _run_i in 5:
		var r: Dictionary = MemoryInspector.inspect(bench_root, 5)
		times_ms.append(float(r["inspect_ms"]))
	var mem_after := OS.get_static_memory_usage()
	times_ms.sort()

	# 3. PerfRecorder per-frame overhead across 600 frames.
	var recorder := PerfRecorder.new()
	recorder.start(root)
	var perf_mem_before := OS.get_static_memory_usage()
	var t0 := Time.get_ticks_usec()
	for _f in 600:
		recorder.sample()
	var sample_total_ms := (Time.get_ticks_usec() - t0) / 1000.0
	var perf_mem_after := OS.get_static_memory_usage()
	var perf_summary: Dictionary = recorder.summary(true, bench_root)

	bench_root.free()

	print("MEMORY_CHECK " + JSON.stringify({
		"exact": exact_report,
		"bench": {
			"nodes": 500,
			"unique_textures": 50,
			"unique_meshes": 50,
			"unique_audio": 20,
			"inspect_median_ms": times_ms[2],
			"inspect_retained_bytes": mem_after - mem_before,
			"sample_ms_per_frame": sample_total_ms / 600.0,
			"sample_mem_delta_bytes": perf_mem_after - perf_mem_before,
			"perf_has_buffer_bytes": perf_summary["memory"].has("buffer_bytes"),
			"perf_has_render_target_bytes": perf_summary["memory"].has("render_target_bytes"),
			"perf_has_orphan_nodes": perf_summary["scene"].has("orphan_nodes"),
			"perf_has_resources": perf_summary["scene"].has("resources"),
			"perf_has_holders": perf_summary["memory"].has("holders"),
			"perf_has_soak": perf_summary.has("soak"),
		},
	}))
	quit()
