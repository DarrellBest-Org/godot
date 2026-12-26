"""State trees (addons/aaa_ai/state_tree*.gd): behaviour, bad trees, repeatability, memory, cost and debug view."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

LIMIT_MS = 1.0  # 100 agents of 15 states at 10 Hz, on one core of a 2020 desktop
ALLOWANCE = 2.0  # for a slow or busy test machine


def _run(settings: Settings, script: str, marker: str, out: Path, *, rendered: bool = False) -> dict[str, Any]:
    lines = Platform(settings).build(f"res://addons/aaa_ai/{script}", [str(out)], rendered=rendered)["lines"]
    line = next(entry for entry in lines if entry.startswith(marker))
    return dict(json.loads(line[len(marker) :]))


@pytest.mark.godot
def test_state_tree(settings: Settings, tmp_path: Path) -> None:
    report = _run(settings, "state_tree_check.gd", "BUILD STATE_TREE ", tmp_path / "work")
    _assert_transitions(report["transitions"])
    assert report["order"] == {
        "first_listed": "top/x",
        "priority": "top/y",
        "deepest": "top/y",
        "priority_above": "top/y",
        "refused": "top/y",  # the most important one goes to a state that may not be entered
        "across_kinds": "top/y",
    }
    _assert_tasks(report["tasks"])
    _assert_choice(report["choice"])
    assert all(report["compare"].values()), report["compare"]
    _assert_freed(report["freed"])
    _assert_manager(report["manager"])
    _assert_bad_trees(report["bad_trees"])

    reload = report["reload"]
    assert reload["saved"] and reload["is_another"] and reload["problems"] == [] and reload["states"] == 15
    assert reload["same_paths"] and reload["same_decisions"]
    assert report["determinism"] == {"same_seed": True, "same_new_tree": True, "other_seed_differs": True}

    memory = report["memory"]
    assert memory["ticks"] == 10000 and memory["changes"] > 5000, "the agents must be busy for this to mean anything"
    assert memory["objects_grown"] == 0
    assert max(memory["marks"]) < 16 * 1024, memory["marks"]  # of 500,000 agent ticks: a leak of 1 byte each is 500 KB
    assert memory["bytes_per_agent"] < 8 * 1024

    for count, cost in report["cost"].items():
        print(f"COST {count} agents: " + ", ".join(f"{k} {cost[k]:.3f} ms" for k in ("mean", "p50", "p99", "max")))
        print(
            "  runs: " + "; ".join(f"mean {r['mean']:.3f} p99 {r['p99']:.3f} max {r['max']:.3f}" for r in cost["runs"])
        )
    print(f"MEMORY {memory['bytes_per_agent']:.0f} bytes an agent; after 10,000 ticks {memory['marks']}")
    hundred = report["cost"]["100"]
    assert hundred["states"] == 15 and hundred["changes_per_agent_second"] > 0.2
    assert hundred["mean"] <= LIMIT_MS * ALLOWANCE
    assert hundred["p99"] <= LIMIT_MS * ALLOWANCE


def _assert_transitions(got: dict[str, Any]) -> None:
    for key, reason in (("succeeded", "succeeded"), ("failed", "failed")):
        assert got[key] == {"ticks": 3, "reason": reason}
    assert got["finished_ok"] == got["finished_bad"] == {"ticks": 3, "reason": "finished"}
    event = got["event"]
    assert (event["first"], event["early"]) == ("top/a", "top/b"), "an event sent before the first tick must wait"
    assert event["other"] == "top/b" and event["used_once"] == "top/a" and event["later"] == "top/a"
    assert event["reason"] == "event 'go'"
    condition = got["condition"]
    assert condition["quiet"] == "top/calm" and condition["loud"] == "top/alert"
    assert condition["changes"] == 2, "it must not restart the state it is already in"
    assert condition["reason"] == "noise > 0.5 (from top)"
    assert got["start_over"]["told"] == ["+top", "+work", "-work", "+work", "-work", "+work"]
    assert got["answered_above"] == {"ticks": 2, "reason": "succeeded (from top/job)"}
    assert got["leads_inside"] == {"state": "top/job/two", "changes": 2, "told": ["+job"]}
    # Seen in the first tick, taken 0.5 s = 5 ticks later; a break starts the time again.
    assert got["delay_condition"] == {"after_4": "top/a", "ticks_after_break": 6, "reason": "on for 0.5 s"}
    assert got["delay_event"] == {"ticks": 4, "reason": "event 'go', 0.3 s later"}
    assert got["delay_finished"] == {"ticks": 4, "went_to_c": False}
    assert got["delay_again"] == [4, 9]
    assert got["ring_cut_off"] == 9
    assert got["waits_to_start"] == ["", "top/a"]


def _assert_tasks(got: dict[str, Any]) -> None:
    into_a, out_of_a = ["+a1", "+a2"], ["-a2", "-a1"]
    assert got["order"] == ["+job", *into_a, *out_of_a, "+b", "-b", "-job", "+job", *into_a, *out_of_a, "-job"]
    assert got["stopped"] == {"running": False, "path": "", "ticks": False, "memory_empty": True}
    assert got["all_good"] == [5, "top/good"] and got["any_good"] == [2, "top/good"]
    assert got["all_bad"] == got["any_bad"] == [2, "top/bad"]
    assert got["event_from_task"] == ["top/a", "top/b"]


def _assert_choice(got: dict[str, Any]) -> None:
    assert got["best"] == "hide" and got["other_best"] == "eat"
    assert got["best_refused"] == "eat", "the next best when the best may not be entered"
    assert got["nothing_wanted"] == "idle" and got["in_order"] == "eat"
    shares = got["random_shares"]  # weights 0.2, 0.5 and 0.1 of 0.8, over 2,000 seeds
    assert abs(shares["eat"] - 500) < 100 and abs(shares["hide"] - 1250) < 100 and abs(shares["idle"] - 250) < 100
    assert got["no_margin"][:3] == ["hide", "hide", 1]
    assert got["margin"] == ["hide", "eat", 2, "another scores higher"]
    assert got["childless"] == {"path": "top/alone", "changes": 1, "told": ["+alone"]}


def _assert_freed(got: dict[str, Any]) -> None:
    told = {"enter": "+a0 +a", "tick": "+a0 +a +a2", "exit": "+a0 +a +a2 -a2 -a"}
    for at, expected in told.items():
        case = got[f"free_self_in_{at}"]
        assert case["told"] == expected, "nothing may be called after the agent is gone"
        assert not case["alive"] and not case["running"]
        assert not got[f"queue_free_self_in_{at}"]["alive"]
        stopped = got[f"stop_in_{at}"]
        assert stopped["alive"] and not stopped["running"]
        entered, left = (stopped["told"].count(sign) for sign in "+-")
        assert entered == left > 0, stopped["told"]
        for deed in ("free_self", "queue_free_self", "stop"):
            assert got[f"{deed}_in_{at}"]["left"] == 0 and got[f"{deed}_in_{at}"]["asleep"]
    assert got["free_in_evaluator"] == [False, False]
    for order in ("earlier", "later"):
        assert got[f"killed_by_{order}"] == {"left": 2, "bystander_time": 0.5}
    assert got["objects_leaked"] == 0


def _assert_manager(got: dict[str, Any]) -> None:
    assert got["asleep_when_new"] and got["awake"] and got["asleep_again"] and got["left"] == 0
    assert got["ticks_per_frame"] == [16, 17], "100 agents at 10 Hz spread over 60 frames a second"
    assert 9.89 <= got["agent_seconds"][0] <= got["agent_seconds"][1] <= 10.001
    assert got["after_long_frame"] == 100, "each thinks once after a long frame"
    assert abs(got["ticks_mixed"] - 6000) <= 2
    assert got["in_physics"] and got["ticks_by_itself"] == "top/a"


def _assert_bad_trees(got: dict[str, Any]) -> None:
    fine = ("good", "no_loop_with_delay")
    fatal = {
        "no_root": ("no_root", "tree"),
        "missing_target": ("missing_target", "top/job/a"),
        "no_target": ("missing_target", "top/a"),
        "ambiguous_target": ("ambiguous_target", "top"),
        "empty_state": ("empty_state", "top"),
        "same_name": ("bad_name", "top/a"),
        "no_name": ("bad_name", "top/"),
        "itself": ("state_inside_itself", "top/itself"),
        "no_event": ("no_event", "top/a"),
        "wait_backwards": ("bad_setting", "top/a"),
        "wrong_type": ("bad_setting", "top/a"),
        "loop_always": ("endless_loop", "top/a"),
        "loop_when_on": ("endless_loop", "top/job/a"),
    }
    warned = {
        "unreachable": ("unreachable", "top/lost"),
        "never_chosen": ("unreachable", "top/pick/never"),
        "never_taken": ("never_taken", "top/a"),
        "nothing_to_choose": ("nothing_to_choose", "top/alone"),
        "unknown_key": ("unknown_key", "top/a"),
    }
    assert set(got) == {*fine, *fatal, *warned}
    for key in fine:
        assert got[key] == {"can_run": True, "codes": [], "messages": []}, got[key]
    for cases, runs in ((fatal, False), (warned, True)):
        for key, (code, path) in cases.items():
            assert got[key]["can_run"] is runs and set(got[key]["codes"]) == {code}, (key, got[key])
            assert got[key]["messages"][0].startswith(f"{path}: "), got[key]
    assert "'nowhere'" in got["missing_target"]["messages"][0]
    assert "top/job/a > top/job/b > top/c > top/job/a" in got["loop_when_on"]["messages"][0]


@pytest.mark.godot
@pytest.mark.render
def test_state_tree_debug_view(settings: Settings, tmp_path: Path) -> None:
    out = tmp_path / "pictures"
    report = _run(settings, "state_tree_render_check.gd", "BUILD STATE_TREE_RENDER ", out, rendered=True)
    if keep := os.environ.get("AAA_KEEP_PICTURES"):
        Path(keep).mkdir(parents=True, exist_ok=True)
        for picture in out.glob("*.png"):
            (Path(keep) / picture.name).write_bytes(picture.read_bytes())
    stages = report["stages"]
    assert [stage["path"] for stage in stages] == [
        "guard/patrol/walk",
        "guard/investigate/go",
        "guard/investigate/inspect",
        "guard/alarmed/chase",
        "guard/search/sweep",
        "guard/return",
    ]
    assert report["history"][-1]["to"] == "guard/return"
    for number, stage in enumerate(stages, 1):
        assert stage["label"].startswith(stage["path"].replace("/", " > ") + "\nbecause: ")
        name = stage["path"].rsplit("/", 1)[-1]
        shot = np.asarray(Image.open(out / f"{number}_{name}.png").convert("RGB"), dtype=np.int16)
        x, y = (int(v) for v in stage["label_at"])
        box = shot[max(y - 150, 0) : y, max(x - 100, 0) : x + 100]
        assert (box.min(axis=2) > 230).sum() > 300, f"no label text over the guard in {number}_{name}.png"
    assert Image.open(out / "sheet.png").size == (1920, 2120)
