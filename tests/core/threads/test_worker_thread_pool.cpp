/**************************************************************************/
/*  test_worker_thread_pool.cpp                                           */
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

TEST_FORCE_LINK(test_worker_thread_pool)

#include "core/object/callable_mp.h"
#include "core/object/worker_thread_pool.h"
#include "core/os/os.h"

namespace TestWorkerThreadPool {

static LocalVector<SafeNumeric<int>> counter;
static SafeFlag exit;

static void static_test(void *p_arg) {
	counter[(uint64_t)p_arg].increment();
	counter[0].add(2);
}
static void static_callable_test() {
	counter[0].sub(2);
}
TEST_CASE("[WorkerThreadPool] Process threads using individual tasks") {
	for (int iterations = 0; iterations < 500; iterations++) {
		const int count = Math::pow(2.0f, Math::random(0.0f, 5.0f));
		const bool low_priority = Math::rand() % 2;

		LocalVector<WorkerThreadPool::TaskID> tasks1;
		LocalVector<WorkerThreadPool::TaskID> tasks2;
		tasks1.resize(count);
		tasks2.resize(count);

		counter.clear();
		counter.resize(count);
		for (int i = 0; i < count; i++) {
			tasks1[i] = WorkerThreadPool::get_singleton()->add_native_task(static_test, (void *)(uintptr_t)i, low_priority);
			tasks2[i] = WorkerThreadPool::get_singleton()->add_task(callable_mp_static(static_callable_test), !low_priority);
		}
		for (int i = 0; i < count; i++) {
			WorkerThreadPool::get_singleton()->wait_for_task_completion(tasks1[i]);
			WorkerThreadPool::get_singleton()->wait_for_task_completion(tasks2[i]);
		}

		bool all_run_once = true;
		for (int i = 0; i < count; i++) {
			//Reduce number of check messages
			all_run_once &= counter[i].get() == 1;
		}
		CHECK(all_run_once);
	}
}

static void static_group_test(void *p_arg, uint32_t p_index) {
	counter[p_index].increment();
	counter[0].add((uintptr_t)p_arg);
}
static void static_callable_group_test(uint32_t p_index) {
	counter[p_index].increment();
	counter[0].sub(2);
}
TEST_CASE("[WorkerThreadPool] Process elements using group tasks") {
	for (int iterations = 0; iterations < 500; iterations++) {
		const int count = Math::pow(2.0f, Math::random(0.0f, 5.0f));
		const int tasks = Math::pow(2.0f, Math::random(0.0f, 5.0f));
		const bool low_priority = Math::rand() % 2;

		counter.clear();
		counter.resize(count);
		WorkerThreadPool::GroupID group1 = WorkerThreadPool::get_singleton()->add_native_group_task(static_group_test, (void *)2, count, tasks, !low_priority);
		WorkerThreadPool::GroupID group2 = WorkerThreadPool::get_singleton()->add_group_task(callable_mp_static(static_callable_group_test), count, tasks, low_priority);
		WorkerThreadPool::get_singleton()->wait_for_group_task_completion(group1);
		WorkerThreadPool::get_singleton()->wait_for_group_task_completion(group2);

		bool all_run_once = true;
		for (int i = 0; i < count; i++) {
			//Reduce number of check messages
			all_run_once &= counter[i].get() == 2;
		}
		CHECK(all_run_once);
	}
}

static void static_test_daemon(void *p_arg) {
	while (!exit.is_set()) {
		counter[0].add(1);
		WorkerThreadPool::get_singleton()->yield();
	}
}

static void static_busy_task(void *p_arg) {
	while (!exit.is_set()) {
		OS::get_singleton()->delay_usec(1);
	}
}

static void static_legit_task(void *p_arg) {
	*((bool *)p_arg) = counter[0].get() > 0;
	counter[1].add(1);
}

TEST_CASE("[WorkerThreadPool] Run a yielding daemon as the only hope for other tasks to run") {
	exit.clear();
	counter.clear();
	counter.resize(2);

	WorkerThreadPool::TaskID daemon_task_id = WorkerThreadPool::get_singleton()->add_native_task(static_test_daemon, nullptr, true);

	int num_threads = WorkerThreadPool::get_singleton()->get_thread_count();

	// Keep all the other threads busy.
	LocalVector<WorkerThreadPool::TaskID> task_ids;
	for (int i = 0; i < num_threads - 1; i++) {
		task_ids.push_back(WorkerThreadPool::get_singleton()->add_native_task(static_busy_task, nullptr, true));
	}

	LocalVector<WorkerThreadPool::TaskID> legit_task_ids;
	LocalVector<bool> legit_task_needed_yield;
	int legit_tasks_count = num_threads * 4;
	legit_task_needed_yield.resize(legit_tasks_count);
	for (int i = 0; i < legit_tasks_count; i++) {
		legit_task_needed_yield[i] = false;
		task_ids.push_back(WorkerThreadPool::get_singleton()->add_native_task(static_legit_task, &legit_task_needed_yield[i], i >= legit_tasks_count / 2));
	}

	while (counter[1].get() != legit_tasks_count) {
		OS::get_singleton()->delay_usec(1);
	}

	exit.set();
	for (uint32_t i = 0; i < task_ids.size(); i++) {
		WorkerThreadPool::get_singleton()->wait_for_task_completion(task_ids[i]);
	}
	WorkerThreadPool::get_singleton()->notify_yield_over(daemon_task_id);
	WorkerThreadPool::get_singleton()->wait_for_task_completion(daemon_task_id);

	CHECK_MESSAGE(counter[0].get() > 0, "Daemon task should have looped at least once.");
	CHECK_MESSAGE(counter[1].get() == legit_tasks_count, "All legit tasks should have been able to run.");

	bool all_needed_yield = true;
	for (int i = 0; i < legit_tasks_count; i++) {
		if (!legit_task_needed_yield[i]) {
			all_needed_yield = false;
			break;
		}
	}
	CHECK_MESSAGE(all_needed_yield, "All legit tasks should have needed the daemon yielding to run.");
}

static void static_slow_task(void *p_arg) {
	OS::get_singleton()->delay_usec(20'000);
	((SafeNumeric<int> *)p_arg)->increment();
}

struct PoolQuit {
	WorkerThreadPool *pool = nullptr;
	SafeFlag done;
};

static void static_quit_pool(void *p_arg) {
	PoolQuit *quit = (PoolQuit *)p_arg;
	quit->pool->exit_languages_threads();
	quit->done.set();
}

TEST_CASE("[WorkerThreadPool] Quit with low priority tasks still queued") {
	const int task_count = 6;
	SafeNumeric<int> tasks_run;

	// Four threads, only one of which may run low priority tasks: the others find nothing to do but the queue not empty.
	WorkerThreadPool *pool = memnew(WorkerThreadPool(false));
	pool->init(4, 0.25);
	for (int i = 0; i < task_count; i++) {
		pool->add_native_task(static_slow_task, &tasks_run, false);
	}

	PoolQuit quit;
	quit.pool = pool;
	Thread quitter;
	quitter.start(static_quit_pool, &quit);

	const uint64_t deadline = OS::get_singleton()->get_ticks_msec() + 10'000;
	while (!quit.done.is_set() && OS::get_singleton()->get_ticks_msec() < deadline) {
		OS::get_singleton()->delay_usec(1000);
	}
	CHECK_MESSAGE(quit.done.is_set(), "The pool should quit once its queued tasks are done.");
	CHECK_MESSAGE(tasks_run.get() == task_count, "Every queued task should have run.");

	// If it is stuck, new tasks wake the sleeping threads, so that a failure does not hang the test run.
	SafeNumeric<int> wake_ups;
	while (!quit.done.is_set()) {
		pool->add_native_task(static_slow_task, &wake_ups, true);
		OS::get_singleton()->delay_usec(50'000);
	}
	quitter.wait_to_finish();
	pool->finish();
	memdelete(pool);
}

static void static_locking_task(void *p_arg) {
	MutexLock lock(*(Mutex *)p_arg);
}

static void static_count_element(void *p_arg, uint32_t p_index) {
	((SafeNumeric<int> *)p_arg)->increment();
}

struct GroupWait {
	Mutex mutex;
	SafeNumeric<int> elements_run;
	SafeFlag locked;
	SafeFlag go;
	SafeFlag done;
};

static void static_wait_for_group_with_lock(void *p_arg) {
	GroupWait *wait = (GroupWait *)p_arg;
	WorkerThreadPool *pool = WorkerThreadPool::get_singleton();
	MutexLock lock(wait->mutex);
	wait->locked.set();
	while (!wait->go.is_set()) {
		OS::get_singleton()->delay_usec(100);
	}
	WorkerThreadPool::GroupID group = pool->add_native_group_task(static_count_element, &wait->elements_run, 20, -1, true);
	pool->help_group_task(group);
	wait->done.set_to(wait->elements_run.get() == 20);
	lock.temp_unlock(); // The threads are free again, whether or not the group was run.
	pool->wait_for_group_task_completion(group);
}

TEST_CASE("[WorkerThreadPool] Help a group while every thread is blocked on the caller's lock") {
	WorkerThreadPool *pool = WorkerThreadPool::get_singleton();
	GroupWait wait;
	Thread waiter;
	waiter.start(static_wait_for_group_with_lock, &wait);
	while (!wait.locked.is_set()) {
		OS::get_singleton()->delay_usec(100);
	}

	LocalVector<WorkerThreadPool::TaskID> blocked;
	for (int i = 0; i < pool->get_thread_count(); i++) {
		blocked.push_back(pool->add_native_task(static_locking_task, &wait.mutex, true));
	}
	OS::get_singleton()->delay_usec(20'000); // Long enough for every thread to take one and block.
	wait.go.set();
	waiter.wait_to_finish();
	for (WorkerThreadPool::TaskID id : blocked) {
		pool->wait_for_task_completion(id);
	}

	CHECK_MESSAGE(wait.done.is_set(), "The caller should have run the whole group itself, without a free thread.");
	CHECK_MESSAGE(wait.elements_run.get() == 20, "Every element should have run exactly once.");
}

static void static_count_running(void *p_arg) {
	SafeNumeric<int> *running = static_cast<SafeNumeric<int> *>(p_arg);
	running[1].exchange_if_greater(running[0].increment());
	OS::get_singleton()->delay_usec(2'000);
	running[0].decrement();
}

TEST_CASE("[WorkerThreadPool] A named pool runs no more tasks at once than the threads it was created with") {
	WorkerThreadPool *pool = WorkerThreadPool::get_named_pool("TestLimitedPool", 2, 1.0);
	REQUIRE(pool->get_thread_count() == 2);
	CHECK_MESSAGE(WorkerThreadPool::get_named_pool("TestLimitedPool") == pool, "The same name should give the same pool.");

	SafeNumeric<int> running[2]; // Now, and the most so far.
	LocalVector<WorkerThreadPool::TaskID> tasks;
	for (int i = 0; i < 40; i++) {
		tasks.push_back(pool->add_native_task(static_count_running, running, i % 2 == 0));
	}
	for (WorkerThreadPool::TaskID id : tasks) {
		pool->wait_for_task_completion(id);
	}

	CHECK(running[0].get() == 0);
	CHECK(running[1].get() == 2);
}

struct PumpTest {
	WorkerThreadPool *pool = nullptr;
	SafeNumeric<uint64_t> pump_thread;
	SafeNumeric<int> rounds;
	SafeNumeric<int> run_by_pump;
	SafeNumeric<int> run;
	SafeFlag quit;

	static PumpTest *current;
	static void run_pump() { current->pump(); }
	void pump() {
		pump_thread.set(Thread::get_caller_id());
		while (!quit.is_set()) {
			rounds.increment();
			pool->yield();
		}
	}
	void other(int p_unused) {
		if (pump_thread.get() == Thread::get_caller_id()) {
			run_by_pump.increment();
		}
		OS::get_singleton()->delay_usec(2'000);
		run.increment();
	}
};
PumpTest *PumpTest::current = nullptr;

TEST_CASE("[WorkerThreadPool] A pump task that yields is not made to run other tasks") {
	WorkerThreadPool *pool = WorkerThreadPool::get_named_pool("TestPumpPool", 3, 1.0);
	PumpTest test;
	test.pool = pool;
	PumpTest::current = &test;
	WorkerThreadPool::TaskID pump = pool->add_task(callable_mp_static(&PumpTest::run_pump), true, "Pump", true);
	while (test.rounds.get() == 0) {
		OS::get_singleton()->delay_usec(100);
	}

	LocalVector<WorkerThreadPool::TaskID> tasks;
	for (int i = 0; i < 40; i++) {
		tasks.push_back(pool->add_template_task(&test, &PumpTest::other, 0, i % 2 == 0));
	}
	OS::get_singleton()->delay_usec(5'000);
	pool->notify_yield_over(pump); // The pump has its turn while the others still wait.
	for (int i = 0; i < 20 && test.rounds.get() < 2; i++) {
		OS::get_singleton()->delay_usec(500);
	}
	CHECK_MESSAGE(test.rounds.get() == 2, "The pump should go on at once.");
	CHECK_MESSAGE(test.run.get() < 40, "The pump should not have to wait for the other tasks.");
	for (WorkerThreadPool::TaskID id : tasks) {
		pool->wait_for_task_completion(id);
	}
	CHECK_MESSAGE(test.run.get() == 40, "The other threads should run every task.");
	CHECK_MESSAGE(test.run_by_pump.get() == 0, "The pump's thread should have run none of them.");

	test.quit.set();
	pool->notify_yield_over(pump);
	pool->wait_for_task_completion(pump);
}

TEST_CASE("[WorkerThreadPool] A pool with one thread runs low priority tasks") {
	WorkerThreadPool *pool = WorkerThreadPool::get_named_pool("TestOneThreadPool", 1, 1.0);
	SafeNumeric<int> running[2];
	WorkerThreadPool::TaskID task = pool->add_native_task(static_count_running, running, false);

	// Waiting for a task that never starts would hang, so give up after 5 seconds.
	for (int i = 0; i < 5000 && !pool->is_task_completed(task); i++) {
		OS::get_singleton()->delay_usec(1'000);
	}
	REQUIRE(pool->is_task_completed(task));
	pool->wait_for_task_completion(task);
	CHECK(running[1].get() == 1);
}

struct OrderedTasks {
	Semaphore started;
	Semaphore go_on;
	LocalVector<int> order; // Only one thread adds to it.

	void block(int p_unused) {
		started.post();
		go_on.wait();
	}
	void note(int p_number) { order.push_back(p_number); }
};

TEST_CASE("[WorkerThreadPool] Tasks that wait for a thread can be expedited and canceled") {
	WorkerThreadPool *pool = WorkerThreadPool::get_named_pool("TestExpeditePool", 1, 1.0);
	OrderedTasks ordered;
	WorkerThreadPool::TaskID blocker = pool->add_template_task(&ordered, &OrderedTasks::block, 0, true);
	ordered.started.wait();

	WorkerThreadPool::TaskID tasks[4];
	for (int i = 0; i < 4; i++) {
		tasks[i] = pool->add_template_task(&ordered, &OrderedTasks::note, i, true);
	}
	pool->expedite_task(blocker); // Has started: nothing happens.
	CHECK_FALSE(pool->try_cancel_task(blocker));
	pool->expedite_task(tasks[2]);
	CHECK(pool->try_cancel_task(tasks[1]));

	ordered.go_on.post();
	pool->wait_for_task_completion(blocker);
	for (int i : { 0, 2, 3 }) {
		pool->wait_for_task_completion(tasks[i]);
	}
	REQUIRE(ordered.order.size() == 3);
	CHECK(ordered.order[0] == 2);
	CHECK(ordered.order[1] == 0);
	CHECK(ordered.order[2] == 3);
}

TEST_CASE("[WorkerThreadPool] Low priority tasks behind many others can be expedited and canceled") {
	WorkerThreadPool *pool = WorkerThreadPool::get_named_pool("TestExpediteLowPool", 1, 1.0);
	OrderedTasks ordered;
	WorkerThreadPool::TaskID blocker = pool->add_template_task(&ordered, &OrderedTasks::block, 0, true);
	ordered.started.wait();

	// The first gets the only thread for low priority tasks and is next in line, the others wait for it.
	WorkerThreadPool::TaskID low[4];
	for (int i = 0; i < 4; i++) {
		low[i] = pool->add_template_task(&ordered, &OrderedTasks::note, 10 + i, false);
	}
	WorkerThreadPool::TaskID high = pool->add_template_task(&ordered, &OrderedTasks::note, 0, true);
	CHECK(pool->try_cancel_task(low[0]));
	CHECK(pool->try_cancel_task(low[2]));
	pool->expedite_task(low[3]);

	ordered.go_on.post();
	pool->wait_for_task_completion(blocker);
	for (WorkerThreadPool::TaskID task : { low[3], high, low[1] }) {
		pool->wait_for_task_completion(task);
	}
	REQUIRE(ordered.order.size() == 3);
	CHECK(ordered.order[0] == 13);
	CHECK(ordered.order[1] == 0);
	CHECK(ordered.order[2] == 11);

	// The thread for low priority tasks is free again.
	WorkerThreadPool::TaskID last = pool->add_template_task(&ordered, &OrderedTasks::note, 20, false);
	pool->wait_for_task_completion(last);
	CHECK(ordered.order[3] == 20);
}

} // namespace TestWorkerThreadPool
