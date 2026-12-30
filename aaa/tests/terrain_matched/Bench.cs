using Godot;
using StayBelow.World;
using StayBelow.Game.World;
using StayBelow.Game.Logic.World;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;

public partial class Bench : Node3D
{
    static readonly string Data = System.Environment.GetEnvironmentVariable("CITY_TERRAIN_DIR") ?? throw new InvalidOperationException("Set CITY_TERRAIN_DIR to hydrated City terrain tile directory");
    const int Side=2001, Combined=4001, Frames=1800;
    readonly HeightField[] fields = new HeightField[4];
    readonly List<TerrainView> views = new();
    private readonly FloatingOrigin origin = new(10000000);
    private Camera3D cam = null!;
    private Node3D? clip;
    private string mode="baseline", prefix="baseline";
    private bool cpuOnly, ready, paced;
    private int frame=-1, warm, patch=32;
    private long lastTs;
    private readonly List<double> frameMs = new();
    private readonly List<double> processMs = new();
    private readonly List<long> drawCalls = new(), primitives = new(), objects = new();
    private readonly List<double> memMB = new(), vramMB = new();
    private readonly List<long> pending = new();
    private readonly List<double> cpuStep = new();
    private readonly List<string> captures = new();
    private readonly Stopwatch boot = Stopwatch.StartNew();
    private ShaderMaterial mat = null!;
    private readonly Process proc=Process.GetCurrentProcess();
    private readonly List<double> gpuMs=new(), renderCpuMs=new();
    private readonly List<int> captureFrames=new();


    public override void _Ready()
    {
        foreach (var arg in OS.GetCmdlineUserArgs()) {
            if(arg.StartsWith("--mode=")) mode=arg[7..];
            if(arg.StartsWith("--out=")) prefix=arg[6..];
            if(arg.StartsWith("--patch=")) patch=int.Parse(arg[8..]);
            if(arg=="--cpu-only") cpuOnly=true;
            if(arg=="--paced") paced=true;
        }
        Engine.MaxFps=paced?60:0;
        DisplayServer.WindowSetVsyncMode(DisplayServer.VSyncMode.Disabled);
        RenderingServer.ViewportSetMeasureRenderTime(GetViewport().GetViewportRid(),true);
        var environment=new Godot.Environment {
            BackgroundMode=Godot.Environment.BGMode.Color, BackgroundColor=new Color(0.12f, 0.17f, 0.23f),
            AmbientLightSource=Godot.Environment.AmbientSource.Color, AmbientLightColor=new Color(0.9f,0.9f,0.9f), AmbientLightEnergy=0.65f
        };
        AddChild(new WorldEnvironment{Environment=environment});
        AddChild(new DirectionalLight3D{RotationDegrees=new Vector3(-55, -35, 0), LightEnergy=1, ShadowEnabled=false});
        mat = new ShaderMaterial{Shader=GD.Load<Shader>("res://compare_baseline.gdshader")};
        cam = new Camera3D{Fov=75, Far=4500, Near=0.1f}; AddChild(cam); cam.MakeCurrent();
        for(int z=0;z<2;z++) for(int x=0;x<2;x++) {
            using var f=File.OpenRead($"{Data}/x{x}z{z}/height.bin");
            fields[z*2+x]=HeightField.ReadPacked(f);
        }
        Route(0);
        if(mode=="baseline"){
            MeshJobs.Loading=true;
            foreach(var f in fields) {
                var view=new TerrainView{Origin=origin,Material=mat};
                AddChild(view); views.Add(view);
                var p=TerrainView.PrepareWhole(f,mat,null);
                view.SetWhole(p.Data(),f.OriginXmm,f.OriginZmm);
                view.EnableChunks(f);
            }
        } else {
            var floats = new float[Combined*Combined];
            for(int tz=0;tz<2;tz++) for(int tx=0;tx<2;tx++){
                using var file=File.OpenRead($"{Data}/x{tx}z{tz}/height.bin"); file.Position=36;
                var row=new int[Side]; var bytes=MemoryMarshal.AsBytes(row.AsSpan());
                for(int z=0;z<Side;z++) {
                    file.ReadExactly(bytes);
                    for(int x=0;x<Side;x++) floats[(tz*2000+z)*Combined+tx*2000+x]=row[x]*0.001f;
                }
            }
            var img=Image.CreateFromData(Combined, Combined, false, Image.Format.Rf, MemoryMarshal.AsBytes(floats.AsSpan()).ToArray());
            var script=GD.Load<GDScript>("res://addons/aaa_terrain/terrain.gd");
            clip=script.New().As<Node3D>();
            clip.Set("grid_size",new Vector2I(40,40)); clip.Set("tile_cells",100);
            clip.Set("patch_cells",patch); clip.Set("cell_size",1.0f);
            clip.Set("load_radius",850.0f); clip.Set("unload_radius",930.0f); clip.Set("max_gpu_slots",255);
            clip.Set("auto_follow_camera",false);
            AddChild(clip);
            var rc=clip.Call("import_height_image",img,1.0f,0.0f,1.0f).AsInt32();
            if(rc!=0)throw new Exception("import rc="+rc+" "+clip.Get("last_error"));
            clip.Call("flush_streaming",cam.GlobalPosition);
            GD.Print("CANDIDATE_STATS "+clip.Call("stats"));
        }
        GD.Print($"BENCH_READY mode={mode} patch={patch} startup_ms={boot.Elapsed.TotalMilliseconds:F2}");
    }
    private float H(float x,float z) {
        var f=fields[Math.Clamp((int)(z/2000),0,1)*2+Math.Clamp((int)(x/2000),0,1)];
        return f.SampleMm((long)(x*1000),(long)(z*1000))*0.001f;
    }
    private void Route(int f) {
        float x=1450+0.60f*f, z=1740+60*Mathf.Sin(f*0.003f);
        cam.Position=new Vector3(x,H(x,z)+6,z);
        float nx=x+42, nz=z+43;
        cam.LookAt(new Vector3(nx,H(nx,nz)+3,nz),Vector3.Up);
    }
    public override void _Process(double delta) {
        if(!ready) {
            if(mode=="baseline" && (!views.All(v=>v.Ready)||MeshJobs.Pending>0)) { if(++warm>30000){GD.PrintErr("baseline initial warmup timeout");GetTree().Quit(2);} return; }
            if(mode=="baseline") MeshJobs.Loading=false;
            ready=true; warm=0;
            if(cpuOnly){GD.Print("CPU_SMOKE_READY"); GetTree().Quit(0);return;}
            GD.Print($"BENCH_WARM_READY {boot.Elapsed.TotalMilliseconds:F2}ms");
        }
        if(frame<0 && ++warm<120) return;
        long entryTs=Stopwatch.GetTimestamp();
        if(frame>=0) {
            frameMs.Add(Stopwatch.GetElapsedTime(lastTs,entryTs).TotalMilliseconds);
            processMs.Add(1000.0*Performance.GetMonitor(Performance.Monitor.TimeProcess));
            drawCalls.Add((long)Performance.GetMonitor(Performance.Monitor.RenderTotalDrawCallsInFrame));
            primitives.Add((long)Performance.GetMonitor(Performance.Monitor.RenderTotalPrimitivesInFrame));
            objects.Add((long)Performance.GetMonitor(Performance.Monitor.RenderTotalObjectsInFrame));
            proc.Refresh(); memMB.Add(proc.WorkingSet64/1048576.0);
            gpuMs.Add(RenderingServer.ViewportGetMeasuredRenderTimeGpu(GetViewport().GetViewportRid()));
            renderCpuMs.Add(RenderingServer.ViewportGetMeasuredRenderTimeCpu(GetViewport().GetViewportRid()));
            vramMB.Add(Performance.GetMonitor(Performance.Monitor.RenderVideoMemUsed)/1048576.0);
            pending.Add(mode=="baseline"?MeshJobs.Pending:clip!.Call("stats").AsGodotDictionary()["pending_tasks"].AsInt64());
        }
        if(DisplayServer.GetName()!="headless" && (frame==300||frame==900||frame==1500)){
            string capture=prefix+"-frame"+frame+".png";
            GetViewport().GetTexture().GetImage().SavePng(capture); captures.Add(capture); captureFrames.Add(frame);
        }
        if(++frame>=Frames) {
            string path=prefix+".json";
            File.WriteAllText(path,JsonSerializer.Serialize(new{mode,patch,paced,viewport=GetViewport().GetVisibleRect().Size.ToString(),frameMs,processMs,cpuStep,drawCalls,primitives,objects,memMB,vramMB,pending,gpuMs,renderCpuMs,captures,captureFrames,route="x=1450+.60*f;z=1740+60*sin(.003*f);height exact+6m;look+42/+43;1800 frames;16km²;2560x1440;no collision"}));
            GD.Print("BENCH_DONE "+path);
            GetTree().Quit(0); return;
        }
        Route(frame);
        long s=Stopwatch.GetTimestamp();
        if(mode!="baseline")clip!.Call("step",cam.GlobalPosition,1.0/60);
        cpuStep.Add(Stopwatch.GetElapsedTime(s).TotalMilliseconds);
        lastTs=entryTs;
    }
}
