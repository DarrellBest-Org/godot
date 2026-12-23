"""Crash reporting and telemetry (T11): stdlib collector tests (no Godot) and end-to-end Godot crash/budget tests."""

from __future__ import annotations

import contextlib
import http.client
import json
import shutil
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


@contextlib.contextmanager
def _running_server(
    store_dir: Path,
    *,
    max_body_bytes: int = reports.DEFAULT_MAX_BODY_BYTES,
    rate_limit_per_min: int = 100,
) -> Iterator[reports.ReportServer]:
    store = reports.ReportStore(store_dir)
    server = reports.ReportServer(("127.0.0.1", 0), reports.ServerConfig(store, max_body_bytes, rate_limit_per_min))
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
        for version, fp, kind in (
            ("1.0.0", "aaaa1111bbbb2222", "crash"),
            ("1.0.0", "aaaa1111bbbb2222", "crash"),
            ("1.1.0", "aaaa1111bbbb2222", "crash"),
            ("1.1.0", "cccc3333dddd4444", "error"),
        ):
            payload = {
                "kind": kind,
                "fingerprint": fp,
                "version": version,
                "build_id": f"build-{version}",
                "scene": "res://slices/pool/pool.tscn",
                "backtrace": "[1] /app/game(+0x1234) [0x555500001234]",
            }
            status, _, data = _http_raw(srv.url, "POST", "/v1/reports", json.dumps(payload).encode("utf-8"))
            assert status == 201 and data["ok"] and data["fingerprint"] == fp
        status, _, health = _http_raw(srv.url, "GET", "/health")
        assert status == 200 and health == {"ok": True, "reports": 4, "groups": 2}

    assert cli.main(["reports", "list", "--store", str(store_dir)]) == 0
    listed = json.loads(capsys.readouterr().out)
    assert listed["ok"] and listed["total_reports"] == 4 and len(listed["groups"]) == 2
    top = listed["groups"][0]
    assert top["fingerprint"] == "aaaa1111bbbb2222" and top["count"] == 3
    assert top["counts_by_version"] == {"1.0.0": 2, "1.1.0": 1}

    assert cli.main(["reports", "list", "--store", str(store_dir), "--version", "1.0.0"]) == 0
    v1 = json.loads(capsys.readouterr().out)
    assert v1["total_reports"] == 2 and len(v1["groups"]) == 1 and v1["groups"][0]["version_count"] == 2

    assert cli.main(["reports", "show", "aaaa1111bbbb2222", "--store", str(store_dir)]) == 0
    shown = json.loads(capsys.readouterr().out)
    assert shown["ok"] and shown["group"]["count"] == 3 and shown["report"]["version"] == "1.1.0"


def test_collector_privacy_no_ip_and_path_scrubbing(tmp_path: Path) -> None:
    store_dir = tmp_path / "privacy_store"
    with _running_server(store_dir) as srv:
        payload = {
            "kind": "crash",
            "version": "1.0.0",
            "ip": "198.51.100.7",
            "_local_log_path": "/home/secretuser/godot.log",
            "scene": "res://main.tscn",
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

    all_text = "\n".join(p.read_text(encoding="utf-8") for p in store_dir.rglob("*.json"))
    for forbidden in (
        "127.0.0.1",
        "198.51.100.7",
        "203.0.113.9",
        "203.0.113.10",
        "alice",
        "bob",
        "carol",
        "secretuser",
    ):
        assert forbidden not in all_text, f"private token leaked to store: {forbidden}"
    assert "_local_log_path" not in all_text
    stored = reports.ReportStore(store_dir).show(resp["report_id"])["report"]
    msgs = [c["message"] for c in stored["breadcrumbs"]]
    assert msgs == [
        "loaded /home/<USER>/dev/mod.pck",
        "read /Users/<USER>/Library/Application Support/save.dat",
        r"opened C:\Users\<USER>\AppData\Local\cfg.ini",
    ]
    assert stored["log_tail"] == "ERROR at /home/<USER>/src/player.gd:12"


def test_collector_size_rate_and_path_tricks(tmp_path: Path) -> None:
    store_dir = tmp_path / "hardened_store"
    with _running_server(store_dir, max_body_bytes=1024, rate_limit_per_min=3) as srv:
        # 1. Oversize body -> 413 before reading full body.
        big = json.dumps({"kind": "crash", "log_tail": "X" * 2048}).encode("utf-8")
        status, _, err = _http_raw(srv.url, "POST", "/v1/reports", big)
        assert status == 413 and err["error"]["code"] == "payload_too_large"

        # 2. Path traversal in URL -> 400.
        for bad_url in ("/v1/reports/../../etc/passwd", "/..%2fhealth", "/v1/%2e%2e/reports"):
            status, _, err = _http_raw(srv.url, "POST", bad_url, b"{}")
            assert status == 400 and err["error"]["code"] == "bad_path"

        # 3. Malformed JSON, excessive nesting and chunked transfer -> 400.
        status, _, err = _http_raw(srv.url, "POST", "/v1/reports", b"{bad json")
        assert status == 400 and err["error"]["code"] == "bad_json"
        deep: dict[str, Any] = {}
        cur = deep
        for _ in range(18):
            nxt: dict[str, Any] = {}
            cur["a"] = nxt
            cur = nxt
        status, _, _ = _http_raw(srv.url, "POST", "/v1/reports", json.dumps(deep).encode("utf-8"))
        assert status == 400

    # 4. Rate limit (3/min) + client-supplied traversal IDs are ignored/sanitised.
    with _running_server(store_dir, max_body_bytes=4096, rate_limit_per_min=3) as srv:
        tricky = {
            "kind": "crash",
            "report_id": "../../escape",
            "fingerprint": "../../../etc/passwd",
            "build_id": "../../bad_sym",
            "version": "1.0.0",
        }
        body = json.dumps(tricky).encode("utf-8")
        for _ in range(3):
            status, _, data = _http_raw(srv.url, "POST", "/v1/reports", body)
            assert status == 201 and reports.SAFE_ID_RE.match(data["report_id"])
            assert reports.HEX_FP_RE.match(data["fingerprint"])
        status, hdrs, err = _http_raw(srv.url, "POST", "/v1/reports", body)
        assert status == 429 and err["error"]["code"] == "rate_limited" and int(hdrs["Retry-After"]) >= 1

    store = reports.ReportStore(store_dir)
    for bad_id in ("../groups", "a/b", "id\x00x", "..\\evil", "x"):
        with pytest.raises(AaaError) as exc:
            store.show(bad_id)
        assert exc.value.code == "bad_report_id"
    sym_dir = tmp_path / "syms"
    sym_dir.mkdir()
    with pytest.raises(AaaError) as exc:
        reports.symbolize_backtrace("[1] /bin/game(+0x100) [0x401000]", sym_dir, build_id="../../etc/passwd")
    assert exc.value.code == "bad_symbols"


def test_symbolize_backtrace_addr2line(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    bt = "\n".join(
        [
            "handle_crash: Program crashed with signal 11",
            "[1] /app/godot.x86_64(+0x2a1b3c) [0x55aabbccdd12]",
            "[2] /app/godot.x86_64 [0x401234]",
            "[3] --version not-an-address",
            "-- END OF C++ BACKTRACE --",
        ]
    )
    extracted = reports.extract_backtrace_addresses(bt)
    assert [addr for _, addr in extracted] == ["0x2a1b3c", "0x401234"]

    sym_file = tmp_path / "build-123.debug"
    sym_file.write_bytes(b"\x7fELF")
    seen_cmd: list[str] = []

    def fake_run(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        seen_cmd.extend(cmd)
        out = "OS_Unix::crash()\n/home/builder/godot/drivers/unix/os_unix.cpp:412\nmain\n/Users/ci/godot/main.cpp:88\n"
        return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")

    monkeypatch.setattr(reports.subprocess, "run", fake_run)
    res = reports.symbolize_backtrace(bt, tmp_path, build_id="build-123", addr2line_bin="/usr/bin/addr2line")
    assert seen_cmd == ["/usr/bin/addr2line", "-e", str(sym_file.resolve()), "-f", "-C", "0x2a1b3c", "0x401234"]
    assert res["ok"] and res["resolved"] == 2
    assert res["frames"][0]["function"] == "OS_Unix::crash()"
    assert res["frames"][0]["file"] == "/home/<USER>/godot/drivers/unix/os_unix.cpp"
    assert res["frames"][0]["line"] == 412
    assert res["frames"][1]["file"] == "/Users/<USER>/godot/main.cpp" and res["frames"][1]["line"] == 88

    # Also exercise real addr2line against the Python binary when available.
    monkeypatch.undo()
    if shutil.which("addr2line"):
        real_res = reports.symbolize_backtrace("[1] /bin/test(+0x1000) [0x1000]", Path(sys.executable))
        assert real_res["ok"] and len(real_res["frames"]) == 1 and real_res["frames"][0]["address"] == "0x1000"


def test_collector_efficiency_budget(tmp_path: Path) -> None:
    store = reports.ReportStore(tmp_path / "perf_store")
    sample = {
        "kind": "crash",
        "fingerprint": "deadbeef01234567",
        "version": "1.0.0",
        "scene": "res://slices/pool/pool.tscn",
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

        # Privacy gate: no request reached the collector before explicit consent.
        assert rec["found_crash"] is True
        assert rec["refused_without_consent"]["ok"] is False
        assert rec["refused_without_consent"]["code"] == "no_consent"
        assert rec["refused_without_consent"]["sent"] == 0
        assert srv.total_requests == 1 and srv.paths_seen == ["/v1/reports"], (srv.total_requests, srv.paths_seen)
        assert rec["sent_with_consent"]["ok"] is True and rec["sent_with_consent"]["sent"] == 1
        assert rec["remaining_pending"] == 0 and rec["second_check_empty"] is True
        assert elapsed_s < 60.0, f"crash report took {elapsed_s:.2f} s (budget 60 s)"

    # Verify stored report matches preview, groups 10,000 repeated errors, scrubs user paths and symbolises backtrace.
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
    assert rep["backtrace"], "expected Godot crash handler backtrace in report"
    assert "symbolized" in shown and len(shown["symbolized"]["frames"]) >= 1

    # Username/home scrubbing proven in both preview and persisted store.
    all_stored = "\n".join(p.read_text(encoding="utf-8") for p in collector_store.rglob("*.json"))
    for leak in ("alice", "bob", "127.0.0.1"):
        assert leak not in rec["preview_json"] and leak not in all_stored
    home_env = rec.get("home_env", "")
    if len(home_env) >= 4:
        assert home_env not in rec["preview_json"] and home_env not in all_stored
    print(f"forced crash -> collector in {elapsed_s:.2f} s, backtrace frames={len(shown['symbolized']['frames'])}")


@pytest.mark.godot
def test_reporter_efficiency_and_rate_limit_in_godot(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_reports/report_check.gd", [str(tmp_path), "bench"])["lines"]
    bench = json.loads(next(line for line in lines if line.startswith("BUILD REPORTS "))[len("BUILD REPORTS ") :])
    assert bench["tick_mean_ms"] < 0.05 and bench["tick_p95_ms"] < 0.1, bench
    assert bench["tick_mem_delta_bytes"] == 0, bench
    assert bench["flushes_during_burst"] == 1 and bench["flushes_after_1s"] == 2, bench
    assert bench["log_error_total"] == 10000 and bench["log_error_groups"] == 1 and bench["log_first_count"] == 10000
    assert bench["log_first_file"] == "/home/<USER>/src/game.gd"
    assert bench["default_in_user_dir"] is True and bench["error_report_ok"] is True
    assert bench["total_mem_delta_mb"] < 2.0, bench
    assert bench["clean_shutdown_no_crash"] is True
    print(
        f"godot bench: tick mean={bench['tick_mean_ms']:.4f} ms p95={bench['tick_p95_ms']:.4f} ms "
        f"alloc={bench['tick_mem_delta_bytes']} B | 10k errors={bench['log_10k_ms']:.2f} ms | "
        f"mem={bench['total_mem_delta_mb']:.3f} MB | idle={bench['idle_mem_bytes']} B"
    )
