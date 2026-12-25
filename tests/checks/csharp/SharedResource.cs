using Godot;

namespace CSharpChecks;

/// <summary>A reference counted object with a C# script, so that its managed instance hangs on a script instance.</summary>
[GlobalClass]
public partial class SharedResource : Resource
{
    public int Answer() => 42;
}
