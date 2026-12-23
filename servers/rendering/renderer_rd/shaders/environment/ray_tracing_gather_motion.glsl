#[vertex]

#version 450

#VERSION_DEFINES

// How far each visible surface that moved went since the previous frame, for the history of the final gather
// (MODE_TEMPORAL in ray_tracing_gather.glsl). Draws only what moved, at the gather's resolution.

layout(push_constant, std430) uniform PushConstant {
	vec4 to_view[3]; // Rows. From the vertices as they are stored.
	vec4 to_prev_view[3]; // The same for the previous frame, camera and all.
}
push_constant;

layout(set = 0, binding = 0, std140) uniform Params {
	mat4 projection; // See FinalGather::get_gather_projection.
}
params;

layout(location = 0) in vec3 vertex_attrib;
layout(location = 12) in vec3 previous_vertex_attrib;

layout(location = 0) out vec3 view_pos_interp;
layout(location = 1) out vec3 motion_interp;

vec3 transform(vec4 p_rows[3], vec3 p_vertex) {
	vec4 v = vec4(p_vertex, 1.0);
	return vec3(dot(p_rows[0], v), dot(p_rows[1], v), dot(p_rows[2], v));
}

void main() {
	view_pos_interp = transform(push_constant.to_view, vertex_attrib);
	motion_interp = transform(push_constant.to_prev_view, previous_vertex_attrib) - view_pos_interp;
	gl_Position = params.projection * vec4(view_pos_interp, 1.0);
}

#[fragment]

#version 450

#VERSION_DEFINES

layout(location = 0) in vec3 view_pos_interp;
layout(location = 1) in vec3 motion_interp;

// From the position in this frame's view space to that in the previous one's, and the depth it belongs to: something that did
// not move may be in front.
layout(location = 0) out vec4 motion;

void main() {
	motion = vec4(motion_interp, -view_pos_interp.z);
}
