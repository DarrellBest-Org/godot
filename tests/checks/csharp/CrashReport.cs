using System;
using System.Linq;
using System.Runtime.InteropServices;
using Godot;

namespace CSharpChecks;

/// <summary>
/// Crashes on purpose, for a look at the report. `collection` crashes in the middle of a garbage collection, where no C#
/// code can run. `engine` crashes in the engine, called from C#.
/// </summary>
public partial class CrashReport : Node
{
    public override void _Ready()
    {
        if (OS.GetCmdlineUserArgs().Contains("--kind=engine"))
            OS.Crash("On purpose.");
        else
            CrashInCollection();
    }

    public override void _Notification(int what)
    {
        if (what == NotificationCrash)
            GD.Print("CRASH_REPORT the game was told");
    }

    private static void CrashInCollection()
    {
        GCHandle handle = GCHandle.Alloc(new byte[16], GCHandleType.Pinned);
        // An array starts with a pointer to its type, then its length. The collector follows that pointer.
        Marshal.WriteIntPtr(handle.AddrOfPinnedObject() - 2 * IntPtr.Size, 0x1234560);
        GC.Collect();
    }
}
