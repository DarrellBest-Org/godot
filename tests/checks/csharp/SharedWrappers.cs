using System;
using System.Diagnostics;
using System.Linq;
using System.Threading;
using Godot;

namespace CSharpChecks;

/// <summary>
/// Several threads take and let go of references to the same native object, each through managed instances of its own.
/// Every read must lead to that object. Run with the .NET garbage collector on a short leash, see the README.
/// </summary>
public partial class SharedWrappers : Node
{
    private const string SharedName = "shared";

    private long _reads;
    private long _wrong;
    private string? _firstWrong;

    public override void _Ready()
    {
        double seconds = 10;
        string[] kinds = ["dispose", "collect", "script", "last", "last_script"];

        foreach (string arg in OS.GetCmdlineUserArgs())
        {
            if (arg.StartsWith("--seconds="))
                seconds = double.Parse(arg["--seconds=".Length..], System.Globalization.CultureInfo.InvariantCulture);
            else if (arg.StartsWith("--kind="))
                kinds = [arg["--kind=".Length..]];
        }

        bool ok = kinds.Select(kind => Check(kind, seconds)).ToArray().All(passed => passed);
        GetTree().Quit(ok ? 0 : 1);
    }

    private bool Check(string kind, double seconds)
    {
        _reads = 0;
        _wrong = 0;
        _firstWrong = null;
        double before = CountObjects();

        switch (kind)
        {
            case "dispose":
                DisposeWhileOthersCopy(seconds);
                break;
            case "collect":
                CollectWhileOthersRead(seconds);
                break;
            case "script":
                PassScriptAround(seconds);
                break;
            case "last":
                LetGoOfTheLastTwo(seconds, () => new StandardMaterial3D { ResourceName = SharedName });
                break;
            case "last_script":
                LetGoOfTheLastTwo(seconds, () => new SharedResource { ResourceName = SharedName });
                break;
            default:
                throw new ArgumentException($"No such kind: {kind}");
        }

        // A managed instance that stays tied by a strong handle is never collected, nor is its object freed.
        double left = CountObjects() - before;
        Count(left <= 0, $"{left} objects left over");

        bool ok = _wrong == 0;
        GD.Print($"SHARED_WRAPPERS {(ok ? "OK" : "FAILED")} {kind}: {_reads} reads, {_wrong} wrong{(ok ? "" : $", first: {_firstWrong}")}");
        return ok;
    }

    private static double CountObjects()
    {
        // Twice, because the finalizers of the first lot can let go of more.
        for (int i = 0; i < 2; i++)
        {
            GC.Collect();
            GC.WaitForPendingFinalizers();
        }

        return Performance.GetMonitor(Performance.Monitor.ObjectCount);
    }

    /// <summary>One thread reads and disposes. Others duplicate the outer material, which makes no managed instance of the inner one.</summary>
    private void DisposeWhileOthersCopy(double seconds)
    {
        using var outer = MakeNested();
        Run(seconds,
            () =>
            {
                Material? got = outer.NextPass;
                CheckMaterial(got);
                got?.Dispose();
            },
            () => outer.Duplicate().Dispose(),
            () => outer.Duplicate().Dispose());
    }

    /// <summary>All threads read, and leave what they read to the garbage collector.</summary>
    private void CollectWhileOthersRead(double seconds)
    {
        using var outer = MakeNested();
        Action read = () =>
        {
            for (int i = 0; i < 50; i++)
                CheckMaterial(outer.NextPass);
        };
        Run(seconds, read, read, () => GC.Collect(0));
    }

    /// <summary>The managed instance holds the only lasting reference. Every thread adds one and lets go of it.</summary>
    private void PassScriptAround(double seconds)
    {
        using var shared = new SharedResource();
        Action pass = () =>
        {
            using var array = new Godot.Collections.Array { shared };
            Count(array[0].AsGodotObject() is SharedResource got && got.Answer() == 42, "not the shared resource");
        };
        Run(seconds, pass, pass, pass);
    }

    /// <summary>The native side and the managed instance let go of an object at the same time, so either can be the last.</summary>
    private void LetGoOfTheLastTwo(double seconds, Func<Resource> make)
    {
        Godot.Collections.Array? array = null;
        bool stop = false;

        using var barrier = new Barrier(2);
        var other = new Thread(() =>
        {
            while (true)
            {
                barrier.SignalAndWait();
                if (Volatile.Read(ref stop))
                    return;
                array!.Dispose();
                barrier.SignalAndWait();
            }
        });
        other.Start();

        var clock = Stopwatch.StartNew();
        while (clock.Elapsed.TotalSeconds < seconds)
        {
            Resource resource = make();
            array = new Godot.Collections.Array { resource };
            Count(resource.ResourceName == SharedName, "another resource");
            barrier.SignalAndWait();
            // Not always at the same moment as the other thread.
            Thread.SpinWait(Random.Shared.Next(60));
            resource.Dispose();
            barrier.SignalAndWait();
        }

        Volatile.Write(ref stop, true);
        barrier.SignalAndWait();
        other.Join();
    }

    private static StandardMaterial3D MakeNested()
    {
        using var inner = new StandardMaterial3D { ResourceName = SharedName };
        return new StandardMaterial3D { NextPass = inner };
    }

    private void CheckMaterial(Material? got)
    {
        string? wrong = null;
        try
        {
            if (got is not StandardMaterial3D material)
                wrong = got is null ? "null" : $"a {got.GetType().Name}";
            else if (material.ResourceName != SharedName)
                wrong = "another material";
        }
        catch (Exception e)
        {
            wrong = e.GetType().Name;
        }

        Count(wrong is null, wrong);
    }

    private void Count(bool right, string? wrong)
    {
        Interlocked.Increment(ref _reads);
        if (!right)
        {
            Interlocked.Increment(ref _wrong);
            Interlocked.CompareExchange(ref _firstWrong, wrong, null);
        }
    }

    private void Run(double seconds, params Action[] actions)
    {
        var clock = Stopwatch.StartNew();
        Thread[] threads = actions.Select(action => new Thread(() =>
        {
            try
            {
                while (clock.Elapsed.TotalSeconds < seconds)
                    action();
            }
            catch (Exception e)
            {
                Count(false, e.GetType().Name);
            }
        })).ToArray();

        foreach (Thread thread in threads)
            thread.Start();
        foreach (Thread thread in threads)
            thread.Join();
    }
}
