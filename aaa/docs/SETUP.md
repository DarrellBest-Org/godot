# Setup

Everything for the platform lives in `aaa/`. The engine source around it is not built or changed by this
milestone: it runs on **stock Godot 4.7.2**.

## Checkout and fresh-clone QA

Follow the [branch-only checkout workflow](../../AGENTS.md#branch-only-checkout-workflow). Claim exclusive
use of the existing canonical checkout and work on the issue branch. Queue if the checkout is occupied or has
unfinished work. Hand off through the verified remote branch before another issue takes the checkout.

For required fresh-clone QA, verify that an already existing, authorized checkout is a fresh, clean clone at the
exact revision, has the required Git LFS objects, and has no prior `.godot/` import cache. Without a checkout
that meets those conditions, record the exact QA blocker on the issue and PR. The setup commands below do not
authorize a new worktree, duplicate clone or source copy for routine QA.

## Pinned versions

| Tool | Version | Notes |
|---|---|---|
| Godot | 4.7.2 stable (standard build, not .NET) | Forward+ on Vulkan. CONA uses the .NET build of the same version. |
| Blender | 5.2 LTS | A desktop install, or the `bpy` 5.2.6 module from PyPI in its own venv |
| Python | 3.11 or newer | For the `aaa` CLI and MCP server |
| MCP Python SDK | `mcp>=2.4,<3` | v2 API (`MCPServer`) |
| Git LFS | 3.x | Some assets are in LFS: the pool's lightmap (`pool.exr`, `pool.lmbake`), the audio, three trees, two impostors and `studio.hdr`. Run `git lfs install` once before cloning, or `git lfs pull` after. Without it `aaa import` (and every command that imports first) stops at once with `lfs_pointers`, naming the files, before any download or import starts; only pointers of types Godot imports, and `.lmbake`, count. `AAA_ALLOW_LFS_POINTERS=1` skips that check: Godot then fails on each imported pointer, so the run still ends with `lfs_pointers`; a missing `.lmbake` only gives a warning and the pool loads with no baked light. |

## Install (Linux)

```bash
# Godot
mkdir -p ~/tools/godot && cd ~/tools/godot
curl -LO https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_linux.x86_64.zip
unzip Godot_v4.7.2-stable_linux.x86_64.zip && ln -sf Godot_v4.7.2-stable_linux.x86_64 godot

# Blender: either a desktop install (set AAA_BLENDER to it) or the bpy module
python3 -m venv ~/tools/bpyenv && ~/tools/bpyenv/bin/pip install bpy==5.2.6

# The platform tools
cd <repo>/aaa
python3 -m venv .venv && .venv/bin/pip install -e '.[dev]'

# Machines without a display or GPU (cloud): a virtual display and software Vulkan
sudo apt-get install -y xvfb mesa-vulkan-drivers libvulkan1
```

Windows and macOS: install Godot 4.7.2 and Blender 5.2 from their sites, then the same `pip install -e .`
in a venv. Set `AAA_GODOT` and `AAA_BLENDER` to the executables (on macOS the binary inside the `.app`, e.g.
`/Applications/Godot.app/Contents/MacOS/Godot`). The automated tests have run on Linux and on Windows; not yet
on macOS.

## Install (Windows)

Checked on Windows 11 with an RTX 3080 (2026-12-20). Keep the tools outside the repo; Git Bash shown, PowerShell
works the same with its own syntax.

```bash
# Godot 4.7.2 (the standard build; check the zip against SHA512-SUMS.txt from the same release)
#   https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_win64.exe.zip
# Blender 5.2 LTS portable zip (check against blender-5.2.6.sha256)
#   https://download.blender.org/release/Blender5.2/blender-5.2.6-windows-x64.zip
# ffmpeg and ffprobe on PATH for recordings and their tests (any build, e.g. gyan.dev "essentials")

cd <repo>/aaa
py -3.13 -m venv .venv && .venv/Scripts/pip install -e '.[dev]'

export AAA_GODOT="C:/tools/godot-4.7.2/Godot_v4.7.2-stable_win64.exe"   # the GUI exe, not the _console one
export AAA_BLENDER="C:/tools/blender-5.2.6-windows-x64/blender.exe"
export AAA_OFFSCREEN=1   # on a desktop someone is using: test windows stay hidden
```

Windows notes:

- Rendered runs open a real window. With `AAA_OFFSCREEN=1` it opens hidden, and a window the program shows
  itself (the editor, for bakes) is hidden again (`process.keep_hidden`): no window on a monitor and no
  taskbar button, which would pop the taskbar up over a full-screen game. Frames are identical to an
  on-screen run. Godot's own `--position` cannot do this (it clamps a new window onto a screen).
- `test_a_self_contained_editor_reads_templates_beside_itself` skips its symlink half unless Windows allows
  symlinks (Developer Mode or an admin shell).
- A venv's `python.exe` is a launcher that starts the real interpreter as a child process: a window or process
  check by pid must use `sys._base_executable`.

## Configuration

All optional, read from the environment:

| Variable | Default | Meaning |
|---|---|---|
| `AAA_ROOT` | found from the package | the `aaa/` directory |
| `AAA_PROJECT` | `<root>/game` | the Godot project to work on; point it at another game to use the same tools |
| `AAA_GODOT` | `godot` on PATH, then `~/tools/godot/godot` | Godot executable |
| `AAA_BLENDER` | `blender` on PATH, then `~/tools/blender/blender` | Blender, or a Python that has `bpy` |
| `AAA_ARTIFACTS` | `<root>/artifacts` (gitignored) | where runs, logs and comparisons go |
| `AAA_DISPLAY` | `native` if a display exists, else `xvfb` | how graphical runs get a window |
| `AAA_OFFSCREEN` | off | `1`: on Windows, windows of rendered runs and bakes stay hidden (no monitor, no taskbar button) |

Check everything with `aaa doctor` (prints what is found and what is missing).

A fresh clone has no `.godot/` import cache. Every command that runs Godot imports first when the cache is
missing or a source asset (`.glb`, textures, audio, fonts) changed since the last `aaa import`, so a first
run takes about 10 s longer. A game that hangs while starting is stopped with `not_ready` and its log,
instead of idling until the run timeout: the harness prints `HARNESS STARTING ...` when it loads, when the scene is up
and as the warm-up frames are drawn, and the watchdog stops a game that prints none of these for 240 s (60 to 240 s once
the machine's start time is known). A slow start is not a hang: a software renderer can take minutes over the pool's
first frames. So where 240 s apply, the silence after the harness has loaded may last 600 s (one frame with a cold shader
cache). The start as a whole may take 1800 s.

## Scope: what the tools may touch

The MCP server runs with your user's rights, so it limits itself:

| | Allowed by default | Widen with |
|---|---|---|
| Write | the project, the artifacts directory, `aaa/sources/` (editable asset sources); never a script directory, the platform's code or docs | `AAA_WRITE_PATHS=/art/sources:/other` |
| Read | the platform root (`aaa/`) and the writable places | `AAA_ALLOW_PATHS=/photos/refs:/other` (`;` on Windows) |
| Run Blender scripts | `aaa/blender/` only | `AAA_SCRIPT_DIRS=...`, or `AAA_ALLOW_ANY_SCRIPT=1` for any readable path |
| Godot scripts | `res://` paths inside the project only | |

Anything else fails with `bad_path` or `script_not_allowed`. Script directories are never writable, so a tool
cannot write a script and then run it. The scope stops accidents and stray paths; it is not a sandbox. Run agents
in a container or a separate user account for that.

Live games listen on 127.0.0.1 only, and each run has a random token (given to the game in its environment)
that every control request must carry. A game started by hand with `--aaa-control-port` prints its token.

An editor started by `aaa live-edit` or `editor_start` does the same, on a free port of 127.0.0.1. It takes a fixed
list of operations on the one scene it was started for: none runs a script, a command or an expression, loads a file or
sets an arbitrary property. The plugin never listens in an editor you open yourself. A project other than
`aaa/game` needs `addons/aaa_live_edit` copied into it and enabled in its project settings.

## Connecting an agent (MCP)

The server speaks MCP over stdio and opens no network port. Live games it starts listen on 127.0.0.1 only.

Claude Code:

```bash
claude mcp add aaa --env AAA_GODOT=$HOME/tools/godot/godot --env AAA_BLENDER=$HOME/tools/bpyenv/bin/python \
  -- <repo>/aaa/.venv/bin/aaa-mcp
```

Codex (`~/.codex/config.toml`; paths are examples, use your own):

```toml
[mcp_servers.aaa]
command = "/home/you/projects/godot/aaa/.venv/bin/aaa-mcp"
env = { AAA_GODOT = "/home/you/tools/godot/godot", AAA_BLENDER = "/home/you/tools/bpyenv/bin/python" }
```

Then ask the agent to call `doctor`. If the server does not answer: run `aaa-mcp` by hand to see import
errors, check the venv path, restart the client. Live runs end when the server stops.

## Verify an install

```bash
cd aaa
.venv/bin/aaa doctor
.venv/bin/pytest -q tests          # 46 tests; ones whose tool is missing are skipped, not failed
.venv/bin/aaa playtest --route --smoke 5
```

Without a GPU, a playtest takes about 2 minutes (software Vulkan renders at about 3 frames per second) and a
LOW lightmap bake about 15 minutes. Frame times from such a machine are not performance numbers.

## One Godot at a time on shared machines

On Thor (the main Linux box) only one Godot process may run at a time across all agents. Run the test suite
and bakes sequentially, never in the background next to another Godot.
