// Clods and chips in a drift bank. Per instance custom data: x kind (0 clod of the soil, 1 chip), y a random, z the
// soil's height there. Per instance colour: the chip's.
shader_type spatial;

#include "drift_common.gdshaderinc"

varying vec3 world_pos;
varying vec3 local_pos;
varying flat vec4 piece;
varying flat vec3 finish;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	local_pos = VERTEX;
	piece = INSTANCE_CUSTOM;
	// Instance colours reach the shader as they were picked (sRGB).
	finish = mix(COLOR.rgb / 12.92, pow((COLOR.rgb + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), COLOR.rgb));
}

void fragment() {
	vec2 p = world_pos.xz + world_pos.y * vec2(0.7, 0.4) + piece.y * 7.0;
	float fine = drift_noise(p * 160.0);
	float broad = drift_noise(p * 35.0);
	vec3 soil = mix(grit_color, dry_color, smoothstep(0.02, 0.1, piece.z) * 0.7) * (0.7 + 1.1 * piece.y);
	soil *= 0.65 + 0.7 * mix(broad, fine, 0.5);
	vec3 albedo = soil;
	float rough = 0.95;
	if (piece.x > 0.5) {
		// Dirt clings in patches and creeps up from below.
		float dirty = smoothstep(0.3, 0.75, broad + 0.35 * piece.y - local_pos.y * 0.3);
		albedo = mix(finish * (0.55 + 0.35 * fine), soil, 0.25 + 0.65 * dirty);
		rough = mix(0.7, 0.95, dirty);
	}
	ALBEDO = albedo * mix(1.0, 0.4, wetness);
	ROUGHNESS = mix(rough, 0.65, wetness);
	SPECULAR = 0.25;
	// The sunken side sits in the soil's shadow.
	AO = smoothstep(-0.5, 0.3, local_pos.y) * 0.6 + 0.4;
	AO_LIGHT_AFFECT = 0.5;
}
