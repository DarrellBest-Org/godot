shader_type spatial;
// Vertex Animation Texture (VAT) instanced crowd shader (G20).
//
// MultiMesh instance data:
//   COLOR.rgb        per-instance albedo tint (linear multiplier, weighted by `tint_strength`)
//   INSTANCE_CUSTOM  x: clip_a + clip_b * 256 (0..63 each), y: normalized phase [0, 1),
//                    z: playback speed multiplier, w: cross-fade weight [0, 1] from clip_a to clip_b
//
// Multi-surface meshes:
//   Each surface receives its own ShaderMaterial with `vat_vertex_offset` set to that surface's starting
//   vertex in the VAT texture, because VERTEX_ID resets to 0 per surface.
//
// Normals under non-uniform instance scale and rotation:
//   Each instance may vary in height scale (1, h, 1) while the MultiMeshInstance3D node has unit scale, so
//   Godot's MODEL_NORMAL_MATRIX can omit the per-instance inverse-transpose. Computing world_n with
//   transpose(inverse(mat3(MODEL_MATRIX))) and pre-multiplying by inverse(MODEL_NORMAL_MATRIX) makes Godot's
//   post-vertex MODELVIEW_NORMAL_MATRIX produce the exact geometric normal whether or not non-uniform flags are set.
//
// Motion vectors (left to the engine):
//   We keep Godot's built-in vertex transform (no skip_vertex_transform), so the engine velocity pass generates
//   exact motion vectors for camera motion and rigid instance transforms whenever previous-frame instance history
//   is tracked. Intra-frame VAT limb motion has no PREV_VERTEX output in Godot spatial shaders and inherits the
//   rigid-body velocity (minor at crowd distances; close-up agents hand over to full Skeleton3D actors).
render_mode depth_draw_opaque, diffuse_burley, specular_schlick_ggx;

const int VAT_MAX_CLIPS = 64;

uniform sampler2D vat_positions : filter_nearest, repeat_disable;
uniform sampler2D vat_normals : filter_nearest, repeat_disable;
uniform int vat_width = 1;
uniform int vat_rows_per_frame = 1;
uniform int vat_vertex_offset = 0;
/** Clip table: x start_frame, y frame_count, z loop (1 or 0), w duration in seconds. */
uniform int vat_clip_count = 1;
uniform vec4 vat_clips[VAT_MAX_CLIPS];
/** Seconds offset from INSTANCE_CUSTOM.y (0 when synced directly, or (alpha - 1) * fixed_dt when interpolating). */
uniform float vat_elapsed = 0.0;
/** When true, advances phase from engine TIME directly for standalone GPU-only playback. */
uniform bool vat_use_time = false;

uniform sampler2D albedo_texture : source_color, hint_default_white, filter_linear_mipmap_anisotropic;
uniform vec4 albedo_tint : source_color = vec4(1.0);
/** Share of per-instance MultiMesh COLOR tint applied to this surface (1.0 clothes, lower for skin/hair). */
uniform float tint_strength : hint_range(0.0, 1.0) = 1.0;
uniform float roughness : hint_range(0.0, 1.0) = 0.78;
uniform float metallic : hint_range(0.0, 1.0) = 0.0;
uniform float specular : hint_range(0.0, 1.0) = 0.35;
uniform sampler2D normal_texture : hint_normal, filter_linear_mipmap_anisotropic;
uniform float normal_scale : hint_range(-16.0, 16.0) = 1.0;
uniform bool use_normal_map = false;

varying flat vec3 v_tint;

void vat_fetch(int vid, int frame, out vec3 pos, out vec3 nrm) {
	int w = max(vat_width, 1);
	ivec2 uv = ivec2(vid % w, frame * max(vat_rows_per_frame, 1) + vid / w);
	pos = texelFetch(vat_positions, uv, 0).xyz;
	nrm = texelFetch(vat_normals, uv, 0).xyz;
}

void vat_sample(int vid, int clip_idx, float phase, float dt, float speed, out vec3 pos, out vec3 nrm) {
	vec4 meta = vat_clips[clamp(clip_idx, 0, max(vat_clip_count - 1, 0))];
	int start = int(meta.x + 0.5);
	int count = max(int(meta.y + 0.5), 1);
	bool loops = meta.z > 0.5;
	float p = phase + (meta.w > 1e-6 ? (dt * speed / meta.w) : 0.0);
	int f0 = 0;
	int f1 = 0;
	float frac = 0.0;
	if (count > 1) {
		float scaled = loops ? fract(p) * float(count) : clamp(p, 0.0, 1.0) * float(count - 1);
		f0 = loops ? int(floor(scaled)) % count : min(int(floor(scaled)), count - 1);
		f1 = loops ? (f0 + 1) % count : min(f0 + 1, count - 1);
		frac = fract(scaled);
	}
	vec3 p0, n0;
	vat_fetch(vid, start + f0, p0, n0);
	if (f0 == f1 || frac <= 0.0) {
		pos = p0;
		nrm = n0;
	} else {
		vec3 p1, n1;
		vat_fetch(vid, start + f1, p1, n1);
		pos = mix(p0, p1, frac);
		vec3 bn = mix(n0, n1, frac);
		float nl = length(bn);
		nrm = nl > 1e-5 ? bn / nl : n0;
	}
}

void vertex() {
	v_tint = COLOR.rgb;
	int vid = VERTEX_ID + vat_vertex_offset;
	int packed = int(floor(INSTANCE_CUSTOM.x + 0.5));
	int clip_a = packed % 256;
	int clip_b = packed / 256;
	float blend = clamp(INSTANCE_CUSTOM.w, 0.0, 1.0);
	float dt = vat_use_time ? TIME : vat_elapsed;
	vec3 pos, nrm;
	if (blend <= 0.0001) {
		vat_sample(vid, clip_a, INSTANCE_CUSTOM.y, dt, INSTANCE_CUSTOM.z, pos, nrm);
	} else if (blend >= 0.9999) {
		vat_sample(vid, clip_b, INSTANCE_CUSTOM.y, dt, INSTANCE_CUSTOM.z, pos, nrm);
	} else {
		vec3 pa, na, pb, nb;
		vat_sample(vid, clip_a, INSTANCE_CUSTOM.y, dt, INSTANCE_CUSTOM.z, pa, na);
		vat_sample(vid, clip_b, INSTANCE_CUSTOM.y, dt, INSTANCE_CUSTOM.z, pb, nb);
		pos = mix(pa, pb, blend);
		vec3 bn = mix(na, nb, blend);
		float nl = length(bn);
		nrm = nl > 1e-5 ? bn / nl : na;
	}
	VERTEX = pos;
	mat3 m = mat3(MODEL_MATRIX);
	if (abs(determinant(m)) > 1e-6 && abs(determinant(MODEL_NORMAL_MATRIX)) > 1e-6) {
		vec3 compensated = inverse(MODEL_NORMAL_MATRIX) * (transpose(inverse(m)) * nrm);
		float cl = length(compensated);
		NORMAL = cl > 1e-5 ? compensated / cl : nrm;
	} else {
		NORMAL = nrm;
	}
}

void fragment() {
	ALBEDO = texture(albedo_texture, UV).rgb * albedo_tint.rgb * mix(vec3(1.0), v_tint, tint_strength);
	ROUGHNESS = roughness;
	METALLIC = metallic;
	SPECULAR = specular;
	if (use_normal_map) {
		NORMAL_MAP = texture(normal_texture, UV).xyz;
		NORMAL_MAP_DEPTH = normal_scale;
	}
}
