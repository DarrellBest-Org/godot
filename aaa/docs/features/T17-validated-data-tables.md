# T17 Validated data tables

**Rating: 50 / 100.** Goal: 100.

**Rating basis:** 20 points for typed validation and actionable diagnostics, 15 for deterministic packing
and 15 for checked runtime access and atomic reload. The editor workflow, export integration, version
migration and reference hardware runs remain open.

## What 100 looks like

Use Unreal Engine Data Tables as the comparison. A designer can change a row, find every reference,
preview the result, ship the table and roll it back without breaking saved row keys.

## Sub-features a 100 requires

1. Validate CSV and JSON input against a schema. Locate bad cells, duplicate keys and broken links.
2. Build a repeatable packed table, resolve string and integer keys and keep references valid across edits.
3. Check a replacement before publishing it. Keep the previous generation on failure.
4. Preview and edit rows in the editor. Check schema migrations against old saves and package dependencies.

## Acceptance criteria and budgets

On a Ryzen 9 9950X3D and separately on Steam Deck, load 100,000 rows in at most 100 ms median for
each key type. Average at most 1 microsecond per lookup over 10,000 keys. Require 10,000 correct
results, no idle processing and no new idle allocations. Report both file size and live bytes.
The portable regression guard allows twice the timing targets. Record actual measurements separately.

## Evidence that proves it

From `aaa/`, run `pytest -q tests/test_tables.py` with Godot 4.7.2 installed. Keep the
`BUILD` report from `aaa_data_check.gd`. Compare repeated builds byte for byte. Check a bad reload
against live references, two independent instances and a good replacement. For export, load the
same pack on each target and verify that old saves still resolve their keys.

## Where we are

Godot provides file access and CSV and JSON readers. The [table tests](../../tests/test_tables.py)
exercise the compiler and runtime reader. Track editor, export, migration and hardware evidence in #378.

## How it gets built

The Python CLI and service build the pack. The [GDScript add-on](../../game/addons/aaa_data/)
loads it on demand. This path needs neither an autoload nor engine C++.
