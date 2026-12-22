// Haze for a transparent material at its own distance. Without it, glass, water or smoke gets the haze of whatever
// stands behind it, for the haze is laid over the finished frame by depth. In a spatial shader of the default blend mode:
//
//     #include "res://addons/aaa_sky/haze_material.gdshaderinc"
//     void fragment() {
//         ...
//         FOG = aaa_haze(VERTEX, SCREEN_UV, INV_PROJECTION_MATRIX);
//     }
//
// and once in the game: sky.haze.feed(material).
//
// The haze of the surface behind will come on top of this one, so this takes it back out: what is laid on is
// colour * kept + added at the depth behind, and for a colour S at our own depth we want S * kept_here + added_here.
// Hence the odd fog, whose share may be below 0. It uses the frame before's volume.

uniform sampler3D aaa_haze_added : filter_linear, repeat_disable;
uniform sampler3D aaa_haze_kept : filter_linear, repeat_disable;
uniform bool aaa_haze_fed = false;
uniform sampler2D aaa_haze_depth : hint_depth_texture, filter_nearest, repeat_disable;

vec3 aaa_haze_cell(vec2 screen_uv, float away, float range) {
	vec3 grid = vec3(textureSize(aaa_haze_added, 0));
	// As in haze_apply.glsl: the last slice is the sky's.
	return (vec3(screen_uv, sqrt(clamp(away / range, 0.0, 1.0))) * (grid - vec3(1.0, 1.0, 2.0)) + 0.5) / grid;
}

vec4 aaa_haze(vec3 vertex, vec2 screen_uv, mat4 inv_projection) {
	if (!aaa_haze_fed) {
		return vec4(0.0);
	}
	float range = textureLod(aaa_haze_added, vec3(0.5), 0.0).a / max(textureLod(aaa_haze_kept, vec3(0.5), 0.0).a, 1e-7);
	vec3 here = aaa_haze_cell(screen_uv, length(vertex), range);
	vec3 added = textureLod(aaa_haze_added, here, 0.0).rgb;
	float kept = dot(textureLod(aaa_haze_kept, here, 0.0).rgb, vec3(0.2126, 0.7152, 0.0722));
	float depth = textureLod(aaa_haze_depth, screen_uv, 0.0).r;
	if (depth > 0.0) { // the sky gets none
		vec4 behind = inv_projection * vec4(screen_uv * 2.0 - 1.0, depth, 1.0);
		vec3 there = aaa_haze_cell(screen_uv, length(behind.xyz / behind.w), range);
		float kept_there = max(dot(textureLod(aaa_haze_kept, there, 0.0).rgb, vec3(0.2126, 0.7152, 0.0722)), 1e-4);
		added = (added - textureLod(aaa_haze_added, there, 0.0).rgb) / kept_there;
		kept /= kept_there;
	}
	float share = 1.0 - kept;
	share = abs(share) < 1e-3 ? 1e-3 : share;
	return vec4(added / share, share);
}
