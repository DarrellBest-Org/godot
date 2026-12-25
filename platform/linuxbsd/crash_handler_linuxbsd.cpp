/**************************************************************************/
/*  crash_handler_linuxbsd.cpp                                            */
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

#include "crash_handler_linuxbsd.h"

#include "core/config/project_settings.h"
#include "core/io/file_access.h"
#include "core/object/script_language.h"
#include "core/os/main_loop.h"
#include "core/os/os.h"
#include "core/string/print_string.h"
#include "core/version.h"
#include "main/main.h"

#ifndef DEBUG_ENABLED
#undef CRASH_HANDLER_ENABLED
#endif

#ifdef CRASH_HANDLER_ENABLED
#include "main/crash_backtrace_linuxbsd.h"

#include <cxxabi.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <link.h>
#include <pthread.h>
#include <sys/mman.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>

// The C libraries that can move a thread to another stack. Without it (musl), the report is written on the stack the signal came in on.
#if defined(__GLIBC__) || defined(__FreeBSD__) || defined(__NetBSD__)
#define CRASH_REPORT_STACK_ENABLED
#include <ucontext.h>
#endif

static constexpr int CRASH_SIGNALS[] = { SIGSEGV, SIGFPE, SIGILL };
// What can end a report halfway: another crash, a failed check in the C library, or the time limit.
static constexpr int REPORT_FAILURE_SIGNALS[] = { SIGSEGV, SIGFPE, SIGILL, SIGBUS, SIGABRT, SIGALRM };
// A report can wait forever, for example for the heap's lock when the crash was inside malloc().
static constexpr unsigned int REPORT_TIME_LIMIT_SECONDS = 60;
static constexpr int MAX_FRAMES = 256;

// Static, because a signal can come in on a stack of a few kilobytes: .NET gives its threads one of that size.
static void *bt_buffer[MAX_FRAMES];
static int bt_size = 0;
static int crash_signal = 0;
static bool crashed_inside_dotnet = false;
static std::atomic<bool> crash_reported = false;
static pthread_t crash_thread;
static struct sigaction previous_abort_action;

#ifdef CRASH_REPORT_STACK_ENABLED
// Address space only: the pages take memory once a report uses them.
static constexpr size_t REPORT_STACK_SIZE = 8 * 1024 * 1024;
// The lowest part of it is the signal stack while the report runs: the one the crash came in on must stay as it is.
static constexpr size_t REPORT_SIGNAL_STACK_SIZE = 256 * 1024;
// Asked for, not required. .NET takes a caller to be at a higher address than what it calls, so from a stack
// above the crashed thread's own it finds none of the C# functions that led to the crash.
static constexpr uint64_t REPORT_STACK_ADDRESS = 0x200000000;
static void *report_stack = nullptr;
static ucontext_t report_context;
static ucontext_t crash_context;
#endif

// The raw_* functions are safe anywhere: they take no lock, no heap memory and next to no stack.
static void raw_print(const char *p_text) {
	size_t left = strlen(p_text);
	while (left > 0) {
		const ssize_t written = write(STDERR_FILENO, p_text, left);
		if (written < 0) {
			if (errno == EINTR) {
				continue;
			}
			return;
		}
		p_text += written;
		left -= written;
	}
}

static void raw_print_number(uint64_t p_value, unsigned int p_base) {
	char text[24];
	char *start = text + sizeof(text) - 1;
	*start = '\0';
	do {
		*--start = "0123456789abcdef"[p_value % p_base];
		p_value /= p_base;
	} while (p_value > 0);
	raw_print(start);
}

static void raw_print_signal(int p_signal) {
	raw_print_number(p_signal, 10);
	switch (p_signal) {
		case SIGSEGV:
			raw_print(" (SIGSEGV)");
			break;
		case SIGFPE:
			raw_print(" (SIGFPE)");
			break;
		case SIGILL:
			raw_print(" (SIGILL)");
			break;
		case SIGBUS:
			raw_print(" (SIGBUS)");
			break;
		case SIGABRT:
			raw_print(" (SIGABRT)");
			break;
	}
}

static void raw_print_origin(const siginfo_t *p_info) {
	if (p_info->si_code == SI_USER || p_info->si_code == SI_QUEUE
#ifdef SI_TKILL
			|| p_info->si_code == SI_TKILL
#endif
	) {
		// Sent with kill() or the like: there is no address.
		raw_print(", sent by process ");
		raw_print_number(p_info->si_pid, 10);
#ifdef SI_KERNEL
	} else if (p_info->si_code == SI_KERNEL) {
		// The processor names no address for a pointer that can't be one, such as 0x4141414141414141.
		raw_print(", address not known (not a valid one)");
#endif
	} else {
		raw_print(", address 0x");
		raw_print_number((uint64_t)(uintptr_t)p_info->si_addr, 16);
	}
}

template <size_t N>
static void set_signal_action(const int (&p_signals)[N], const struct sigaction &p_action) {
	for (int sig : p_signals) {
		sigaction(sig, &p_action, nullptr);
	}
}

template <size_t N>
static void unblock_signals(const int (&p_signals)[N]) {
	sigset_t set;
	sigemptyset(&set);
	for (int sig : p_signals) {
		sigaddset(&set, sig);
	}
	pthread_sigmask(SIG_UNBLOCK, &set, nullptr);
}

// Such as in the middle of a garbage collection. When C# code is called from there, .NET ends the program at once with
// an error about that call, or waits forever for the collection to end.
static bool is_crash_inside_dotnet(const void *p_context) {
#if defined(__GLIBC__) && defined(__x86_64__)
	const void *crash_address = (const void *)((const ucontext_t *)p_context)->uc_mcontext.gregs[REG_RIP];
#elif defined(__GLIBC__) && defined(__aarch64__)
	const void *crash_address = (const void *)((const ucontext_t *)p_context)->uc_mcontext.pc;
#else
	const void *crash_address = nullptr;
#endif

	// The frames before it are the signal handlers', and .NET has one too.
	int crash_frame = 0;
	while (crash_frame < bt_size && bt_buffer[crash_frame] != crash_address) {
		crash_frame++;
	}

	Dl_info engine;
	if (!dladdr((void *)&is_crash_inside_dotnet, &engine)) {
		return false;
	}
	for (int i = crash_frame; i < bt_size; i++) {
		Dl_info info;
		if (!dladdr(bt_buffer[i], &info) || info.dli_fbase == engine.dli_fbase) {
			return false; // C# code is in no module. What it or the engine calls may call C# code.
		}
		const char *file = strrchr(info.dli_fname, '/');
		file = file ? file + 1 : info.dli_fname;
		if (strncmp(file, "libcoreclr", 10) == 0 || strncmp(file, "libclrgc", 8) == 0) {
			return true;
		}
	}
	return false;
}

[[noreturn]] static void wait_for_the_report() {
	while (true) {
		pause();
	}
}

inline String find_addr2line_executable() {
	List<String> args;
	args.push_back("--version");
	String output;
	OS *os = OS::get_singleton();
	int ret = 0;
	Error err = OK;
	// First, check for addr2line in the home directory's cargo bin.
	if (os->has_environment("HOME")) {
		// Faster implementation from gimli-rs/addr2line.
		const String cargo_addr2line = os->get_environment("HOME").path_join(String("/.cargo/bin/addr2line"));
		err = os->execute(cargo_addr2line, args, &output, &ret);
		if (err == OK && ret == 0) {
			return cargo_addr2line;
		}
	}
	// Otherwise, check for llvm-addr2line.
	err = os->execute(String("llvm-addr2line"), args, &output, &ret);
	if (err == OK && ret == 0) {
		return String("llvm-addr2line");
	}
	// Fallback guess if none of the above returned a definitive result.
	return String("addr2line");
}

// The report itself failed. Leave what is known without it, and end.
static void handle_report_failure(int p_signal, siginfo_t *p_info, void *p_context) {
	if (p_signal != SIGALRM && !pthread_equal(pthread_self(), crash_thread)) {
		// Another thread crashed as well: don't cut the report short.
		wait_for_the_report();
	}

	struct sigaction default_action = {};
	default_action.sa_handler = SIG_DFL;
	set_signal_action(REPORT_FAILURE_SIGNALS, default_action);
	unblock_signals(REPORT_FAILURE_SIGNALS);

	if (p_signal == SIGALRM) {
		raw_print("\nThe crash report took too long and was given up.");
	} else {
		raw_print("\nThe crash handler crashed too, with signal ");
		raw_print_signal(p_signal);
		raw_print_origin(p_info);
		raw_print(".");
	}
	raw_print(" The first crash was signal ");
	raw_print_signal(crash_signal);
	if (bt_size > 0) {
		raw_print(", at:\n");
		backtrace_symbols_fd(bt_buffer, bt_size, STDERR_FILENO);
	} else {
		raw_print(", without a backtrace.\n");
	}

	abort();
}

// Runs on the report's own stack where there is one.
static void report_crash() {
#ifdef CRASH_REPORT_STACK_ENABLED
	if (report_stack) {
		stack_t signal_stack = {};
		signal_stack.ss_sp = report_stack;
		signal_stack.ss_size = REPORT_SIGNAL_STACK_SIZE;
		sigaltstack(&signal_stack, nullptr);
	}
#endif

	const int sig = crash_signal;
	const size_t size = bt_size;

	String _execpath = OS::get_singleton()->get_executable_path();

	if (FileAccess::exists(_execpath + ".debugsymbols")) {
		_execpath = _execpath + ".debugsymbols";
	}

	String msg;
	if (ProjectSettings::get_singleton()) {
		msg = GLOBAL_GET("debug/settings/crash_handler/message");
	}

	// Dump the backtrace to stderr with a message to the user
	print_error("\n================================================================");
	print_error(vformat("handle_crash: Program crashed with signal %d", sig));

	// Print the engine version just before, so that people are reminded to include the version in backtrace reports.
	if (String(GODOT_VERSION_HASH).is_empty()) {
		print_error(vformat("Engine version: %s", GODOT_VERSION_FULL_NAME));
	} else {
		print_error(vformat("Engine version: %s (%s)", GODOT_VERSION_FULL_NAME, GODOT_VERSION_HASH));
	}
	print_error(vformat("Dumping the backtrace. %s", msg));
	char **strings = backtrace_symbols(bt_buffer, size);
	// PIE executable relocation, zero for non-PIE executables
#ifdef __GLIBC__
	// This is a glibc only thing apparently.
	uintptr_t relocation = _r_debug.r_map->l_addr;
#else
	// Non glibc systems apparently don't give PIE relocation info.
	uintptr_t relocation = 0;
#endif //__GLIBC__

	void *load_addr = nullptr;
	{
		Dl_info info;
		// Not the outermost frame: on a thread of .NET's that one is in another module.
		if (dladdr((void *)&report_crash, &info)) {
			load_addr = info.dli_fbase;
		}
	}

	print_error(vformat("Load address: %x\n", (uint64_t)load_addr));

	if (strings) {
		int ret;
		const String exe_name = find_addr2line_executable();

		List<String> args;
		for (size_t i = 0; i < size; i++) {
			char str[1024];
			snprintf(str, 1024, "%p", (void *)((uintptr_t)bt_buffer[i] - relocation));
			args.push_back(str);
		}
		args.push_back("-e");
		args.push_back(_execpath);
		args.push_back("-f");
		args.push_back("-p");
		args.push_back("-C");

		// Try to get the file/line number using addr2line
		String addr2line_output;
		Error err = OS::get_singleton()->execute(exe_name, args, &addr2line_output, &ret);
		const Vector<String> addr2line_results = addr2line_output.substr(0, addr2line_output.length() - 1).split("\n", false);
		// Nothing comes back where addr2line isn't installed.
		if (err == OK && addr2line_results.size() >= (int64_t)size) {
			for (size_t i = 1; i < size; i++) {
				String output = addr2line_results[i].replace("/./", "/");
				String mod_name = "main";
				uint64_t mod_off = (uint64_t)load_addr;
				Dl_info info;
				const bool is_module_known = dladdr(bt_buffer[i], &info) != 0;
				if (is_module_known) {
					mod_off = (uint64_t)info.dli_fbase;
					if (mod_off != (uint64_t)load_addr) {
						mod_name = String(info.dli_fname).get_file();
					}
				} else {
					mod_name = "<unknown module>";
				}

				// A file with symbols only, from `separate_debug_symbols=yes`, gives names without lines. For an address
				// outside the engine it gives a name too: that of its last symbol.
				const String name = output.trim_suffix(" at ??:0").trim_suffix(" at ??:?");
				const bool is_in_engine = is_module_known && mod_off == (uint64_t)load_addr;
				if (name != output && is_in_engine && !name.begins_with("??")) {
					output = name;
				} else if (name != output || output.begins_with("??")) {
					output = String(strings[i]);
					if (is_module_known && info.dli_sname && info.dli_sname[0] == '_') {
						int status = 0;
						char *demangled = abi::__cxa_demangle(info.dli_sname, nullptr, nullptr, &status);

						if (status == 0 && demangled) {
							output = String(demangled);
						}

						if (demangled) {
							free(demangled);
						}
					}
				}

				// Simplify printed file paths to remove redundant `/./` sections (e.g. `/opt/godot/./core` -> `/opt/godot/core`).
				print_error(vformat("[%d] %x (%s+%x) - %s", (int64_t)i, (uint64_t)bt_buffer[i], mod_name, (uint64_t)bt_buffer[i] - mod_off, output));
			}
		} else {
			// Otherwise fall back to trace symbols.
			for (size_t i = 1; i < size; i++) {
				String output = String(strings[i]);
				String mod_name = "main";
				uint64_t mod_off = (uint64_t)load_addr;

				Dl_info info;
				// Try to demangle the function name to provide a more readable one.
				if (dladdr(bt_buffer[i], &info)) {
					mod_off = (uint64_t)info.dli_fbase;
					if (mod_off != (uint64_t)load_addr) {
						mod_name = String(info.dli_fname).get_file();
					}
					if (info.dli_sname && info.dli_sname[0] == '_') {
						int status = 0;
						char *demangled = abi::__cxa_demangle(info.dli_sname, nullptr, nullptr, &status);

						if (status == 0 && demangled) {
							output = String(demangled);
						}

						if (demangled) {
							free(demangled);
						}
					}
				} else {
					mod_name = "<unknown module>";
				}

				print_error(vformat("[%d] %x (%s+%x) - %s", (int64_t)i, (uint64_t)bt_buffer[i], mod_name, (uint64_t)bt_buffer[i] - mod_off, output));
			}
		}

		free(strings);
	}
	print_error("-- END OF C++ BACKTRACE --");
	print_error("================================================================");

	if (crashed_inside_dotnet) {
		print_error("The crash is inside .NET itself, where no C# code can run: no script backtrace and no crash notification.");
		return;
	}

	for (const Ref<ScriptBacktrace> &backtrace : ScriptServer::capture_script_backtraces(false)) {
		if (!backtrace->is_empty()) {
			print_error(backtrace->format());
			print_error(vformat("-- END OF %s BACKTRACE --", backtrace->get_language_name().to_upper()));
			print_error("================================================================");
		}
	}

	// Tell MainLoop about the crash. This can be handled by users too in Node.
	// After the report, because their code can crash or wait forever.
	if (OS::get_singleton()->get_main_loop()) {
		OS::get_singleton()->get_main_loop()->notification(MainLoop::NOTIFICATION_CRASH);
	}
}

static void handle_crash(int p_signal, siginfo_t *p_info, void *p_context) {
	if (OS::get_singleton() && OS::get_singleton()->is_crash_handler_silent()) {
		std::_Exit(0);
	}

	if (crash_reported.exchange(true)) {
		// Another thread crashed at the same moment. This one can't be back here: its signals go to handle_report_failure() from here on.
		wait_for_the_report();
	}
	crash_thread = pthread_self();
	crash_signal = p_signal;

	// First what can't fail, so that a crash always leaves a trace.
	raw_print("\nCrash: signal ");
	raw_print_signal(p_signal);
	raw_print_origin(p_info);
	raw_print(". " GODOT_VERSION_FULL_NAME " (");
	raw_print(GODOT_VERSION_HASH);
	raw_print(")\n");

	if (OS::get_singleton() == nullptr) {
		abort();
	}

	struct sigaction failure_action = {};
	failure_action.sa_sigaction = handle_report_failure;
	failure_action.sa_flags = SA_SIGINFO | SA_ONSTACK;
	sigaction(SIGABRT, nullptr, &previous_abort_action);
	set_signal_action(REPORT_FAILURE_SIGNALS, failure_action);
	// A crash in the handler of the same signal would otherwise end the program without a word.
	unblock_signals(REPORT_FAILURE_SIGNALS);
	alarm(REPORT_TIME_LIMIT_SECONDS);

	// Here and not in the report: only from this stack does it lead back to the crash.
	bt_size = crash_backtrace(bt_buffer, MAX_FRAMES, p_context);
	crashed_inside_dotnet = is_crash_inside_dotnet(p_context);

#ifdef CRASH_REPORT_STACK_ENABLED
	// The rest formats text, runs addr2line and asks C# for its backtrace, which is far too much for .NET's signal stack.
	if (report_stack && getcontext(&report_context) == 0) {
		report_context.uc_stack.ss_sp = (uint8_t *)report_stack + REPORT_SIGNAL_STACK_SIZE;
		report_context.uc_stack.ss_size = REPORT_STACK_SIZE - REPORT_SIGNAL_STACK_SIZE;
		report_context.uc_link = &crash_context;
		makecontext(&report_context, report_crash, 0);
		swapcontext(&crash_context, &report_context);
	} else
#endif
	{
		report_crash();
	}

	// Abort to pass the error to the OS. Back on the stack the signal came in on, so that a core dump leads to the crash.
	alarm(0);
	sigaction(SIGABRT, &previous_abort_action, nullptr);
	abort();
}
#endif

CrashHandler::CrashHandler() {
	disabled = false;
}

CrashHandler::~CrashHandler() {
	disable();
}

void CrashHandler::disable() {
	if (disabled) {
		return;
	}

#ifdef CRASH_HANDLER_ENABLED
	struct sigaction default_action = {};
	default_action.sa_handler = SIG_DFL;
	set_signal_action(CRASH_SIGNALS, default_action);
#endif

	disabled = true;
}

void CrashHandler::initialize() {
#ifdef CRASH_HANDLER_ENABLED
	// The first call loads libgcc, which needs more stack than a signal may have.
	void *frame;
	crash_backtrace(&frame, 1);

#ifdef CRASH_REPORT_STACK_ENABLED
	if (!report_stack) {
		void *memory = mmap((void *)(uintptr_t)REPORT_STACK_ADDRESS, REPORT_STACK_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
		if (memory != MAP_FAILED) {
			report_stack = memory;
		}
	}
#endif

	struct sigaction crash_action = {};
	crash_action.sa_sigaction = handle_crash;
	crash_action.sa_flags = SA_SIGINFO | SA_RESTART;
	set_signal_action(CRASH_SIGNALS, crash_action);
#endif
}
