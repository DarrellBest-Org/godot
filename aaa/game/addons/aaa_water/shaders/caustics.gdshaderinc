// Caustics for any opaque shader: the sun's direct light under an AaaWaterSurface, focused by its waves. It is light,
// not a decal: multiply the directional light's contribution in light() by the value, and the sun's shadow, N.L and
// the surface's own colour all apply as usual.
//
//     varying vec3 world_pos;                      // set in vertex()
//     varying float sun_focus;
//     void fragment() { sun_focus = caustics_focus(world_pos); ... }
//     void light() {
//         float focus = LIGHT_IS_DIRECTIONAL ? sun_focus : 1.0;
//         DIFFUSE_LIGHT += max(dot(NORMAL, LIGHT), 0.0) * ATTENUATION * LIGHT_COLOR / PI * focus;
//     }
//
// The mean over a level floor is the share of sunlight that enters the water (0.98 with a high sun). Absorption is
// not applied here: the water surface shader does the whole light path, down and back up. The node sets every uniform
// on the materials in its `caustic_receivers`; without a node the function returns 1.

const int CAUSTIC_LAYERS = 8;

uniform sampler2D caustics_map : hint_default_white, filter_linear, repeat_disable;
uniform mat4 caustics_from_world;                  // world to the water's frame (surface at y = 0)
uniform vec4 caustics_field = vec4(1.0);           // xy metres covered by a layer, zw half the water's size
uniform float caustics_depths[CAUSTIC_LAYERS];     // each layer's depth, increasing
uniform int caustics_layers = 0;
uniform vec3 caustics_sun = vec3(0.0, -1.0, 0.0);  // sunlight's direction under still water, in the water's frame
uniform float caustics_strength = 0.0;             // 1 physical, 0 even light (the sun still loses `entering`)
uniform float caustics_entering = 1.0;             // share of sunlight that enters (1 - Fresnel)
uniform float caustics_blur = 0.003;               // metres of blur per metre of depth: sun disc and unresolved ripples
uniform float caustics_turbidity = 0.0;            // scattering per metre: scattered light no longer focuses

float caustics_layer(vec2 uv, int layer) {
	float layers = float(caustics_layers);
	// Half a texel clear of the neighbouring layers.
	float edge = 0.5 / float(textureSize(caustics_map, 0).y);
	float v = clamp((uv.y + float(layer)) / layers, float(layer) / layers + edge, float(layer + 1) / layers - edge);
	return textureLod(caustics_map, vec2(uv.x, v), 0.0).r;
}

float caustics_soft(vec2 uv, vec2 radius, int layer) {
	float sum = 0.28 * caustics_layer(uv, layer);
	for (int i = 0; i < 6; i++) {
		float turn = 1.0472 * float(i) + 0.4;
		sum += 0.12 * caustics_layer(uv + radius * vec2(cos(turn), sin(turn)), layer);
	}
	return sum;
}

float caustics_focus(vec3 world_pos) {
	if (caustics_layers < 1) {
		return 1.0;
	}
	vec3 p = (caustics_from_world * vec4(world_pos, 1.0)).xyz;
	float depth = -p.y;
	// Where this point's sunlight entered the water.
	vec2 entry = p.xz - caustics_sun.xz / -caustics_sun.y * depth;
	vec2 inside = caustics_field.zw - abs(entry);
	if (depth <= 0.0 || min(inside.x, inside.y) < -0.1 || any(greaterThan(abs(p.xz), caustics_field.zw + 0.3))) {
		return 1.0;
	}
	vec2 uv = entry / caustics_field.xy + 0.5;
	vec2 radius = vec2(max(caustics_blur * depth, 0.004)) / caustics_field.xy;
	float focus;
	if (depth <= caustics_depths[0]) {
		focus = mix(1.0, caustics_soft(uv, radius, 0), depth / caustics_depths[0]);
	} else {
		int layer = 0;
		while (layer < caustics_layers - 1 && caustics_depths[layer + 1] < depth) {
			layer++;
		}
		focus = caustics_soft(uv, radius, layer);
		if (layer < caustics_layers - 1) {
			float t = (depth - caustics_depths[layer]) / (caustics_depths[layer + 1] - caustics_depths[layer]);
			if (t > 0.01) {
				focus = mix(focus, caustics_soft(uv, radius, layer + 1), t);
			}
		}
	}
	float unscattered = exp(-caustics_turbidity * depth / -caustics_sun.y);
	return caustics_entering * mix(1.0, focus, caustics_strength * unscattered);
}

// Metres of water over this point; 0 when it is dry.
float caustics_depth(vec3 world_pos) {
	if (caustics_layers < 1) {
		return 0.0;
	}
	vec3 p = (caustics_from_world * vec4(world_pos, 1.0)).xyz;
	return any(greaterThan(abs(p.xz), caustics_field.zw + 0.3)) ? 0.0 : max(-p.y, 0.0);
}

// How wet a wall is just above the water: 1 at the surface, fading out over `height` metres with a ragged edge.
float caustics_wet_band(vec3 world_pos, float height) {
	if (caustics_layers < 1) {
		return 0.0;
	}
	vec3 p = (caustics_from_world * vec4(world_pos, 1.0)).xyz;
	if (any(greaterThan(abs(p.xz), caustics_field.zw + 0.3))) {
		return 0.0;
	}
	vec2 along = vec2(p.x + p.z, p.x - p.z);
	float ragged = 0.6 + 0.4 * sin(along.x * 9.0 + 1.7 * sin(along.y * 4.0)) * sin(along.y * 13.0 + 2.0 * sin(along.x * 5.0));
	return smoothstep(height * ragged, height * ragged * 0.55, p.y);
}
