# T1 Agent control (CLI and MCP)

**Rating: 68 / 100.** Goal: 100. Agents build, play, inspect and fix a project end to end.

## What 100 looks like

[UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) ships an experimental MCP plugin so any LLM can drive the editor, and [UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available) an in-editor AI assistant; OpenAI's [Building Afterlight with Astra](https://developers.openai.com/blog/building-afterlight-with-astra) showed agents building a level. Our platform goes further: agents play, measure and fix.

## Sub-features a 100 requires

- Live editor bridge with undo
- Every editor operation reachable
- Run budgets and saved traces
- Checked from Claude and Codex
- Security scopes by default

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- An agent builds, bakes, plays and fixes a seeded defect in a fresh clone with no human step
- All ops covered by tests

## Evidence that proves it

- Recorded agent session with the route video
- Test report

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `aaa` CLI and MCP server, routes, real input, live runs, scene ops, 70+ tests from a fresh clone (merged).
- **Gap to 100:** Live editor bridge, traces, Codex check.

## How it gets built

- **Engine or add-on:** Add-on and tools.
- **Depends on:** [T2](T2-visual-testing-and-baselines.md), [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Live editor bridge
2. Saved traces
