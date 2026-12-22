// Loose paper from litter_field.gd: office sheets, newspaper, scraps. INSTANCE_CUSTOM: rgb = the paper's colour (sRGB),
// a = the piece's random, which picks its print, stains and tears. Vertex colour r: layer of `print` + 1 over 16, or 0.
shader_type spatial;
render_mode cull_disabled;

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

uniform sampler2DArray print : filter_linear_mipmap_anisotropic, repeat_disable;
// How much light comes through a sheet from behind.
uniform float translucency : hint_range(0.0, 1.0) = 0.35;
// Share of the loose sheets with a piece torn off.
uniform float torn : hint_range(0.0, 1.0) = 0.45;
// Scraps carry no print and are not torn again.
uniform bool scraps = false;

varying vec3 world_pos;
varying vec3 world_normal;
varying float above;
varying flat vec4 piece;

void vertex() {
	piece = INSTANCE_CUSTOM;
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
	above = VERTEX.y;  // every mesh stands on Y = 0
}

void fragment() {
	float random = piece.a;
	float dice = fract(random * 57.31);
	bool news = COLOR.r > 0.03;
	vec2 size = news ? vec2(0.58, 0.40) : vec2(0.21, 0.297);
	vec2 sheet = UV * size;  // meters on the sheet
	vec3 grain_at = vec3(sheet, random * 31.0);
	float grain = scraps ? 0.0 : fbm(grain_at * 95.0) - 0.47;

	// Torn: gone past a ragged line across a corner or an end.
	float fibre_rim = 0.0;
	if (!scraps && !news && dice < torn) {
		float turn = random * 211.0;
		vec2 way = vec2(cos(turn), sin(turn));
		float line = dot(sheet - size * 0.5, way) - mix(0.02, 0.10, fract(random * 19.7));
		line += 0.05 * (n3(vec3(sheet * 22.0, random * 9.0)) - 0.5) + 0.006 * grain;
		if (line > 0.0) {
			discard;
		}
		fibre_rim = smoothstep(-0.0025, -0.0008, line);
	}

	vec3 paper = to_linear(piece.rgb);
	float broad = fbm(grain_at * vec3(14.0, 14.0, 1.0) + 3.0);
	float fine = fbm(grain_at * vec3(130.0, 130.0, 1.0));
	vec3 albedo = paper * (0.94 + 0.12 * fine);

	if (!scraps) {
		float layer = news ? floor(COLOR.r * 16.0 + 0.5) - 1.0 : 2.0 + step(0.6, fract(random * 7.77));
		bool blank = !news && fract(random * 3.33) < 0.45;
		vec2 at = UV;
		if (!FRONT_FACING) {
			at.x = 1.0 - at.x;
			layer = news ? 1.0 - layer : layer;
			blank = blank || !news;
		}
		float ink = blank ? 1.0 : texture(print, vec3(at, layer)).r;
		// The other side shows through thin newsprint.
		float ghost = news ? texture(print, vec3(1.0 - at.x, at.y, 1.0 - layer), 1.5).r : 1.0;
		albedo *= mix(1.0, ink, mix(0.92, 0.8, broad)) * mix(1.0, ghost, 0.12);
	}
	// Old paper yellows from its edges in.
	vec2 rim = min(UV, 1.0 - UV) * size;
	float edge = scraps ? 0.4 : smoothstep(0.05, 0.0, min(rim.x, rim.y) + 0.05 * (broad - 0.4));
	albedo *= mix(vec3(1.0), vec3(0.86, 0.72, 0.5), edge * 0.55 * fract(random * 11.0 + 0.2));
	// Water stains: pale brown inside, a darker line where each one dried.
	float pool = fbm(grain_at * vec3(9.0, 9.0, 1.0) + 40.0) + 0.12 * (fract(random * 23.0) - 0.5);
	float stained = smoothstep(0.50, 0.53, pool);
	float tide = smoothstep(0.03, 0.0, abs(pool - 0.515));
	albedo *= mix(vec3(1.0), vec3(0.82, 0.71, 0.54), 0.6 * stained * soiling);
	albedo *= mix(vec3(1.0), vec3(0.66, 0.5, 0.33), 0.55 * tide * soiling);
	// Dirt: trodden in where the sheet touches the floor and on whatever stands proud, in blotches; grit in between.
	float tread = smoothstep(0.50, 0.62, fbm(world_pos * 16.0 + random * 5.0) + 0.16 * (fine - 0.47) + 0.06 * smoothstep(0.012, 0.0, above));
	float grit = smoothstep(0.60, 0.72, fine) * smoothstep(0.35, 0.6, broad);
	float dirt = soiling * clamp(tread * (0.35 + 0.65 * fract(random * 5.7)) + 0.6 * grit, 0.0, 0.75);
	albedo = mix(albedo, soil_color * (0.55 + 0.5 * fine), dirt);
	albedo *= 1.0 - grime * fract(random * 13.3) * (0.6 + 0.4 * broad);
	albedo = mix(albedo, paper * 1.05, fibre_rim * 0.8);

	float rough = 0.92;
	float through = translucency;
	float water = 0.0;
	if (wetness > 0.0) {
		// Soaked paper lets light in instead of throwing it back: greyer, darker, the floor's dirt showing through.
		float damp = wetness * smoothstep(0.15, 0.5, broad + 0.6 * wetness);
		albedo = mix(albedo, albedo * mix(vec3(1.0), soil_color * 1.4 + 0.12, 0.75), damp);
		water = damp * smoothstep(0.42, 0.62, broad + 0.25 * fine) * smoothstep(0.6, 0.95, abs(world_normal.y));
		rough = mix(mix(rough, 0.55, damp), 0.14, water * 0.8);
		through *= 1.0 - 0.5 * damp;
	}
	// Small creases between the big ones, and the tooth of the surface.
	float creases = 1.0 - abs(2.0 * n3(grain_at * vec3(26.0, 26.0, 1.0) + 9.0) - 1.0);
	float height = 0.0007 * creases * creases * creases + 0.00012 * fine;
	NORMAL = bump(VERTEX, NORMAL, height * (1.0 - 0.7 * water));
	ALBEDO = albedo;
	ROUGHNESS = rough;
	SPECULAR = mix(0.3, 0.5, water);
	BACKLIGHT = albedo * through;
	// Under a sheet that stands off the floor it is dark.
	vec3 wn = normalize(world_normal) * (FRONT_FACING ? 1.0 : -1.0);
	AO = 1.0 - 0.55 * smoothstep(0.2, -0.6, wn.y) * smoothstep(0.05, 0.0, above) - 0.25 * smoothstep(0.004, 0.0, above) * step(0.0005, fwidth(above));
	AO_LIGHT_AFFECT = 0.35;
}
