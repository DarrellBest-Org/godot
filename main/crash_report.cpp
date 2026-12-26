/**************************************************************************/
/*  crash_report.cpp                                                      */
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

#include "core/config/engine.h"
#include "core/config/project_settings.h"
#include "core/io/dir_access.h"
#include "core/io/file_access.h"
#include "core/os/os.h"
#include "core/os/time.h"
#include "core/version.h"

#ifdef CRASH_REPORT_ENABLED
static constexpr int MAX_KEPT_REPORTS = 10;

static void remove_old_reports(const String &p_folder) {
	Vector<String> reports;
	for (const String &file : DirAccess::get_files_at(p_folder)) {
		if (!file.begins_with("crash_") || file.get_extension() != "txt") {
			continue;
		}
		const String path = p_folder.path_join(file);
		if (FileAccess::get_size(path) == 0) {
			// Windows: from a game that was killed. While its game still runs it can't be removed.
			DirAccess::remove_absolute(path);
		} else {
			reports.push_back(path);
		}
	}
	// The names begin with the date, so the oldest come first.
	reports.sort();
	for (int i = 0; i < reports.size() - MAX_KEPT_REPORTS; i++) {
		DirAccess::remove_absolute(reports[i]);
	}
}
#endif

void CrashReport::initialize() {
	const bool enabled = GLOBAL_DEF("debug/settings/crash_handler/write_report_file", true);

#ifdef CRASH_REPORT_ENABLED
	OS *os = OS::get_singleton();
	if (!enabled || os->is_disable_crash_handler() || os->is_crash_handler_silent()) {
		return;
	}

	const String folder = os->get_user_data_dir().path_join("crash_reports");
	if (DirAccess::make_dir_recursive_absolute(folder) != OK) {
		return;
	}
	remove_old_reports(folder);

	const String started = Time::get_singleton()->get_datetime_string_from_system(false, true);
	const String name = vformat("crash_%s_%d.txt", started.replace(" ", "_").replace(":", "-"), os->get_process_id());

	String header;
	header += vformat("Game: %s %s\n", GLOBAL_GET("application/config/name"), GLOBAL_GET("application/config/version"));
	header += vformat("Engine: %s (%s), %s\n", GODOT_VERSION_FULL_NAME, GODOT_VERSION_HASH, Engine::get_singleton()->get_architecture_name());
	header += vformat("Build: %s\n", _get_build_id());
	header += vformat("System: %s %s, %s, %d threads\n", os->get_distribution_name(), os->get_version(), os->get_processor_name(), os->get_processor_count());
	header += vformat("Game started: %s (local time)\n", started);

	_start(folder.path_join(name), header.utf8());
#else
	(void)enabled;
#endif
}

#if !defined(CRASH_REPORT_ENABLED) || !defined(WINDOWS_ENABLED)
void CrashReport::scripts_loaded() {
}
#endif
