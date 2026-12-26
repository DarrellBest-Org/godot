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
        Type[] classes = MakeClasses();

        using var start = new Barrier(ThreadCount);
        Thread[] threads = Enumerable.Range(0, ThreadCount).Select(_ => new Thread(() =>
        {
            foreach (Type type in classes)
            {
                start.SignalAndWait();
                if (FindFault(type) is not { } fault)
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
        GD.Print($"{(ok ? "OK" : "FAILED")} first_use: {classes.Length} classes, {_wrong} wrong of {classes.Length * ThreadCount}. {_firstWrong}");
        GetTree().Quit(ok ? 0 : 1);
    }

    /// <summary>A generic class is a script class of its own for every type argument.</summary>
    public static Type[] MakeClasses() =>
        (from a in s_arguments from b in s_arguments select typeof(FirstUsedObject<,>).MakeGenericType(a, b)).ToArray();

    /// <summary>Creates an instance and says what is missing, or null.</summary>
    public static string? FindFault(Type type)
    {
        try
        {
            using var instance = (GodotObject)Activator.CreateInstance(type)!;
            if (!instance.HasSignal("Hit"))
                return "no signal";
            if (!instance.HasMethod("Answer"))
                return "no method";
            return instance.Get("Number").AsInt32() == 7 ? null : "no property";
        }
        catch (Exception e)
        {
            return e.GetType().Name;
        }
    }
}
