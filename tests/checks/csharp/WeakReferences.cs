using System;
using System.Diagnostics;
using System.Linq;
using System.Threading;
using Godot;

namespace CSharpChecks;

/// <summary>
/// Threads read weak references while another thread deletes the objects. A read must give the object or nothing.
/// It quits with thousands of objects still waiting for .NET's finalizer thread, which must not crash either.
/// </summary>
public partial class WeakReferences : Node
{
    private const int Mark = 5;

    private volatile WeakRef? _latest;
    private long _reads;
    private long _gone;
    private long _wrong;

    public override void _Ready()
    {
        double seconds = 10;
        foreach (string arg in OS.GetCmdlineUserArgs())
        {
            if (arg.StartsWith("--seconds="))
                seconds = double.Parse(arg["--seconds=".Length..], System.Globalization.CultureInfo.InvariantCulture);
        }

        var clock = Stopwatch.StartNew();
        bool IsOver() => clock.Elapsed.TotalSeconds >= seconds;

        Thread[] threads = Enumerable.Range(0, 2).Select(_ => new Thread(() => Read(IsOver))).Append(new Thread(() => MakeAndDelete(IsOver))).ToArray();
        foreach (Thread thread in threads)
            thread.Start();
        foreach (Thread thread in threads)
            thread.Join();

        bool ok = _wrong == 0 && _gone > 0; // Gone means nothing at all, not a null object.
        GD.Print($"{(ok ? "OK" : "FAILED")} weak_references: {_reads} reads, {_gone} gone, {_wrong} wrong");
        GetTree().Quit(ok ? 0 : 1);
    }

    private void MakeAndDelete(Func<bool> isOver)
    {
        while (!isOver())
        {
            using var image = new Image();
            image.SetMeta("mark", Mark);
            _latest = GodotObject.WeakRef(image);
            Thread.SpinWait(20);
        }
    }

    private void Read(Func<bool> isOver)
    {
        while (!isOver())
        {
            if (_latest is not { } reference)
                continue;

            using Variant value = reference.GetRef();
            Interlocked.Increment(ref _reads);
            if (value.VariantType == Variant.Type.Nil)
                Interlocked.Increment(ref _gone);
            else if (value.VariantType != Variant.Type.Object)
                Interlocked.Increment(ref _wrong);
        }
    }
}
