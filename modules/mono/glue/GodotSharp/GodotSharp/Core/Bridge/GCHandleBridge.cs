using System;
using System.Runtime.InteropServices;
using Godot.NativeInterop;

namespace Godot.Bridge
{
    internal static class GCHandleBridge
    {
        [UnmanagedCallersOnly]
        internal static void FreeGCHandle(IntPtr gcHandlePtr)
        {
            try
            {
                CustomGCHandle.Free(GCHandle.FromIntPtr(gcHandlePtr));
            }
            catch (Exception e)
            {
                ExceptionUtils.LogException(e);
            }
        }

        // Returns a strong handle to the target of a weak one, or null if the target was collected.
        [UnmanagedCallersOnly]
        internal static IntPtr AllocStrongGCHandle(IntPtr weakGCHandlePtr)
        {
            try
            {
                object target = GCHandle.FromIntPtr(weakGCHandlePtr).Target;
                return target != null ? GCHandle.ToIntPtr(CustomGCHandle.AllocStrong(target)) : IntPtr.Zero;
            }
            catch (Exception e)
            {
                ExceptionUtils.LogException(e);
                return IntPtr.Zero;
            }
        }

        // Puts the target of a strong handle into a weak one, which is made if there is none yet, and returns the weak one.
        [UnmanagedCallersOnly]
        internal static IntPtr AttachGodotObject(IntPtr weakGCHandlePtr, IntPtr strongGCHandlePtr, ulong attachment)
        {
            try
            {
                var target = (GodotObject)GCHandle.FromIntPtr(strongGCHandlePtr).Target;
                target!.NativeAttachment = attachment;

                if (weakGCHandlePtr == IntPtr.Zero)
                    return GCHandle.ToIntPtr(CustomGCHandle.AllocWeak(target));

                var weakGCHandle = GCHandle.FromIntPtr(weakGCHandlePtr);
                weakGCHandle.Target = target;
                return weakGCHandlePtr;
            }
            catch (Exception e)
            {
                ExceptionUtils.LogException(e);
                return IntPtr.Zero;
            }
        }

        // Returns true, if releasing the provided handle is necessary for assembly unloading to succeed.
        // This check is not perfect and only intended to prevent things in GodotTools from being reloaded.
        [UnmanagedCallersOnly]
        internal static godot_bool GCHandleIsTargetCollectible(IntPtr gcHandlePtr)
        {
            try
            {
                var target = GCHandle.FromIntPtr(gcHandlePtr).Target;

                if (target is Delegate @delegate)
                    return DelegateUtils.IsDelegateCollectible(@delegate).ToGodotBool();

                return target.GetType().IsCollectible.ToGodotBool();
            }
            catch (Exception e)
            {
                ExceptionUtils.LogException(e);
                return godot_bool.True;
            }
        }
    }
}
