/**************************************************************************/
/*  crash_backtrace_linuxbsd.cpp                                          */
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

#ifdef LINUXBSD_ENABLED // Every platform compiles this folder, and others have no <execinfo.h>.

#include "crash_backtrace_linuxbsd.h"

#ifdef CRASH_BACKTRACE_ENABLED

#include <pthread.h>
#include <sys/uio.h>
#include <ucontext.h>
#include <unistd.h>
#include <unwind.h>

#include <atomic>
#include <csetjmp>
#include <csignal>
#include <cstdint>
#include <iterator>

// Part of libgcc and of LLVM's libunwind, but in no header.
struct dwarf_eh_bases {
	void *tbase;
	void *dbase;
	void *func;
};
extern "C" const void *_Unwind_Find_FDE(void *p_address, dwarf_eh_bases *r_bases);

static constexpr int DWARF_RBP = 6;

// Calls p_function, and tells the unwinder that the call came from the given place in the program instead of here.
extern "C" void crash_backtrace_call_from(uintptr_t p_address, uintptr_t p_stack, uintptr_t p_frame, void (*p_function)(void *), void *p_argument);
asm(R"(
	.pushsection .text
	.type crash_backtrace_call_from, @function
	.hidden crash_backtrace_call_from
crash_backtrace_call_from:
	.cfi_startproc
	pushq %r12
	pushq %r13
	pushq %r14
	movq %rdi, %r13
	movq %rsi, %r12
	movq %rdx, %r14
	movq %r8, %rdi
	.cfi_remember_state
	.cfi_def_cfa %r12, 0
	.cfi_register %rip, %r13
	.cfi_register %rbp, %r14
	call *%rcx
	.cfi_restore_state
	popq %r14
	popq %r13
	popq %r12
	ret
	.cfi_endproc
	.size crash_backtrace_call_from, . - crash_backtrace_call_from
	.popsection
)");

struct Walk {
	void **frames = nullptr;
	int max_frames = 0;
	int count = 0;
	int frames_to_skip = 0;
	// Of the last frame.
	uintptr_t address = 0;
	uintptr_t stack = 0;
	uintptr_t frame = 0;
	bool interrupted = false; // By the signal, instead of calling the frame before it.
	bool complete = false;
};

static bool add_frame(Walk &r_walk, uintptr_t p_address) {
	if (r_walk.count == r_walk.max_frames) {
		return false;
	}
	r_walk.address = p_address;
	r_walk.frames[r_walk.count++] = (void *)p_address;
	return true;
}

static _Unwind_Reason_Code handle_frame(_Unwind_Context *p_context, void *p_walk) {
	Walk &walk = *(Walk *)p_walk;
	if (walk.frames_to_skip > 0) {
		walk.frames_to_skip--;
		return _URC_NO_REASON;
	}
	int interrupted = 0;
	const uintptr_t address = _Unwind_GetIPInfo(p_context, &interrupted);
	if (address == 0 && !interrupted) {
		walk.complete = true; // How the first function of a thread says that nothing called it.
		return _URC_END_OF_STACK;
	}
	if (!add_frame(walk, address)) {
		return _URC_END_OF_STACK;
	}
	walk.interrupted = interrupted;
	walk.stack = _Unwind_GetCFA(p_context);
	walk.frame = _Unwind_GetGR(p_context, DWARF_RBP);
	return _URC_NO_REASON;
}

__attribute__((noinline)) static void unwind(void *p_walk) {
	_Unwind_Backtrace(handle_frame, p_walk);
	asm volatile(""); // Keeps this function in the backtrace: no tail call.
}

// The unwinder reads the stack directly, so it crashes itself when the stack is damaged, and at an address without code.
// These signals then end the unwinding instead of the report.
static constexpr int UNWIND_SIGNALS[] = { SIGSEGV, SIGBUS };
static constexpr int UNWIND_SIGNAL_COUNT = std::size(UNWIND_SIGNALS);
static struct sigaction outer_actions[UNWIND_SIGNAL_COUNT];
static sigjmp_buf unwind_stopped;
static pthread_t unwinding_thread;
static std::atomic<bool> unwinding = false;

static void handle_unwind_signal(int p_signal, siginfo_t *p_info, void *p_context) {
	if (unwinding && pthread_equal(pthread_self(), unwinding_thread)) {
		siglongjmp(unwind_stopped, 1);
	}
	// Another thread's: as if this handler were not there.
	for (int i = 0; i < UNWIND_SIGNAL_COUNT; i++) {
		if (UNWIND_SIGNALS[i] != p_signal) {
			continue;
		}
		const struct sigaction &outer = outer_actions[i];
		if (outer.sa_flags & SA_SIGINFO) {
			outer.sa_sigaction(p_signal, p_info, p_context);
		} else if (outer.sa_handler != SIG_DFL && outer.sa_handler != SIG_IGN) {
			outer.sa_handler(p_signal);
		} else {
			sigaction(p_signal, &outer, nullptr); // It happens again on return, and ends the program.
		}
	}
}

// False if the unwinder crashed. What it found before that is in the list.
__attribute__((noinline)) static bool unwind_safely(Walk &r_walk, bool p_from_walk) {
	struct sigaction action = {};
	action.sa_sigaction = handle_unwind_signal;
	action.sa_flags = SA_SIGINFO | SA_ONSTACK;
	sigset_t signals;
	sigset_t old_signals;
	sigemptyset(&signals);
	for (int i = 0; i < UNWIND_SIGNAL_COUNT; i++) {
		sigaction(UNWIND_SIGNALS[i], &action, &outer_actions[i]);
		sigaddset(&signals, UNWIND_SIGNALS[i]);
	}
	unwinding_thread = pthread_self();
	unwinding = true;
	pthread_sigmask(SIG_UNBLOCK, &signals, &old_signals);

	const bool ok = sigsetjmp(unwind_stopped, 0) == 0;
	if (ok) {
		if (p_from_walk) {
			r_walk.frames_to_skip = 3; // unwind(), crash_backtrace_call_from() and the caller, which is in the list already.
			crash_backtrace_call_from(r_walk.address, r_walk.stack, r_walk.frame, unwind, &r_walk);
		} else {
			r_walk.frames_to_skip = 3; // unwind(), this function and crash_backtrace().
			unwind(&r_walk);
		}
	}

	unwinding = false;
	pthread_sigmask(SIG_SETMASK, &old_signals, nullptr);
	for (int i = 0; i < UNWIND_SIGNAL_COUNT; i++) {
		sigaction(UNWIND_SIGNALS[i], &outer_actions[i], nullptr);
	}
	return ok;
}

// Through the kernel, because the address can be anything.
static bool read_memory(uintptr_t p_address, void *r_data, size_t p_size) {
	const iovec local = { r_data, p_size };
	const iovec remote = { (void *)p_address, p_size };
	return process_vm_readv(getpid(), &local, 1, &remote, 1, 0) == (ssize_t)p_size;
}

static bool has_unwind_information(uintptr_t p_address) {
	dwarf_eh_bases bases;
	return _Unwind_Find_FDE((void *)(p_address - 1), &bases) != nullptr;
}

// From a function without unwind information to the one that called it.
static bool step_out(Walk &r_walk) {
	uint8_t code;
	if (r_walk.interrupted && !read_memory(r_walk.address, &code, 1)) {
		// No code here: a call to a bad address. All it did was to leave the return address.
		uintptr_t caller;
		if (!read_memory(r_walk.stack, &caller, sizeof(caller)) || !add_frame(r_walk, caller)) {
			return false;
		}
		r_walk.stack += sizeof(caller);
		r_walk.interrupted = false;
		return true;
	}

	// .NET's code keeps the frame pointer: the caller's frame and address are where it points.
	uintptr_t saved[2];
	if (r_walk.frame < r_walk.stack || !read_memory(r_walk.frame, saved, sizeof(saved)) || saved[1] == 0 || !add_frame(r_walk, saved[1])) {
		return false;
	}
	r_walk.stack = r_walk.frame + sizeof(saved);
	r_walk.frame = saved[0];
	r_walk.interrupted = false;
	return true;
}

__attribute__((noinline)) int crash_backtrace(void **r_frames, int p_max_frames, const void *p_context) {
	static Walk walk; // Not on the stack: it must keep its values when the unwinder is stopped.
	walk = Walk();
	walk.frames = r_frames;
	walk.max_frames = p_max_frames;

	if (!unwind_safely(walk, false)) {
		// At a call to an address without code, the unwinder stops at the signal. Go on from the crash itself.
		const ucontext_t *context = (const ucontext_t *)p_context;
		uint8_t code;
		if (!context || read_memory(context->uc_mcontext.gregs[REG_RIP], &code, 1) || !add_frame(walk, context->uc_mcontext.gregs[REG_RIP])) {
			return walk.count;
		}
		walk.stack = context->uc_mcontext.gregs[REG_RSP];
		walk.frame = context->uc_mcontext.gregs[REG_RBP];
		walk.interrupted = true;
		if (!step_out(walk) || (has_unwind_information(walk.address) && !unwind_safely(walk, true))) {
			return walk.count;
		}
	}

	while (!walk.complete && walk.count > 0 && walk.count < p_max_frames && !has_unwind_information(walk.address)) {
		if (!step_out(walk) || (has_unwind_information(walk.address) && !unwind_safely(walk, true))) {
			break;
		}
	}
	return walk.count;
}

#endif // CRASH_BACKTRACE_ENABLED

#endif // LINUXBSD_ENABLED
