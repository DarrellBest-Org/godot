shader_type particles;
render_mode disable_velocity;
// Where the drops of AaaRain land. Each splash waits at the bottom of the height map, below everything, and reads there
// how far up the way the rain comes from the first surface is.

uniform vec3 middle; // of what is drawn
uniform float side = 16.0; // of the square of ground that gets splashes, metres
uniform float clock; // in splashes: one lasts from one whole number to the next
uniform float step_clock; // what the last frame added
uniform float amount : hint_range(0.0, 1.0) = 1.0;
uniform vec3 floor_at; // on the bottom of the height map
uniform vec3 up_rain = vec3(0.0, 1.0, 0.0); // the way the rain comes from
uniform vec3 test_offset;
uniform bool aimed; // the height map is a new one: what splashes were told of is not where they asked

float pick(uint number, uint salt) {
	uint h = number * 1597334677u ^ salt * 3812015801u;
	h = (h ^ (h >> 15u)) * 2246822519u;
	h = (h ^ (h >> 13u)) * 3266489917u;
	return float((h ^ (h >> 16u)) >> 8u) / 16777216.0;
}

void process() {
	float age = clock + pick(NUMBER, 1u);
	uint turn = uint(age);
	age -= float(turn);
	// It is new each time, also in where it lands.
	uint self = NUMBER * 1024u + turn % 1024u;
	vec2 at = (fract(vec2(pick(self, 2u), pick(self, 3u)) - middle.xz / side) - 0.5) * side;
	vec2 rim = abs(at) / (0.5 * side);
	float shown = 1.0 - smoothstep(0.7, 1.0, max(rim.x, rim.y));
	shown *= step(pick(NUMBER, 4u), amount);
	// The answer is of the place of the frame before: a new splash has to wait for its own. None on walls.
	bool fresh = age <= step_clock * 1.01;
	bool lands = COLLIDED && abs(COLLISION_NORMAL.y) >= 0.6;
	vec3 below = middle + vec3(at.x, 0.0, at.y);
	below -= up_rain * dot(below - floor_at, up_rain);
	if (!aimed) {
		float rise = COLLIDED ? COLLISION_DEPTH / COLLISION_NORMAL.y : 0.0;
		USERDATA1 = vec4(below + up_rain * rise, lands ? 1.0 : 0.0);
	}
	shown *= fresh ? 0.0 : USERDATA1.w;
	TRANSFORM = mat4(vec4(USERDATA1.xyz - below, 0.0), vec4(0.0, 1.0, 0.0, 0.0), vec4(0.0, 0.0, 1.0, 0.0), vec4(below + test_offset, 1.0));
	CUSTOM = vec4(shown, age, pick(self, 5u), pick(self, 6u));
}
