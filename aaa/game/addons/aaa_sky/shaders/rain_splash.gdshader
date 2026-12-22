shader_type spatial;
render_mode blend_mix, depth_draw_never, cull_disabled, skip_vertex_transform, specular_disabled;
// A drop that lands: a little water that stands up, and droplets that fly out of it and fall back.

uniform float strength = 1.0;
uniform float seconds = 0.22; // a splash lasts
uniform float shutter = 0.0167; // seconds
uniform vec3 test_offset;

varying float cover;
varying float unit; // metres from the middle of the quad to its side
varying float pixel;
varying flat vec3 self; // age, two random numbers

void vertex() {
	vec3 foot = MODEL_MATRIX[3].xyz - test_offset + MODEL_MATRIX[0].xyz;
	vec3 look = foot - INV_VIEW_MATRIX[3].xyz;
	float away = length(look);
	pixel = 2.0 * away / (abs(PROJECTION_MATRIX[1][1]) * VIEWPORT_SIZE.y);
	self = INSTANCE_CUSTOM.yzw;
	unit = mix(0.05, 0.13, self.y * self.y) + pixel;
	vec3 side = normalize(vec3(-look.z, 0.0, look.x) + vec3(1e-6, 0.0, 0.0));
	vec3 at = foot + side * VERTEX.x * 2.0 * unit + vec3(0.0, (VERTEX.y + 0.4) * 2.0 * unit, 0.0);
	VERTEX = (VIEW_MATRIX * vec4(at, 1.0)).xyz;
	cover = strength * INSTANCE_CUSTOM.x * smoothstep(0.4, 1.2, away);
	if (cover < 0.001) {
		VERTEX = vec3(0.0, 0.0, 1.0);
	}
}

float drop_cover(vec2 uv) {
	vec2 at = vec2(uv.x * 2.0 - 1.0, 1.8 - 2.0 * uv.y) * unit;
	float age = self.x * seconds;
	float before = max(age - shutter, 0.0);
	float reach = unit - pixel;
	float sum = 0.0;
	// Thin things are drawn a pixel wide and that much fainter.
	for (int i = 0; i < 6; i++) {
		vec2 dice = fract(self.yz * vec2(37.0, 91.0) * float(i + 1) + vec2(0.31, 0.77) * float(i));
		vec2 thrown = vec2((dice.x * 2.0 - 1.0) * 8.0, 4.0 + 10.0 * dice.y) * reach;
		vec2 now = thrown * age - vec2(0.0, 4.9 * age * age);
		vec2 way = thrown * before - vec2(0.0, 4.9 * before * before) - now;
		// The droplet's path while the shutter is open.
		vec2 off = at - now - way * clamp(dot(at - now, way) / max(dot(way, way), 1e-9), 0.0, 1.0);
		float real = 0.0010 + 0.0012 * dice.y;
		float drawn = max(real, 0.6 * pixel);
		sum += exp(-dot(off, off) / (drawn * drawn)) * real / drawn * min(3.0 * real / length(way) + 0.25, 1.0) * step(0.0, now.y);
	}
	// Where the drop hit, water stands up for the first third.
	float open = self.x * 3.0;
	if (open < 1.0) {
		vec2 crown = vec2(reach * 0.10 * (1.0 + open), reach * 0.25 * open) + 0.6 * pixel;
		vec2 off = at / crown;
		sum += exp(-dot(off, off)) * (1.0 - open) * 0.8 * (reach / unit) * (reach / unit);
	}
	return clamp(sum * cover, 0.0, 1.0);
}

#include "rain_light.gdshaderinc"
