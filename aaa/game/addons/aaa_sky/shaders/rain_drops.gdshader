shader_type particles;
render_mode disable_velocity;
// Where each drop of AaaRain is. Drops hang in a box that repeats through the world, and the box falls: so a drop stays
// where it is when the camera moves, and one that leaves on one side comes in on the other, where it is faded out.

const int SPEEDS = 8;

uniform vec3 middle; // of what is drawn: ahead of the camera
uniform vec3 near_middle;
uniform vec3 box; // of the drops far off; the near ones have a box NEAR times the size
uniform vec3 far_shift[SPEEDS]; // how far each size of drop has come, less the box's middle, within its box
uniform vec3 near_shift[SPEEDS];
uniform vec3 streaks[SPEEDS]; // seen from the camera while the shutter is open, metres
uniform float widths[SPEEDS]; // metres
uniform float amount : hint_range(0.0, 1.0) = 1.0; // the share of the drops that fall
uniform vec3 test_offset; // rain.gd, _roof_offset()
uniform bool aimed; // the height map is a new one: what drops were told of is not where they asked

const float NEAR = 0.3;

float pick(uint number, uint salt) {
	uint h = number * 1597334677u ^ salt * 3812015801u;
	h = (h ^ (h >> 15u)) * 2246822519u;
	h = (h ^ (h >> 13u)) * 3266489917u;
	return float((h ^ (h >> 16u)) >> 8u) / 16777216.0;
}

void process() {
	int speed = int(NUMBER % uint(SPEEDS));
	bool near = (NUMBER / uint(SPEEDS)) % 6u == 0u;
	vec3 size = near ? box * NEAR : box;
	vec3 at = (fract(vec3(pick(NUMBER, 1u), pick(NUMBER, 2u), pick(NUMBER, 3u)) + (near ? near_shift[speed] : far_shift[speed])) - 0.5) * size;
	vec3 rim = abs(at) / (0.5 * size);
	float shown = 1.0 - smoothstep(0.75, 1.0, max(max(rim.x, rim.z), rim.y));
	shown *= smoothstep(0.0, 0.05, amount - pick(NUMBER, 4u) * 0.95);
	// COLLIDED tells of where the drop was the frame before.
	if (!aimed) {
		USERDATA1.x = COLLIDED ? 0.0 : 1.0;
	}
	shown *= USERDATA1.x;
	TRANSFORM = mat4(vec4(streaks[speed], 0.0), vec4(0.0, 1.0, 0.0, 0.0), vec4(0.0, 0.0, 1.0, 0.0), vec4((near ? near_middle : middle) + at + test_offset, 1.0));
	CUSTOM = vec4(shown, widths[speed], 0.0, 0.0);
}
