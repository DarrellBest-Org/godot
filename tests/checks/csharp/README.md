# C# checks

Several threads may take and let go of the same native object, and .NET's garbage collector runs beside them. Every read must lead to that
object, and nothing may be left over:

    dotnet build tests/checks/csharp
    DOTNET_GCgen0size=0x40000 godot --headless --path tests/checks/csharp

It prints OK for each kind and exits with 0, and must print no errors. `-- --kind=dispose` (or `collect`, `script`, `last`, `last_script`) runs one kind,
`-- --seconds=60` runs each for longer. `DOTNET_GCgen0size` makes .NET collect more often.

`moved_owners.tscn` reads and lets go of arrays, dictionaries and variants while .NET moves the objects that own them. Same options, with the kinds
`read` and `release`.

`collected_arguments.tscn` gives the engine arguments that nothing else holds, and collects during the call. Kinds: `mesh`, `signal`. The editor
loads a debug build of GodotSharp, which keeps such objects until the calling method returns, so it always passes there. Use an exported game, or
a copy of the engine with `GodotSharp/Api/Release` in place of `GodotSharp/Api/Debug`. On Linux, `MALLOC_PERTURB_=165` overwrites freed memory,
so that reading it shows:

    MALLOC_PERTURB_=165 godot --headless --path tests/checks/csharp res://collected_arguments.tscn

`first_use.tscn` lets six threads create the first instance of 100 script classes at the same moment. `script_churn.tscn` creates and
drops them on six threads, each with classes of its own, or all with the same ones after `-- --share`. Both must also print no errors.

`weak_references.tscn` reads weak references while another thread deletes the objects, and quits with thousands of objects waiting for .NET's
finalizer thread. It must exit with 0 and print no errors every time, so run it 20 times with `-- --seconds=1.5` and `MALLOC_PERTURB_=165`.

What it costs to pass objects between C# and the engine, to compare two builds:

    godot --headless --path tests/checks/csharp res://wrapper_cost.tscn

Text after `--` picks the lines that contain it. Run the builds in turns: the times move by 10% from run to run.

Build with the packages in the engine's own `GodotSharp/Tools/nupkgs`.

`crash_report.tscn` crashes on purpose, in a garbage collection or with `-- --kind=engine` in the engine. Both must print a whole C++ backtrace first.
After it comes the C# backtrace and "the game was told" for `engine`, and for `collection` a line that says why there are none.

`termination.sh GODOT` sends SIGTERM to a game, as Linux does at logout. The game must be able to save, now or a second later, and a second signal or 10
seconds without an answer must end it.
