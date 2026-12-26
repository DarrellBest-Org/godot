using System;
using System.IO;
using System.Threading;
using Godot;

namespace CSharpChecks;

/// <summary>
/// A game that saves when it is told to close. <c>termination.sh</c> sends it SIGTERM, as Linux does at logout, and looks at what it saved.
/// </summary>
public partial class Termination : Node
{
    private string _kind = "save";
    private string? _savePath;
    private bool _isReady;

    public override void _Ready()
    {
        foreach (string arg in OS.GetCmdlineUserArgs())
        {
            if (arg.StartsWith("--kind="))
                _kind = arg["--kind=".Length..];
            else if (arg.StartsWith("--save="))
                _savePath = arg["--save=".Length..];
        }

        // By default the scene tree quits by itself once every node had the notification.
        GetTree().AutoAcceptQuit = _kind == "save";
    }

    public override void _Process(double delta)
    {
        if (_isReady)
            return;

        _isReady = true;
        Console.WriteLine("READY");
        if (_kind == "frozen")
            Thread.Sleep(Timeout.Infinite);
    }

    public override void _Notification(int what)
    {
        if (what != NotificationWMCloseRequest)
            return;

        Console.WriteLine("ASKED");
        if (_kind == "save")
            Save();
        else if (_kind == "save_later")
            SaveLater();
    }

    private async void SaveLater()
    {
        await ToSignal(GetTree().CreateTimer(1), SceneTreeTimer.SignalName.Timeout);
        Save();
        GetTree().Quit();
    }

    private void Save() => File.WriteAllText(_savePath!, "saved");
}
