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

        // Calls that change nothing but numbers show what the call itself costs.
        using var values = new Godot.Collections.Array { "some text", 5 };
        using var name = new StringName("some_name");
        Variant number = 5;
        Variant text = "some text";
        float size = 0;
        Measure("set a number", () => inner.Metallic = 0.5f);
        Measure("read a number", () => size += inner.Metallic);
        Measure("pass a StringName", () => inner.HasMeta(name));
        Measure("pass a Variant", () => inner.SetMeta(name, number));
        Measure("size of an array", () => _ = values.Count);
        Measure("number out of an array", () => _ = values[1]);
        Measure("number out of a Variant", () => _ = number.AsInt32());
        Measure("text out of a Variant", () => _ = text.AsString());
        Measure("new array and dispose", () => new Godot.Collections.Array().Dispose());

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
