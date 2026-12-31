"""Live edit: a Godot editor with a scene open, changed one undoable transaction at a time (addons/aaa_live_edit).

The editor listens on 127.0.0.1 and takes only requests with this session's token, which it gets in its environment.
Every action goes into the session's receipt (``artifacts/runs/<session>/receipt.json``): what was asked, what came of
it, the scene's revision before and after, and whether a refused edit was taken back. The token, fields that are not
part of the protocol and paths of this machine never get in. ``replay`` runs a receipt again on the same scene and
checks each outcome and revision against it."""

from __future__ import annotations

import contextlib
import json
import os
import re
import secrets
import subprocess
import threading
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from aaa_platform import process
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import START_SECONDS, LiveRun, RunManager, new_run_id

ADDON = "res://addons/aaa_live_edit/plugin.cfg"
TOKEN_VARIABLE = "AAA_LIVE_EDIT_TOKEN"
RECEIPT_SCHEMA = "aaa.live_edit.receipt/1"
READY = re.compile(r"^LIVE EDIT READY port=(\d+)\s*$", re.MULTILINE)
FAILED = re.compile(r"^LIVE EDIT FAIL (.*)$", re.MULTILINE)
# What a receipt keeps of a request. The editor has the authoritative list (OPS in live_session.gd).
TEXT_FIELDS = ("transaction", "revision", "node", "parent", "type", "name")
VECTOR_FIELDS = ("position", "rotation_degrees", "scale")
OPS = ("state", "create", "move", "undo", "redo", "save")
TRANSACTIONS = ("create", "move")
REPLAYED = (*TRANSACTIONS, "undo", "redo")
REDACTED = "<redacted>"
MAX_TEXT = 512
QUIT_SECONDS = 30.0


@dataclass
class EditSession:
    """One open editor and the receipt of what was done in it."""

    run: LiveRun
    receipt: dict[str, Any]
    lock: threading.Lock = field(default_factory=threading.Lock)

    @property
    def receipt_path(self) -> Path:
        return self.run.artifacts / "receipt.json"


class LiveEditor:
    """Owns the editors it starts. One per project: two would overwrite each other's scene and import cache."""

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self._runs = RunManager(settings)  # processes, tokens and the request protocol, as for live games
        self._sessions: dict[str, EditSession] = {}
        self._starting = threading.Lock()

    # --- the editor's life ----------------------------------------------------------------------------------

    def start(self, scene: str, *, headless: bool = False, timeout: float = START_SECONDS) -> dict[str, Any]:
        """Opens ``scene`` in an editor and returns its session id, first state and receipt path."""
        with self._starting:
            self._check_scene(scene)
            if any(session.run.alive for session in self._sessions.values()):
                raise AaaError("editor_running", "This project already has a live-edit session: stop it first.")
            self._runs.godot.ensure_imported()
            run = self._launch(scene, headless)
            self._runs.runs[run.run_id] = run
            try:
                run.port = self._wait_ready(run, timeout)
                state = self._runs.request(run.run_id, {"op": "state"})
            except BaseException:
                self._runs.kill(run.run_id)  # never leave an editor the caller has no id for
                raise
            session = EditSession(
                run,
                {
                    "schema": RECEIPT_SCHEMA,
                    "session": run.run_id,
                    "engine": self._runs.godot.version(),
                    "scene": scene,
                    "start_revision": state["revision"],
                    "actions": [],
                },
            )
            self._sessions[run.run_id] = session
            self._write(session)
        return {
            "ok": True,
            "session": run.run_id,
            "artifacts": str(run.artifacts),
            "receipt": str(session.receipt_path),
            "state": state,
        }

    def stop(self, session_id: str, *, discard: bool = False) -> dict[str, Any]:
        """Closes the editor. With unsaved scenes it refuses (``unsaved_changes``) unless ``discard``."""
        session = self._get(session_id)
        discarded: list[str] = []
        with session.lock:
            if session.run.alive:
                try:
                    discarded = self._runs.request(session_id, {"op": "quit", "discard": discard})["unsaved"]
                except AaaError as error:
                    if error.code == "unsaved_changes":
                        raise
                with contextlib.suppress(subprocess.TimeoutExpired):
                    session.run.popen.wait(timeout=QUIT_SECONDS)
            left = self._runs.kill(session_id)
            self._sessions.pop(session_id, None)
        return {
            "ok": True,
            "session": session_id,
            "discarded": discarded,
            "processes_left": left,
            "receipt": str(session.receipt_path),
            "log": str(session.run.artifacts / "godot.log"),
        }

    def stop_all(self) -> None:
        for session_id in tuple(self._sessions):
            with contextlib.suppress(AaaError):
                self.stop(session_id, discard=True)

    def kill_all(self) -> None:
        self._runs.kill_all()

    # --- actions --------------------------------------------------------------------------------------------

    def request(self, session_id: str, payload: dict[str, Any]) -> dict[str, Any]:
        """Sends one action and records it. ``create`` and ``move`` get a transaction id when they have none."""
        session = self._get(session_id)
        op = payload.get("op")
        if op not in OPS:
            raise AaaError("bad_request", f"op must be one of {', '.join(OPS)}.")
        if "token" in payload or "id" in payload:
            raise AaaError("bad_request", "token and id are set by the platform.")
        request = {key: value for key, value in payload.items() if value is not None}
        if op in TRANSACTIONS:
            request.setdefault("transaction", uuid.uuid4().hex[:12])
        with session.lock:
            entry: dict[str, Any] = {
                "action": len(session.receipt["actions"]) + 1,
                "utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "input": self._redacted(request),
            }
            try:
                result = self._runs.request(session_id, request)
            except AaaError as error:
                entry.update(ok=False, error=error.code, rollback=error.details.get("rollback", "not_needed"))
                raise
            else:
                entry.update(ok=True, outcome=_outcome(result))
                return result
            finally:
                if op != "state":
                    session.receipt["actions"].append(self._scrub(entry))
                    self._write(session)

    def run_requests(
        self, scene: str, requests: list[dict[str, Any]], *, headless: bool = False, keep_going: bool = False
    ) -> dict[str, Any]:
        """Opens an editor, sends ``requests`` in order, closes it: for callers that cannot hold one open (the CLI).
        What the requests did not ``save`` is discarded."""
        if not isinstance(requests, list) or not all(isinstance(request, dict) for request in requests):
            raise AaaError("bad_request", "Expected a JSON list of requests.")
        session_id = self.start(scene, headless=headless)["session"]
        replies: list[dict[str, Any]] = []
        try:
            for request in requests:
                try:
                    replies.append({"op": request.get("op"), "ok": True, "result": self.request(session_id, request)})
                except AaaError as error:
                    replies.append({"op": request.get("op"), **error.to_dict()})
                    if not keep_going:
                        break
        finally:
            stopped = self.stop(session_id, discard=True)
        ok = all(reply["ok"] for reply in replies)
        return {"ok": ok, "session": session_id, "replies": replies, "stopped": stopped}

    # --- receipts -------------------------------------------------------------------------------------------

    def replay(self, receipt: Path, *, scene: str | None = None, headless: bool = False) -> dict[str, Any]:
        """Runs a receipt's edits, undos and redos again in a new editor and compares each outcome. Saves are left
        out, so the scene file stays as it is. The scene must be as it was when the receipt's session began."""
        recorded = read_receipt(receipt)
        started = self.start(scene or recorded["scene"], headless=headless)
        session_id = started["session"]
        steps: list[dict[str, Any]] = []
        try:
            if started["state"]["revision"] != recorded["start_revision"]:
                raise AaaError(
                    "replay_mismatch",
                    "The scene is not as it was when the receipt's session began.",
                    expected=recorded["start_revision"],
                    found=started["state"]["revision"],
                )
            for action in recorded["actions"]:
                if action["input"].get("op") not in REPLAYED:
                    continue
                expected = _comparable(action)
                try:
                    found = _comparable({"ok": True, "outcome": self.request(session_id, action["input"])})
                except AaaError as error:
                    found = _comparable({"ok": False, "error": error.code})
                same = found == expected
                steps.append({"action": action.get("action"), "op": action["input"]["op"], "same": same, **found})
                if not same:
                    steps[-1]["expected"] = expected
                    break
        finally:
            stopped = self.stop(session_id, discard=True)
        same = all(step["same"] for step in steps)
        return {"ok": same, "session": session_id, "steps": steps, "receipt": stopped["receipt"], "stopped": stopped}

    def _write(self, session: EditSession) -> None:
        """Whole or not at all: a reader never sees half a receipt."""
        temporary = session.receipt_path.with_suffix(".tmp")
        temporary.write_text(json.dumps(session.receipt, indent=2) + "\n", encoding="utf-8")
        temporary.replace(session.receipt_path)

    def _redacted(self, request: dict[str, Any]) -> dict[str, Any]:
        kept: dict[str, Any] = {"op": request["op"]}
        for key in TEXT_FIELDS:
            if key in request:
                value = request[key]
                kept[key] = value if isinstance(value, str) and len(value) <= MAX_TEXT else REDACTED
        for key in VECTOR_FIELDS:
            if key in request:
                kept[key] = request[key] if _is_vector(request[key]) else REDACTED
        if unknown := len(request.keys() - kept.keys()):
            kept["redacted_fields"] = unknown
        return kept

    def _scrub(self, value: Any) -> Any:
        """Without the places of this machine: the project's folder and the user's home."""
        if isinstance(value, dict):
            return {key: self._scrub(item) for key, item in value.items()}
        if isinstance(value, list):
            return [self._scrub(item) for item in value]
        if isinstance(value, str):
            for place, name in ((self.settings.project, "<project>"), (Path.home(), "<home>")):
                value = value.replace(str(place), name)
        return value

    # --- helpers --------------------------------------------------------------------------------------------

    def _check_scene(self, scene: str) -> None:
        path = self.settings.writable(self.settings.inside_project(scene))
        if path.suffix not in (".tscn", ".scn") or not path.is_file():
            raise AaaError("no_scene", f"No scene at {scene}.")
        project_file = self.settings.require_project() / "project.godot"
        enabled = ADDON in project_file.read_text(encoding="utf-8")
        if not enabled or not self.settings.inside_project(ADDON).is_file():
            raise AaaError(
                "live_edit_not_enabled",
                f"The project does not have {ADDON} enabled: copy addons/aaa_live_edit into it and enable the plugin.",
            )

    def _launch(self, scene: str, headless: bool) -> LiveRun:
        run_id = new_run_id("edit")
        artifacts = self.settings.artifacts / "runs" / run_id
        artifacts.mkdir(parents=True, exist_ok=True)
        command = [
            *([] if headless else process.display_prefix(self.settings.display)),
            str(self.settings.require_godot()),
            *(["--headless"] if headless else []),
            "--editor",
            "--path",
            str(self.settings.require_project()),
            "--audio-driver",
            "Dummy",
            "--",
            f"--aaa-live-edit={scene}",
        ]
        token = secrets.token_hex(32)
        with (artifacts / "godot.log").open("w", encoding="utf-8") as log:  # the child keeps its own handle
            try:
                popen = subprocess.Popen(
                    command,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    text=True,
                    env={**os.environ, TOKEN_VARIABLE: token},
                    **process.own_group(),
                )
            except OSError as error:
                raise process.cannot_start(command, error) from None
        return LiveRun(run_id, 0, artifacts, popen, token)

    def _wait_ready(self, run: LiveRun, timeout: float) -> int:
        """The port the editor says it listens on."""
        path = run.artifacts / "godot.log"
        deadline = time.monotonic() + timeout
        while True:
            alive = run.alive  # before the log is read: the last lines of an editor that ended are in it
            log = path.read_text(encoding="utf-8", errors="replace")
            if ready := READY.search(log):
                return int(ready[1])
            if (failed := FAILED.search(log)) or not alive:
                reason = failed[1].strip() if failed else "it exited before it was ready"
                raise AaaError(
                    "launch_failed", f"The editor did not start: {reason}.", log=str(path), tail=process.tail(log)
                )
            if time.monotonic() > deadline:
                raise AaaError("not_ready", f"The editor was not ready within {timeout:.0f} s.", log=str(path))
            time.sleep(0.2)

    def _get(self, session_id: str) -> EditSession:
        session = self._sessions.get(session_id)
        if session is None:
            live = ", ".join(self._sessions) or "none"
            raise AaaError("no_session", f"No live-edit session {session_id}. Open ones: {live}.")
        return session


def read_receipt(path: Path) -> dict[str, Any]:
    """A receipt, checked for the shape ``replay`` relies on; the editor checks each action's fields itself."""
    try:
        receipt = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise AaaError("bad_receipt", f"Cannot read a receipt from {path}: {error}") from None
    if (
        not isinstance(receipt, dict)
        or receipt.get("schema") != RECEIPT_SCHEMA
        or not isinstance(receipt.get("scene"), str)
        or not isinstance(receipt.get("start_revision"), str)
        or not isinstance(receipt.get("actions"), list)
        or not all(isinstance(a, dict) and isinstance(a.get("input"), dict) for a in receipt["actions"])
    ):
        raise AaaError("bad_receipt", f"{path} is not a {RECEIPT_SCHEMA} receipt.")
    return receipt


def _outcome(result: dict[str, Any]) -> dict[str, Any]:
    keys = ("transaction", "previous_revision", "revision", "dirty", "before", "after")
    return {key: result[key] for key in keys if key in result}


def _comparable(action: dict[str, Any]) -> dict[str, Any]:
    """What must come out the same in a replay. Not ``dirty``: a replay does not save."""
    if action.get("ok"):
        return {"ok": True, "revision": action.get("outcome", {}).get("revision")}
    return {"ok": False, "error": action.get("error")}


def _is_vector(value: Any) -> bool:
    return isinstance(value, list) and len(value) == 3 and all(type(n) in (int, float) for n in value)
