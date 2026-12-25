# C# checks

Several threads may take and let go of the same native object, and .NET's garbage collector runs beside them. Every read must lead to that
object, and nothing may be left over:

    dotnet build tests/checks/csharp
    DOTNET_GCgen0size=0x40000 godot --headless --path tests/checks/csharp

It prints OK for each kind and exits with 0, and must print no errors. `-- --kind=dispose` (or `collect`, `script`, `last`, `last_script`) runs one kind,
`-- --seconds=60` runs each for longer. `DOTNET_GCgen0size` makes .NET collect more often.

What it costs to pass objects between C# and the engine, to compare two builds:

    godot --headless --path tests/checks/csharp res://wrapper_cost.tscn

Text after `--` picks the lines that contain it. Run the builds in turns: the times move by 10% from run to run.

Build with the packages in the engine's own `GodotSharp/Tools/nupkgs`.

`crash_report.tscn` crashes on purpose, in a garbage collection or with `-- --kind=engine` in the engine. Both must print a whole C++ backtrace first.
After it comes the C# backtrace and "the game was told" for `engine`, and for `collection` a line that says why there are none.
