using System;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Threading;
using Godot;

namespace CSharpChecks;

/// <summary>
/// Gives the engine arguments that nothing else holds, and lets .NET collect while the engine still works with them.
/// </summary>
public partial class CollectedArguments : Node
{
    private const int VertexCount = 3000;

    private int _wrong;
    private string? _heard;

    [Signal]
    public delegate void HitEventHandler(string text);

    public override void _Ready()
    {
        double seconds = 10;
        string[] kinds = ["mesh", "signal"];

        foreach (string arg in OS.GetCmdlineUserArgs())
        {
            if (arg.StartsWith("--seconds="))
                seconds = double.Parse(arg["--seconds=".Length..], CultureInfo.InvariantCulture);
            else if (arg.StartsWith("--kind="))
                kinds = [arg["--kind=".Length..]];
        }

        bool ok = kinds.Select(kind => Check(kind, seconds)).ToArray().All(passed => passed);
        GetTree().Quit(ok ? 0 : 1);
    }

    private bool Check(string kind, double seconds)
    {
        _wrong = 0;
        int calls = kind switch
        {
            "mesh" => BuildMeshes(seconds),
            "signal" => SendSignals(seconds),
            _ => throw new ArgumentException($"No such kind: {kind}"),
        };

        bool ok = _wrong == 0;
        GD.Print($"COLLECTED_ARGUMENTS {(ok ? "OK" : "FAILED")} {kind}: {calls} calls, {_wrong} wrong");
        return ok;
    }

    private static int Repeat(double seconds, Action action)
    {
        int calls = 0;
        for (var clock = Stopwatch.StartNew(); clock.Elapsed.TotalSeconds < seconds; calls++)
            action();
        return calls;
    }

    /// <summary>The arrays of a mesh are temporary objects, and another thread collects while the engine reads them.</summary>
    private int BuildMeshes(double seconds)
    {
        bool stop = false;
        var collector = new Thread(() =>
        {
            while (!Volatile.Read(ref stop))
            {
                GC.Collect(0);
                GC.WaitForPendingFinalizers();
            }
        });
        collector.Start();

        int calls = Repeat(seconds, () =>
        {
            using var mesh = new ArrayMesh();
            mesh.AddSurfaceFromArrays(Mesh.PrimitiveType.Triangles, MakeSurface());
            if (mesh.GetSurfaceCount() != 1 || mesh.SurfaceGetArrayLen(0) != VertexCount)
                _wrong++;
        });

        Volatile.Write(ref stop, true);
        collector.Join();
        return calls;
    }

    private static Godot.Collections.Array MakeSurface()
    {
        var arrays = new Godot.Collections.Array();
        arrays.Resize((int)Mesh.ArrayType.Max);
        arrays[(int)Mesh.ArrayType.Vertex] = new Vector3[VertexCount];
        arrays[(int)Mesh.ArrayType.Normal] = Enumerable.Repeat(Vector3.Up, VertexCount).ToArray();
        return arrays;
    }

    /// <summary>The first listener collects. The engine then hands the same argument to the second.</summary>
    private int SendSignals(double seconds)
    {
        // Through the engine: for handlers added with += it makes one call, and they share what it was given.
        Connect(SignalName.Hit, Callable.From<string>(CollectNow));
        Connect(SignalName.Hit, Callable.From<string>(text => _heard = text));

        int number = 0;
        return Repeat(seconds, () =>
        {
            number++;
            _heard = null;
            EmitSignal(SignalName.Hit, MakeArguments(number));
            if (_heard != $"text number {number}")
                _wrong++;
        });
    }

    // In a method of its own, so that nothing of it stays on the caller's stack.
    [MethodImpl(MethodImplOptions.NoInlining)]
    private static Variant[] MakeArguments(int number) => [$"text number {number}"];

    private static void CollectNow(string text)
    {
        GC.Collect();
        GC.WaitForPendingFinalizers();
    }
}
