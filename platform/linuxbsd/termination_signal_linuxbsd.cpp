/**************************************************************************/
/*  termination_signal_linuxbsd.cpp                                       */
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

#include "termination_signal_linuxbsd.h"

#include "core/config/engine.h"
#include "scene/main/scene_tree.h"
#include "scene/main/window.h"

#include <unistd.h>

#include <csignal>

static volatile sig_atomic_t termination_requested = 0;

// A project that doesn't get to the request in this time is taken to be frozen.
static constexpr unsigned int TERMINATION_TIMEOUT_SECONDS = 10;

static void _handle_termination_signal(int p_signal) {
	alarm(TERMINATION_TIMEOUT_SECONDS); // Ends the process, unless the main loop cancels it.
	termination_requested = 1; // Last: this can run on another thread, and the main loop must find an alarm to cancel.
}

void TerminationSignal::set_up(const MainLoop *p_main_loop) {
	// The editor would ask about unsaved changes, with nobody there to answer.
	if (!Object::cast_to<SceneTree>(p_main_loop) || Engine::get_singleton()->is_editor_hint() || Engine::get_singleton()->is_project_manager_hint()) {
		return;
	}

	struct sigaction action = {};
	action.sa_handler = _handle_termination_signal;
	action.sa_flags = SA_RESTART | SA_RESETHAND; // A second signal ends the process at once.
	sigaction(SIGTERM, &action, nullptr);
}

void TerminationSignal::process(MainLoop *p_main_loop) {
	if (!termination_requested) {
		return;
	}
	termination_requested = 0;
	alarm(0);

	const SceneTree *tree = Object::cast_to<SceneTree>(p_main_loop);
	if (tree && tree->get_root()) {
		tree->get_root()->notify_close_request();
	}
}
