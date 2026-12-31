#[compute]
#version 450
// Depth of field, pass 9: what a near object hides, for the composite to show through its blurred rim. It was never
// drawn, so the nearest visible cell's colour stands in, blurred already if it is behind the focus.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D flood;
layout(set = 0, binding = 1) uniform sampler2D focus_layer;
layout(set = 0, binding = 2) uniform sampler2D far_layer;
layout(set = 0, binding = 3) uniform sampler2D far_blur;
layout(set = 0, binding = 4) uniform sampler2D near_blur;
layout(set = 0, binding = 5) uniform sampler2D near_layer;
layout(set = 0, binding = 6) uniform sampler2D radii;
layout(rgba16f, set = 0, binding = 7) uniform restrict writeonly image2D near_fill; // colour, 1 where valid

layout(push_constant, std430) uniform Params {
	ivec2 size;
	ivec2 pad;
} params;

const float SHARP = 0.25; // as in dof_gather
const float PI = 3.14159265;

// The share of the lens that sees past a straight edge from `depth` blur radii inside it: a disc's segment.
float seen_past(float depth) {
	float x = min(depth, 1.0);
	return (acos(x) - x * sqrt(1.0 - x * x)) / PI;
}

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(cell, params.size))) {
		return;
	}
	vec4 fill = vec4(0.0);
	if (texelFetch(near_layer, cell, 0).a > 0.0) {
		vec4 near = texelFetch(near_blur, cell, 0);
		vec4 itself = near.a > 0.0 ? vec4(near.rgb / near.a, 1.0) : vec4(0.0);
		vec4 nearest = texelFetch(flood, cell, 0);
		vec4 radius = texelFetch(radii, cell, 0);
		float own = max(radius.y / max(radius.w, 1e-7), SHARP);
		// The gathered opacity of a rim is a little low, and what it lacks must not all show what is behind. An object
		// wider than its blur is seen past at two edges at most (a thin bar's), one no wider than that all round.
		float share = seen_past(max(length(nearest.xy) - 0.5, 0.0) / own);
		float most = share * max(4.0, 2.0 / max(1.0 - near.a, 1e-4));
		float known = nearest.z > 0.0 ? min(most, 1.0) : 0.0;
		fill = itself;
		if (known > 0.0) {
			ivec2 at = cell + ivec2(nearest.xy);
			vec4 focus = texelFetch(focus_layer, at, 0);
			float behind = texelFetch(far_layer, at, 0).a;
			vec4 found = vec4((focus.rgb + texelFetch(far_blur, at, 0).rgb * behind) / (focus.a + behind), 1.0);
			fill = itself.a > 0.0 ? mix(itself, found, known) : found;
		}
	}
	imageStore(near_fill, cell, fill);
}
