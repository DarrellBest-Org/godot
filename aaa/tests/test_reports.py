"""Crash reporting and telemetry (T11): stdlib collector tests (no Godot) and end-to-end Godot crash/budget tests."""

from __future__ import annotations

import contextlib
import http.client
import json
import shutil
import socket
import subprocess
import sys
import threading
import time
import tracemalloc
from collections.abc import Iterator
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

import pytest

from aaa_platform import cli, process, reports
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot
from aaa_platform.service import Platform

LINUX_CRASH_BT_A = "\n".join(
    [
        "handle_crash: Program crashed with signal 4",
        "Engine version: Godot Engine v4.7.2.stable",
        "Dumping the backtrace. Please include this when reporting the bug.",
        "Load address: 55aabbcc0000",
        "[1] 7f1122334455 (libc.so.6+42520) - gsignal",
        "[2] 55aabbcc1234 (main+2a1b3c) - CoreBind::OS::crash(String const&)",
        "[3] 55aabbcc5678 (main+401234) - main",
        "-- END OF C++ BACKTRACE --",
    ]
)
LINUX_CRASH_BT_B = LINUX_CRASH_BT_A.replace("55aabbcc", "56ddeeff").replace("7f1122334455", "7f9988776655")


@contextlib.contextmanager
def _running_server(
    store_dir: Path,
    *,
    max_body_bytes: int = reports.DEFAULT_MAX_BODY_BYTES,
    rate_limit_per_min: int = 100,
    socket_timeout_sec: float = reports.DEFAULT_SOCKET_TIMEOUT_SEC,
    max_groups: int = reports.MAX_GROUPS,
) -> Iterator[reports.ReportServer]:
    store = reports.ReportStore(store_dir, max_groups=max_groups)
    cfg = reports.ServerConfig(store, max_body_bytes, rate_limit_per_min, socket_timeout_sec)
    server = reports.ReportServer(("127.0.0.1", 0), cfg)
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
    thread.start()
    try:
        yield server
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)


def _http_raw(
    url: str,
    method: str,
    path: str,
    body: bytes | None = None,
    headers: dict[str, str] | None = None,
) -> tuple[int, dict[str, str], dict[str, Any]]:
    parsed = urlparse(url)
    conn = http.client.HTTPConnection(str(parsed.hostname), parsed.port, timeout=5)
    try:
        req_headers = {"Content-Type": "application/json", **(headers or {})}
        if body is not None and "Content-Length" not in req_headers and "Transfer-Encoding" not in req_headers:
            req_headers["Content-Length"] = str(len(body))
        conn.putrequest(method, path)
        for k, v in req_headers.items():
            conn.putheader(k, v)
        conn.endheaders()
        if body:
            conn.send(body)
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8")
        return resp.status, dict(resp.getheaders()), json.loads(raw)
    finally:
        conn.close()


def test_collector_ingest_grouping_versions_and_cli(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    store_dir = tmp_path / "store"
    with _running_server(store_dir) as srv:
        # Identical Linux crash with different bare-hex ASLR addresses must collapse into one server fingerprint.
        fps_crash: list[str] = []
        for version, bt in (("1.0.0", LINUX_CRASH_BT_A), ("1.0.0", LINUX_CRASH_BT_B), ("1.1.0", LINUX_CRASH_BT_A)):
            payload = {
                "kind": "crash",
                "version": version,
                "build_id": f"build-{version}",
                "scene": "res://slices/pool/pool.tscn",
                "backtrace": bt,
            }
            status, _, data = _http_raw(srv.url, "POST", "/v1/reports", json.dumps(payload).encode("utf-8"))
            assert status == 201 and data["ok"]
            fps_crash.append(data["fingerprint"])
        assert len(set(fps_crash)) == 1
        crash_fp = fps_crash[0]

        err_payload = {
            "kind": "error",
            "version": "1.1.0",
            "scene": "res://slices/pool/pool.tscn",
            "errors": [{"kind": "script", "file": "res://a.gd", "line": 10, "function": "tick", "message": "boom"}],
        }
        status, _, err_resp = _http_raw(srv.url, "POST", "/v1/reports", json.dumps(err_payload).encode("utf-8"))
        assert status == 201 and err_resp["fingerprint"] != crash_fp
        status, _, health = _http_raw(srv.url, "GET", "/health")
        assert status == 200 and health == {"ok": True, "reports": 4, "groups": 2}

    assert cli.main(["reports", "list", "--store", str(store_dir)]) == 0
    listed = json.loads(capsys.readouterr().out)
    assert listed["ok"] and listed["total_reports"] == 4 and len(listed["groups"]) == 2
    top = listed["groups"][0]
    assert top["fingerprint"] == crash_fp and top["count"] == 3
    assert top["counts_by_version"] == {"1.0.0": 2, "1.1.0": 1}

    assert cli.main(["reports", "list", "--store", str(store_dir), "--version", "1.0.0"]) == 0
    v1 = json.loads(capsys.readouterr().out)
    assert v1["total_reports"] == 2 and len(v1["groups"]) == 1 and v1["groups"][0]["version_count"] == 2

    assert cli.main(["reports", "show", crash_fp, "--store", str(store_dir)]) == 0
    shown = json.loads(capsys.readouterr().out)
    assert shown["ok"] and shown["group"]["count"] == 3 and shown["report"]["version"] == "1.1.0"


def test_collector_privacy_no_ip_nested_keys_and_recursion_error(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    store_dir = tmp_path / "privacy_store"
    with _running_server(store_dir) as srv:
        payload = {
            "kind": "crash",
            "version": "1.0.0",
            "ip": "198.51.100.7",
            "_local_log_path": "/home/secretuser/godot.log",
            "scene": "res://main.tscn",
            "state": {"ip": "10.0.0.5", "client_ip": "10.0.0.6", "remote_addr": "10.0.0.7", "room": "pool"},
            "breadcrumbs": [
                {"category": "io", "message": "loaded /home/alice/dev/mod.pck"},
                {"category": "io", "message": "read /Users/bob/Library/Application Support/save.dat"},
                {"category": "io", "message": r"opened C:\Users\carol\AppData\Local\cfg.ini"},
            ],
            "log_tail": "ERROR at /home/alice/src/player.gd:12",
        }
        status, _, resp = _http_raw(
            srv.url,
            "POST",
            "/v1/reports",
            json.dumps(payload).encode("utf-8"),
            headers={"X-Forwarded-For": "203.0.113.9", "X-Real-IP": "203.0.113.10"},
        )
        assert status == 201 and resp["ok"]

        # Deeply nested JSON triggers Python RecursionError; must return 400 and NEVER log client IP to stderr.
        deep_obj = b'{"a":' * 12000 + b"1" + b"}" * 12000
        status, _, err = _http_raw(srv.url, "POST", "/v1/reports", deep_obj)
        assert status == 400 and err["error"]["code"] == "bad_json"
        # Even an unexpected server exception must never leak client_address to stderr.
        srv.handle_error(None, ("127.0.0.1", 54321))

    stderr = capsys.readouterr().err
    assert "127.0.0.1" not in stderr and "Exception occurred" not in stderr, stderr

    all_text = "\n".join(p.read_text(encoding="utf-8") for p in store_dir.rglob("*.json"))
    for forbidden in (
        "127.0.0.1",
        "198.51.100.7",
        "203.0.113.9",
        "203.0.113.10",
        "10.0.0.5",
        "10.0.0.6",
        "10.0.0.7",
        "alice",
        "bob",
        "carol",
        "secretuser",
        "_local_log_path",
    ):
        assert forbidden not in all_text, f"private token leaked to store: {forbidden}"
    stored = reports.ReportStore(store_dir).show(resp["report_id"])["report"]
    assert [c["message"] for c in stored["breadcrumbs"]] == [
        "loaded /home/<USER>/dev/mod.pck",
        "read /Users/<USER>/Library/Application Support/save.dat",
        r"opened C:\Users\<USER>\AppData\Local\cfg.ini",
    ]
    assert stored["state"] == {"room": "pool"}


def test_collector_size_rate_slowloris_poisoning_and_path_tricks(tmp_path: Path) -> None:
    store_dir = tmp_path / "hardened_store"
    with _running_server(store_dir, max_body_bytes=1024, rate_limit_per_min=10, socket_timeout_sec=0.3) as srv:
        # 1. Oversize body -> 413.
        big = json.dumps({"kind": "crash", "log_tail": "X" * 2048}).encode("utf-8")
        status, _, err = _http_raw(srv.url, "POST", "/v1/reports", big)
        assert status == 413 and err["error"]["code"] == "payload_too_large"

        # 2. Slowloris: send headers with Content-Length: 100 and 0 body bytes -> times out cleanly (408).
        parsed = urlparse(srv.url)
        t0 = time.monotonic()
        with socket.create_connection((str(parsed.hostname), int(parsed.port or 80)), timeout=2.0) as sock:
            sock.sendall(b"POST /v1/reports HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100\r\n\r\n")
            raw_resp = sock.recv(1024)
        assert time.monotonic() - t0 < 2.0 and b"408" in raw_resp
        status, _, health = _http_raw(srv.url, "GET", "/health")
        assert status == 200 and health["ok"]

        # 3. Path traversal URLs, empty object, bad kind, unknown keys and client-forged fingerprint.
        for bad_url in ("/v1/reports/../../etc/passwd", "/..%2fhealth", "/v1/%2e%2e/reports"):
            status, _, err = _http_raw(srv.url, "POST", bad_url, b"{}")
            assert status == 400 and err["error"]["code"] == "bad_path"
        status, _, _ = _http_raw(srv.url, "POST", "/v1/reports", b"{}")
        assert status == 400
        status, _, _ = _http_raw(srv.url, "POST", "/v1/reports", b'{"kind":"crash"}')
        assert status == 400

        # Group poisoning attempt: two distinct crashes both send forged fingerprint "aaaa1111bbbb2222".
        p1 = {"kind": "crash", "fingerprint": "aaaa1111bbbb2222", "scene": "res://a.tscn", "evil_blob": "dropme"}
        p2 = {"kind": "crash", "fingerprint": "aaaa1111bbbb2222", "scene": "res://b.tscn"}
        s1, _, d1 = _http_raw(srv.url, "POST", "/v1/reports", json.dumps(p1).encode("utf-8"))
        s2, _, d2 = _http_raw(srv.url, "POST", "/v1/reports", json.dumps(p2).encode("utf-8"))
        assert s1 == 201 and s2 == 201 and d1["fingerprint"] != d2["fingerprint"]
        assert d1["fingerprint"] != "aaaa1111bbbb2222"
        stored1 = reports.ReportStore(store_dir).show(d1["report_id"])["report"]
        assert "evil_blob" not in stored1

    # 4. Rate limit (3/min) + client traversal fields + group capacity cap (507).
    cap_dir = tmp_path / "cap_store"
    with _running_server(cap_dir, max_body_bytes=4096, rate_limit_per_min=3, max_groups=2) as srv:
        for idx, scene in enumerate(("res://s1.tscn", "res://s2.tscn", "res://s3.tscn")):
            tricky = {
                "kind": "crash",
                "report_id": "../../escape",
                "fingerprint": "../../../etc/passwd",
                "build_id": "../../bad_sym",
                "version": "1.0.0",
                "scene": scene,
            }
            status, _, data = _http_raw(srv.url, "POST", "/v1/reports", json.dumps(tricky).encode("utf-8"))
            if idx < 2:
                assert status == 201 and reports.SAFE_ID_RE.match(data["report_id"])
            else:
                assert status == 507 and data["error"]["code"] == "store_full"
        status, hdrs, err = _http_raw(
            srv.url, "POST", "/v1/reports", json.dumps({"kind": "crash", "scene": "res://s1.tscn"}).encode("utf-8")
        )
        assert status == 429 and err["error"]["code"] == "rate_limited" and int(hdrs["Retry-After"]) >= 1

    # 5. Rate limiter expired-bucket eviction must NOT reset active rate-limited peers.
    limiter = reports._RateLimiter(per_minute=2, window_sec=60.0, max_buckets=3)
    assert limiter.allow("old1", now=0.0)[0] and limiter.allow("old2", now=0.0)[0]
    assert limiter.allow("attacker", now=100.0)[0] and limiter.allow("attacker", now=101.0)[0]
    assert not limiter.allow("attacker", now=102.0)[0]
    # Trigger eviction at t=103 (old1 & old2 are expired; attacker stays rate-limited).
    assert limiter.allow("fresh1", now=103.0)[0] and limiter.allow("fresh2", now=103.0)[0]
    assert not limiter.allow("attacker", now=104.0)[0]

    # 6. Path-trick rejection in store.show and symbol directory lookup.
    store = reports.ReportStore(store_dir)
    for bad_id in ("../groups", "a/b", "id\x00x", "..\\evil", "x"):
        with pytest.raises(AaaError) as exc:
            store.show(bad_id)
        assert exc.value.code == "bad_report_id"
    sym_dir = tmp_path / "syms"
    sym_dir.mkdir()
    with pytest.raises(AaaError) as exc:
        reports.symbolize_backtrace(LINUX_CRASH_BT_A, sym_dir, build_id="../../etc/passwd")
    assert exc.value.code == "bad_symbols"


def test_symbolize_backtrace_addr2line(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    # Real Godot Linux crash handler format (even if preceded by a GDScript [0]/[1] backtrace).
    script_prefix = (
        "GDScript backtrace (most recent call first):\n"
        "    [0] earlier_fn (res://foo.gd:12)\n"
        "    [1] caller_fn (res://foo.gd:4)\n"
    )
    extracted = reports.extract_backtrace_addresses(
        script_prefix + LINUX_CRASH_BT_A + "\n[4] --version not-an-address\n"
    )
    assert [addr for _, addr in extracted] == ["0x2a1b3c", "0x401234"]

    sym_file = tmp_path / "build-123.debug"
    sym_file.write_bytes(b"\x7fELF")
    seen_cmd: list[str] = []

    def fake_run(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        seen_cmd.extend(cmd)
        out = "OS_Unix::crash()\n/home/builder/godot/drivers/unix/os_unix.cpp:412\nmain\n/Users/ci/godot/main.cpp:88\n"
        return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")

    monkeypatch.setattr(reports.subprocess, "run", fake_run)
    res = reports.symbolize_backtrace(
        LINUX_CRASH_BT_A, tmp_path, build_id="build-123", addr2line_bin="/usr/bin/addr2line"
    )
    assert seen_cmd == ["/usr/bin/addr2line", "-e", str(sym_file.resolve()), "-f", "-C", "0x2a1b3c", "0x401234"]
    assert res["ok"] and res["resolved"] == 2
    assert res["frames"][0]["function"] == "OS_Unix::crash()"
    assert res["frames"][0]["file"] == "/home/<USER>/godot/drivers/unix/os_unix.cpp"
    assert res["frames"][0]["line"] == 412
    assert res["frames"][1]["file"] == "/Users/<USER>/godot/main.cpp" and res["frames"][1]["line"] == 88

    monkeypatch.undo()
    if shutil.which("addr2line"):
        real_res = reports.symbolize_backtrace("[1] 55aa1000 (main+1000) - test", Path(sys.executable))
        assert real_res["ok"] and len(real_res["frames"]) == 1 and real_res["frames"][0]["address"] == "0x1000"


def test_collector_efficiency_budget(tmp_path: Path) -> None:
    store = reports.ReportStore(tmp_path / "perf_store")
    sample = {
        "kind": "crash",
        "version": "1.0.0",
        "scene": "res://slices/pool/pool.tscn",
        "backtrace": LINUX_CRASH_BT_A,
        "breadcrumbs": [{"t_ms": i, "category": "nav", "message": f"step {i}", "data": {}} for i in range(64)],
        "log_tail": "line\n" * 80,
    }
    tracemalloc.start()
    t0 = time.perf_counter()
    for _ in range(100):
        store.ingest(sample)
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    _, peak_bytes = tracemalloc.get_traced_memory()
    tracemalloc.stop()
    peak_mb = peak_bytes / (1024 * 1024)
    print(f"collector 100x4KiB ingest: {elapsed_ms:.1f} ms ({elapsed_ms / 100.0:.2f} ms/report), peak={peak_mb:.2f} MB")
    assert elapsed_ms < 2000.0 and peak_mb < 10.0


@pytest.mark.godot
def test_forced_crash_reaches_collector_within_60s_and_respects_consent(settings: Settings, tmp_path: Path) -> None:
    work_dir = tmp_path / "crash_e2e"
    work_dir.mkdir()
    crash_log = work_dir / "crash.log"
    collector_store = work_dir / "collector_store"
    Godot(settings).ensure_imported()

    with _running_server(collector_store) as srv:
        started = time.monotonic()
        crash_res = process.run(
            [
                str(settings.require_godot()),
                "--headless",
                "--path",
                str(settings.require_project()),
                "--script",
                "res://addons/aaa_reports/report_check.gd",
                "--",
                str(work_dir),
                "crash",
                str(crash_log),
            ],
            timeout=60,
            log=crash_log,
        )
        assert crash_res.returncode != 0, "OS.crash() must terminate Godot with a non-zero exit code"
        assert crash_log.is_file() and crash_log.stat().st_size > 0

        lines = Platform(settings).build(
            "res://addons/aaa_reports/report_check.gd",
            [str(work_dir), "recover", str(crash_log), srv.url],
        )["lines"]
        elapsed_s = time.monotonic() - started
        rec = json.loads(next(line for line in lines if line.startswith("BUILD REPORTS "))[len("BUILD REPORTS ") :])

        # Privacy gate + non-blocking async send.
        assert rec["found_crash"] is True
        assert rec["refused_without_consent"]["ok"] is False
        assert rec["refused_without_consent"]["code"] == "no_consent"
        assert rec["refused_without_consent"]["sent"] == 0
        assert rec["refused_async_without_consent"] is False
        assert rec["started_async_send"] is True and rec["start_send_ms"] < 20.0
        assert srv.total_requests == 1 and srv.paths_seen == ["/v1/reports"], (srv.total_requests, srv.paths_seen)
        assert rec["sent_with_consent"]["ok"] is True and rec["sent_with_consent"]["sent"] == 1
        assert rec["remaining_pending"] == 0 and rec["second_check_empty"] is True
        assert elapsed_s < 60.0, f"crash report took {elapsed_s:.2f} s (budget 60 s)"

    store = reports.ReportStore(collector_store)
    listed = store.list_groups()
    assert listed["total_reports"] == 1 and len(listed["groups"]) == 1
    report_id = listed["groups"][0]["latest_report_id"]
    shown = store.show(report_id, symbols=settings.require_godot())
    rep = shown["report"]
    preview = json.loads(rec["preview_json"])
    assert rep["version"] == preview["version"] == "1.2.3"
    assert rep["build_id"] == preview["build_id"] == "build-abc"
    assert rep["scene"] == "res://slices/pool/pool.tscn"
    assert rep["frame_times_ms"]["count"] == 60
    assert rep["error_total"] == 10000 and len(rep["errors"]) == 1 and rep["errors"][0]["count"] == 10000
    assert rep["warning_total"] >= 1
    assert rep["backtrace"] and "(main+" in rep["backtrace"], rep["backtrace"]
    sym = shown["symbolized"]
    assert sym["ok"] and len(sym["frames"]) >= 1
    assert all(f["address"].startswith("0x") and "(main+" in f["raw"] for f in sym["frames"])

    all_stored = "\n".join(p.read_text(encoding="utf-8") for p in collector_store.rglob("*.json"))
    for leak in ("alice", "bob", "charlie", "dana", "erin", "frank", "127.0.0.1"):
        assert leak not in rec["preview_json"] and leak not in all_stored
    home_env = rec.get("home_env", "")
    if len(home_env) >= 4:
        assert home_env not in rec["preview_json"] and home_env not in all_stored
    print(
        f"forced crash -> collector in {elapsed_s:.2f} s, main frames={len(sym['frames'])}, "
        f"resolved={sym['resolved']}, start_send={rec['start_send_ms']:.2f} ms"
    )


@pytest.mark.godot
def test_reporter_efficiency_and_rate_limit_in_godot(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_reports/report_check.gd", [str(tmp_path), "bench"])["lines"]
    bench = json.loads(next(line for line in lines if line.startswith("BUILD REPORTS "))[len("BUILD REPORTS ") :])
    assert bench["default_in_user_dir"] is True and bench["error_report_ok"] is True
    assert bench["fp_aslr_stable"] is True
    assert bench["script_only_empty"] is True
    assert bench["ignores_script_bt_before_crash"] is True
    assert bench["rotated_picked_bt"] is True
    assert bench["marker_preserved_on_write_fail"] is True
    assert bench["types_scrubbed_ok"] is True
    assert bench["tick_mean_ms"] < 0.05 and bench["tick_p95_ms"] < 0.1, bench
    assert bench["tick_mem_delta_bytes"] == 0, bench
    assert bench["flushes_during_burst"] == 0 and bench["flushes_after_1s"] == 1, bench
    assert bench["log_error_total"] == 20000 and bench["log_error_groups"] == 2
    assert bench["log_first_file"] == "/home/<USER>/src/game.gd"
    assert bench["total_mem_delta_mb"] < 2.0, bench
    assert bench["clean_shutdown_no_crash"] is True
    print(
        f"godot bench: tick mean={bench['tick_mean_ms']:.4f} ms p95={bench['tick_p95_ms']:.4f} ms "
        f"alloc={bench['tick_mem_delta_bytes']} B | 10k same={bench['log_10k_same_ms']:.2f} ms "
        f"10k var={bench['log_10k_var_ms']:.2f} ms | mem={bench['total_mem_delta_mb']:.3f} MB | "
        f"idle={bench['idle_mem_bytes']} B"
    )


def test_multiword_profiles() -> None:
    assert reports.scrub_text(r"C:\Users\Jane Smith\mods\a.pck") == r"C:\Users\<USER>\mods\a.pck"
    assert reports.scrub_text(r"C:\Users\Jane O'Brien\file") == r"C:\Users\<USER>\file"
    assert reports.scrub_text("/Users/Name (Work)/game") == "/Users/<USER>/game"
    assert reports.scrub_text("/home/Jane Smith/game") == "/home/<USER>/game"


@pytest.mark.godot
def test_withdraw_during_batch(settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    with _running_server(tmp_path / "received") as srv:
        ingest = srv.config.store.ingest
        received = []

        def pause_response(payload: dict[str, Any]) -> dict[str, Any]:
            received.append(payload["log_tail"])
            (tmp_path / "started").touch()
            deadline = time.monotonic() + 5
            while not (tmp_path / "revoked").exists() and time.monotonic() < deadline:
                time.sleep(0.005)
            return ingest(payload)

        monkeypatch.setattr(srv.config.store, "ingest", pause_response)
        lines = Platform(settings).build(
            "res://addons/aaa_reports/report_check.gd", [str(tmp_path), "withdraw", srv.url]
        )["lines"]
        report = json.loads(next(line for line in lines if line.startswith("BUILD REPORTS "))[len("BUILD REPORTS ") :])
        assert srv.total_requests == 1
        assert report["result"]["sent"] == 1 and report["pending"] == 1
        assert not report["result"]["ok"] and report["result"]["code"] == "no_consent"
        assert received == [json.loads(report["preview"])["log_tail"]] == [r"C:\Users\<USER>\mods\test.pck"]
