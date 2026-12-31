# Rendering checks

Uniform sets must not be used after they are gone:

    MALLOC_PERTURB_=165 godot --path tests/checks/rendering

Run it with `--rendering-method mobile` too. Software Vulkan will do (`xvfb-run -a`). It prints OK and exits with 0, or prints FAIL and how many
errors there were. `MALLOC_PERTURB_` (glibc) fills freed memory with junk, so that the crash at exit this looks for does not depend
on luck. The leak warnings at exit are part of the check.

Where directional shadow splits blend, only the last tenth of a split may look up the next one:

    godot --path tests/checks/rendering res://shadow_split_blend.tscn

It draws the same ground with and without blending and prints OK when they differ only where splits meet. `SHOTS=<folder>` keeps both pictures. Run it with `--rendering-method mobile` and `--rendering-method gl_compatibility` too: each renderer has its own code for this.

A viewport's measured render time stays right when the frame is flushed while the viewport draws, as large uploads do:

    godot --path tests/checks/rendering res://measured_time.tscn

It prints OK when no time is below zero or holds the pause between two frames. Forward+ only, because the flush comes from a compositor effect.

Reading it does not wait for a frame that is drawn on another thread:

    godot --path tests/checks/rendering --render-thread separate res://measured_time_wait.tscn

It draws frames that take 50 ms and prints OK when the reads take next to none of it. Forward+ only.

A reflection probe that is updated once and already shows a picture takes the next one a face a frame:

    godot --path tests/checks/rendering --gpu-profile res://probe_faces.tscn

It counts the faces each frame draws, and compares the result with a fresh probe's. Compatibility cannot count them, and compares only.

A whole thing with `INSTANCE_FLAG_PLAIN_SHADOW` casts the shadow it always had, and gets its own back in the first frame without it:

    godot --path tests/checks/rendering res://plain_shadow.tscn

It draws a box and a sheet whose shader can cut a hole, whole and cut, with and without the flag, under the sun and under a lamp. In a row that shares one mesh and material, the whole boxes keep the flag beside those with a hole. Each renderer has its own code for this too. `SHOTS=<folder>` keeps the pictures.

How long the processor takes to draw 12,000 things that lie all over memory, to compare two builds on one machine:

    godot --path tests/checks/rendering res://draw_cost.tscn

Things that share a mesh and a material, but not `SHADOW_CASTING_SETTING_DOUBLE_SIDED`, each cast their own shadow:

    godot --path tests/checks/rendering res://double_sided_shadow.tscn

It draws a row of sheets that share one mesh, then the same row with a mesh each, and prints OK when the pictures are the same.

Textures and buffers that are freed soon after their upload, from the main thread and from three others:

    godot --path tests/checks/rendering --gpu-validation res://freed_uploads.tscn

It prints OK when the validation layer finds no fault. `KIND=array` (or `texture`, `volume`, `cubemap`, `buffer`) uploads one kind only.

A MultiMesh with `gpu_culling` keeps the instances in view and no others, and looks the same:

    godot --path tests/checks/rendering res://multimesh_culling.tscn

It compares the instances kept with those that a calculation on the processor finds in view, and each picture with that of the same MultiMesh without culling. It prints OK when the instances are the same, in the same order, and no pixel differs. It moves the camera, the node and the instances, puts boxes right on the edges of the view and just beyond, resizes the MultiMesh, shares it between nodes and cameras, and uses materials that must not be culled. `SHOTS=<folder>` keeps the pictures. Add `--gpu-validation` to look for faults in the use of Vulkan. Forward+ only.

What that costs and saves with 10,000, 100,000 and 1,000,000 instances:

    godot --path tests/checks/rendering --gpu-profile --resolution 2560x1440 res://multimesh_culling_cost.tscn

It prints the times of both ways as JSON. Only numbers from a real graphics card mean anything.

A MultiMesh with a custom AABB changes its mesh, as levels of detail do, without its instances being read back from the GPU:

    godot --path tests/checks/rendering res://multimesh_box.tscn

It prints OK when `full waits` in `RenderingDevice.get_perf_report()` stays the same meanwhile, and when the AABB is right again once the custom one is taken away. That number is how often the CPU has waited for the GPU to finish everything since the start: a running game should not add to it.

A material that gets another texture draws with it at once on everything it is on, cut shadows too:

    godot --path tests/checks/rendering res://changed_texture.tscn

Under a sun, a lamp and a spot light it swaps the texture of 6,000 things every frame, prints how long the processor takes, and prints OK when the picture is the same as of things that had that texture from the start. Nothing else in it moves: lamps keep their shadows until something in them changes. Run it with `--rendering-method mobile` too.

Things that appear get their pipelines ahead of the draw, and again after their shader's code changed:

    godot --path tests/checks/rendering res://appearing_things.tscn

It adds 120 things a frame and prints OK when pipelines were asked for both times. Two builds should ask for the same number, and for none only when a thing is drawn. Forward+ only. On software Vulkan, set `rendering/rendering_device/pipeline_precompilation` to Always first, or nothing is asked for ahead.

Drawing on a thread of its own must survive a game that changes and drops everything meanwhile:

    godot --path tests/checks/rendering --render-thread separate res://render_thread.tscn

For 20 seconds (`SECONDS=<n>`) it makes meshes on other threads, drops compositor effects while they draw, resizes the window, changes quality and VSync, reads pictures back, and then quits with everything still there. It must end with OK and without errors. Run it with a `use_tsan=yes` build too: that reports unsafe access that did not crash by luck (`TSAN_OPTIONS=log_path=<file>`; X11, accesskit and the graphics driver report their own).

With the separate thread, `frame_post_draw` can belong to the frame before the last change, so checks that take a picture right after a change (`plain_shadow.tscn`) are for the usual thread model.

What an occluder that is hidden when it leaves the scene keeps in memory (it needs an editor or debug build):

    godot --path tests/checks/rendering res://hidden_occluders.tscn

In a streamed world with thousands of occluders, one that comes or goes must not hold up the thread that draws while the occlusion scene is made anew:

    godot --path tests/checks/rendering --render-thread safe res://occluder_rebuild.tscn

It compares a frame in which one of 6,000 occluders comes with one in which nothing does, and allows 2.5 ms more. With a separate rendering thread it measures almost nothing. Run it on a machine that does nothing else.

Occluders that come, go, move, change their shape or are turned off and on, in any order and at every build quality, must hide exactly what stands behind them:

    godot --path tests/checks/rendering --resolution 720x720 res://occluder_changes.tscn

When a large world is moved back near zero, with everything in it by the same offset in one frame, the same must be in view and be found afterwards. It also prints what that frame costs:

    godot --path tests/checks/rendering --render-thread safe --resolution 320x180 res://world_shift.tscn

A game that closes while its pipelines are still built in the background must end by itself:

    godot --path tests/checks/rendering res://quit_while_building.tscn

It closes 1 to 4 frames after ten new shaders appear (`FRAMES=<n>` for an exact one). Run it many times, with a time limit, on a driver that takes long to build a pipeline: with a quick one they are done before the engine gets that far. It fails when the engine is still there after 40 seconds or prints an error. With `LONG=500` the driver works for many seconds on each pipeline, and `--render-thread separate` with `FRAMES=2` closes while the first frame still waits for them: the engine must be gone a few seconds after the scene says that it closes.

A height map collider for particles that is hidden must not be drawn when it moves, and must know its new place once it is shown:

    godot --path tests/checks/rendering res://hidden_height_map.tscn

It prints OK, and the processor's time for a hidden one that stands still and one that moves.

A picture or an array that a script writes into again right after handing it to the renderer must still arrive as it was:

    godot --path tests/checks/rendering --render-thread separate res://shared_values.tscn

It keeps the renderer busy, hands over a picture and two arrays, paints them red and looks at what was drawn.

A mesh stored in another vertex format looks the same and needs no pipelines of its own:

    godot --path tests/checks/rendering res://vertex_formats.tscn

It draws one ball in ten formats with one shader, prints how many pipelines each one adds, and prints OK when that is none after the first and all
balls look alike. `MOTION=1` draws them with motion vectors. Devices without `VK_EXT_vertex_input_dynamic_state`, and games that leave
`rendering/rendering_device/vulkan/dynamic_vertex_formats` off, as it is by default, build them for each format: add `ANY_COUNT=1` there.

Pipelines are built ahead while the 3D scene isn't drawn, as behind a loading screen:

    godot --path tests/checks/rendering res://pipelines_ahead.tscn

It prints OK when all of them were asked for, counted down to none left, and the first drawn frame needed no more. Software Vulkan builds nothing
ahead unless `rendering_device/pipeline_precompilation=1` stands under `[rendering]`, for example in an `override.cfg` next to `project.godot`.

A thing that scatters light under its skin does not make everything else build another version of its pipelines, and things that begin to
move get theirs then:

    godot --path tests/checks/rendering --fixed-fps 60 res://soft_skin_passes.tscn

It draws skin, plain and moving things without antialiasing, with MSAA, TAA and FSR 2. `SHOTS=<folder>` keeps the pictures, to compare two builds.

The glare of what stands behind such a thing does not run into its edge:

    godot --path tests/checks/rendering res://soft_skin_edge.tscn

It draws soft balls in front of a wall with and without glare, also with MSAA, and prints OK when no pixel of the balls changed. `SHOTS=<folder>` keeps
the pictures.

Things that are freed while pipelines for them are still queued leave the count of needed pipelines at zero:

    godot --path tests/checks/rendering res://freed_pending.tscn

It prints OK when the count is zero after everything is gone. Software Vulkan needs `rendering_device/pipeline_precompilation=1` here too.

A view that goes frees its drawing buffers, also while a script still holds a reference to them:

    godot --path tests/checks/rendering --render-thread separate res://held_buffers.tscn

It prints OK when the view's memory is given back at once, and must print no errors and no leaked objects.

The sky stays as bright as it was in the first frame after a viewport with volumetric fog changes its size:

    godot --path tests/checks/rendering res://sky_fog_resize.tscn

It changes the 3D scale a few times, turns the fog off and on, and prints OK. `SHOTS=<folder>` keeps the pictures. Forward+ only.

More reflection probes than the reflection atlas has room for:

    godot --path tests/checks/rendering res://probe_room.tscn

One in view takes the place of one that is not, and with all of them in view the last goes without. It prints OK when each mirror ball looked at shows its probe's picture and nothing is logged but a warning. Run it with `--rendering-method mobile` and `--rendering-method gl_compatibility` too.

A reflection probe uses the pipelines of the color pass:

    godot --path tests/checks/rendering res://probe_pipelines.tscn

It adds a probe to a drawn scene and prints OK when that asked for no pipeline. Forward+ without MSAA; software Vulkan needs
`rendering_device/pipeline_precompilation=1` here too.

More things with instance uniforms than there are places for in the buffer must not print an error at every change, and must get a place once others are gone:

    godot --path tests/checks/rendering res://instance_places.tscn

It prints OK when there was one error in all and the last thing shows its own colour in the end, and how long the changes took. Run it with `--rendering-method gl_compatibility` too.

Normals for ambient occlusion and indirect light in screen space come from the material, the mesh or the depth buffer, as the project settings say, and nothing else gets less than before:

    godot --path tests/checks/rendering res://prepass_normals.tscn

It prints OK when the picture is the same without the unread roughness, and with screen-space reflections, which need everything, whatever the settings say. The occlusion on plain meshes looks the same with normals rebuilt from depth. `SHOTS=<folder>` keeps the pictures. Forward+ only.

A whole thing with `INSTANCE_FLAG_PLAIN_DEPTH` looks as it does without it, and a hole shows in the first frame after the flag is gone:

    godot --path tests/checks/rendering res://plain_depth.tscn

It draws boxes that share one mesh and a material that can cut a hole, and prints OK. `SHOTS=<folder>` keeps the pictures. Forward+ only.

With `depth_prepass/near_to_far` the depth prepass draws near things first, and the picture stays the same:

    godot --path tests/checks/rendering res://near_to_far.tscn

It prints OK when nothing in the picture changes and 20 walls behind each other take the graphics card far less time than in the usual order. `SHOTS=<folder>` keeps the pictures. Forward+ only.

Blend shapes that move little are stored packed, and deform every vertex as they do in full:

    godot --path tests/checks/rendering res://packed_blend_shapes.tscn

It reads each deformed vertex back bit for bit, normalized and relative, in 2D and 3D, with and without bones, and prints OK when packed and full differ by rounding only and the mesh takes less than half the memory. Run it with `--rendering-method mobile` too. Compatibility has its own storage and does not pack. `DUMP=<folder>` keeps the vertices, to compare two builds.

A `TrimmedMesh` looks like a mesh made anew without the hidden triangles, and shares the memory of its source:

    godot --path tests/checks/rendering res://trimmed_mesh.tscn

It compares both, still, skinned and from afar, changes the hidden part and the source while they are drawn, and frees the source first. With nothing hidden, ten copies must take no memory and no wait for the GPU, look like the source from near and far, and wear a material of their own. Run it with `--rendering-method mobile` and `--rendering-method gl_compatibility` too: Compatibility copies the mesh, so its memory is only reported. `SHOTS=<folder>` keeps the pictures.

The same things are in the picture whether one thread looks through the scene or several do, and the drawing thread does not wait for the others:

    godot --path tests/checks/rendering res://shared_culling.tscn

It draws things that show, cast a shadow, do both or neither, then the same with 40,000 more out of sight, and prints OK when the pictures are the same. Then it prints how long the processor takes to prepare the frame, alone and with every processor busy, to compare two builds on one machine.

Other threads may make and free things while the drawing thread looks through the scene:

    godot --path tests/checks/rendering --render-thread safe res://culling_while_freeing.tscn

It prints OK after 10 seconds, or crashes. Run it with `--render-thread separate` too.

The file of built pipelines is used again, takes no memory while the project runs, and is started again once it is over `rendering/rendering_device/pipeline_cache/max_size_mb`:

    godot --path tests/checks/rendering res://pipeline_cache.tscn

It starts itself three times and prints OK when all of it holds. It needs a real Vulkan driver: software Vulkan keeps nothing in its pipeline cache.
