using System;
using System.Diagnostics;
using System.Linq;
using System.Threading;
using Godot;

namespace CSharpChecks;

/// <summary>
/// Threads create and drop instances of many script classes, so that scripts come and go all the time. Every instance must be complete.
/// </summary>
public partial class ScriptChurn : Node
{
    private const int ThreadCount = 6;

    private long _made;
    private int _wrong;
    private string? _firstWrong;

    public override void _Ready()
    {
        double seconds = 15;
        bool share = false;
        foreach (string arg in OS.GetCmdlineUserArgs())
        {
            if (arg.StartsWith("--seconds="))
                seconds = double.Parse(arg["--seconds=".Length..], System.Globalization.CultureInfo.InvariantCulture);
            else if (arg == "--share")
                share = true;
        }

        Type[] classes = FirstUse.MakeClasses();
        var clock = Stopwatch.StartNew();

        Thread[] threads = Enumerable.Range(0, ThreadCount).Select(index => new Thread(() =>
        {
            var random = new Random(index);
            Type[] mine = share ? classes : classes.Where((_, i) => i % ThreadCount == index).ToArray();
            while (clock.Elapsed.TotalSeconds < seconds)
            {
                string? fault = FirstUse.FindFault(mine[random.Next(mine.Length)]);
                Interlocked.Increment(ref _made);
                if (fault == null)
                    continue;

                Interlocked.Increment(ref _wrong);
                Interlocked.CompareExchange(ref _firstWrong, fault, null);
            }
        })).ToArray();

        foreach (Thread thread in threads)
            thread.Start();
        foreach (Thread thread in threads)
            thread.Join();

        bool ok = _wrong == 0;
        GD.Print($"{(ok ? "OK" : "FAILED")} script_churn: {_wrong} wrong of {_made}. {_firstWrong}");
        GetTree().Quit(ok ? 0 : 1);
    }
}
