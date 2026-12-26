using System;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Threading;
using Godot;

namespace CSharpChecks;

/// <summary>
/// Reads and lets go of native values from several threads while .NET moves the managed objects that own them. The engine
/// must not read or write where such an object was before.
/// </summary>
public partial class MovedOwners : Node
{
    // Enough items, and with something to free, that .NET collects while the engine still lets go of them.
    private const int ItemCount = 300;
    private const ulong Pattern = 0x5AFE_5AFE_5AFE_5AFE;

    private static readonly Godot.Collections.Array SourceArray = new(Enumerable.Range(0, ItemCount).Select(i => (Variant)$"item {i}"));
    private static readonly Godot.Collections.Dictionary SourceDictionary = MakeDictionary();

    private long _uses;
    private long _wrong;

    public override void _Ready()
    {
        double seconds = 10;
        string[] kinds = ["read", "release"];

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
        _uses = 0;
        _wrong = 0;
        int before = GC.CollectionCount(0);

        switch (kind)
        {
            case "read":
                Run(seconds, ReadArray, ReadDictionary, ReadVariant, Collect);
                break;
            case "release":
                Run(seconds, () => Release(SourceArray.Duplicate()), () => Release(SourceDictionary.Duplicate()), CheckNewMemory, Collect);
                break;
            default:
                throw new ArgumentException($"No such kind: {kind}");
        }

        bool ok = _wrong == 0;
        GD.Print($"MOVED_OWNERS {(ok ? "OK" : "FAILED")} {kind}: {_uses} uses, {_wrong} wrong, {GC.CollectionCount(0) - before} collections");
        return ok;
    }

    private static Godot.Collections.Dictionary MakeDictionary()
    {
        var dictionary = new Godot.Collections.Dictionary();
        for (int i = 0; i < ItemCount; i++)
            dictionary[i] = $"item {i}";
        return dictionary;
    }

    private void ReadArray()
    {
        // A new object each time: one that has lived through a few collections is not moved any more.
        using var array = new Godot.Collections.Array { 1, 2, 3 };
        for (int i = 0; i < 200; i++)
            Count(array.Count == 3 && !array.IsReadOnly);
    }

    private void ReadDictionary()
    {
        using var dictionary = new Godot.Collections.Dictionary { [1] = 2, [3] = 4 };
        for (int i = 0; i < 200; i++)
            Count(dictionary.Count == 2 && !dictionary.IsReadOnly);
    }

    private void ReadVariant()
    {
        // The variant lies in managed memory here, inside the array.
        var variants = new Variant[] { "some text", 5 };
        for (int i = 0; i < 200; i++)
            Count(variants[0].As<string>() == "some text" && variants[1].As<int>() == 5);
    }

    private void Release(IDisposable owner)
    {
        owner.Dispose();
        Count(true);
    }

    /// <summary>New memory with a known pattern takes the places that were left, and shows a stray write.</summary>
    private void CheckNewMemory()
    {
        var blocks = new ulong[64][];
        for (int i = 0; i < blocks.Length; i++)
        {
            blocks[i] = new ulong[30];
            Array.Fill(blocks[i], Pattern);
        }

        foreach (ulong[] block in blocks)
            Count(block.All(value => value == Pattern));
    }

    private static void Collect()
    {
        GC.Collect(0, GCCollectionMode.Forced, blocking: true, compacting: true);
        // The other threads get no work done if they are always stopped.
        Thread.SpinWait(2000);
    }

    private void Count(bool right)
    {
        Interlocked.Increment(ref _uses);
        if (!right)
            Interlocked.Increment(ref _wrong);
    }

    private static void Run(double seconds, params Action[] actions)
    {
        var clock = Stopwatch.StartNew();
        Thread[] threads = Array.ConvertAll(actions, action => new Thread(() =>
        {
            while (clock.Elapsed.TotalSeconds < seconds)
                action();
        }));

        foreach (Thread thread in threads)
            thread.Start();
        foreach (Thread thread in threads)
            thread.Join();
    }
}
