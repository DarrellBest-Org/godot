/**************************************************************************/
/*  crash_report_text.h                                                   */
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

#pragma once

#include <cstddef>
#include <cstdint>

// Text for a crash report. Takes no heap memory and no lock, so it works whatever state the program is in.
class CrashReportText {
	char text[2048];
	size_t length = 0;

public:
	const char *get_text() const { return text; }
	size_t get_length() const { return length; }
	void clear() { length = 0; }

	void add_char(char p_char) {
		if (length < sizeof(text)) {
			text[length++] = p_char;
		}
	}

	void add(const char *p_text) {
		while (*p_text) {
			add_char(*p_text++);
		}
	}

	void add_number(uint64_t p_value, unsigned int p_base = 10, int p_digits = 1) {
		char digits[24];
		int count = 0;
		do {
			digits[count++] = "0123456789abcdef"[p_value % p_base];
			p_value /= p_base;
		} while (p_value > 0 || count < p_digits);
		while (count > 0) {
			add_char(digits[--count]);
		}
	}

	void add_address(uint64_t p_address) {
		add("0x");
		add_number(p_address, 16);
	}

	// `engine` marks the program itself, whatever its file is called: read_crash_report.py looks for it.
	void add_place(uint64_t p_address, uint64_t p_module_base, const char *p_module) {
		if (p_module) {
			add(p_module);
			add("+");
			add_address(p_address - p_module_base);
		} else {
			add("no module (C# or other generated code)");
		}
	}

	void add_register(const char *p_name, uint64_t p_value) {
		add(" ");
		add(p_name);
		add("=");
		add_number(p_value, 16);
	}
};
