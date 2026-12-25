using System;
using System.Linq;
using System.Threading;
using Godot;

namespace CSharpChecks;

/// <summary>
/// Several threads create the first instance of a script class at the same moment. All must get a class that is complete.
/// </summary>
public partial class FirstUse : Node
{
    private const int ThreadCount = 6;

    private static readonly Type[] s_arguments =
        [typeof(bool), typeof(byte), typeof(short), typeof(int), typeof(long), typeof(float), typeof(double), typeof(string), typeof(Vector2), typeof(Vector3)];

    private int _wrong;
    private string? _firstWrong;

    public override void _Ready()
    {
        // A generic class is a script class of its own for every type argument.
        Type[] classes = (from a in s_arguments from b in s_arguments select typeof(FirstUsedObject<,>).MakeGenericType(a, b)).ToArray();

        using var start = new Barrier(ThreadCount);
        Thread[] threads = Enumerable.Range(0, ThreadCount).Select(_ => new Thread(() =>
        {
            foreach (Type type in classes)
            {
                start.SignalAndWait();
                CheckNew(type);
            }
        })).ToArray();

        foreach (Thread thread in threads)
            thread.Start();
        foreach (Thread thread in threads)
            thread.Join();

        bool ok = _wrong == 0;
        GD.Print($"{(ok ? "OK" : "FAILED")} first_use: {classes.Length} classes, {_wrong} wrong of {classes.Length * ThreadCount}. {_firstWrong}");
        GetTree().Quit(ok ? 0 : 1);
    }

    private void CheckNew(Type type)
    {
        string? fault = null;
        try
        {
            using var instance = (GodotObject)Activator.CreateInstance(type)!;
            if (!instance.HasSignal("Hit"))
                fault = "no signal";
            else if (!instance.HasMethod("Answer"))
                fault = "no method";
            else if (instance.Get("Number").AsInt32() != 7)
                fault = "no property";
        }
        catch (Exception e)
        {
            fault = e.GetType().Name;
        }

        if (fault == null)
            return;

        Interlocked.Increment(ref _wrong);
        Interlocked.CompareExchange(ref _firstWrong, fault, null);
    }
}
