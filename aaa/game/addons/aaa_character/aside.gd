class_name AaaAside
extends RefCounted
## Work that goes on beside the game, on another thread, and that nobody has to wait for: not the frame that asked for it, and
## not the node either, which may be freed long before it ends. `AaaHair` and `AaaHairMotion` do their long parts so.

## It has ended, however that came. Emitted on the main thread, once: connect with CONNECT_ONE_SHOT what holds on to this.
signal ended

## Asks it to end early. The work has to look at this now and then.
var stop := false
## It has ended, and what it made may be used.
var done := false
## What it made, for whoever asked.
var made: Variant

var _task := -1

## How many go on is also in this meta of `Engine`, once there have been any: the harness takes no picture until it is 0.
const COUNT := &"aaa_going"

static var _going: Array[AaaAside] = []
static var _root: Window


## Calls `work` with the new `AaaAside`, on another thread. From the main thread only.
static func begin(work: Callable) -> AaaAside:
	var out := AaaAside.new()
	_going.append(out)
	Engine.set_meta(COUNT, _going.size())
	var tree := Engine.get_main_loop() as SceneTree
	if tree != null and tree.root != _root:  # before the engine takes itself apart, all has to have ended
		_root = tree.root
		_root.tree_exiting.connect(wait_for_all)
	out._task = WorkerThreadPool.add_task(func() -> void:
		if not out.stop:
			work.call(out)
		_end.bind(out).call_deferred())
	return out


## How many go on, with those that were asked to end.
static func going() -> int:
	return _going.size()


## Asks all to end and waits until they have.
static func wait_for_all() -> void:
	for one in _going:
		one.stop = true
	for one: AaaAside in _going.duplicate():
		while not WorkerThreadPool.is_task_completed(one._task):
			RenderingServer.force_sync()  # it may be waiting for a mesh, which this thread has to hand over
		_end(one)


static func _end(one: AaaAside) -> void:
	if one._task == -1:
		return
	WorkerThreadPool.wait_for_task_completion(one._task)  # it has nothing left to do
	one._task = -1
	_going.erase(one)
	Engine.set_meta(COUNT, _going.size())
	one.done = true
	one.ended.emit()
