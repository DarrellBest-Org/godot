/**************************************************************************/
/*  crash_report_windows.cpp                                              */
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

#if defined(CRASH_REPORT_ENABLED) && defined(WINDOWS_ENABLED)

#include "crash_report_text.h"

#include <windows.h>

#include <atomic>
#include <csignal>
#include <cstdlib>
#include <cstring>

// A crash can reach a program in three ways, and none of them sees every crash:
// - The vectored handler comes first, on whatever thread. It also sees exceptions that are handled later, and C# makes
//   one for each null reference. .NET ends the game itself when native code called from C# crashes, so for those
//   there is no second chance.
// - The unhandled exception filter comes last, only when nobody handled the exception.
// - abort() is no exception, but a signal.

static constexpr DWORD CODE_HEAP_CORRUPTION = 0xC0000374;
static constexpr DWORD CODE_ABORT = 0x40000015; // STATUS_FATAL_APP_EXIT
static constexpr DWORD CODE_CSHARP = 0xE0434352;
static constexpr DWORD CODE_CPP_GCC = 0x20474343;
static constexpr DWORD CODE_CPP_MSVC = 0xE06D7363;
// Windows keeps the first 64 KiB free. C# turns a fault there into a null reference exception.
static constexpr ULONG_PTR NULL_AREA = 0x10000;
static constexpr int MAX_FRAMES = 128;
static constexpr int MAX_REPORTS = 8;
// The rest are kept for real ones.
static constexpr int MAX_MAYBE_HANDLED_REPORTS = 4;
static constexpr DWORD DETAILS_TIMEOUT_MSEC = 10000;

enum Certainty {
	NO_CRASH,
	MAYBE_HANDLED,
	CRASH,
};

struct Module {
	uint64_t base = 0;
	char name[64] = {};
	bool is_dotnet = false;
};

// Everything needed exists before the crash: the file is open, and a thread with a stack of its own waits to write the
// details. The crashed thread may have next to no stack left, and may hold the heap's lock or the loader's.
static HANDLE report_file = INVALID_HANDLE_VALUE;
static Char16String report_path;
static CharString report_header;
static HANDLE request_event = nullptr;
static HANDLE answer_event = nullptr;
static DWORD main_thread_id = 0;
static DWORD details_thread_id = 0;
static std::atomic<bool> details_possible = false;
static uint64_t engine_base = 0;
static uint64_t engine_end = 0;
static LPTOP_LEVEL_EXCEPTION_FILTER previous_filter = nullptr;
static std::atomic<DWORD> filtering_thread_id = 0;

static std::atomic<bool> writing = false;
static DWORD writing_thread_id = 0;
static int report_count = 0;
static bool game_crashed = false;
static CrashReportText crash_text;
static EXCEPTION_RECORD crash_record;
static CONTEXT crash_context;
static DWORD crash_thread_id = 0;
static HANDLE crash_thread = nullptr;

using NtQueryVirtualMemoryFunction = LONG(NTAPI *)(HANDLE, PVOID, int, PVOID, SIZE_T, PSIZE_T);
using NtQueryInformationThreadFunction = LONG(NTAPI *)(HANDLE, int, PVOID, ULONG, PULONG);
static NtQueryVirtualMemoryFunction nt_query_virtual_memory = nullptr;
static NtQueryInformationThreadFunction nt_query_information_thread = nullptr;

struct NtString {
	USHORT length; // In bytes.
	USHORT capacity;
	WCHAR *text;
};

static void flush(CrashReportText &r_text) {
	DWORD written = 0;
	WriteFile(report_file, r_text.get_text(), (DWORD)r_text.get_length(), &written, nullptr);
	r_text.clear();
}

static bool read_memory(uint64_t p_address, void *r_data, size_t p_size) {
	SIZE_T done = 0;
	return ReadProcessMemory(GetCurrentProcess(), (void *)(uintptr_t)p_address, r_data, p_size, &done) && done == p_size;
}

// Asks the system directly. GetModuleHandleEx() and the like wait for the loader's lock.
static bool find_module(uint64_t p_address, Module &r_module) {
	MEMORY_BASIC_INFORMATION memory;
	if (!VirtualQuery((void *)(uintptr_t)p_address, &memory, sizeof(memory)) || memory.State != MEM_COMMIT || memory.Type != MEM_IMAGE) {
		return false;
	}
	r_module.base = (uintptr_t)memory.AllocationBase;
	strcpy(r_module.name, "unknown");

	struct {
		NtString string;
		WCHAR text[512];
	} mapped = {};
	if (nt_query_virtual_memory && nt_query_virtual_memory(GetCurrentProcess(), memory.AllocationBase, 2 /* MemoryMappedFilenameInformation */, &mapped, sizeof(mapped), nullptr) >= 0 && mapped.string.text) {
		// Without its folder, which can hold the player's name.
		const int length = mapped.string.length / sizeof(WCHAR);
		int start = length;
		while (start > 0 && mapped.string.text[start - 1] != '\\') {
			start--;
		}
		int count = 0;
		for (int i = start; i < length && count < (int)sizeof(r_module.name) - 1; i++) {
			const WCHAR c = mapped.string.text[i];
			r_module.name[count++] = c < 128 ? (char)c : '?';
		}
		r_module.name[count] = '\0';
	}

	// kernelbase.dll: .NET raises each fault in C# code once more, with RaiseException().
	r_module.is_dotnet = _stricmp(r_module.name, "kernelbase.dll") == 0 || _stricmp(r_module.name, "coreclr.dll") == 0 || _stricmp(r_module.name, "clrjit.dll") == 0;
	IMAGE_DOS_HEADER dos;
	IMAGE_NT_HEADERS nt;
	if (!r_module.is_dotnet && read_memory(r_module.base, &dos, sizeof(dos)) && read_memory(r_module.base + dos.e_lfanew, &nt, sizeof(nt))) {
		// A C# library that holds machine code as well.
		r_module.is_dotnet = nt.OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_COM_DESCRIPTOR].Size > 0;
	}
	return true;
}

static uint64_t get_code_address(const CONTEXT &p_context) {
#if defined(_M_X64) || defined(__x86_64__)
	return p_context.Rip;
#elif defined(_M_ARM64) || defined(__aarch64__)
	return p_context.Pc;
#else
	return p_context.Eip;
#endif
}

static Certainty judge(const EXCEPTION_RECORD &p_record, const CONTEXT &p_context) {
	switch (p_record.ExceptionCode) {
		case EXCEPTION_STACK_OVERFLOW:
		case CODE_HEAP_CORRUPTION:
			return CRASH;
		case EXCEPTION_ACCESS_VIOLATION:
		case EXCEPTION_IN_PAGE_ERROR:
		case EXCEPTION_ILLEGAL_INSTRUCTION:
		case EXCEPTION_PRIV_INSTRUCTION:
		case EXCEPTION_INT_DIVIDE_BY_ZERO:
		case EXCEPTION_INT_OVERFLOW:
		case EXCEPTION_NONCONTINUABLE_EXCEPTION:
			break;
		default:
			return NO_CRASH;
	}

	// The engine handles none of these.
	const uint64_t address = get_code_address(p_context);
	if (address >= engine_base && address < engine_end) {
		return CRASH;
	}

	const bool is_arithmetic = p_record.ExceptionCode == EXCEPTION_INT_DIVIDE_BY_ZERO || p_record.ExceptionCode == EXCEPTION_INT_OVERFLOW;
	const bool is_null = p_record.ExceptionCode == EXCEPTION_ACCESS_VIOLATION && p_record.NumberParameters >= 2 && p_record.ExceptionInformation[1] < NULL_AREA;
	if (is_arithmetic || is_null) {
		Module module;
		if (!find_module(address, module) || module.is_dotnet) {
			return NO_CRASH; // An ordinary C# exception.
		}
	}
	return MAYBE_HANDLED;
}

static const char *exception_name(DWORD p_code) {
	switch (p_code) {
		case EXCEPTION_ACCESS_VIOLATION:
			return "access violation";
		case EXCEPTION_IN_PAGE_ERROR:
			return "a file could not be read into memory";
		case EXCEPTION_ILLEGAL_INSTRUCTION:
			return "illegal instruction, also the engine's own CRASH_NOW()";
		case EXCEPTION_PRIV_INSTRUCTION:
			return "privileged instruction";
		case EXCEPTION_INT_DIVIDE_BY_ZERO:
			return "division by zero";
		case EXCEPTION_INT_OVERFLOW:
			return "integer overflow";
		case EXCEPTION_STACK_OVERFLOW:
			return "stack overflow";
		case EXCEPTION_NONCONTINUABLE_EXCEPTION:
			return "noncontinuable exception";
		case CODE_HEAP_CORRUPTION:
			return "heap corruption";
		case CODE_ABORT:
			return "abort()";
		case CODE_CSHARP:
			return "C# exception that nothing caught";
		case CODE_CPP_GCC:
		case CODE_CPP_MSVC:
			return "C++ exception that nothing caught";
		default:
			return "exception";
	}
}

static void add_registers(CrashReportText &r_text, const CONTEXT &p_context) {
#if defined(_M_X64) || defined(__x86_64__)
	r_text.add("Registers:");
	r_text.add_register("rip", p_context.Rip);
	r_text.add_register("rsp", p_context.Rsp);
	r_text.add_register("rbp", p_context.Rbp);
	r_text.add_register("rax", p_context.Rax);
	r_text.add_register("rbx", p_context.Rbx);
	r_text.add_register("rcx", p_context.Rcx);
	r_text.add_register("rdx", p_context.Rdx);
	r_text.add_register("rsi", p_context.Rsi);
	r_text.add_register("rdi", p_context.Rdi);
	r_text.add_register("r8", p_context.R8);
	r_text.add_register("r9", p_context.R9);
	r_text.add_register("r10", p_context.R10);
	r_text.add_register("r11", p_context.R11);
	r_text.add_register("r12", p_context.R12);
	r_text.add_register("r13", p_context.R13);
	r_text.add_register("r14", p_context.R14);
	r_text.add_register("r15", p_context.R15);
	r_text.add("\n");
#endif
}

// Moves the context to the caller. False at the end of the stack.
static bool unwind(CONTEXT &r_context) {
#if defined(_M_X64) || defined(__x86_64__)
	DWORD64 base = 0;
	PRUNTIME_FUNCTION function = RtlLookupFunctionEntry(r_context.Rip, &base, nullptr);
	if (function) {
		void *handler_data = nullptr;
		DWORD64 frame = 0;
		RtlVirtualUnwind(UNW_FLAG_NHANDLER, base, r_context.Rip, function, &r_context, &handler_data, &frame, nullptr);
		return r_context.Rip != 0;
	}
	// A function without a frame, or a call to an address that holds no code: the return address is on top of the stack.
	uint64_t caller = 0;
	if (!read_memory(r_context.Rsp, &caller, sizeof(caller))) {
		return false;
	}
	r_context.Rip = caller;
	r_context.Rsp += sizeof(caller);
	return caller != 0;
#elif defined(_M_ARM64) || defined(__aarch64__)
	DWORD64 base = 0;
	PRUNTIME_FUNCTION function = RtlLookupFunctionEntry(r_context.Pc, &base, nullptr);
	if (function) {
		void *handler_data = nullptr;
		DWORD64 frame = 0;
		RtlVirtualUnwind(UNW_FLAG_NHANDLER, base, r_context.Pc, function, &r_context, &handler_data, &frame, nullptr);
		return r_context.Pc != 0;
	}
	if (r_context.Pc == r_context.Lr) {
		return false;
	}
	r_context.Pc = r_context.Lr;
	return r_context.Pc != 0;
#else
	return false;
#endif
}

static void add_thread_name(CrashReportText &r_text) {
	struct {
		NtString string;
		WCHAR text[64];
	} name = {};
	if (nt_query_information_thread && crash_thread && nt_query_information_thread(crash_thread, 38 /* ThreadNameInformation */, &name, sizeof(name), nullptr) >= 0) {
		for (int i = 0; i < name.string.length / (int)sizeof(WCHAR); i++) {
			r_text.add_char(name.string.text[i] < 128 ? (char)name.string.text[i] : '?');
		}
	}
}

static void write_details() {
	static CrashReportText text;

	flush(text); // Left over if the last report ended early.
	SYSTEMTIME now;
	GetSystemTime(&now);
	text.add("Crashed: ");
	text.add_number(now.wYear);
	text.add("-");
	text.add_number(now.wMonth, 10, 2);
	text.add("-");
	text.add_number(now.wDay, 10, 2);
	text.add(" ");
	text.add_number(now.wHour, 10, 2);
	text.add(":");
	text.add_number(now.wMinute, 10, 2);
	text.add(":");
	text.add_number(now.wSecond, 10, 2);
	text.add(" UTC\nThread name: ");
	add_thread_name(text);
	text.add("\n");
	add_registers(text, crash_context);
	text.add("\nBacktrace:\n");
	flush(text);

	CONTEXT context = crash_context;
	for (int i = 0; i < MAX_FRAMES; i++) {
		const uint64_t address = get_code_address(context);
		Module module;
		const bool found = find_module(address, module);
		text.add("[");
		text.add_number(i);
		text.add("] ");
		text.add_place(address, module.base, found ? (module.base == engine_base ? "engine" : module.name) : nullptr);
		text.add("\n");
		// Line by line: if the stack is damaged, the next step can crash.
		flush(text);
		if (!unwind(context)) {
			break;
		}
	}
	text.add("End of report.\n");
	flush(text);
}

static DWORD WINAPI details_thread(void *) {
	while (WaitForSingleObject(request_event, INFINITE) == WAIT_OBJECT_0) {
		write_details();
		SetEvent(answer_event);
	}
	return 0;
}

// Whether the last report is about this one: raised again by .NET, or now at the unhandled exception filter.
static bool is_same_fault(const EXCEPTION_RECORD &p_record, DWORD p_thread_id) {
	if (p_record.ExceptionCode != crash_record.ExceptionCode || p_thread_id != crash_thread_id) {
		return false;
	}
	if (p_record.ExceptionCode == EXCEPTION_ACCESS_VIOLATION && p_record.NumberParameters >= 2 && crash_record.NumberParameters >= 2) {
		return p_record.ExceptionInformation[1] == crash_record.ExceptionInformation[1];
	}
	return p_record.ExceptionAddress == crash_record.ExceptionAddress;
}

static void write_report(const EXCEPTION_RECORD &p_record, const CONTEXT &p_context, Certainty p_certainty) {
	const DWORD thread_id = GetCurrentThreadId();
	while (writing.exchange(true)) {
		if (writing_thread_id == thread_id) {
			return;
		}
		Sleep(10);
	}
	writing_thread_id = thread_id;
	game_crashed |= p_certainty == CRASH;
	if (report_count >= (p_certainty == CRASH ? MAX_REPORTS : MAX_MAYBE_HANDLED_REPORTS) || (report_count > 0 && is_same_fault(p_record, thread_id))) {
		writing_thread_id = 0;
		writing = false;
		return;
	}
	report_count++;

	const uint64_t address = get_code_address(p_context);
	CrashReportText &text = crash_text;
	text.add("CRASH REPORT\nException: ");
	text.add_address(p_record.ExceptionCode);
	text.add(" (");
	text.add(exception_name(p_record.ExceptionCode));
	text.add(")");
	if ((p_record.ExceptionCode == EXCEPTION_ACCESS_VIOLATION || p_record.ExceptionCode == EXCEPTION_IN_PAGE_ERROR) && p_record.NumberParameters >= 2) {
		const ULONG_PTR kind = p_record.ExceptionInformation[0];
		text.add(kind == 0 ? ", reading address " : (kind == 1 ? ", writing address " : ", running code at address "));
		text.add_address(p_record.ExceptionInformation[1]);
	}
	text.add("\nThread: ");
	text.add_number(thread_id);
	text.add(thread_id == main_thread_id ? " (main)\nCode: " : "\nCode: ");
	text.add_address(address);
	text.add("\nEngine loaded at: ");
	text.add_address(engine_base);
	text.add("\n");
	if (p_certainty == MAYBE_HANDLED) {
		text.add("Outside the engine, so something may have handled this. The file is removed if the game goes on and is closed normally.\n");
	}
	flush(text);
	DWORD written = 0;
	WriteFile(report_file, report_header.get_data(), report_header.length(), &written, nullptr);

	crash_record = p_record;
	crash_context = p_context;
	crash_thread_id = thread_id;
	crash_thread = OpenThread(THREAD_QUERY_LIMITED_INFORMATION, FALSE, thread_id);
	if (details_possible) {
		SetEvent(request_event);
		if (WaitForSingleObject(answer_event, DETAILS_TIMEOUT_MSEC) != WAIT_OBJECT_0) {
			details_possible = false;
		}
	}

	writing_thread_id = 0;
	writing = false;
}

static LONG CALLBACK handle_first_chance(EXCEPTION_POINTERS *p_exception) {
	const EXCEPTION_RECORD &record = *p_exception->ExceptionRecord;
	if (GetCurrentThreadId() == details_thread_id) {
		if (record.ExceptionCode == EXCEPTION_ACCESS_VIOLATION) {
			// The crash left the stack damaged. Let the crashed thread go on, and never come back.
			static CrashReportText text;
			text.add("The stack can't be read any further.\nEnd of report.\n");
			flush(text);
			details_possible = false;
			SetEvent(answer_event);
			Sleep(INFINITE);
		}
		return EXCEPTION_CONTINUE_SEARCH;
	}

	const Certainty certainty = judge(record, *p_exception->ContextRecord);
	if (certainty != NO_CRASH) {
		write_report(record, *p_exception->ContextRecord, certainty);
	}
	return EXCEPTION_CONTINUE_SEARCH;
}

static LONG WINAPI handle_unhandled(EXCEPTION_POINTERS *p_exception) {
	const DWORD thread_id = GetCurrentThreadId();
	if (filtering_thread_id == thread_id) {
		return EXCEPTION_CONTINUE_SEARCH; // The previous filter is .NET's, which calls the one it replaced: this.
	}
	filtering_thread_id = thread_id;
	write_report(*p_exception->ExceptionRecord, *p_exception->ContextRecord, CRASH);
	const LONG result = previous_filter ? previous_filter(p_exception) : EXCEPTION_CONTINUE_SEARCH;
	filtering_thread_id = 0;
	return result;
}

static void handle_abort(int) {
	EXCEPTION_RECORD record = {};
	record.ExceptionCode = CODE_ABORT;
	CONTEXT context = {};
	RtlCaptureContext(&context);
	record.ExceptionAddress = (void *)(uintptr_t)get_code_address(context);
	write_report(record, context, CRASH);
}

static void remove_unused_report() {
	if (GetStdHandle(STD_ERROR_HANDLE) == report_file) {
		SetStdHandle(STD_ERROR_HANDLE, nullptr);
	}
	if (!game_crashed) {
		CloseHandle(report_file);
		DeleteFileW((const WCHAR *)report_path.get_data());
	}
}

void CrashReport::_start(const String &p_path, const CharString &p_header) {
	report_path = p_path.replace_char('/', '\\').utf16();
	report_header = p_header;
	main_thread_id = GetCurrentThreadId();

	const HMODULE engine = GetModuleHandleW(nullptr);
	const IMAGE_NT_HEADERS *headers = (const IMAGE_NT_HEADERS *)((const char *)engine + ((const IMAGE_DOS_HEADER *)engine)->e_lfanew);
	engine_base = (uintptr_t)engine;
	engine_end = engine_base + headers->OptionalHeader.SizeOfImage;

	const HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
	if (ntdll) {
		nt_query_virtual_memory = (NtQueryVirtualMemoryFunction)(void *)GetProcAddress(ntdll, "NtQueryVirtualMemory");
		nt_query_information_thread = (NtQueryInformationThreadFunction)(void *)GetProcAddress(ntdll, "NtQueryInformationThread");
	}

	request_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
	answer_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
	if (!request_event || !answer_event) {
		return;
	}
	report_file = CreateFileW((const WCHAR *)report_path.get_data(), FILE_APPEND_DATA, FILE_SHARE_READ, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
	if (report_file == INVALID_HANDLE_VALUE) {
		return;
	}
	atexit(remove_unused_report);

	const HANDLE thread = CreateThread(nullptr, 0, details_thread, nullptr, 0, &details_thread_id);
	if (thread) {
		details_possible = true;
		CloseHandle(thread);
	}

	// When .NET ends the game itself (a crash in or below C# code, an exception that nothing caught, FailFast), it first
	// prints why and which C# functions led there. A game that was not started from a console has nowhere to print it.
	const HANDLE error_output = GetStdHandle(STD_ERROR_HANDLE);
	if (!error_output || error_output == INVALID_HANDLE_VALUE || GetFileType(error_output) == FILE_TYPE_UNKNOWN) {
		SetStdHandle(STD_ERROR_HANDLE, report_file);
	}

	AddVectoredExceptionHandler(0, handle_first_chance);
	previous_filter = SetUnhandledExceptionFilter(handle_unhandled);
	signal(SIGABRT, handle_abort);
}

bool CrashReport::is_report_file(void *p_handle) {
	return report_file != INVALID_HANDLE_VALUE && p_handle == report_file;
}

void CrashReport::scripts_loaded() {
	if (report_file == INVALID_HANDLE_VALUE) {
		return;
	}
	const LPTOP_LEVEL_EXCEPTION_FILTER replaced = SetUnhandledExceptionFilter(handle_unhandled);
	if (replaced != handle_unhandled) {
		previous_filter = replaced;
	}
}

// The sizes of the sections, which the file with the symbols has too. Its time stamp is not that of the program.
String CrashReport::_get_build_id() {
	const char *engine = (const char *)GetModuleHandleW(nullptr);
	const IMAGE_NT_HEADERS *headers = (const IMAGE_NT_HEADERS *)(engine + ((const IMAGE_DOS_HEADER *)engine)->e_lfanew);
	const IMAGE_SECTION_HEADER *sections = IMAGE_FIRST_SECTION(headers);
	String id;
	for (int i = 0; i < headers->FileHeader.NumberOfSections; i++) {
		const char *name = (const char *)sections[i].Name;
		if (strncmp(name, ".text", 8) == 0 || strncmp(name, ".rdata", 8) == 0 || strncmp(name, ".pdata", 8) == 0) {
			id += (id.is_empty() ? "" : "-") + String::num_uint64(sections[i].Misc.VirtualSize, 16);
		}
	}
	return id;
}

#endif // CRASH_REPORT_ENABLED && WINDOWS_ENABLED
