/**************************************************************************/
/*  crash_report_linuxbsd.cpp                                             */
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

#include "crash_report.h"

#if defined(CRASH_REPORT_ENABLED) && defined(LINUXBSD_ENABLED)

#include "crash_backtrace_linuxbsd.h"
#include "crash_report_text.h"

#include <dlfcn.h>
#include <fcntl.h>
#include <link.h>
#include <poll.h>
#include <pthread.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <ucontext.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <csignal>
#include <cstring>
#include <ctime>
#include <iterator>

static constexpr int SIGNALS[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT };
static constexpr int SIGNAL_COUNT = std::size(SIGNALS);
static constexpr int MAX_FRAMES = 128;
static constexpr int DETAILS_TIMEOUT_MSEC = 10000;

// Everything the signal handler needs exists before the crash. It runs on .NET's signal stack of a few kilobytes,
// so nothing large is on the stack, and what needs more is done by a thread that waits for it.
static struct sigaction previous_actions[SIGNAL_COUNT];
static char report_path[4096];
static CharString report_header;
static int report_file = -1;
static int request_pipe[2];
static int answer_pipe[2];
static uintptr_t engine_base = 0;

static std::atomic<bool> crashed = false;
static pthread_t crash_thread;
static CrashReportText crash_text;
static void *frames[MAX_FRAMES];
static int frame_count = 0;
static uintptr_t crash_address = 0;

static void write_out(const char *p_text, size_t p_length) {
	while (p_length > 0) {
		const ssize_t written = write(report_file, p_text, p_length);
		if (written < 0) {
			if (errno == EINTR) {
				continue;
			}
			return;
		}
		p_text += written;
		p_length -= written;
	}
}

static void flush(CrashReportText &r_text) {
	write_out(r_text.get_text(), r_text.get_length());
	r_text.clear();
}

static const char *signal_name(int p_signal) {
	switch (p_signal) {
		case SIGSEGV:
			return "SIGSEGV";
		case SIGBUS:
			return "SIGBUS";
		case SIGILL:
			return "SIGILL";
		case SIGFPE:
			return "SIGFPE";
		case SIGABRT:
			return "SIGABRT";
		default:
			return "?";
	}
}

static uintptr_t get_code_address(const ucontext_t *p_context) {
#if defined(__x86_64__)
	return p_context->uc_mcontext.gregs[REG_RIP];
#elif defined(__aarch64__)
	return p_context->uc_mcontext.pc;
#else
	return 0;
#endif
}

static void add_registers(CrashReportText &r_text, const ucontext_t *p_context) {
#if defined(__x86_64__)
	static constexpr struct {
		const char *name;
		int index;
	} REGISTERS[] = {
		{ "rip", REG_RIP }, { "rsp", REG_RSP }, { "rbp", REG_RBP }, { "rax", REG_RAX }, { "rbx", REG_RBX }, { "rcx", REG_RCX },
		{ "rdx", REG_RDX }, { "rsi", REG_RSI }, { "rdi", REG_RDI }, { "r8", REG_R8 }, { "r9", REG_R9 }, { "r10", REG_R10 },
		{ "r11", REG_R11 }, { "r12", REG_R12 }, { "r13", REG_R13 }, { "r14", REG_R14 }, { "r15", REG_R15 }
	};
	r_text.add("Registers:");
	for (const auto &reg : REGISTERS) {
		r_text.add_register(reg.name, p_context->uc_mcontext.gregs[reg.index]);
	}
	r_text.add("\n");
#endif
}

// The part that may take locks or a lot of stack.
static void write_details() {
	static CrashReportText text;

	time_t now = time(nullptr);
	tm utc = {};
	gmtime_r(&now, &utc);
	text.add("Crashed: ");
	text.add_number(utc.tm_year + 1900);
	text.add("-");
	text.add_number(utc.tm_mon + 1, 10, 2);
	text.add("-");
	text.add_number(utc.tm_mday, 10, 2);
	text.add(" ");
	text.add_number(utc.tm_hour, 10, 2);
	text.add(":");
	text.add_number(utc.tm_min, 10, 2);
	text.add(":");
	text.add_number(utc.tm_sec, 10, 2);
	text.add(" UTC\n\nBacktrace:\n");
	flush(text);

	// The first frames are this handler and what called it. Start at the crash, if it is in the list.
	int first = 0;
	for (int i = 0; i < frame_count; i++) {
		if ((uintptr_t)frames[i] == crash_address) {
			first = i;
			break;
		}
	}
	for (int i = first; i < frame_count; i++) {
		const uintptr_t address = (uintptr_t)frames[i];
		Dl_info info;
		const char *module = nullptr;
		uintptr_t base = 0;
		if (dladdr(frames[i], &info) && info.dli_fname) {
			base = (uintptr_t)info.dli_fbase;
			// Without its folder, which can hold the player's name.
			const char *slash = strrchr(info.dli_fname, '/');
			module = base == engine_base ? "engine" : (slash ? slash + 1 : info.dli_fname);
		}
		text.add("[");
		text.add_number(i - first);
		text.add("] ");
		text.add_place(address, base, module);
		if (module && base != engine_base && info.dli_sname) {
			text.add(" (near ");
			text.add(info.dli_sname);
			text.add(")");
		}
		text.add("\n");
		flush(text);
	}
	text.add("End of report.\n");
	flush(text);
}

static void *details_thread(void *) {
	char request;
	while (read(request_pipe[0], &request, 1) != 1) {
	}
	write_details();
	const char answer = 1;
	(void)!write(answer_pipe[1], &answer, 1);
	return nullptr;
}

static void write_report(int p_signal, const siginfo_t *p_info, const ucontext_t *p_context) {
	report_file = open(report_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
	if (report_file < 0) {
		return;
	}

	CrashReportText &text = crash_text;
	crash_address = get_code_address(p_context);
	const pid_t thread_id = syscall(SYS_gettid);
	char thread_name[17] = {};
	prctl(PR_GET_NAME, thread_name);

	text.add("CRASH REPORT\nSignal: ");
	text.add_number(p_signal);
	text.add(" (");
	text.add(signal_name(p_signal));
	if (p_info->si_code <= 0) {
		text.add("), sent by process ");
		text.add_number(p_info->si_pid);
	} else if (p_info->si_code == SI_KERNEL) {
		text.add("), address not known (not a valid one)");
	} else {
		text.add("), address ");
		text.add_address((uintptr_t)p_info->si_addr);
	}
	text.add("\nThread: ");
	text.add(thread_name);
	text.add(", ");
	text.add_number(thread_id);
	text.add(thread_id == getpid() ? " (main)\nCode: " : "\nCode: ");
	text.add_address(crash_address);
	text.add("\nEngine loaded at: ");
	text.add_address(engine_base);
	text.add("\n");
	flush(text);

	write_out(report_header.get_data(), report_header.length());
	add_registers(text, p_context);
	flush(text);

	frame_count = crash_backtrace(frames, MAX_FRAMES, p_context);
	// Enough to go on with if nothing after this works.
	text.add("Addresses:");
	for (int i = 0; i < frame_count; i++) {
		text.add_char(' ');
		text.add_number((uintptr_t)frames[i], 16);
	}
	text.add("\n");
	flush(text);

	const char request = 1;
	if (write(request_pipe[1], &request, 1) == 1) {
		pollfd answer = { answer_pipe[0], POLLIN, 0 };
		while (poll(&answer, 1, DETAILS_TIMEOUT_MSEC) < 0 && errno == EINTR) {
		}
	}
}

// Go on as if this handler were not there: a crash still ends the game, with the same exit code and core dump.
static void pass_on(int p_signal, siginfo_t *p_info, void *p_context) {
	for (int i = 0; i < SIGNAL_COUNT; i++) {
		if (SIGNALS[i] != p_signal) {
			continue;
		}
		const struct sigaction &previous = previous_actions[i];
		if (previous.sa_flags & SA_SIGINFO) {
			previous.sa_sigaction(p_signal, p_info, p_context);
		} else if (previous.sa_handler != SIG_DFL && previous.sa_handler != SIG_IGN) {
			previous.sa_handler(p_signal);
		} else {
			// The signal is blocked until this handler returns, and then ends the game.
			struct sigaction default_action = {};
			default_action.sa_handler = SIG_DFL;
			sigaction(p_signal, &default_action, nullptr);
			raise(p_signal);
		}
		return;
	}
}

static void handle_signal(int p_signal, siginfo_t *p_info, void *p_context) {
	if (!crashed.exchange(true)) {
		crash_thread = pthread_self();
		write_report(p_signal, p_info, (const ucontext_t *)p_context);
	} else if (!pthread_equal(pthread_self(), crash_thread)) {
		// Another thread is writing its report, and ends the game after it.
		while (true) {
			pause();
		}
	}
	pass_on(p_signal, p_info, p_context);
}

void CrashReport::_start(const String &p_path, const CharString &p_header) {
	const CharString path = p_path.utf8();
	if ((size_t)path.length() >= sizeof(report_path)) {
		return;
	}
	memcpy(report_path, path.get_data(), path.length() + 1);
	report_header = p_header;

	Dl_info info;
	if (dladdr((void *)&handle_signal, &info)) {
		engine_base = (uintptr_t)info.dli_fbase;
	}

	// The first call loads libgcc, which needs more stack than a signal may have.
	void *frame;
	crash_backtrace(&frame, 1);

	if (pipe2(request_pipe, O_CLOEXEC) != 0 || pipe2(answer_pipe, O_CLOEXEC) != 0) {
		return;
	}

	// The thread takes no signals: the game's are not for it.
	sigset_t all_signals;
	sigset_t old_signals;
	sigfillset(&all_signals);
	pthread_sigmask(SIG_SETMASK, &all_signals, &old_signals);
	pthread_t thread;
	if (pthread_create(&thread, nullptr, details_thread, nullptr) == 0) {
		pthread_detach(thread);
	}
	pthread_sigmask(SIG_SETMASK, &old_signals, nullptr);

	struct sigaction action = {};
	action.sa_sigaction = handle_signal;
	action.sa_flags = SA_SIGINFO | SA_ONSTACK;
	for (int i = 0; i < SIGNAL_COUNT; i++) {
		sigaction(SIGNALS[i], &action, &previous_actions[i]);
	}
}

static int find_build_id(dl_phdr_info *p_info, size_t, void *r_id) {
	for (int i = 0; i < p_info->dlpi_phnum; i++) {
		const ElfW(Phdr) &header = p_info->dlpi_phdr[i];
		if (header.p_type != PT_NOTE) {
			continue;
		}
		const uint8_t *data = (const uint8_t *)(p_info->dlpi_addr + header.p_vaddr);
		const uint8_t *end = data + header.p_memsz;
		while (data + sizeof(ElfW(Nhdr)) <= end) {
			const ElfW(Nhdr) *note = (const ElfW(Nhdr) *)data;
			const uint8_t *name = data + sizeof(*note);
			const uint8_t *content = name + ((note->n_namesz + 3) & ~3);
			if (note->n_type == NT_GNU_BUILD_ID && note->n_namesz == 4 && memcmp(name, "GNU", 4) == 0) {
				*(String *)r_id = String::hex_encode_buffer(content, note->n_descsz);
				return 1;
			}
			data = content + ((note->n_descsz + 3) & ~3);
		}
	}
	return 1; // The first module is the program itself.
}

String CrashReport::_get_build_id() {
	String id;
	dl_iterate_phdr(find_build_id, &id);
	return id;
}

#endif // CRASH_REPORT_ENABLED && LINUXBSD_ENABLED
