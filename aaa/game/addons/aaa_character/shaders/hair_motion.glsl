#[versions]

skin = "#define SKIN";
block = "#define BLOCKS";
near = "#define NEAR";
room = "#define ROOM";
lay = "#define LAY";
place = "#define PLACE";
move = "#define MOVE";
clear = "#define CLEAR";
show = "#define SHOW";

#[compute]
#version 450

#VERSION_DEFINES

// Moves the guide hairs of a groom (AaaHairMotion). Places are in the axes of the world, from where the hair's origin is.
//
//   skin  the points that stand for skin and clothes, at the start and at the end of this frame
//   block how far each 16 of them reach
//   near  the ones that each point of a guide is closest to
//   near  also where the guides around it would have it: hair clings together
//   room  how far a guide lies off them in the shape it was combed in: there it does not touch
//   lay   the shape each guide comes to rest in: as combed, but along skin and clothes where it was combed into them. Hair
//         that is drawn back to a shape inside a shoulder never lies still
//   place the guides, in that shape where the head is now
//   move  the guides, in short steps: pendulums that keep their lengths (Mueller, "Position Based Dynamics", 2007) and are
//         drawn back to that shape, as a whole near the root and bend by bend further out (Han and
//         Harada, "Real-time Hair Simulation with Efficient Hairstyle Preservation", 2012)
//   clear takes out what still got into the skin, wherever that is by now
//   show  how each point has turned and moved from where it was combed: what the other hairs follow; and the skin or cloth
//         that it is over, which they stay off as well

layout(local_size_x = 64) in;

const int MOST = 32;  // points of a guide, at most
const int TOUCH = 4;
const uint BLOCK = 16u;  // points of the skin that lie together, in the order they come in
const float LEAST = 0.001;  // metres off the skin that loose hair stays, however close it was combed
const float RECOIL = 0.9;
const float GRAZE = 0.004;  // metres that hair may be combed into the skin: the points that stand for it are no more exact
const float BULGE = 0.002;  // metres that skin and cloth rise over the points that stand for them, at most: hair ends no closer
const float EAR = 0.007;  // and the folds of an ear: for hair that swings over it from elsewhere
const float LIFTED = 0.01;  // metres from where it was combed in an ear at which hair is out of it
const float BESIDE = 0.014;  // metres that such a point stands for around it
const float DEEP = 0.012;  // metres that it may be combed into the head
const float FAST = 5.0;  // metres a second past the head that hair moves at most
const float FOLD = 1.0;  // radians that a guide turns the hairs around it from one point to the next, at most
const float OVER = 0.06;  // metres from skin or cloth at which the hairs around a guide have nothing to do with it any more
const float CLOSE = 0.02;  // metres over which locks cling to each other

struct Skin {
	vec4 place;  // in the shape the body was built in; in w 1 for the head's own, 2 where that is folded
	vec4 normal;
	uvec4 bones;
	vec4 weights;
};

struct Sample {
	vec4 place;
	vec4 normal;
	vec4 place_was;
	vec4 normal_was;
};

layout(set = 0, binding = 0, std140) uniform Frame {
	mat4 hair;  // the axes of the hair now, from its origin
	mat4 hair_was;
	vec4 moved;  // how far its origin went in this frame; in w the seconds that took
	vec4 gravity;  // now; in w 1 to begin again from the combed shape, 2 to only measure there what each point needs
	vec4 gravity_combed;  // where it was combed, in the hair's own axes; in w how much air slows it, per second
	vec4 wind;  // metres a second; in w how uneven it is
	vec4 firm;  // how firmly it keeps its shape as a whole, bend by bend; friction; seconds since the start
	ivec4 counts;  // guides, points of each, points of skin, steps
	vec4 more;  // gap to the skin; how many bones there are; how firmly locks cling together; the size of the head
} frame;

layout(set = 0, binding = 1, std430) readonly buffer Guides { vec4 combed[]; };  // in w how firmly the head holds it
layout(set = 0, binding = 2, std430) buffer Places { vec4 places[]; };  // in w the room it needs
layout(set = 0, binding = 3, std430) buffer Speeds { vec4 speeds[]; };
layout(set = 0, binding = 4, std430) readonly buffer Skins { Skin skins[]; };
layout(set = 0, binding = 5, std430) readonly buffer Bones { mat4 bones[]; };  // all of them now, then all as they were
layout(set = 0, binding = 6, std430) buffer Samples { Sample samples[]; };
layout(set = 0, binding = 7, std430) buffer Nearest { uvec4 nearest[]; };
layout(set = 0, binding = 10, std430) buffer Friends { uvec4 friends[]; };  // the closest points of other guides, combed
layout(set = 0, binding = 11, std430) buffer Clings { vec4 clings[]; };  // in w how much it does
layout(set = 0, binding = 12, std430) buffer Laid { vec4 laid[]; };  // the guides as they lie at rest; in w as in combed
layout(set = 0, binding = 13, std430) buffer Blocks { vec4 blocks[]; };  // the middle of each and how far it reaches
layout(set = 0, binding = 8, rgba32f) uniform writeonly image2D turns;
layout(set = 0, binding = 9, rgba32f) uniform writeonly image2D shifts;
layout(set = 0, binding = 14, rgba32f) uniform writeonly image2D grounds;  // the way off it; in w how far along that it lies

/** How far a place is off the skin, the way out, and how far the skin goes in this frame.
 * `late` is how much of the frame has gone by. */
float off_skin(vec3 at, uvec4 close, float late, out vec3 way, out vec3 goes) {
	way = vec3(0.0);
	goes = vec3(0.0);
	float off = 0.0;
	float all = 0.0;
	vec3 first = vec3(0.0);
	for (int k = 0; k < TOUCH; k++) {
		Sample skin = samples[close[k]];
		vec3 to = at - mix(skin.place_was.xyz, skin.place.xyz, late);
		vec3 normal = mix(skin.normal_was.xyz, skin.normal.xyz, late);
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

/** The room that a point needs. Hair combed through an ear may stay in it, but not go into the skin elsewhere. */
float room(float combed_room, float gone) {
	return combed_room < 0.0 ? combed_room * (1.0 - smoothstep(0.002, 0.008, gone)) : combed_room;
}

vec4 turned(vec4 a, vec4 b) {
	return vec4(a.w * b.xyz + b.w * a.xyz + cross(a.xyz, b.xyz), a.w * b.w - dot(a.xyz, b.xyz));
}

vec3 turn(vec4 q, vec3 v) {
	return v + 2.0 * cross(q.xyz, cross(q.xyz, v) + q.w * v);
}

/** The shortest turn from one direction to another. */
vec4 between(vec3 a, vec3 b) {
	vec4 q = vec4(cross(a, b), 1.0 + dot(a, b));
	return q.w > 1e-4 ? normalize(q) : vec4(0.0, 0.0, 0.0, 1.0);
}

vec4 quaternion(mat3 m) {
	float trace = m[0][0] + m[1][1] + m[2][2];
	vec4 q;
	if (trace > 0.0) {
		q = vec4(m[1][2] - m[2][1], m[2][0] - m[0][2], m[0][1] - m[1][0], 1.0 + trace);
	} else if (m[0][0] > m[1][1] && m[0][0] > m[2][2]) {
		q = vec4(1.0 + m[0][0] - m[1][1] - m[2][2], m[1][0] + m[0][1], m[2][0] + m[0][2], m[1][2] - m[2][1]);
	} else if (m[1][1] > m[2][2]) {
		q = vec4(m[1][0] + m[0][1], 1.0 + m[1][1] - m[0][0] - m[2][2], m[2][1] + m[1][2], m[2][0] - m[0][2]);
	} else {
		q = vec4(m[2][0] + m[0][2], m[2][1] + m[1][2], 1.0 + m[2][2] - m[0][0] - m[1][1], m[0][1] - m[1][0]);
	}
	return normalize(q);
}

#ifdef SKIN
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.z)) {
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
	samples[i].place = vec4((now * vec4(skin.place.xyz, 1.0)).xyz, 1.0);
	samples[i].normal = vec4(normalize(mat3(now) * skin.normal.xyz), skin.place.w);
	samples[i].place_was = vec4((was * vec4(skin.place.xyz, 1.0)).xyz, 1.0);
	samples[i].normal_was = vec4(normalize(mat3(was) * skin.normal.xyz), 0.0);
}
#endif

#ifdef BLOCKS
void main() {
	uint block = gl_GlobalInvocationID.x;
	uint first = block * BLOCK;
	uint last = min(first + BLOCK, uint(frame.counts.z));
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

#if defined(NEAR) || defined(LAY) || defined(CLEAR)
/** Goes over one block for points that are closer than those found so far. */
void look(uint block, vec3 at, float when, inout uvec4 best, inout vec4 far) {
	uint first = block * BLOCK;
	uint last = min(first + BLOCK, uint(frame.counts.z));
	for (uint s = first; s < last; s++) {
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
uvec4 closest(vec3 at, float when, uvec4 last) {
	uvec4 best = uvec4(0u);
	vec4 far = vec4(1e9);
	uint count = (uint(frame.counts.z) + BLOCK - 1u) / BLOCK;
	uint next = count;
	bool good = last.x != last.y && last.x != last.z && last.x != last.w && last.y != last.z && last.y != last.w && last.z != last.w;
	float reach = 0.0;
	for (int k = 0; k < 4 && good; k++) {
		good = last[k] < uint(frame.counts.z);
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
		look(next, at, when, best, far);
	}
	for (uint b = 0u; b < count; b++) {
		float d = max(distance(at, blocks[b].xyz) - blocks[b].w, 0.0);
		if (b != next && d * d < far.w) {
			look(b, at, when, best, far);
		}
	}
	return best;
}
#endif

#ifdef NEAR
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x * frame.counts.y)) {
		return;
	}
	// Where it will be in the middle of the frame if it goes on as it does.
	vec3 at = frame.gravity.w > 0.0 ? mat3(frame.hair) * combed[i].xyz : places[i].xyz - frame.moved.xyz + 0.5 * frame.moved.w * speeds[i].xyz;
	float late = frame.gravity.w > 0.0 ? 1.0 : 0.5;
	nearest[i] = closest(at, late, nearest[i]);
	vec4 sum = vec4(0.0);
	if (frame.gravity.w == 0.0) {
		for (int k = 0; k < 4; k++) {
			uint f = friends[i][k];
			vec3 apart = laid[i].xyz - laid[f].xyz;
			float share = exp(-dot(apart, apart) / (CLOSE * CLOSE));
			// The way its lock has turned.
			uint a = f % uint(frame.counts.y) == 0u ? f : f - 1u;
			vec4 head = quaternion(mat3(frame.hair_was));
			vec3 combed_way = turn(head, normalize(laid[a + 1u].xyz - laid[a].xyz));
			vec4 turns_ = turned(between(combed_way, normalize(places[a + 1u].xyz - places[a].xyz)), head);
			sum += share * vec4(places[f].xyz + turn(turns_, apart), 1.0);
		}
	}
	clings[i] = vec4(sum.xyz / max(sum.w, 1e-6), min(sum.w, 1.0));
}
#endif

#ifdef ROOM
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x * frame.counts.y)) {
		return;
	}
	vec3 at = mat3(frame.hair) * combed[i].xyz;
	vec3 way;
	vec3 goes;
	float off = frame.counts.z > 0 ? off_skin(at, nearest[i], 1.0, way, goes) : 1.0;
	// Hair that was combed into a shoulder comes to lie on it.
	// Not what runs through an ear, under the hair that covers it: head and hair stay as they are to each other.
	bool of_head = samples[nearest[i][0]].normal.w > 0.5;
	bool begins = frame.gravity.w < 1.5;
	places[i] = vec4(begins ? at : places[i].xyz, off < -GRAZE && !of_head ? LEAST : clamp(off, -DEEP, frame.more.x));
	if (begins) {
		speeds[i] = vec4(0.0);
	}
	uvec4 best = uvec4(i);
	vec4 far = vec4(1e9);
	int own = int(i) / frame.counts.y;
	for (int f = 0; f < frame.counts.x * frame.counts.y; f++) {
		vec3 to = combed[i].xyz - combed[f].xyz;
		float d = dot(to, to);
		if (f / frame.counts.y != own && d < far.w) {
			int k = 3;
			while (k > 0 && d < far[k - 1]) {
				far[k] = far[k - 1];
				best[k] = best[k - 1];
				k--;
			}
			far[k] = d;
			best[k] = uint(f);
		}
	}
	friends[i] = best;
}
#endif

#if defined(LAY) || defined(CLEAR)
/** How far a place is off the skin, whichever points of it are the closest. */
float off_any(vec3 at, uvec4 last, out vec3 way, out bool of_head) {
	uvec4 best = closest(at, 1.0, last);
	of_head = samples[best[0]].normal.w > 0.5;
	vec3 goes;
	return off_skin(at, best, 1.0, way, goes);
}

#endif

#ifdef LAY
void main() {
	int guide = int(gl_GlobalInvocationID.x);
	if (guide >= frame.counts.x) {
		return;
	}
	int from = guide * frame.counts.y;
	mat3 up = mat3(frame.hair);
	laid[from] = combed[from];
	vec4 bent = vec4(0.0, 0.0, 0.0, 1.0);
	vec3 last = up * combed[from].xyz;
	for (int i = 1; i < frame.counts.y; i++) {
		vec4 rest = combed[from + i];
		vec3 at = up * rest.xyz;
		vec3 along = at - up * combed[from + i - 1].xyz;
		float far = max(length(along), 1e-6);
		if (rest.w < 1.0 && frame.counts.z > 0) {
			vec3 way;
			bool of_head;
			// Past what turned it aside it goes back to where it was combed, unless that is inside a shoulder.
			bool buried = off_any(at, uvec4(0u), way, of_head) < -GRAZE && !of_head;
			vec3 wanted = normalize((buried ? along : at - last) + turn(bent, along));
			bool clear = distance(last, at - along) < 0.002;
			clear = clear && (off_any(at, uvec4(0u), way, of_head) >= places[from + i].w - 1e-4 || of_head);
			clear = clear && (off_any(at - 0.5 * along, uvec4(0u), way, of_head) >= 0.0 || of_head);
			if (clear) {
				laid[from + i] = rest;
				last = at;
				continue;
			}
			off_any(last, uvec4(0u), way, of_head);
			vec3 aside = way - wanted * dot(way, wanted);
			aside /= max(length(aside), 1e-6);
			vec3 best = last + wanted * far;
			float most = -1e9;
			// The smallest turn away from the skin that gets this piece out of it.
			for (int t = 0; t < 30 && most < 0.0; t++) {
				vec3 to = (wanted * cos(radians(4.0 * float(t))) + aside * sin(radians(4.0 * float(t)))) * far;
				float off = off_any(last + to, uvec4(0u), way, of_head) - places[from + i].w;
				off = min(off, off_any(last + 0.5 * to, uvec4(0u), way, of_head) - min(places[from + i].w, places[from + i - 1].w));
				if (off > most + 1e-5) {
					most = off;
					best = last + to;
				}
			}
			at = mix(best, at, rest.w);
		}
		laid[from + i] = vec4(transpose(up) * at, rest.w);
		bent = between(along / far, normalize(at - last));
		last = at;
	}
}
#endif

#ifdef PLACE
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i < uint(frame.counts.x * frame.counts.y)) {
		places[i].xyz = mat3(frame.hair) * laid[i].xyz;
		speeds[i] = vec4(frame.moved.xyz / max(frame.moved.w, 1e-4), 0.0);
	}
}
#endif

#ifdef MOVE
/** Wind blows in swirls: this changes over a few decimetres and tenths of a second. */
vec3 swirl(vec3 at, float time) {
	vec3 p = at * 7.0 + time * vec3(2.3, 1.7, 2.9);
	return vec3(sin(p.y + 1.7 * sin(p.z)), sin(p.z + 1.9 * sin(p.x)), sin(p.x + 1.3 * sin(p.y)));
}

void main() {
	int guide = int(gl_GlobalInvocationID.x);
	int count = min(frame.counts.y, MOST);
	if (guide >= frame.counts.x) {
		return;
	}
	int from = guide * frame.counts.y;
	vec3 at[MOST];
	vec3 speed[MOST];
	vec3 goal[MOST];
	vec4 held;
	float longs[MOST];
	vec4 frames[MOST];
	mat3 now = mat3(frame.hair);
	vec4 last = quaternion(mat3(frame.hair_was));
	vec4 next = quaternion(now);
	next = dot(last, next) < 0.0 ? -next : next;
	float free_from = 0.0;
	for (int i = 0; i < count; i++) {
		at[i] = places[from + i].xyz;
		speed[i] = speeds[from + i].xyz;
		longs[i] = i + 1 < count ? distance(laid[from + i].xyz, laid[from + i + 1].xyz) : 0.0;
	}
	int steps = frame.counts.w;
	float h = frame.moved.w / float(max(steps, 1));
	bool skin = frame.counts.z > 0;
	for (int s = 1; s <= steps; s++) {
		float late = float(s) / float(steps);
		vec4 head = normalize(mix(last, next, late));
		vec4 before = normalize(mix(last, next, float(s - 1) / float(steps)));
		vec3 went = frame.moved.xyz / float(steps);
		// Samples are measured from where the origin is at the end of the frame.
		vec3 origin = frame.moved.xyz * (late - 1.0);
		vec3 pull = frame.gravity.xyz - turn(head, frame.gravity_combed.xyz);
		vec3 start[MOST];
		float loose = 0.0;
		for (int i = 0; i < count; i++) {
			vec4 rest = laid[from + i];
			goal[i] = turn(head, rest.xyz);
			loose += i > 0 ? longs[i - 1] * (1.0 - rest.w) : 0.0;
			start[i] = at[i] - went;
			vec3 blown = frame.wind.xyz;
			blown += length(blown) * frame.wind.w * swirl(goal[i], frame.firm.w + frame.moved.w * late);
			// The air, and the hairs around it that go with the head.
			vec3 along = went / h + (goal[i] - turn(before, rest.xyz)) / h;
			speed[i] = mix(blown, speed[i], exp(-frame.gravity_combed.w * h));
			speed[i] = mix(along, speed[i], exp(-1.5 * frame.gravity_combed.w * h));
			vec3 to = start[i] + h * (speed[i] + h * pull);
			// Short hair springs back at once, long hair hangs.
			float spring = frame.firm.x * h / max(loose, 0.01);
			spring *= spring;
			float cling = frame.more.z * h;
			cling = cling * cling * clings[from + i].w;
			// Where they had it when the frame began, gone along with the head since.
			vec3 lock_ = turn(head, turn(vec4(-last.xyz, last.w), clings[from + i].xyz));
			to = mix(to, lock_, cling / (1.0 + cling));
			at[i] = mix(to, goal[i], max(spring / (1.0 + spring), rest.w));
		}
		float bend = frame.firm.y * h;
		bend = bend * bend / (1.0 + bend * bend);
		for (int round = 0; round < 3; round++) {
			vec4 axes = head;
			for (int i = 0; i + 1 < count; i++) {
				float a = 1.0 - laid[from + i].w;
				float b = 1.0 - laid[from + i + 1].w;
				if (b <= 0.0) {
					continue;
				}
				vec3 wanted = turn(axes, laid[from + i + 1].xyz - laid[from + i].xyz);
				vec3 off = at[i] + wanted - at[i + 1];
				at[i + 1] += off * bend * b / (a + b);
				at[i] -= off * bend * a / (a + b);
				vec3 way = at[i + 1] - at[i];
				float stretched = max(length(way), 1e-6);
				vec3 fix = way * (longs[i] / stretched - 1.0);
				at[i + 1] += fix * b / (a + b);
				at[i] -= fix * a / (a + b);
				axes = normalize(turned(between(normalize(wanted), normalize(at[i + 1] - at[i])), axes));
			}
		}
		vec3 fixes[MOST];
		vec4 pushed[MOST];  // the way out of the skin, and how fast it may go that way
		for (int i = 0; i < count; i++) {
			fixes[i] = vec3(0.0);
			pushed[i] = vec4(0.0);
		}
		for (int i = 1; i < count; i++) {
			float b = 1.0 - laid[from + i].w;
			if (b <= 0.0) {
				continue;
			}
			vec3 way = at[i] - at[i - 1];
			vec3 fix = way * (longs[i - 1] / max(length(way), 1e-6) - 1.0) * b;
			at[i] += fix;
			fixes[i] = fix;
			if (skin) {
				vec3 out_;
				vec3 goes;
				float off = off_skin(at[i] + origin, nearest[from + i], late, out_, goes) - room(places[from + i].w, distance(at[i], goal[i]));
				if (off < 0.0) {
					pushed[i] = vec4(out_, max(dot(at[i] - start[i], out_), dot(goes, out_) / float(steps)) / h);
					at[i] -= out_ * off * b;
					// Hair drags over cloth and skin.
					vec3 slid = at[i] - start[i] - went;
					slid -= out_ * dot(slid, out_);
					at[i] -= slid * frame.firm.z * b;
				}
			}
		}
		for (int i = 0; i < count; i++) {
			// Only the outer of two points gave way above: without its share of the recoil that would add speed out of nothing
			// (Mueller, Kim and Chentanez, "Fast Simulation of Inextensible Hair and Fur", 2012).
			speed[i] = (at[i] - start[i] - (i + 1 < count ? RECOIL * fixes[i + 1] : vec3(0.0))) / h;
			// Skin stops hair, or takes it along. It does not throw it.
			speed[i] -= pushed[i].xyz * max(dot(speed[i], pushed[i].xyz) - pushed[i].w, 0.0);
			float fast = length(speed[i] - went / h);
			speed[i] = fast > FAST ? went / h + (speed[i] - went / h) * FAST / fast : speed[i];
		}
	}
	for (int i = 0; i < count; i++) {
		places[from + i].xyz = at[i];
		speeds[from + i].xyz = speed[i];
	}
}
#endif

#ifdef CLEAR
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= uint(frame.counts.x * frame.counts.y) || laid[i].w >= 1.0 || frame.counts.z == 0) {
		return;
	}
	vec3 way;
	bool of_head;
	float off = off_any(places[i].xyz, nearest[i], way, of_head);
	float gone = distance(places[i].xyz, mat3(frame.hair) * laid[i].xyz);
	float least = 0.5 * room(places[i].w, gone);
	if (of_head) {
		least = least < 0.0 ? least : min(2.0 * least, BULGE);  // as close as it was combed
		bool folded = samples[closest(places[i].xyz, 1.0, nearest[i])[0]].normal.w > 1.5;
		least = mix(least, max(least, folded ? EAR : BULGE), smoothstep(0.001, 0.005, gone));
	} else {
		least = max(least, BULGE);
	}
	float loose = 1.0 - laid[i].w;
	places[i].xyz -= way * min(off - least, 0.0) * loose;
	if (of_head) {
		// What has hardly left its place beside the head is where it was combed.
		vec3 combed_here = mat3(frame.hair) * laid[i].xyz;
		if (gone < LIFTED && samples[closest(combed_here, 1.0, nearest[i])[0]].normal.w > 1.5) {
			// Out of an ear it goes straight away from the head first: guides.py keeps that way free. To a side are folds.
			vec3 lifted = combed_here + normalize(combed_here) * gone;
			places[i].xyz = mix(lifted, places[i].xyz, smoothstep(0.6 * LIFTED, LIFTED, gone));
		} else {
			places[i].xyz = mix(combed_here, places[i].xyz, smoothstep(0.001, 0.004, distance(places[i].xyz, combed_here)));
		}
		// Unless the neck has turned in there since.
		uvec4 beside = closest(places[i].xyz, 1.0, nearest[i]);
		for (int k = 0; k < TOUCH; k++) {
			Sample other = samples[beside[k]];
			vec3 from = places[i].xyz - other.place.xyz;
			float above = dot(from, other.normal.xyz);
			if (other.normal.w < 0.5 && above < BULGE && above > -DEEP && length(from - above * other.normal.xyz) < BESIDE) {
				places[i].xyz += other.normal.xyz * (BULGE - above) * loose;
			}
		}
		return;
	}
	// In a corner, as where a collar stands on a neck, the closest is only one side of it. And where the skin of the head
	// goes under that of the neck, both together would be too deep.
	uvec4 close = closest(places[i].xyz, 1.0, nearest[i]);
	Sample one = samples[close[0]];
	for (int k = 0; k < TOUCH; k++) {
		Sample other = samples[close[k]];
		vec3 to = other.place.xyz - one.place.xyz;
		float alike = dot(one.normal.xyz, other.normal.xyz);
		if (k > 0 && (other.normal.w > 0.5 || alike > 0.2 || alike < -0.5 || dot(to, one.normal.xyz) < 0.0 || dot(to, other.normal.xyz) > 0.0)) {
			continue;
		}
		vec3 from = places[i].xyz - other.place.xyz;
		float above = dot(from, other.normal.xyz);
		float need = k > 0 ? BULGE : LEAST;
		if (above < need && length(from - above * other.normal.xyz) < BESIDE) {
			places[i].xyz += other.normal.xyz * (need - above) * loose;
		}
	}
}
#endif

#ifdef SHOW
void main() {
	int guide = int(gl_GlobalInvocationID.x);
	int count = frame.counts.y;
	if (guide >= frame.counts.x) {
		return;
	}
	int from = guide * count;
	vec4 next = quaternion(mat3(frame.hair));
	// What the other strands follow: how each point has turned and moved from the combed shape, in the hair's own axes and size.
	vec4 back = vec4(-next.xyz, next.w);
	vec4 axes = vec4(0.0, 0.0, 0.0, 1.0);
	vec4 shown = axes;
	for (int i = 0; i < count; i++) {
		vec3 rest = combed[from + i].xyz;
		vec3 here = turn(back, places[from + i].xyz);
		vec4 old = axes;
		if (i + 1 < count) {
			vec3 combed_way = normalize(combed[from + i + 1].xyz - rest);
			vec3 way = normalize(turn(back, places[from + i + 1].xyz) - here);
			vec4 bend = between(turn(axes, combed_way), way);
			// Where a guide is folded up, what lies beside it would be flung about.
			if (i > 0 && bend.w < cos(0.5 * FOLD)) {
				bend = vec4(normalize(bend.xyz + 1e-9) * sin(0.5 * FOLD), cos(0.5 * FOLD));
			}
			axes = normalize(turned(bend, axes));
		}
		vec4 middle = normalize(old + axes * (dot(old, axes) < 0.0 ? -1.0 : 1.0));
		middle = i == 0 ? axes : middle;
		middle = dot(middle, shown) < 0.0 ? -middle : middle;
		shown = middle;
		imageStore(turns, ivec2(i, guide), middle);
		imageStore(shifts, ivec2(i, guide), vec4((here - turn(middle, rest)) / frame.more.w, 0.0));
		vec4 ground = vec4(0.0);
		// Not the head: hair grows out of that, and lies on it as it was combed.
		if (frame.counts.z > 0 && samples[nearest[from + i][0]].normal.w < 0.5) {
			vec3 off_way;
			vec3 goes;
			float off = off_skin(places[from + i].xyz, nearest[from + i], 1.0, off_way, goes);
			off_way = turn(back, off_way);
			ground = vec4(off_way, (dot(off_way, here) - off) / frame.more.w) * (1.0 - smoothstep(0.5 * OVER, OVER, off));
		}
		imageStore(grounds, ivec2(i, guide), ground);
	}
}
#endif
