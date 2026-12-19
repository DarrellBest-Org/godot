# Setup

Everything for the platform lives in `aaa/`. The engine source around it is not built or changed by this
milestone: it runs on **stock Godot 4.7.2**.

## Pinned versions

| Tool | Version | Notes |
|---|---|---|
| Godot | 4.7.2 stable (standard build, not .NET) | Forward+ on Vulkan. CONA uses the .NET build of the same version. |
| Blender | 5.2 LTS | A desktop install, or the `bpy` 5.2.6 module from PyPI in its own venv |
| Python | 3.11 or newer | For the `aaa` CLI and MCP server |
| MCP Python SDK | `mcp>=2.4,<3` | v2 API (`MCPServer`) |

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
`/Applications/Godot.app/Contents/MacOS/Godot`). The automated tests have run on Linux only so far.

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

Check everything with `aaa doctor` (prints what is found and what is missing).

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
.venv/bin/pytest -q tests          # 37 tests; ones whose tool is missing are skipped, not failed
.venv/bin/aaa playtest --route --smoke 5
```

Without a GPU, a playtest takes about 2 minutes (software Vulkan renders at about 3 frames per second) and a
LOW lightmap bake about 15 minutes. Frame times from such a machine are not performance numbers.

## One Godot at a time on shared machines

On Thor (the main Linux box) only one Godot process may run at a time across all agents. Run the test suite
and bakes sequentially, never in the background next to another Godot.
