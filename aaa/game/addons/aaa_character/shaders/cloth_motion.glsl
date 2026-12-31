#[versions]

skin = "#define SKIN";
block = "#define BLOCKS";
near = "#define NEAR";
start = "#define START";
begin = "#define BEGIN";
there = "#define RELAX\n#define FROM places\n#define TO others";
back = "#define RELAX\n#define FROM others\n#define TO places";
end = "#define END";
over = "#define ORDER\n#define FROM places";
clear = "#define CLEAR\n#define SEARCH";
clear_again = "#define CLEAR";
taut = "#define TAUT\n#define FROM places\n#define TO others";
taut_back = "#define TAUT\n#define FROM others\n#define TO places";
show = "#define SHOW";

#[compute]
#version 450

#VERSION_DEFINES

// Moves the net of a garment (AaaClothMotion). Places are in the axes of the world, from where the skeleton's origin is.
//
//   skin   where the body carries the net's points, and the points that stand for what is under the cloth, at the start and
//          at the end of this frame
//   block  how far each 16 of those reach
//   near   which of those each point of the net is closest to
//   start  puts the net where the body carries it
//   begin  a short step: speed, weight and wind
//   there, back  bring the threads back to their length, from one buffer to the other (Mueller, "Position Based Dynamics", 2007)
//   end    pushes it aside where hands are, keeps it off the body and works out its speed
//   over   lifts the upper side of a slit off the lower one, where the body has pushed that out
//   clear  takes out what still got into the body, wherever that is by now
//   taut   draws cloth that hangs from the hips tight over what pushes it from inside, as its weight does: hollows are lifted
//   show   how far each point has moved, and turned, from where the body carries it: what the cloth's vertices follow
//
// Cloth that hangs still is exactly as it was sewn: its weight only counts as far as the body leans, and its threads are as
// long as they are where the body carries them.

layout(local_size_x = 64) in;

const int BESIDE = 16;
const uint BLOCK = 16u;  // points of the skin that lie together, in the order they come in
const int ACROSS = 9;  // from this neighbour on they lie across a fold
const float ROOM = 0.006;  // metres between a hand and the net, which is coarser than fingers
const float PRESSED = 0.003;  // metres that cloth keeps off the body where a hand presses it down
const float GIVES = 12.0;  // metres a second that a hand pushes cloth at most: more than its threads pull it back
const float OVER = 0.06;  // metres that cloth may hang over a hand and still be pushed back under it
const float STRETCH = 1.05;  // how much longer than sewn hanging cloth gets
const float BESIDE_IT = 0.02;  // about as far as points of the skin are apart
const float FACES = 1.5;  // how much more the way that cloth faces counts than that of the skin when it is pushed out
const float DEEP = 0.03;  // metres that it is pushed out at most, unless it is deeper in
const float LAP = 0.05;  // metres from each other in which the two sides of a slit feel one another
const float SWINGS = 0.1;  // metres that cloth leaves its place at most, unless it hangs from the hips (net.py)
const float SLIDES = 0.03;  // metres that they part
const float FAST = 6.0;  // metres a second past the body that cloth moves at most

struct Skin {
	vec4 place;  // in the shape the body was built in; in w for skin 1 trunk and legs, 2 left arm, 4 right arm
	vec4 normal;
	uvec4 bones;
	vec4 weights;
};

struct Sample {
	vec4 place;  // in w what it is, as in Skin
	vec4 normal;
	vec4 place_was;
	vec4 normal_was;
};

struct Knot {
	uint beside[BESIDE];
	float loose;
	float off;
	uint touches;
	uint slit;  // beside a slit: where in `layers` the points of its other side begin, from bit 14 on how many, bit 31 if over them
};

layout(set = 0, binding = 0, std140) uniform Frame {
	mat4 model;  // the axes of the garment's mesh
	vec4 moved;  // how far the origin went in this frame; in w the seconds that took
	vec4 gravity;  // in w how much air slows it, per second
	vec4 wind;  // metres a second; in w how uneven it is
	vec4 firm;  // how firmly it is drawn to its place, how firmly folds open; friction; seconds since the start
	ivec4 counts;  // points, points of skin, steps, shapes
	vec4 more;  // metres that it stays off the skin; how many bones there are; the bone of the trunk; how many balls
	vec4 at;  // where the garment's mesh has its origin
} frame;

layout(set = 0, binding = 1, std430) readonly buffer Skins { Skin skins[]; };  // the net's points first
layout(set = 0, binding = 2, std430) readonly buffer Shapes { vec4 shapes[]; };  // for each of those what each shape adds
layout(set = 0, binding = 3, std430) readonly buffer Amounts { float amounts[]; };  // of the shapes now, then as they were
layout(set = 0, binding = 4, std430) readonly buffer Bones { mat4 bones[]; };  // now, then as they were
layout(set = 0, binding = 5, std430) buffer Samples { Sample samples[]; };
layout(set = 0, binding = 6, std430) readonly buffer Knots { Knot knots[]; };
layout(set = 0, binding = 7, std430) buffer Places { vec4 places[]; };
layout(set = 0, binding = 8, std430) buffer Others { vec4 others[]; };
layout(set = 0, binding = 9, std430) buffer Before { vec4 before[]; };
layout(set = 0, binding = 10, std430) buffer Speeds { vec4 speeds[]; };
layout(set = 0, binding = 11, std430) buffer Nearest { uvec4 nearest[]; };
layout(set = 0, binding = 13, std430) readonly buffer Balls { vec4 balls[]; };  // hands: where each is, where it was; in w how big
layout(set = 0, binding = 14, std430) buffer Blocks { vec4 blocks[]; };  // the middle of each and how far it reaches
layout(set = 0, binding = 15, std430) readonly buffer Layers { uint layers[]; };
layout(set = 0, binding = 12, rgba32f) uniform writeonly image2D moves;  // rows: how far, how it turned, and from where

layout(push_constant, std430) uniform Step { int number; int pad0; int pad1; int pad2; } step_;

float late() {
	return float(step_.number) / float(max(frame.counts.z, 1));
}

/** Where the body carries a point, from where the origin is at the end of the frame. */
vec3 goal(uint i, float when) {
	return mix(samples[i].place_was.xyz, samples[i].place.xyz, when);
}

float off_skin(vec3 at, uvec4 close, float when, out vec3 way, out vec3 goes) {
	way = vec3(0.0);
	goes = vec3(0.0);
	float off = 0.0;
	float all = 0.0;
	vec3 first = vec3(0.0);
	for (int k = 0; k < 4; k++) {
		Sample skin = samples[close[k]];
		vec3 to = at - mix(skin.place_was.xyz, skin.place.xyz, when);
		vec3 normal = mix(skin.normal_was.xyz, skin.normal.xyz, when);
		first = k == 0 ? normal : first;
		float share = 1.0 / (dot(to, to) + 1e-5) * step(0.2, dot(normal, first));
		off += share * dot(to, normal);
		way += share * normal;
		goes += share * (skin.place.xyz - skin.place_was.xyz);
		all += share;
	}
	way = normalize(way + 1e-6);
	goes /= max(all, 1e-6);
	return off / max(all, 1e-6);
}

/** How the bones turn a point. */
mat3 turned(uint i) {
	mat3 by = mat3(0.0);
	for (int k = 0; k < 4; k++) {
		by += skins[i].weights[k] * mat3(bones[skins[i].bones[k]]);
	}
	return by;
}

#ifdef SKIN
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x + frame.counts.y)) {
		return;
	}
	Skin skin = skins[i];
	uint all = uint(frame.more.y + 0.5);
	mat4 now = mat4(0.0);
	mat4 was = mat4(0.0);
	for (int k = 0; k < 4; k++) {
		now += skin.weights[k] * bones[skin.bones[k]];
		was += skin.weights[k] * bones[all + skin.bones[k]];
	}
	vec3 place = skin.place.xyz;
	vec3 place_was = place;
	for (int s = 0; s < frame.counts.w; s++) {
		vec3 adds = shapes[i * uint(frame.counts.w) + uint(s)].xyz;
		place += amounts[s] * adds;
		place_was += amounts[frame.counts.w + s] * adds;
	}
	samples[i].place = vec4((now * vec4(place, 1.0)).xyz, skin.place.w);
	samples[i].normal = vec4(normalize(mat3(now) * skin.normal.xyz), 0.0);
	samples[i].place_was = vec4((was * vec4(place_was, 1.0)).xyz, 0.0);
	samples[i].normal_was = vec4(normalize(mat3(was) * skin.normal.xyz), 0.0);
}
#endif

#ifdef BLOCKS
void main() {
	uint block = gl_GlobalInvocationID.x;
	uint first = uint(frame.counts.x) + block * BLOCK;
	uint last = min(first + BLOCK, uint(frame.counts.x + frame.counts.y));
	if (first >= last) {
		return;
	}
	vec3 low = vec3(1e9);
	vec3 high = vec3(-1e9);
	for (uint s = first; s < last; s++) {
		low = min(low, min(samples[s].place.xyz, samples[s].place_was.xyz));
		high = max(high, max(samples[s].place.xyz, samples[s].place_was.xyz));
	}
	vec3 middle = 0.5 * (low + high);
	float wide = 0.0;
	for (uint s = first; s < last; s++) {
		wide = max(wide, max(distance(middle, samples[s].place.xyz), distance(middle, samples[s].place_was.xyz)));
	}
	blocks[block] = vec4(middle, wide + 1e-5);
}
#endif

/** How much of the cloth there hangs from the hips. */
float hanging(uint i) {
	return clamp((knots[i].loose - SWINGS) / 0.1, 0.0, 1.0);
}

/** Which way cloth that is `off` too deep comes out, and how far: what hangs from the hips rather the way it faces
 * itself, or the inside of a thigh would push a coat to the side, into a crumple. */
vec3 outwards(uint i, vec3 way, float off) {
	float level = clamp(1.0 - 1.5 * way.y, 0.0, 1.0);  // what faces up lifts it: a calf that is raised behind, a lap
	vec3 by = normalize(way + FACES * level * hanging(i) * samples[i].normal.xyz + 1e-6);
	return by * min(off / max(dot(by, way), 0.35), max(off, DEEP));
}

#if defined(NEAR) || defined(CLEAR)
/** Goes over one block for points that are closer than those found so far. */
void look(uint block, vec3 at, uint touches, float when, inout uvec4 best, inout vec4 far) {
	uint first = uint(frame.counts.x) + block * BLOCK;
	uint last = min(first + BLOCK, uint(frame.counts.x + frame.counts.y));
	for (uint s = first; s < last; s++) {
		if ((uint(samples[s].place.w + 0.5) & touches) == 0u) {
			continue;
		}
		vec3 to = at - mix(samples[s].place_was.xyz, samples[s].place.xyz, when);
		float d = dot(to, to);
		if (d < far.w) {
			int k = 3;
			while (k > 0 && d < far[k - 1]) {
				far[k] = far[k - 1];
				best[k] = best[k - 1];
				k--;
			}
			far[k] = d;
			best[k] = s;
		}
	}
}

/** The four points of the skin that are closest to a place, `when` that much of the frame has gone by. Blocks that lie
 * further away than the fourth so far are left out. `last` are four that were close a moment ago, or anything: how far
 * they are now is where it begins. */
uvec4 closest(vec3 at, uint touches, float when, uvec4 last) {
	uvec4 best = uvec4(uint(frame.counts.x));
	vec4 far = vec4(1e9);
	uint count = (uint(frame.counts.y) + BLOCK - 1u) / BLOCK;
	uint next = count;
	bool good = last.x != last.y && last.x != last.z && last.x != last.w && last.y != last.z && last.y != last.w && last.z != last.w;
	float reach = 0.0;
	for (int k = 0; k < 4 && good; k++) {
		good = last[k] >= uint(frame.counts.x) && last[k] < uint(frame.counts.x + frame.counts.y) && (uint(samples[last[k]].place.w + 0.5) & touches) != 0u;
		if (good) {
			vec3 to = at - mix(samples[last[k]].place_was.xyz, samples[last[k]].place.xyz, when);
			reach = max(reach, dot(to, to));
		}
	}
	if (good) {
		far = vec4(reach * 1.0001 + 1e-9);
	} else {
		float least = 1e9;
		for (uint b = 0u; b < count; b++) {
			float d = distance(at, blocks[b].xyz) + blocks[b].w;  // no point of it is further away
			if (d < least) {
				least = d;
				next = b;
			}
		}
		look(next, at, touches, when, best, far);
	}
	for (uint b = 0u; b < count; b++) {
		float d = max(distance(at, blocks[b].xyz) - blocks[b].w, 0.0);
		if (b != next && d * d < far.w) {
			look(b, at, touches, when, best, far);
		}
	}
	return best;
}
#endif

#ifdef NEAR
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x)) {
		return;
	}
	// Where the body has it in the middle of the frame, with what it had left of that before.
	vec3 at = goal(i, 0.5) + places[i].xyz - frame.moved.xyz - samples[i].place_was.xyz;
	nearest[i] = closest(at, knots[i].touches, 0.5, nearest[i]);
}
#endif

#if defined(CLEAR) || defined(TAUT)
/** 1 over skin that was found before, 0 beside it: there it would go on pushing what has long slid past it. */
float over_skin(vec3 at, uvec4 close) {
	float least = 1e9;
	for (int k = 0; k < 4; k++) {
		vec3 to = at - samples[close[k]].place.xyz;
		vec3 normal = samples[close[k]].normal.xyz;
		to -= normal * dot(to, normal);
		least = min(least, dot(to, to));
	}
	return 1.0 - smoothstep(BESIDE_IT, 2.0 * BESIDE_IT, sqrt(least));
}
#endif

#ifdef CLEAR
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x)) {
		return;
	}
#ifdef SEARCH
	nearest[i] = closest(places[i].xyz, knots[i].touches, 1.0, nearest[i]);
#endif
	vec3 way;
	vec3 goes;
	float off = off_skin(places[i].xyz, nearest[i], 1.0, way, goes) - mix(0.5, 1.0, hanging(i)) * min(knots[i].off, frame.more.x);
#ifndef SEARCH
	off *= over_skin(places[i].xyz, nearest[i]);
#endif
	places[i].xyz += outwards(i, way, max(-off, 0.0));
}
#endif

#ifdef START
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i < uint(frame.counts.x)) {
		// Kept from where the origin was before this frame, as if it had been there.
		places[i] = vec4(samples[i].place_was.xyz + frame.moved.xyz, 0.0);
		speeds[i] = vec4((samples[i].place.xyz - samples[i].place_was.xyz) / max(frame.moved.w, 1e-4), 0.0);
	}
}
#endif

#ifdef BEGIN
/** Wind blows in swirls: this changes over a few decimetres and tenths of a second. */
vec3 swirl(vec3 at, float time) {
	vec3 p = at * 7.0 + time * vec3(2.3, 1.7, 2.9);
	return vec3(sin(p.y + 1.7 * sin(p.z)), sin(p.z + 1.9 * sin(p.x)), sin(p.x + 1.3 * sin(p.y)));
}

void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x)) {
		return;
	}
	float h = frame.moved.w / float(frame.counts.z);
	// From here on all is measured from where the origin is at the end of the frame.
	vec3 at = places[i].xyz - (step_.number == 1 ? frame.moved.xyz : vec3(0.0));
	before[i] = vec4(at, 0.0);
	uint all = uint(frame.more.y + 0.5);
	uint trunk = uint(frame.more.z + 0.5);
	mat3 lean = mat3(bones[trunk]);
	if (knots[i].touches > 1u) {  // a sleeve hangs from its arm
		lean = turned(i);
	}
	vec3 down = frame.gravity.xyz;
	vec3 sewn = lean * vec3(0.0, -length(down), 0.0);
	vec3 with = (samples[i].place.xyz - samples[i].place_was.xyz) / frame.moved.w;
	vec3 blown = frame.wind.xyz;
	blown += length(blown) * frame.wind.w * swirl(at, frame.firm.w + frame.moved.w * late());
	// The air slows it, and wind takes it along as far as it meets the cloth. Under it the air goes with the body.
	vec3 speed = mix(with, speeds[i].xyz, exp(-frame.gravity.w * h));
	vec3 normal = samples[i].normal.xyz;
	speed += normal * dot(blown, normal) * abs(dot(normal, normalize(blown + 1e-6))) * (1.0 - exp(-2.0 * frame.gravity.w * h));
	vec3 to = at + h * (speed + h * (down - sewn));
	float spring = frame.firm.x * h;
	spring *= spring;
	places[i] = vec4(mix(to, goal(i, late()), knots[i].loose <= 0.0 ? 1.0 : spring / (1.0 + spring)), 0.0);
}
#endif

#if defined(RELAX) || defined(ORDER)
/** Moves a point beside a slit so that the side which lies over the other stays there, and the two part no further than
 * overlapping cloth hides. It goes by how they were sewn: legs carry the two sides apart and through each other. */
vec3 in_order(uint i, vec3 at) {
	uint slit = knots[i].slit;
	uint count = (slit >> 14) & 0x1fffu;
	if (count == 0u) {
		return vec3(0.0);
	}
	float side = (slit >> 31) != 0u ? 1.0 : -1.0;
	mat3 own = turned(i);
	float all = 0.0;
	vec3 wanted = vec3(0.0);
	vec3 way = vec3(0.0);
	for (uint k = 0u; k < count; k++) {
		uint j = layers[(slit & 0x3fffu) + k];
		vec3 sewn = skins[i].place.xyz - skins[j].place.xyz;
		float share = 1.0 - dot(sewn, sewn) / (LAP * LAP);
		if (share <= 0.0) {
			continue;
		}
		share *= share;
		wanted += share * (FROM[j].xyz + 0.5 * (own + turned(j)) * sewn);
		way += share * (samples[i].normal.xyz + samples[j].normal.xyz);
		all += share;
	}
	if (all < 1e-4) {
		return vec3(0.0);
	}
	vec3 apart = at - wanted / all;
	way = side * normalize(way);
	float over = dot(apart, way);
	vec3 slid = apart - way * min(over, 0.0);
#ifdef ORDER
	return -way * min(over, 0.0);  // the last word has the body: nothing is drawn back into it
#else
	return -(way * min(over, 0.0) + slid * max(1.0 - SLIDES / max(length(slid), 1e-6), 0.0));
#endif
}
#endif

#ifdef ORDER
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i < uint(frame.counts.x) && (knots[i].slit >> 31) != 0u) {  // the other side is only read
		places[i].xyz += in_order(i, places[i].xyz);
	}
}
#endif

#ifdef RELAX
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x)) {
		return;
	}
	vec3 at = FROM[i].xyz;
	if (knots[i].loose <= 0.0) {
		TO[i] = vec4(at, 0.0);
		return;
	}
	float when = late();
	vec3 carried = goal(i, when);
	vec3 sum = vec3(0.0);
	float all = 0.0;
	for (int k = 0; k < BESIDE; k++) {
		uint j = knots[i].beside[k];
		if (j == i) {
			continue;
		}
		vec3 apart = FROM[j].xyz - at;
		float now = max(length(apart), 1e-6);
		float wanted = distance(goal(j, when), carried);
		float off = now - wanted;
		// Cloth hardly stretches, but gives when it is pushed together.
		float firm = k < ACROSS ? (off > 0.0 ? 1.0 : 0.4) : frame.firm.y;
		firm *= knots[j].loose <= 0.0 ? 2.0 : 1.0;
		sum += firm * 0.5 * off * apart / now;
		all += k < ACROSS ? 1.0 : 0.5;
	}
	vec3 ordered = in_order(i, at);
	at += 1.7 * sum / max(all, 1.0) + 0.5 * ordered;  // the other half is for the other side
	vec3 left = at - carried;
	float far = length(left);
	at = far > knots[i].loose ? carried + left * knots[i].loose / far : at;
	TO[i] = vec4(at, 0.0);
}
#endif

#ifdef END
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x)) {
		return;
	}
	float h = frame.moved.w / float(frame.counts.z);
	vec3 at = places[i].xyz;
	vec3 start = before[i].xyz;
	vec3 with = (samples[i].place.xyz - samples[i].place_was.xyz) / frame.moved.w;
	vec3 out_ = vec3(0.0);
	float may = 0.0;
	if (frame.counts.y > 0) {
		vec3 goes;
		float room = min(knots[i].off, frame.more.x);
		float off = off_skin(at, nearest[i], late(), out_, goes);
		if (knots[i].touches == 1u) {  // a sleeve goes with its own arm
			float push = 0.0;
			for (int b = 0; b < int(frame.more.w + 0.5); b++) {
				vec4 ball = mix(balls[2 * b + 1], balls[2 * b], late());
				vec3 to = at - ball.xyz;
				float up = dot(to, out_);
				float beside = dot(to, to) - up * up;
				float round_ = (ball.w + ROOM) * (ball.w + ROOM);
				// Hands are outside of clothes: the cloth goes towards the body, also where it already hangs over them.
				if (beside < round_ && length(to) < ball.w + OVER) {
					push = max(push, up + sqrt(round_ - beside));
				}
			}
			if (push > 0.0) {
				push = min(push, GIVES * h);
				at -= out_ * push;
				start -= out_ * push;  // it is moved, not thrown
				off -= push;
				room = min(room, PRESSED);
			}
		}
		off -= room;
		if (off < 0.0) {
			may = max(dot(at - start, out_), dot(goes, out_) / float(frame.counts.z)) / h;
			at += outwards(i, out_, -off);
			vec3 slid = at - start - goes / float(frame.counts.z);
			slid -= out_ * dot(slid, out_);
			at -= slid * frame.firm.z;
		} else {
			out_ = vec3(0.0);
		}
	}
	places[i] = vec4(at, 0.0);
	vec3 speed = (at - start) / h;
	// The body stops cloth, or takes it along. It does not throw it.
	speed -= out_ * max(dot(speed, out_) - may, 0.0);
	float fast = length(speed - with);
	speeds[i] = vec4(fast > FAST ? with + (speed - with) * FAST / fast : speed, 0.0);
}
#endif

#ifdef TAUT
/** How far the cloth half way between two threads has to go to be out of the skin that is near either. */
vec3 between(uint i, uint j, vec3 at, float room) {
	vec3 first = vec3(0.0);
	float least = 1e9;
	for (int k = 0; k < 8; k++) {
		Sample skin = samples[k < 4 ? nearest[i][k] : nearest[j][k - 4]];
		vec3 to = at - skin.place.xyz;
		if (dot(to, to) < least) {
			least = dot(to, to);
			first = skin.normal.xyz;
		}
	}
	vec3 way = vec3(0.0);
	float off = 0.0;
	float all = 0.0;
	for (int k = 0; k < 8; k++) {
		Sample skin = samples[k < 4 ? nearest[i][k] : nearest[j][k - 4]];
		vec3 to = at - skin.place.xyz;
		float share = 1.0 / (dot(to, to) + 1e-5) * step(0.2, dot(skin.normal.xyz, first));
		off += share * dot(to, skin.normal.xyz);
		way += share * skin.normal.xyz;
		all += share;
	}
	float over = max(over_skin(at, nearest[i]), over_skin(at, nearest[j]));
	return outwards(i, normalize(way + 1e-6), over * max(room - off / max(all, 1e-6), 0.0));
}

void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x)) {
		return;
	}
	vec3 at = FROM[i].xyz;
	float hangs = hanging(i);
	if (hangs > 0.0) {
		vec3 off = at - samples[i].place.xyz;
		vec3 mean = vec3(0.0);
		float all = 0.0;
		vec3 drawn = vec3(0.0);
		float tight = 0.0;
		vec3 out_ = vec3(0.0);
		for (int k = 0; k < ACROSS; k++) {
			uint j = knots[i].beside[k];
			if (j != i) {
				mean += FROM[j].xyz - samples[j].place.xyz;
				all += 1.0;
				// Cloth does not stretch: or two threads end up on both sides of a leg, and what is between them in it.
				vec3 apart = FROM[j].xyz - at;
				float now = length(apart);
				float over = now - STRETCH * distance(samples[j].place.xyz, samples[i].place.xyz);
				if (over > 0.0) {
					drawn += 0.5 * over * apart / now;
					tight += 1.0;
				}
				vec3 push = between(i, j, 0.5 * (at + FROM[j].xyz), 0.5 * min(knots[i].off, frame.more.x));
				out_ = dot(push, push) > dot(out_, out_) ? push : out_;
			}
		}
		vec3 to = mean / max(all, 1.0) - off;
		vec3 normal = samples[i].normal.xyz;
		float up = dot(to, normal);
		at += hangs * (0.5 * (to - up * normal) + max(up, 0.0) * normal + drawn / max(tight, 1.0) + out_);
	}
	TO[i] = vec4(at, 0.0);
}
#endif

#ifdef SHOW
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x)) {
		return;
	}
	vec3 carried = samples[i].place.xyz;
	vec3 at = places[i].xyz;
	// The turn that brings the threads around it from where they were to where they are, by least squares.
	mat3 much = mat3(1e-7);
	vec3 sum = vec3(0.0);
	for (int k = 0; k < BESIDE; k++) {
		uint j = knots[i].beside[k];
		if (j == i) {
			continue;
		}
		vec3 was = samples[j].place.xyz - carried;
		vec3 now = places[j].xyz - at;
		much += mat3(dot(was, was)) - outerProduct(was, was);
		sum += cross(was, now);
	}
	vec3 turn = inverse(much) * sum;
	turn *= min(1.0, 1.2 / max(length(turn), 1e-6));
	mat3 back = inverse(mat3(frame.model));
	imageStore(moves, ivec2(i, 0), vec4(back * (at - carried), 0.0));
	imageStore(moves, ivec2(i, 1), vec4(normalize(back * turn + 1e-12) * length(turn), 0.0));
	imageStore(moves, ivec2(i, 2), vec4(back * (carried - frame.at.xyz), 0.0));
}
#endif
