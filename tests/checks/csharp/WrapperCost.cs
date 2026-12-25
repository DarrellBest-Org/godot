using System;
using System.Diagnostics;
using System.Linq;
using Godot;

namespace CSharpChecks;

/// <summary>What it costs to pass objects between C# and the engine, on one thread. Prints the fastest of several rounds.</summary>
public partial class WrapperCost : Node
{
    private const int Rounds = 15;
    private const int Calls = 100_000;

    public override void _Ready()
    {
        using var inner = new StandardMaterial3D();
        using var outer = new StandardMaterial3D { NextPass = inner };
        using var unheldOuter = new StandardMaterial3D();
        using (var unheld = new StandardMaterial3D())
            unheldOuter.NextPass = unheld;
        using var resource = new SharedResource();
        var script = GD.Load<CSharpScript>("res://SharedResource.cs");

        Measure("read an object that C# holds", () => _ = outer.NextPass);
        Measure("read an object and dispose it", () => unheldOuter.NextPass.Dispose());
        Measure("new material and dispose", () => new StandardMaterial3D().Dispose());
        Measure("new node and free", () => new Node().Free());
        Measure("new resource with a C# script", () => new SharedResource().Dispose());
        Measure("the same made by the engine", () => script.New().AsGodotObject().Dispose());
        Measure("hand an object over and back", () =>
        {
            using var array = new Godot.Collections.Array { inner };
        });
        Measure("hand a lone object over and back", () =>
        {
            using var array = new Godot.Collections.Array { resource };
        });
        Measure("engine calls a C# method", () => resource.Call(SharedResource.MethodName.Answer));

        GetTree().Quit();
    }

    private static void Measure(string name, Action action)
    {
        string[] only = OS.GetCmdlineUserArgs();
        if (only.Length > 0 && !only.Any(name.Contains))
            return;

        double best = Enumerable.Range(0, Rounds).Min(_ =>
        {
            GC.Collect();
            GC.WaitForPendingFinalizers();
            long start = Stopwatch.GetTimestamp();
            for (int i = 0; i < Calls; i++)
                action();
            return Stopwatch.GetElapsedTime(start).TotalNanoseconds / Calls;
        });
        GD.Print($"WRAPPER_COST {name}: {best:F0} ns");
    }
}
