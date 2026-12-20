#[compute]
#version 450
// Sun shafts, pass 3: add the blurred shafts to the scene as light, before tonemapping, and a lens starburst
// on the sun when it is in view. The starburst is gated by how much open sky the depth buffer shows around
// the sun, so a column or a mullion in front of it dims or hides it.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict image2D scene_color;
layout(set = 0, binding = 1) uniform sampler2D shafts;
layout(set = 0, binding = 2) uniform sampler2D scene_depth;

layout(push_constant, std430) uniform Params {
	vec4 tint;
	vec2 size;
	float intensity;
	float aspect;
	vec2 sun_uv;
	float starburst;
	float sun_radius;
} params;

const float TAU = 6.28318530718;

float sun_visibility() {
	float open = 0.0;
	for (int i = 0; i < 16; i++) {
		float angle = float(i) * TAU / 16.0;
		float ring = (i % 2 == 0) ? 0.5 : 1.0;
		vec2 offset = vec2(cos(angle) / params.aspect, sin(angle)) * params.sun_radius * ring;
		vec2 uv = params.sun_uv + offset;
		if (all(greaterThanEqual(uv, vec2(0.0))) && all(lessThanEqual(uv, vec2(1.0)))) {
			open += textureLod(scene_depth, uv, 0.0).r <= 0.0 ? 1.0 : 0.0;
		}
	}
	return open / 16.0;
}

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= int(params.size.x) || cell.y >= int(params.size.y)) {
		return;
	}
	vec2 uv = (vec2(cell) + 0.5) / params.size;
	vec4 color = imageLoad(scene_color, cell);
	color.rgb += textureLod(shafts, uv, 0.0).rgb * params.tint.rgb * params.intensity;

	if (params.starburst > 0.0) {
		vec2 d = (uv - params.sun_uv) * vec2(params.aspect, 1.0);
		float r = length(d);
		float visible = sun_visibility();
		visible *= visible;
		if (visible > 0.0 && r < 0.6) {
			float theta = atan(d.y, d.x);
			// Six long spikes (a six-bladed iris) and six faint short ones between them.
			float spikes = pow(abs(cos(theta * 3.0)), 180.0) + 0.35 * pow(abs(cos(theta * 3.0 + 1.5708)), 120.0);
			float reach = exp(-r * 14.0);
			float core = exp(-r * r * 2500.0) * 2.0 + exp(-r * 40.0) * 0.25;
			color.rgb += params.tint.rgb * params.starburst * visible * (spikes * reach + core);
		}
	}
	imageStore(scene_color, cell, color);
}
