/**************************************************************************/
/*  spirv_unused_code.cpp                                                 */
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

#include "spirv_unused_code.h"

#include <thirdparty/spirv-headers/include/spirv/unified1/spirv.h>

#include <cstring>

namespace {

constexpr uint32_t NONE = UINT32_MAX;
constexpr uint32_t HEADER_WORDS = 5;
constexpr uint32_t GLSL_STD_450_MODF = 35;
constexpr uint32_t GLSL_STD_450_FREXP = 51;

enum class Kind {
	UNKNOWN,
	VALUE, // Only makes its result.
	EFFECT, // Does something that can be seen from outside.
	LOAD,
	STORE,
	VARIABLE,
	CALL,
	PHI,
	MERGE,
	TERMINATOR,
	SKIPPED, // Debug lines.
};

struct Instruction {
	uint32_t offset = 0;
	uint16_t op = 0;
	uint16_t words = 0;
	uint32_t block = 0;
	Kind kind = Kind::UNKNOWN;
	bool live = false;
	uint32_t picked = 0; // For a selection between two values by a known constant: the one it is.
};

// A selection or a loop: the blocks from its header up to, and without, its merge block.
struct Construct {
	uint32_t header = 0;
	uint32_t merge = 0;
	uint32_t continue_target = NONE;
	uint32_t parent = NONE;
	bool loop = false;
	bool folded = false; // A known constant decides, so it is no choice.
	bool any_order = false; // Its blocks don't run in the order they are written in.
	bool live = false;
	LocalVector<uint32_t> exits; // Blocks inside whose branch decides what else of the construct runs.
};

struct Block {
	uint32_t label = 0;
	uint32_t first = 0;
	uint32_t terminator = 0;
	uint32_t merge = NONE; // The merge instruction.
	uint32_t own = NONE; // The construct it is the header of.
	uint32_t inside = NONE; // The innermost construct it is in, not counting its own.
	uint32_t taken = 0; // The label its branch goes to, when a known constant decides.
	bool reachable = false;
};

// A variable only this shader sees, or a parameter that points to one. A call counts as a store to every variable it gets a pointer to.
struct Variable {
	LocalVector<uint32_t> stores;
	bool global = false; // Every function sees it, and it outlives them.
	bool wanted = false; // For a parameter: what is stored through it is read by a caller.
};

struct Function {
	uint32_t offset = 0;
	uint32_t id = 0;
	uint32_t first_block = 0;
	uint32_t end_block = 0;
	LocalVector<uint32_t> parameters; // Offsets.
	LocalVector<uint32_t> calls; // The calls of this function.
	LocalVector<uint32_t> returns; // Those that decide what else runs, or give a value.
	bool live = false;
	bool called = false; // From the start of the shader, by whatever way.
	bool has_effect = false; // It can't be left out wherever it is called.
};

bool is_value(uint32_t p_op) {
	return p_op == SpvOpUndef || p_op == SpvOpExtInst || p_op == SpvOpAccessChain || p_op == SpvOpInBoundsAccessChain ||
			(p_op >= SpvOpVectorExtractDynamic && p_op <= SpvOpTranspose) || p_op == SpvOpSampledImage ||
			(p_op >= SpvOpImageSampleImplicitLod && p_op <= SpvOpImageRead) || p_op == SpvOpImage ||
			(p_op >= SpvOpImageQuerySizeLod && p_op <= SpvOpImageQuerySamples) ||
			(p_op >= SpvOpConvertFToU && p_op <= SpvOpFConvert) || p_op == SpvOpQuantizeToF16 || p_op == SpvOpBitcast ||
			(p_op >= SpvOpSNegate && p_op <= SpvOpSMulExtended) || (p_op >= SpvOpAny && p_op <= SpvOpFUnordGreaterThanEqual) ||
			(p_op >= SpvOpShiftRightLogical && p_op <= SpvOpBitCount) || (p_op >= SpvOpDPdx && p_op <= SpvOpFwidthCoarse) ||
			(p_op >= SpvOpGroupNonUniformElect && p_op <= SpvOpGroupNonUniformQuadSwap) || p_op == SpvOpCopyLogical ||
			p_op == SpvOpIsHelperInvocationEXT;
}

Kind kind_of(uint32_t p_op) {
	if (is_value(p_op)) {
		return Kind::VALUE;
	}
	switch (p_op) {
		case SpvOpLoad:
			return Kind::LOAD;
		case SpvOpStore:
			return Kind::STORE;
		case SpvOpVariable:
			return Kind::VARIABLE;
		case SpvOpFunctionCall:
			return Kind::CALL;
		case SpvOpPhi:
			return Kind::PHI;
		case SpvOpSelectionMerge:
		case SpvOpLoopMerge:
			return Kind::MERGE;
		case SpvOpBranch:
		case SpvOpBranchConditional:
		case SpvOpSwitch:
		case SpvOpKill:
		case SpvOpReturn:
		case SpvOpReturnValue:
		case SpvOpUnreachable:
		case SpvOpTerminateInvocation:
			return Kind::TERMINATOR;
		case SpvOpLine:
		case SpvOpNoLine:
			return Kind::SKIPPED;
		case SpvOpImageWrite:
		case SpvOpImageTexelPointer:
		case SpvOpControlBarrier:
		case SpvOpMemoryBarrier:
		case SpvOpDemoteToHelperInvocation:
		case SpvOpBeginInvocationInterlockEXT:
		case SpvOpEndInvocationInterlockEXT:
			return Kind::EFFECT;
		default:
			break;
	}
	if (p_op >= SpvOpAtomicLoad && p_op <= SpvOpAtomicXor) {
		return Kind::EFFECT;
	}
	return Kind::UNKNOWN;
}

// The words of an instruction that are ids it needs, without its type (types are never removed) and without labels.
template <typename F>
void for_each_use(const uint32_t *p_words, uint32_t p_op, uint32_t p_count, F &&p_use) {
	uint32_t from = 3;
	uint32_t to = p_count;
	uint32_t literal = NONE; // One word in between that is a number.
	switch (p_op) {
		case SpvOpLoad:
		case SpvOpCompositeExtract:
			to = 4;
			break;
		case SpvOpStore:
			from = 1;
			to = 3;
			break;
		case SpvOpVariable:
		case SpvOpFunctionCall:
			from = 4;
			break;
		case SpvOpVectorShuffle:
		case SpvOpCompositeInsert:
			to = 5;
			break;
		case SpvOpExtInst:
			from = 5;
			break;
		case SpvOpImageSampleImplicitLod:
		case SpvOpImageSampleExplicitLod:
		case SpvOpImageSampleProjImplicitLod:
		case SpvOpImageSampleProjExplicitLod:
		case SpvOpImageFetch:
		case SpvOpImageRead:
			literal = 5;
			break;
		case SpvOpImageSampleDrefImplicitLod:
		case SpvOpImageSampleDrefExplicitLod:
		case SpvOpImageSampleProjDrefImplicitLod:
		case SpvOpImageSampleProjDrefExplicitLod:
		case SpvOpImageGather:
		case SpvOpImageDrefGather:
			literal = 6;
			break;
		case SpvOpImageWrite:
			from = 1;
			literal = 4;
			break;
		case SpvOpGroupNonUniformBallotBitCount:
			literal = 4;
			break;
		case SpvOpControlBarrier:
		case SpvOpMemoryBarrier:
		case SpvOpAtomicStore:
			from = 1;
			break;
		case SpvOpBranchConditional:
		case SpvOpSwitch:
		case SpvOpReturnValue:
			from = 1;
			to = 2;
			break;
		case SpvOpPhi:
			for (uint32_t i = 3; i + 1 < p_count; i += 2) {
				p_use(p_words[i]);
			}
			return;
		case SpvOpBranch:
		case SpvOpKill:
		case SpvOpReturn:
		case SpvOpUnreachable:
		case SpvOpTerminateInvocation:
		case SpvOpDemoteToHelperInvocation:
		case SpvOpBeginInvocationInterlockEXT:
		case SpvOpEndInvocationInterlockEXT:
			return;
		default:
			if (p_op >= SpvOpGroupNonUniformIAdd && p_op <= SpvOpGroupNonUniformLogicalXor) {
				literal = 4;
			}
			break;
	}
	for (uint32_t i = from; i < MIN(to, p_count); i++) {
		if (i != literal) {
			p_use(p_words[i]);
		}
	}
}

class Remover {
	const uint32_t *code = nullptr;
	const SpirvUnusedCode::Constant *constants = nullptr;
	uint32_t constant_count = 0;
	uint32_t word_count = 0;
	uint32_t glsl_ext = 0;
	uint32_t entry = 0; // The id of the function the shader starts with.
	uint32_t functions_start = 0;

	LocalVector<Function> functions;
	LocalVector<Instruction> instructions;
	LocalVector<Block> blocks;
	LocalVector<Construct> constructs;
	LocalVector<Variable> variables;
	LocalVector<uint32_t> definition; // By id: the instruction of the function that makes it.
	LocalVector<uint32_t> block_of_label; // By id.
	LocalVector<uint32_t> function_of; // By id: the function with this id, or the one a parameter is of.
	LocalVector<uint32_t> variable_of; // By id.
	LocalVector<uint32_t> constant_ids; // Of the constants we were given: the id each one has here.
	LocalVector<uint32_t> constant_of; // By id: where a constant is declared.
	LocalVector<uint32_t> work;

	const uint32_t *words(const Instruction &p_instruction) const { return code + p_instruction.offset; }

	template <typename F>
	void for_each_need(const Instruction &p_instruction, F &&p_use) const;
	bool parse();
	void fold();
	bool evaluate(uint32_t p_id, uint32_t &r_value, uint32_t p_depth = 0) const;
	bool evaluate(uint32_t p_op, const uint32_t *p_operands, uint32_t p_count, uint32_t &r_value, uint32_t p_depth) const;
	bool is_edge(uint32_t p_from, uint32_t p_to) const;
	bool mark_called(uint32_t p_function);
	bool build_constructs();
	bool add_edge(uint32_t p_from, uint32_t p_to);
	bool build_variables();
	bool is_inside(uint32_t p_block, uint32_t p_construct) const {
		return p_construct == NONE || (p_block >= constructs[p_construct].header && p_block < constructs[p_construct].merge);
	}
	uint32_t base_of(uint32_t p_pointer) const;
	bool runs_after(uint32_t p_store, uint32_t p_load) const;

	void need(uint32_t p_instruction) {
		if (!instructions[p_instruction].live) {
			instructions[p_instruction].live = true;
			work.push_back(p_instruction);
		}
	}
	uint32_t function_of_block(uint32_t p_block) const;
	void add_variable(uint32_t p_id, bool p_global);
	void need_stores_before(uint32_t p_variable, uint32_t p_load);
	void need_store(uint32_t p_variable, uint32_t p_store);
	void need_calls(uint32_t p_function);
	void need_function(uint32_t p_function);
	void need_construct(uint32_t p_construct);
	void need_block(uint32_t p_block);
	void spread();
	void write(LocalVector<uint32_t> &r_code) const;

public:
	bool run(const uint32_t *p_code, uint32_t p_word_count, const SpirvUnusedCode::Constant *p_constants, uint32_t p_constant_count, LocalVector<uint32_t> &r_code);
};

void Remover::add_variable(uint32_t p_id, bool p_global) {
	variable_of[p_id] = variables.size();
	Variable variable;
	variable.global = p_global;
	variables.push_back(variable);
}

bool Remover::parse() {
	if (word_count <= HEADER_WORDS || code[0] != SpvMagicNumber) {
		return false;
	}
	const uint32_t bound = code[3];
	for (LocalVector<uint32_t> *by_id : { &definition, &block_of_label, &function_of, &variable_of, &constant_of }) {
		by_id->resize(bound);
		for (uint32_t &entry_of_id : *by_id) {
			entry_of_id = NONE;
		}
	}
	constant_ids.resize_initialized(constant_count);
	LocalVector<bool> own_pointer_type; // By id: a pointer to what only this shader sees.
	own_pointer_type.resize_initialized(bound);

	bool in_function = false;
	bool in_block = false;
	for (uint32_t at = HEADER_WORDS; at < word_count;) {
		const uint32_t op = code[at] & 0xFFFF;
		const uint32_t count = code[at] >> 16;
		if (count == 0 || at + count > word_count) {
			return false;
		}
		const uint32_t offset = at;
		const uint32_t *w = &code[offset];
		at += count;

		if (op == SpvOpFunction) {
			if (in_function) {
				return false;
			}
			in_function = true;
			if (functions_start == 0) {
				functions_start = offset;
			}
			function_of[w[2]] = functions.size();
			Function function;
			function.offset = offset;
			function.id = w[2];
			function.first_block = blocks.size();
			functions.push_back(function);
			continue;
		}
		if (!in_function) {
			if (functions_start != 0) {
				return false;
			}
			if (op == SpvOpEntryPoint) {
				if (entry != 0) {
					return false;
				}
				entry = w[2];
			} else if (op == SpvOpExtInstImport && strcmp((const char *)&w[2], "GLSL.std.450") == 0) {
				glsl_ext = w[1];
			} else if (op == SpvOpTypePointer) {
				own_pointer_type[w[1]] = w[2] == SpvStorageClassFunction || w[2] == SpvStorageClassPrivate;
			} else if ((op >= SpvOpConstantTrue && op <= SpvOpConstant) || (op >= SpvOpSpecConstantTrue && op <= SpvOpSpecConstantOp)) {
				constant_of[w[2]] = offset;
			} else if (op == SpvOpVariable && w[3] == SpvStorageClassPrivate) {
				add_variable(w[2], true);
			} else if (op == SpvOpDecorate && w[2] == SpvDecorationSpecId) {
				for (uint32_t i = 0; i < constant_count; i++) {
					if (constants[i].id == w[3]) {
						constant_ids[i] = w[1];
					}
				}
			} else if (op == SpvOpGroupDecorate || op == SpvOpGroupMemberDecorate) {
				return false;
			}
			continue;
		}
		if (op == SpvOpFunctionEnd) {
			Function &function = functions[functions.size() - 1];
			function.end_block = blocks.size();
			if (in_block || function.end_block == function.first_block) {
				return false;
			}
			in_function = false;
			continue;
		}
		if (op == SpvOpFunctionParameter) {
			functions[functions.size() - 1].parameters.push_back(offset);
			function_of[w[2]] = functions.size() - 1;
			if (own_pointer_type[w[1]]) {
				add_variable(w[2], false);
			}
			continue;
		}
		if (op == SpvOpLabel) {
			if (in_block) {
				return false;
			}
			in_block = true;
			block_of_label[w[1]] = blocks.size();
			Block block;
			block.label = w[1];
			block.first = instructions.size();
			blocks.push_back(block);
			continue;
		}

		Instruction instruction;
		instruction.offset = offset;
		instruction.op = op;
		instruction.words = count;
		instruction.kind = kind_of(op);
		if (instruction.kind == Kind::SKIPPED) {
			continue;
		}
		if (instruction.kind == Kind::UNKNOWN || !in_block) {
			return false;
		}
		if (op == SpvOpExtInst && (w[3] != glsl_ext || w[4] == GLSL_STD_450_MODF || w[4] == GLSL_STD_450_FREXP)) {
			return false; // Those two write through a pointer.
		}
		instruction.block = blocks.size() - 1;

		const uint32_t index = instructions.size();
		switch (instruction.kind) {
			case Kind::MERGE:
				blocks[instruction.block].merge = index;
				break;
			case Kind::TERMINATOR:
				blocks[instruction.block].terminator = index;
				in_block = false;
				break;
			case Kind::STORE:
				break;
			case Kind::EFFECT:
				if (op == SpvOpImageTexelPointer || (op >= SpvOpAtomicLoad && op <= SpvOpAtomicXor && op != SpvOpAtomicStore)) {
					definition[w[2]] = index;
				}
				break;
			default:
				definition[w[2]] = index;
				if (op == SpvOpVariable) {
					add_variable(w[2], false);
				}
				break;
		}
		instructions.push_back(instruction);
	}
	return !in_function && entry != 0 && function_of[entry] != NONE;
}

bool Remover::evaluate(uint32_t p_op, const uint32_t *p_operands, uint32_t p_count, uint32_t &r_value, uint32_t p_depth) const {
	uint32_t v[2] = {};
	for (uint32_t i = 0; i < p_count; i++) {
		if (i >= 2 || !evaluate(p_operands[i], v[i], p_depth + 1)) {
			return false;
		}
	}
	switch (p_op) {
		case SpvOpShiftRightLogical:
			r_value = v[1] < 32 ? v[0] >> v[1] : 0;
			return v[1] < 32;
		case SpvOpBitwiseAnd:
			r_value = v[0] & v[1];
			return true;
		case SpvOpBitwiseOr:
			r_value = v[0] | v[1];
			return true;
		case SpvOpIEqual:
		case SpvOpLogicalEqual:
			r_value = v[0] == v[1];
			return true;
		case SpvOpINotEqual:
		case SpvOpLogicalNotEqual:
			r_value = v[0] != v[1];
			return true;
		case SpvOpLogicalNot:
			r_value = v[0] == 0;
			return true;
		case SpvOpLogicalAnd:
			r_value = v[0] && v[1];
			return true;
		case SpvOpLogicalOr:
			r_value = v[0] || v[1];
			return true;
		default:
			return false;
	}
}

// What the renderer asks of its specialization constants: whether bits of them are set. Whole numbers of 32 bits and booleans.
bool Remover::evaluate(uint32_t p_id, uint32_t &r_value, uint32_t p_depth) const {
	if (p_depth > 16) {
		return false;
	}
	if (constant_of[p_id] != NONE) {
		const uint32_t *w = &code[constant_of[p_id]];
		switch (w[0] & 0xFFFF) {
			case SpvOpConstantTrue:
			case SpvOpConstantFalse:
				r_value = (w[0] & 0xFFFF) == SpvOpConstantTrue;
				return true;
			case SpvOpConstant:
				r_value = w[3];
				return (w[0] >> 16) == 4;
			case SpvOpSpecConstant:
			case SpvOpSpecConstantTrue:
			case SpvOpSpecConstantFalse:
				for (uint32_t i = 0; i < constant_count; i++) {
					if (constant_ids[i] == p_id) {
						r_value = constants[i].value;
						return true;
					}
				}
				return false;
			case SpvOpSpecConstantOp:
				return evaluate(w[3], w + 4, (w[0] >> 16) - 4, r_value, p_depth);
			default:
				return false;
		}
	}
	if (definition[p_id] == NONE) {
		return false;
	}
	const Instruction &instruction = instructions[definition[p_id]];
	const uint32_t *w = words(instruction);
	if (instruction.kind == Kind::CALL) {
		// Each constant has a function that asks for it: one block, no parameters.
		const uint32_t called = function_of[w[3]];
		if (called == NONE || instruction.words != 4 || functions[called].end_block != functions[called].first_block + 1) {
			return false;
		}
		const Instruction &end = instructions[blocks[functions[called].first_block].terminator];
		return end.op == SpvOpReturnValue && evaluate(words(end)[1], r_value, p_depth + 1);
	}
	return instruction.kind == Kind::VALUE && evaluate(instruction.op, w + 3, instruction.words - 3, r_value, p_depth);
}

void Remover::fold() {
	for (Instruction &instruction : instructions) {
		const uint32_t *w = words(instruction);
		uint32_t value = 0;
		if (instruction.op == SpvOpSelect && evaluate(w[3], value)) {
			instruction.picked = w[value ? 4 : 5];
		} else if (instruction.op == SpvOpBranchConditional) {
			Block &block = blocks[instruction.block];
			if (block.merge != NONE && instructions[block.merge].op == SpvOpSelectionMerge && evaluate(w[1], value)) {
				block.taken = w[value ? 2 : 3];
			}
		}
	}
}

bool Remover::is_edge(uint32_t p_from, uint32_t p_to) const {
	return blocks[p_from].reachable && (blocks[p_from].taken == 0 || blocks[p_from].taken == blocks[p_to].label);
}

// The ids an instruction needs, now that some choices are known.
template <typename F>
void Remover::for_each_need(const Instruction &p_instruction, F &&p_use) const {
	const uint32_t *w = words(p_instruction);
	if (p_instruction.picked != 0) {
		p_use(p_instruction.picked);
	} else if (p_instruction.kind == Kind::PHI) {
		for (uint32_t i = 3; i + 1 < p_instruction.words; i += 2) {
			if (is_edge(block_of_label[w[i + 1]], p_instruction.block)) {
				p_use(w[i]);
			}
		}
	} else if (p_instruction.kind != Kind::TERMINATOR || blocks[p_instruction.block].taken == 0) {
		for_each_use(w, p_instruction.op, p_instruction.words, p_use);
	}
}

uint32_t Remover::function_of_block(uint32_t p_block) const {
	uint32_t function = 0;
	while (p_block >= functions[function].end_block) {
		function++;
	}
	return function;
}

// Everything here leans on the blocks of a selection or a loop lying together, between its header and its merge block, entered through the
// header alone. That is how glslang writes them. Anything else is left alone.
bool Remover::build_constructs() {
	LocalVector<uint32_t> open;
	uint32_t function = 0;
	for (uint32_t b = 0; b < blocks.size(); b++) {
		if (b == functions[function].end_block) {
			function++;
			open.clear();
		}
		while (!open.is_empty() && constructs[open[open.size() - 1]].merge <= b) {
			open.resize(open.size() - 1);
		}
		const uint32_t outer = open.is_empty() ? NONE : open[open.size() - 1];
		blocks[b].inside = outer;
		if (blocks[b].merge == NONE) {
			continue;
		}
		const Instruction &merge = instructions[blocks[b].merge];
		Construct construct;
		construct.header = b;
		construct.merge = block_of_label[words(merge)[1]];
		construct.parent = outer;
		construct.loop = merge.op == SpvOpLoopMerge;
		if (construct.loop) {
			construct.continue_target = block_of_label[words(merge)[2]];
		}
		if (construct.merge == NONE || construct.merge <= b || construct.merge >= functions[function].end_block || (outer != NONE && construct.merge > constructs[outer].merge)) {
			return false;
		}
		if (construct.loop && (construct.continue_target == NONE || construct.continue_target < b || construct.continue_target >= construct.merge)) {
			return false;
		}
		construct.folded = blocks[b].taken != 0;
		blocks[b].own = constructs.size();
		open.push_back(constructs.size());
		constructs.push_back(construct);
	}

	for (const Function &f : functions) {
		blocks[f.first_block].reachable = true;
	}
	for (uint32_t b = 0; b < blocks.size(); b++) {
		if (!blocks[b].reachable) {
			continue; // Its code goes.
		}
		const Instruction &terminator = instructions[blocks[b].terminator];
		const uint32_t *w = words(terminator);
		switch (terminator.op) {
			case SpvOpBranch:
				if (!add_edge(b, block_of_label[w[1]])) {
					return false;
				}
				break;
			case SpvOpBranchConditional:
			case SpvOpSwitch: {
				if (blocks[b].taken != 0) {
					if (!add_edge(b, block_of_label[blocks[b].taken])) {
						return false;
					}
				} else if (terminator.op == SpvOpBranchConditional) {
					if (!add_edge(b, block_of_label[w[2]]) || !add_edge(b, block_of_label[w[3]])) {
						return false;
					}
				} else {
					for (uint32_t i = 2; i < terminator.words; i += 2) {
						if (!add_edge(b, block_of_label[w[i]])) {
							return false;
						}
					}
				}
				if (blocks[b].own == NONE) {
					// A choice without a merge block of its own leaves a loop, or goes around again.
					uint32_t loop = blocks[b].inside;
					while (loop != NONE && !constructs[loop].loop) {
						loop = constructs[loop].parent;
					}
					if (loop == NONE) {
						return false;
					}
					constructs[loop].exits.push_back(b);
				}
			} break;
			default:
				break;
		}
	}

	for (const Construct &construct : constructs) {
		if (construct.loop && blocks[construct.header].reachable && !blocks[construct.continue_target].reachable && instructions[blocks[construct.header].first].kind == Kind::PHI) {
			return false; // The way back stays in the code, and the phi would need a value for it.
		}
	}
	return true;
}

bool Remover::add_edge(uint32_t p_from, uint32_t p_to) {
	if (p_to == NONE || !is_inside(p_from, blocks[p_to].inside)) {
		// Into the middle of a construct, unless it is the way back to the start of a loop.
		return false;
	}
	if (p_to <= p_from) {
		const uint32_t loop = blocks[p_to].own;
		if (loop != NONE && constructs[loop].loop && is_inside(p_from, loop)) {
			constructs[loop].any_order = true;
			return true;
		}
		// The default case is written before the others, also when the last of them runs on into it.
		const uint32_t choice = blocks[p_to].inside;
		if (choice == NONE || blocks[p_from].own != NONE || blocks[p_from].inside != choice || instructions[blocks[constructs[choice].header].terminator].op != SpvOpSwitch) {
			return false;
		}
		constructs[choice].any_order = true;
		return true;
	}
	blocks[p_to].reachable = true;

	// The innermost construct whose choice this block follows.
	const uint32_t innermost = blocks[p_from].own != NONE ? blocks[p_from].own : blocks[p_from].inside;
	bool known = innermost == NONE || is_inside(p_to, innermost) || constructs[innermost].merge == p_to;
	for (uint32_t c = innermost; c != NONE; c = constructs[c].parent) {
		Construct &construct = constructs[c];
		const bool leaves = construct.merge == p_to && (construct.loop || c != innermost);
		if (leaves || (construct.loop && construct.continue_target == p_to)) {
			construct.exits.push_back(p_from);
			known = true;
		}
	}
	return known;
}

uint32_t Remover::base_of(uint32_t p_pointer) const {
	while (true) {
		const uint32_t at = definition[p_pointer];
		if (at == NONE || instructions[at].op == SpvOpVariable) {
			return p_pointer;
		}
		const Instruction &instruction = instructions[at];
		if (instruction.op != SpvOpAccessChain && instruction.op != SpvOpInBoundsAccessChain && instruction.op != SpvOpCopyObject) {
			return NONE;
		}
		p_pointer = words(instruction)[3];
	}
}

bool Remover::build_variables() {
	if (!mark_called(function_of[entry])) {
		return false;
	}
	for (const Function &function : functions) {
		for (uint32_t b = function.first_block; !function.called && b < function.end_block; b++) {
			blocks[b].reachable = false; // Only code that never runs calls it.
		}
	}

	for (uint32_t i = 0; i < instructions.size(); i++) {
		const Instruction &instruction = instructions[i];
		if (!blocks[instruction.block].reachable) {
			continue;
		}
		const uint32_t *w = words(instruction);
		if (instruction.kind == Kind::LOAD || instruction.kind == Kind::STORE) {
			const uint32_t base = base_of(w[instruction.kind == Kind::LOAD ? 3 : 1]);
			if (base == NONE) {
				return false;
			}
			if (instruction.kind == Kind::STORE && variable_of[base] != NONE) {
				variables[variable_of[base]].stores.push_back(i);
			}
			continue;
		}

		// A pointer to one of our variables may go into a call, and nowhere else.
		const bool chain = instruction.op == SpvOpAccessChain || instruction.op == SpvOpInBoundsAccessChain || instruction.op == SpvOpCopyObject;
		bool known = true;
		for_each_need(instruction, [&](uint32_t p_id) {
			const uint32_t at = definition[p_id];
			const bool pointer = variable_of[p_id] != NONE || (at != NONE && (instructions[at].op == SpvOpAccessChain || instructions[at].op == SpvOpInBoundsAccessChain));
			if (!pointer || (chain && p_id == w[3])) {
				return;
			}
			const uint32_t base = base_of(p_id);
			if (base == NONE) {
				known = false;
			} else if (variable_of[base] != NONE) {
				known = known && instruction.kind == Kind::CALL;
				variables[variable_of[base]].stores.push_back(i);
			}
		});
		if (!known) {
			return false;
		}

		if (instruction.kind == Kind::CALL) {
			const uint32_t called = function_of[w[3]];
			if (functions[called].parameters.size() + 4 != instruction.words) {
				return false;
			}
			functions[called].calls.push_back(i);
		} else if (instruction.op == SpvOpReturnValue || (instruction.op == SpvOpReturn && blocks[instruction.block].inside != NONE)) {
			functions[function_of_block(instruction.block)].returns.push_back(i);
		}
	}

	// What can be seen from outside, wherever it is.
	need_function(function_of[entry]);
	for (uint32_t i = 0; i < instructions.size(); i++) {
		const Instruction &instruction = instructions[i];
		if (!blocks[instruction.block].reachable) {
			continue;
		}
		const bool outside_store = instruction.kind == Kind::STORE && variable_of[base_of(words(instruction)[1])] == NONE;
		if (outside_store || instruction.kind == Kind::EFFECT || instruction.op == SpvOpKill || instruction.op == SpvOpTerminateInvocation) {
			need(i);
			need_calls(function_of_block(instruction.block));
		}
	}
	return true;
}

bool Remover::mark_called(uint32_t p_function) {
	Function &function = functions[p_function];
	if (function.called) {
		return true;
	}
	function.called = true;
	for (uint32_t b = function.first_block; b < function.end_block; b++) {
		for (uint32_t i = blocks[b].first; blocks[b].reachable && i < blocks[b].terminator; i++) {
			if (instructions[i].kind != Kind::CALL) {
				continue;
			}
			const uint32_t id = words(instructions[i])[3];
			if (function_of[id] == NONE || functions[function_of[id]].id != id || !mark_called(function_of[id])) {
				return false;
			}
		}
	}
	return true;
}

// Whether a load can see what a store wrote: it comes later, or both are in one loop.
bool Remover::runs_after(uint32_t p_store, uint32_t p_load) const {
	if (p_load > p_store) {
		return true;
	}
	const uint32_t load_block = instructions[p_load].block;
	const uint32_t store_block = instructions[p_store].block;
	for (uint32_t c = blocks[load_block].own != NONE ? blocks[load_block].own : blocks[load_block].inside; c != NONE; c = constructs[c].parent) {
		if (constructs[c].any_order && is_inside(store_block, c)) {
			return true;
		}
	}
	return false;
}

void Remover::need_stores_before(uint32_t p_variable, uint32_t p_load) {
	for (uint32_t store : variables[p_variable].stores) {
		// A global can be read in one call of a function and written in the next.
		if (variables[p_variable].global || runs_after(store, p_load)) {
			need_store(p_variable, store);
		}
	}
}

void Remover::need_store(uint32_t p_variable, uint32_t p_store) {
	const Instruction &store = instructions[p_store];
	need(p_store);
	if (variables[p_variable].global) {
		need_calls(function_of_block(store.block));
	}
	if (store.kind != Kind::CALL) {
		return;
	}
	const uint32_t *w = words(store);
	const Function &called = functions[function_of[w[3]]];
	for (uint32_t i = 0; i < called.parameters.size(); i++) {
		const uint32_t parameter = variable_of[code[called.parameters[i] + 2]];
		if (parameter == NONE || variables[parameter].wanted || variable_of[base_of(w[4 + i])] != p_variable) {
			continue;
		}
		variables[parameter].wanted = true;
		for (uint32_t inner : variables[parameter].stores) {
			need_store(parameter, inner);
		}
	}
}

void Remover::need_calls(uint32_t p_function) {
	Function &function = functions[p_function];
	if (function.has_effect) {
		return;
	}
	function.has_effect = true;
	for (uint32_t call : function.calls) {
		need(call);
		need_calls(function_of_block(instructions[call].block));
	}
}

void Remover::need_function(uint32_t p_function) {
	Function &function = functions[p_function];
	if (!function.live) {
		function.live = true;
		for (uint32_t i : function.returns) {
			need(i);
		}
	}
}

void Remover::need_construct(uint32_t p_construct) {
	for (uint32_t c = p_construct; c != NONE && !constructs[c].live; c = constructs[c].parent) {
		constructs[c].live = true;
		need(blocks[constructs[c].header].terminator);
		for (uint32_t b : constructs[c].exits) {
			need(blocks[b].terminator);
		}
	}
}

void Remover::need_block(uint32_t p_block) {
	const uint32_t own = blocks[p_block].own;
	if (own != NONE && constructs[own].loop) {
		need_construct(own);
	}
	need_construct(blocks[p_block].inside);
}

void Remover::spread() {
	while (!work.is_empty()) {
		const uint32_t index = work[work.size() - 1];
		work.resize(work.size() - 1);
		const Instruction instruction = instructions[index];
		const uint32_t *w = words(instruction);

		for_each_need(instruction, [&](uint32_t p_id) {
			if (definition[p_id] != NONE) {
				need(definition[p_id]);
			}
		});

		if (instruction.kind == Kind::VARIABLE) {
			continue; // Declared in the first block, which always runs.
		}
		need_block(instruction.block);

		if (instruction.kind == Kind::TERMINATOR) {
			need_construct(blocks[instruction.block].own);
		} else if (instruction.kind == Kind::PHI) {
			// Which way the program came is what it asks.
			for (uint32_t i = 4; i < instruction.words; i += 2) {
				const uint32_t from = block_of_label[w[i]];
				if (is_edge(from, instruction.block)) {
					need(blocks[from].terminator);
				}
			}
		} else if (instruction.kind == Kind::LOAD) {
			const uint32_t variable = variable_of[base_of(w[3])];
			if (variable != NONE) {
				need_stores_before(variable, index);
			}
		} else if (instruction.kind == Kind::CALL) {
			need_function(function_of[w[3]]);
			for (uint32_t i = 4; i < instruction.words; i++) {
				const uint32_t at = definition[w[i]];
				if (variable_of[w[i]] == NONE && (at == NONE || (instructions[at].op != SpvOpAccessChain && instructions[at].op != SpvOpInBoundsAccessChain))) {
					continue; // Not a pointer.
				}
				const uint32_t variable = variable_of[base_of(w[i])];
				if (variable != NONE) {
					need_stores_before(variable, index);
				}
			}
		}
	}
}

void Remover::write(LocalVector<uint32_t> &r_code) const {
	auto copy = [&](uint32_t p_offset, uint32_t p_count) {
		const uint32_t at = r_code.size();
		r_code.resize(at + p_count);
		memcpy(&r_code[at], &code[p_offset], p_count * sizeof(uint32_t));
	};

	// A block that never runs can still be named by a merge instruction. It stays as an empty one.
	LocalVector<uint32_t> stub; // The instruction it then ends with.
	stub.resize_initialized(blocks.size());
	LocalVector<bool> kept_block;
	kept_block.resize_initialized(blocks.size());
	for (uint32_t b = 0; b < blocks.size();) {
		const Block &block = blocks[b];
		if (!block.reachable) {
			kept_block[b] = stub[b] != 0;
			b++;
			continue;
		}
		kept_block[b] = true;
		if (block.own == NONE) {
			b++;
			continue;
		}
		const Construct &construct = constructs[block.own];
		if (!construct.live || !construct.folded) {
			stub[construct.merge] = SpvOpUnreachable;
		}
		if (construct.live && construct.loop) {
			stub[construct.continue_target] = SpvOpBranch;
		}
		b = construct.live ? b + 1 : construct.merge;
	}

	r_code.clear();
	r_code.reserve(word_count);
	copy(0, HEADER_WORDS);
	for (uint32_t at = HEADER_WORDS; at < functions_start; at += code[at] >> 16) {
		const uint32_t op = code[at] & 0xFFFF;
		if (op == SpvOpName || op == SpvOpDecorate || op == SpvOpDecorateId || op == SpvOpDecorateString) {
			const uint32_t target = code[at + 1];
			if ((function_of[target] != NONE && !functions[function_of[target]].live) || (definition[target] != NONE && !instructions[definition[target]].live) || (block_of_label[target] != NONE && !kept_block[block_of_label[target]])) {
				continue;
			}
		}
		copy(at, code[at] >> 16);
	}

	for (const Function &function : functions) {
		if (!function.live) {
			continue;
		}
		copy(function.offset, code[function.offset] >> 16);
		for (uint32_t parameter : function.parameters) {
			copy(parameter, code[parameter] >> 16);
		}
		for (uint32_t b = function.first_block; b < function.end_block; b++) {
			if (!kept_block[b]) {
				continue;
			}
			const Block &block = blocks[b];
			r_code.push_back((2 << 16) | SpvOpLabel);
			r_code.push_back(block.label);
			if (!block.reachable) {
				if (stub[b] == SpvOpBranch) {
					uint32_t loop = block.inside;
					while (constructs[loop].continue_target != b) {
						loop = constructs[loop].parent;
					}
					r_code.push_back((2 << 16) | SpvOpBranch);
					r_code.push_back(blocks[constructs[loop].header].label);
				} else {
					r_code.push_back((1 << 16) | SpvOpUnreachable);
				}
				continue;
			}
			for (uint32_t i = block.first; i < block.terminator; i++) {
				const Instruction &instruction = instructions[i];
				const uint32_t *w = words(instruction);
				if (!instruction.live || instruction.kind == Kind::MERGE) {
					continue;
				}
				if (instruction.picked != 0) {
					for (uint32_t word : { uint32_t(4 << 16) | SpvOpCopyObject, w[1], w[2], instruction.picked }) {
						r_code.push_back(word);
					}
				} else if (instruction.kind == Kind::PHI) {
					const uint32_t at = r_code.size();
					copy(instruction.offset, 3);
					for (uint32_t k = 3; k + 1 < instruction.words; k += 2) {
						if (is_edge(block_of_label[w[k + 1]], b)) {
							copy(instruction.offset + k, 2);
						}
					}
					r_code[at] = ((r_code.size() - at) << 16) | SpvOpPhi;
				} else {
					copy(instruction.offset, instruction.words);
				}
			}
			if (block.own != NONE && !constructs[block.own].live) {
				r_code.push_back((2 << 16) | SpvOpBranch);
				r_code.push_back(blocks[constructs[block.own].merge].label);
				continue;
			}
			if (block.taken != 0) {
				r_code.push_back((2 << 16) | SpvOpBranch);
				r_code.push_back(block.taken);
				continue;
			}
			if (block.merge != NONE) {
				copy(instructions[block.merge].offset, instructions[block.merge].words);
			}
			copy(instructions[block.terminator].offset, instructions[block.terminator].words);
		}
		r_code.push_back((1 << 16) | SpvOpFunctionEnd);
	}
}

bool Remover::run(const uint32_t *p_code, uint32_t p_word_count, const SpirvUnusedCode::Constant *p_constants, uint32_t p_constant_count, LocalVector<uint32_t> &r_code) {
	code = p_code;
	word_count = p_word_count;
	constants = p_constants;
	constant_count = p_constant_count;
	if (!parse()) {
		return false;
	}
	fold();
	if (!build_constructs() || !build_variables()) {
		return false;
	}
	spread();
	write(r_code);
	return true;
}

} // namespace

bool SpirvUnusedCode::remove(const uint32_t *p_code, uint32_t p_word_count, const Constant *p_constants, uint32_t p_constant_count, LocalVector<uint32_t> &r_code) {
	return Remover().run(p_code, p_word_count, p_constants, p_constant_count, r_code);
}
