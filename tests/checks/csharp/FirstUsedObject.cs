using Godot;

namespace CSharpChecks;

/// <summary>What <see cref="FirstUse"/> creates.</summary>
public partial class FirstUsedObject<TFirst, TSecond> : RefCounted
{
    [Signal]
    public delegate void HitEventHandler();

    [Export]
    public int Number { get; set; } = 7;

    public int Answer() => Number;
}
