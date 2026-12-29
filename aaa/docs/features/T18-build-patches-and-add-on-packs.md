# T18 Build patches and add-on packs

**Rating: 40 / 100.** Goal: 100.

**Rating basis:** 15 points for deterministic build deltas with size limits, 15 for recovery
at the simulated interruption points and 10 for pack manifests and folder validation.
Runtime mounting on reference hardware, updates of a shipped build, power-loss testing and
end-to-end delivery remain open on #377.

## What 100 looks like

A player gets a small download for a small change, as with SteamPipe. After an interrupted
update the launcher can restore the old build or finish installing the new one. A separately
installed content pack only adds files in the folder assigned to it.

## Sub-features a 100 requires

1. Repeatable deltas, build identity checks, install, recovery and rollback.
2. A launcher that checks available space, resumes downloads and reports recovery failures.
3. Pack creation and verification, compatible runtime loading, diagnostics and version handling.
4. Measurements on shipped exports, including cold storage and a real interruption during install.

## Acceptance criteria and evidence

Run `pytest -q -s tests/test_patch.py` from `aaa/`. Record the OS, drive, build sizes,
delta bytes, load time, memory and the final build digest.

- For a 1,040 MiB fixture on Thor and Windows, a 2 MiB texture edit produces a patch
  under 3,000,000 bytes and the test script edit stays below 512 KiB. Apply each change and
  compare every output file with the target build.
- At every simulated interruption, restore either the complete prior build or the complete
  new build. Refuse a failed directory scan before commit. On Windows a file flush alone
  does not guarantee directory durability after an actual power cut.
- On the Windows RTX 3080 reference system, mount the fixture pack within 50 ms with
  no idle processing. The portable 100 ms regression limit leaves the tighter goal open.
  Check the Python and Godot packs, two loader instances, and refusal of entries outside
  the assigned folder. A pack may contain executable scripts. Only load trusted content.

## Current implementation and dependencies

Stock Godot 4.7.2 mounts resource packs. The Python CLI builds and checks deltas.
The optional `aaa_packs` add-on verifies and mounts packs. Neither needs an engine change.
See [the CLI and recovery steps](../COMMANDS.md#patches-and-add-on-packs-patchpy-addonsaaa_packs).
Export integration depends on [T7](T7-engine-builds-and-releases.md).
