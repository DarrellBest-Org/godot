/**************************************************************************/
/*  crash_report.h                                                        */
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

#include "core/string/ustring.h"

#if !defined(TOOLS_ENABLED) && (defined(WINDOWS_ENABLED) || (defined(LINUXBSD_ENABLED) && defined(__GLIBC__)))
#define CRASH_REPORT_ENABLED
#endif

// Leaves a file in the user data folder of an exported game when it crashes, also from a release template, which has
// no crash handler. The file stays on the player's computer. `misc/scripts/read_crash_report.py` puts names to its addresses.
class CrashReport {
#ifdef CRASH_REPORT_ENABLED
	// Per platform. `p_header` is written into each report as it is.
	static void _start(const String &p_path, const CharString &p_header);
	static String _get_build_id();
#endif

public:
	// Call once the user data folder exists.
	static void initialize();
	// Call once the script languages are loaded: on Windows, .NET puts itself in our place.
	static void scripts_loaded();

#if defined(CRASH_REPORT_ENABLED) && defined(WINDOWS_ENABLED)
	// The report can stand in for the error output. The engine's own messages don't belong in it.
	static bool is_report_file(void *p_handle);
#endif
};
