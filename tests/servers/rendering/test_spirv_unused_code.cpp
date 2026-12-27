/**************************************************************************/
/*  test_spirv_unused_code.cpp                                            */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#include "tests/test_macros.h"

TEST_FORCE_LINK(test_spirv_unused_code)

#include "modules/modules_enabled.gen.h" // For glslang.

#if defined(VULKAN_ENABLED) && defined(MODULE_GLSLANG_ENABLED)

#include "core/templates/hash_set.h"
#include "drivers/vulkan/spirv_unused_code.h"

#include "modules/glslang/shader_compile.h"

#include <thirdparty/spirv-headers/include/spirv/unified1/spirv.h>

namespace TestSpirvUnusedCode {

struct Code {
	LocalVector<uint32_t> before;
	LocalVector<uint32_t> after;

	static uint32_t count(const LocalVector<uint32_t> &p_code, uint32_t p_op) {
		uint32_t found = 0;
		for (uint32_t at = 5; at < p_code.size(); at += p_code[at] >> 16) {
			found += (p_code[at] & 0xFFFF) == p_op ? 1 : 0;
		}
		return found;
	}
	// Whether everything that has a name is still there.
	bool names_are_defined() const {
		HashSet<uint32_t> defined;
		for (uint32_t at = 5; at < after.size(); at += after[at] >> 16) {
			const uint32_t op = after[at] & 0xFFFF;
			const bool first = op == SpvOpLabel || op == SpvOpExtInstImport || (op >= SpvOpTypeVoid && op <= SpvOpTypeForwardPointer);
			if (first || (op >= SpvOpConstantTrue && (after[at] >> 16) > 2 && op != SpvOpStore && op != SpvOpDecorate && op != SpvOpMemberDecorate)) {
				defined.insert(after[at + (first ? 1 : 2)]);
			}
		}
		for (uint32_t at = 5; at < after.size(); at += after[at] >> 16) {
			if ((after[at] & 0xFFFF) == SpvOpName && !defined.has(after[at + 1])) {
				return false;
			}
		}
		return true;
	}
	uint32_t had(uint32_t p_op) const { return count(before, p_op); }
	uint32_t has(uint32_t p_op) const { return count(after, p_op); }
};

Code clean(const String &p_functions, const String &p_main, uint32_t p_constant = 0) {
	const String source = "#version 450\n"
						  "layout(location = 0) in vec2 uv;\n"
						  "layout(location = 0) out vec4 color;\n"
						  "layout(constant_id = 3) const uint bits = 0;\n"
						  "layout(set = 0, binding = 0) uniform sampler2D picture;\n" +
			p_functions + "\nvoid main() {\n" + p_main + "\n}\n";
	String error;
	const Vector<uint8_t> spirv = compile_glslang_shader(RenderingDeviceCommons::SHADER_STAGE_FRAGMENT, source, RenderingDeviceCommons::SHADER_LANGUAGE_VULKAN_VERSION_1_1, RenderingDeviceCommons::SHADER_SPIRV_VERSION_1_3, &error);
	REQUIRE_MESSAGE(!spirv.is_empty(), error);
	Code code;
	code.before.resize(spirv.size() / sizeof(uint32_t));
	memcpy(code.before.ptr(), spirv.ptr(), spirv.size());
	const SpirvUnusedCode::Constant constant = { 3, p_constant };
	REQUIRE(SpirvUnusedCode::remove(code.before.ptr(), code.before.size(), &constant, 1, code.after));
	CHECK(code.names_are_defined());
	return code;
}

TEST_CASE("[SpirvUnusedCode] What nothing reads goes, what cuts holes stays") {
	const Code code = clean(
			"float noise(vec2 p) { return fract(sin(dot(p, vec2(12.9, 78.2))) * 43758.5); }",
			"vec3 wall = texture(picture, uv).rgb;\n"
			"for (int i = 0; i < 4; i++) { wall += texture(picture, uv * float(i)).rgb; }\n"
			"if (noise(uv) > 0.5) { discard; }\n"
			"if (wall.r > 0.5) { wall *= 2.0; }\n"
			"color = vec4(uv, 0.0, 1.0);");
	CHECK(code.had(SpvOpImageSampleImplicitLod) == 2);
	CHECK(code.has(SpvOpImageSampleImplicitLod) == 0);
	CHECK(code.has(SpvOpLoopMerge) == 0);
	CHECK(code.has(SpvOpSelectionMerge) == 1);
	CHECK(code.has(SpvOpKill) == 1);
	CHECK(code.has(SpvOpFunction) == 2);
}

TEST_CASE("[SpirvUnusedCode] A value is only needed by what comes after it") {
	const Code code = clean("",
			"float edge = uv.x;\n"
			"if (edge > 0.5) { discard; }\n"
			"edge = texture(picture, uv).r;\n"
			"color = vec4(1.0);");
	CHECK(code.has(SpvOpImageSampleImplicitLod) == 0);
	CHECK(code.has(SpvOpKill) == 1);
}

TEST_CASE("[SpirvUnusedCode] In a loop, what comes later is read the next time around") {
	const Code code = clean("",
			"float edge = uv.x;\n"
			"for (int i = 0; i < 4; i++) {\n"
			"	if (edge > 0.5) { discard; }\n"
			"	edge = texture(picture, uv * float(i)).r;\n"
			"}\n"
			"color = vec4(1.0);");
	CHECK(code.has(SpvOpImageSampleImplicitLod) == 1);
	CHECK(code.has(SpvOpLoopMerge) == 1);
}

TEST_CASE("[SpirvUnusedCode] A branch that leaves a loop decides about the rest of it") {
	const Code code = clean("",
			"float sum = 0.0;\n"
			"for (int i = 0; i < 4; i++) {\n"
			"	if (texture(picture, uv * float(i)).r > 0.5) { break; }\n"
			"	sum += uv.y;\n"
			"}\n"
			"color = vec4(sum);");
	CHECK(code.has(SpvOpImageSampleImplicitLod) == 1);
}

TEST_CASE("[SpirvUnusedCode] What a function hands back through a parameter, or leaves in a global, counts") {
	const String functions = "float kept = 0.0;\n"
							 "void split(vec2 p, out float a, out float b) { a = texture(picture, p).r; b = textureLod(picture, p, 1.0).r; }\n"
							 "void keep(float v) { kept = textureGrad(picture, vec2(v), uv, uv).r; }";
	const Code read = clean(functions, "float a, b;\nsplit(uv, a, b);\nkeep(uv.x);\ncolor = vec4(a, kept, 0.0, 1.0);");
	CHECK(read.has(SpvOpImageSampleImplicitLod) == 1);
	CHECK(read.has(SpvOpImageSampleExplicitLod) == 1);
	const Code unread = clean(functions, "float a, b;\nsplit(uv, a, b);\nkeep(uv.x);\ncolor = vec4(1.0);");
	CHECK(unread.has(SpvOpImageSampleImplicitLod) == 0);
	CHECK(unread.has(SpvOpImageSampleExplicitLod) == 0);
	CHECK(unread.has(SpvOpFunction) == 1);
}

TEST_CASE("[SpirvUnusedCode] A known constant settles a branch, and what led to the other side goes") {
	const String functions = "uint get_bits() { return bits; }\nbool plain() { return ((get_bits() >> 2) & 1U) != 0; }";
	const String main = "vec4 rich = texture(picture, uv);\n"
						"vec4 result;\n"
						"if (plain()) { result = vec4(uv, 0.0, 1.0); } else { result = rich; }\n"
						"color = vec4(result.rgb, plain() ? 1.0 : result.a);";
	const Code plain = clean(functions, main, 4);
	CHECK(plain.has(SpvOpImageSampleImplicitLod) == 0);
	CHECK(plain.has(SpvOpBranchConditional) == 0);
	CHECK(plain.has(SpvOpSelectionMerge) == 0);
	CHECK(plain.has(SpvOpFunction) == 1);
	const Code rich = clean(functions, main, 2);
	CHECK(rich.has(SpvOpImageSampleImplicitLod) == 1);
	CHECK(rich.has(SpvOpBranchConditional) == 0);
	const Code kills = clean(functions, "if (plain()) { discard; }\ncolor = texture(picture, uv);", 4);
	CHECK(kills.has(SpvOpKill) == 1);
	CHECK(kills.has(SpvOpImageSampleImplicitLod) == 0);
}

TEST_CASE("[SpirvUnusedCode] A function that only switched off code calls leaves nothing behind") {
	const Code code = clean(
			"float kept = 0.0;\n"
			"void split(vec2 p, out float a) { a = texture(picture, p).r; }\n"
			"void fill() { float inner; split(uv, inner); kept = inner; }",
			"if (bits != 0) { fill(); }\n"
			"color = vec4(kept);");
	CHECK(code.had(SpvOpFunction) == 3);
	CHECK(code.has(SpvOpFunction) == 1);
	CHECK(code.has(SpvOpImageSampleImplicitLod) == 0);
}

TEST_CASE("[SpirvUnusedCode] What is not known is left alone") {
	LocalVector<uint32_t> result;
	const uint32_t nothing[] = { SpvMagicNumber, 0x10300, 0, 8, 0 };
	CHECK_FALSE(SpirvUnusedCode::remove(nothing, 5, nullptr, 0, result));
	const uint32_t cut_short[] = { SpvMagicNumber, 0x10300, 0, 8, 0, (9 << 16) | SpvOpFunction };
	CHECK_FALSE(SpirvUnusedCode::remove(cut_short, 6, nullptr, 0, result));
	CHECK(result.is_empty());
}

} // namespace TestSpirvUnusedCode

#endif // VULKAN_ENABLED && MODULE_GLSLANG_ENABLED
