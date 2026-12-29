"""Crash and error report collector, file store and backtrace symboliser (Python standard library only).

Privacy and security contract:
- No client IP address is ever written to disk or logged: ``_ReportHandler.log_message`` and
  ``ReportServer.handle_error`` suppress all peer output, rate limiting hashes peer addresses in memory
  with a per-process random salt, and IP-like keys are stripped at every JSON nesting depth.
- Usernames in OS paths are scrubbed defensively on ingest and in symbolised output.
- Client-supplied strings are never used as filesystem paths or group fingerprints: report IDs and
  fingerprints are derived server-side, top-level keys follow an explicit allow-list, and lookup IDs and
  build IDs are jailed with ``Path.is_relative_to``.
- Sockets enforce read timeouts and bounded concurrency; POST bodies are bounded before reading (HTTP 413)
  and rate-limited per client with expired-bucket eviction (HTTP 429).
"""

from __future__ import annotations

import collections
import contextlib
import hashlib
import http.server
import json
import re
import secrets
import shutil
import subprocess
import threading
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from aaa_platform.errors import AaaError

DEFAULT_MAX_BODY_BYTES = 262_144  # 256 KiB
DEFAULT_RATE_LIMIT_PER_MIN = 30
DEFAULT_SOCKET_TIMEOUT_SEC = 10.0
DEFAULT_MAX_CONCURRENCY = 32
MAX_JSON_DEPTH = 12
MAX_DICT_KEYS = 64
MAX_STRING_CHARS = 1024
MAX_LOG_TAIL_CHARS = 32_768
MAX_BACKTRACE_CHARS = 16_384
MAX_LIST_ITEMS = 128
MAX_ADDR2LINE_FRAMES = 64
MAX_GROUPS = 2048
MAX_VERSIONS_PER_GROUP = 64
MAX_STORED_REPORTS = 10_000
MAX_RATE_BUCKETS = 4096

SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{4,64}$")
SAFE_BUILD_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
SAFE_VERSION_RE = re.compile(r"^[A-Za-z0-9._+-]{1,32}$")
HEX_FP_RE = re.compile(r"^[a-f0-9]{8,64}$")
SAFE_ADDR_RE = re.compile(r"^0x[0-9a-fA-F]{1,16}$")

UNIX_HOME_RE = re.compile(r"(/home/|/Users/)([^/\r\n\t:\"'<>|\)\]]+)")
WIN_HOME_RE = re.compile(r"([A-Za-z]:[/\\]Users[/\\])([^/\\\r\n\t:\"'<>|\)\]]+)", re.IGNORECASE)
# Godot Linux crash_handler_linuxbsd.cpp: `[i] <bare_hex> (<mod>+<bare_hex>) - <output>`.
GODOT_FRAME_RE = re.compile(r"^\[\d+\]\s+[0-9a-fA-F]+\s+\(([^+()]+)\+([0-9a-fA-F]{1,16})\)")
GODOT_ADDR_NORM_RE = re.compile(r"^(\[\d+\]\s+)(?:0x)?[0-9a-fA-F]{4,16}\b")
REL_OFFSET_RE = re.compile(r"\(\+(0x[0-9a-fA-F]{1,16})\)")
BRACKET_ADDR_RE = re.compile(r"\[(0x[0-9a-fA-F]{1,16})\]")
BARE_ADDR_RE = re.compile(r"\b(0x[0-9a-fA-F]{4,16})\b")
SHARED_LIB_RE = re.compile(r"\.so(?:\.\d+)*\b", re.IGNORECASE)
HEX_PTR_RE = re.compile(r"0x[0-9a-fA-F]{4,16}")
OBJ_ID_RE = re.compile(r"#\d{4,}")

ALLOWED_REPORT_KEYS = frozenset(
    {
        "kind",
        "version",
        "build_id",
        "run_id",
        "started_utc",
        "detected_utc",
        "updated_utc",
        "scene",
        "state",
        "hardware",
        "settings",
        "frame_times_ms",
        "breadcrumbs",
        "errors",
        "warnings",
        "error_total",
        "warning_total",
        "log_tail",
        "backtrace",
    }
)
FORBIDDEN_KEYS = frozenset({"ip", "client_ip", "remote_addr", "x_forwarded_for", "x_real_ip"})
PATH_TRICK_TOKENS = ("..", "%2e", "%2f", "%5c", "\\", "\x00")


def scrub_text(text: str) -> str:
    """Replaces usernames in Unix and Windows home paths."""
    if not text:
        return text
    out = UNIX_HOME_RE.sub(r"\1<USER>", text)
    return WIN_HOME_RE.sub(r"\1<USER>", out)


def scrub_payload(value: Any, *, depth: int = 0, str_limit: int = MAX_STRING_CHARS) -> Any:
    """Recursively scrubs paths and drops local/IP keys at every depth while enforcing size/depth caps."""
    if depth > MAX_JSON_DEPTH:
        raise AaaError("bad_report", f"Report JSON exceeds maximum nesting depth ({MAX_JSON_DEPTH}).")
    if isinstance(value, str):
        return scrub_text(value[:str_limit])
    if isinstance(value, dict):
        out: dict[str, Any] = {}
        for k, v in value.items():
            key = scrub_text(str(k))[:128]
            if key.startswith("_local_") or key.lower() in FORBIDDEN_KEYS:
                continue
            if len(out) >= MAX_DICT_KEYS:
                break
            child_limit = (
                MAX_LOG_TAIL_CHARS
                if depth == 0 and key == "log_tail"
                else MAX_BACKTRACE_CHARS
                if depth == 0 and key == "backtrace"
                else MAX_STRING_CHARS
            )
            out[key] = scrub_payload(v, depth=depth + 1, str_limit=child_limit)
        return out
    if isinstance(value, list):
        return [scrub_payload(item, depth=depth + 1) for item in value[:MAX_LIST_ITEMS]]
    if isinstance(value, (int, float, bool)) or value is None:
        return value
    return scrub_text(str(value)[:str_limit])


def extract_backtrace_addresses(backtrace: str) -> list[tuple[str, str]]:
    """Extracts ``(raw_line, hex_address)`` pairs for the main executable from an engine backtrace.

    Matches Godot's Linux crash handler format ``[N] <addr> (main+<hex>) - ...`` (prepending ``0x`` and
    skipping shared libraries like ``libc.so.6``), with a fallback for generic ``(+0x...)`` / ``[0x...]``
    non-shared-library frames.
    """
    frames: list[tuple[str, str]] = []
    for raw_line in backtrace.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("Load address:"):
            continue
        godot_match = GODOT_FRAME_RE.match(line)
        if godot_match:
            mod_name, offset_hex = godot_match.group(1), godot_match.group(2)
            if mod_name != "main":
                continue
            addr = f"0x{offset_hex}"
        else:
            if SHARED_LIB_RE.search(line):
                continue
            match = REL_OFFSET_RE.search(line) or BRACKET_ADDR_RE.search(line) or BARE_ADDR_RE.search(line)
            if not match:
                continue
            addr = match.group(1)
        if SAFE_ADDR_RE.match(addr):
            frames.append((line, addr))
            if len(frames) >= MAX_ADDR2LINE_FRAMES:
                break
    return frames


def symbolize_backtrace(
    backtrace: str,
    symbols: Path,
    *,
    build_id: str = "",
    addr2line_bin: str | None = None,
) -> dict[str, Any]:
    """Symbolises an engine backtrace with ``addr2line`` against a binary, ``.debug`` file, or build-ID directory."""
    sym_file = _resolve_symbol_file(symbols, build_id)
    frames_in = extract_backtrace_addresses(backtrace)
    if not frames_in:
        return {"ok": True, "symbols": str(sym_file), "tool": addr2line_bin or "addr2line", "resolved": 0, "frames": []}
    tool = addr2line_bin or shutil.which("addr2line")
    if not tool:
        unresolved = [
            {"raw": scrub_text(raw), "address": addr, "function": "??", "file": "??", "line": 0}
            for raw, addr in frames_in
        ]
        return {"ok": False, "code": "addr2line_missing", "symbols": str(sym_file), "resolved": 0, "frames": unresolved}
    addrs = [addr for _, addr in frames_in]
    proc = subprocess.run(
        [tool, "-e", str(sym_file), "-f", "-C", *addrs],
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
        encoding="utf-8",
        errors="replace",
    )
    lines = proc.stdout.splitlines()
    out_frames: list[dict[str, Any]] = []
    resolved = 0
    for idx, (raw, addr) in enumerate(frames_in):
        func = lines[2 * idx].strip() if 2 * idx < len(lines) else "??"
        loc = lines[2 * idx + 1].strip() if 2 * idx + 1 < len(lines) else "??:0"
        file_part, line_num = _split_location(loc)
        if func != "??" or (file_part != "??" and line_num > 0):
            resolved += 1
        out_frames.append(
            {"raw": scrub_text(raw), "address": addr, "function": func, "file": scrub_text(file_part), "line": line_num}
        )
    return {
        "ok": proc.returncode == 0,
        "symbols": str(sym_file),
        "tool": tool,
        "resolved": resolved,
        "frames": out_frames,
    }


def _resolve_symbol_file(symbols: Path, build_id: str) -> Path:
    resolved = symbols.resolve()
    if resolved.is_file():
        return resolved
    if resolved.is_dir():
        if not build_id or not SAFE_BUILD_ID_RE.match(build_id):
            raise AaaError("bad_symbols", f"Symbol directory {resolved} needs a safe build_id; got {build_id!r}.")
        for name in (build_id, f"{build_id}.debug"):
            candidate = (resolved / name).resolve()
            if candidate.is_relative_to(resolved) and candidate.is_file():
                return candidate
        raise AaaError("bad_symbols", f"No symbol file for build_id {build_id!r} in {resolved}.")
    raise AaaError("bad_symbols", f"Symbol file or directory does not exist: {resolved}.")


def _split_location(loc: str) -> tuple[str, int]:
    cleaned = loc.split(" (discriminator", 1)[0].strip()
    if ":" not in cleaned:
        return cleaned, 0
    file_part, line_text = cleaned.rsplit(":", 1)
    try:
        return file_part, int(line_text)
    except ValueError:
        return file_part, 0


def _atomic_write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f"{path.name}.{uuid.uuid4().hex[:8]}.tmp")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True), encoding="utf-8")
    tmp.replace(path)


def compute_fingerprint(payload: dict[str, Any]) -> str:
    """Computes a canonical fingerprint server-side from normalized crash/error fields (never trusting client hex)."""
    kind = str(payload.get("kind", "crash"))
    bt = str(payload.get("backtrace", "")).strip()
    if kind == "crash" and bt:
        norm_lines: list[str] = []
        for raw in bt.splitlines():
            line = raw.strip()
            if line.startswith("Load address:"):
                continue
            if line.startswith("handle_crash:") or line.startswith("["):
                norm = GODOT_ADDR_NORM_RE.sub(r"\1<ADDR>", line)
                norm = BRACKET_ADDR_RE.sub("[<ADDR>]", norm)
                norm_lines.append(norm)
                if len(norm_lines) >= 8:
                    break
        if norm_lines:
            seed = "crash|" + "\n".join(norm_lines)
            return hashlib.sha256(seed.encode("utf-8")).hexdigest()[:16]
    errors = payload.get("errors")
    if isinstance(errors, list) and errors and isinstance(errors[0], dict):
        e0 = errors[0]
        msg = OBJ_ID_RE.sub("#<ID>", HEX_PTR_RE.sub("0x<ADDR>", str(e0.get("message", ""))))
        seed = "|".join(
            [
                kind,
                str(e0.get("kind", "error")),
                str(e0.get("file", "")),
                str(e0.get("line", 0)),
                str(e0.get("function", "")),
                str(e0.get("code", "")),
                msg,
            ]
        )
        return hashlib.sha256(seed.encode("utf-8")).hexdigest()[:16]
    seed = f"{kind}|{payload.get('scene', '')}|{str(payload.get('log_tail', ''))[-256:]}"
    return hashlib.sha256(seed.encode("utf-8")).hexdigest()[:16]


def _report_summary(payload: dict[str, Any]) -> str:
    bt = str(payload.get("backtrace", "")).strip()
    if bt:
        return bt.splitlines()[0][:160]
    errors = payload.get("errors")
    if isinstance(errors, list) and errors and isinstance(errors[0], dict):
        return str(errors[0].get("message", ""))[:160]
    return f"{payload.get('kind', 'crash')} in {payload.get('scene', 'unknown')}"[:160]


class ReportStore:
    """Thread-safe file store for crash and error reports, grouped by server-derived fingerprint."""

    def __init__(self, root: Path, *, max_groups: int = MAX_GROUPS, max_reports: int = MAX_STORED_REPORTS) -> None:
        self.root = root.resolve()
        self.reports_dir = self.root / "reports"
        self.groups_path = self.root / "groups.json"
        self.max_groups = max_groups
        self.max_reports = max_reports
        self._lock = threading.Lock()
        self._groups_cache: dict[str, dict[str, Any]] | None = None
        self._groups_mtime_ns: int = -1

    def ingest(self, payload: dict[str, Any]) -> dict[str, Any]:
        """Validates, sanitizes, fingerprints server-side, persists and indexes one report."""
        if not isinstance(payload, dict) or not payload:
            raise AaaError("bad_report", "Report body must be a non-empty JSON object.")
        raw_kind = payload.get("kind")
        if raw_kind not in ("crash", "error"):
            raise AaaError("bad_report", "Report must include 'kind' set to 'crash' or 'error'.")
        filtered = {k: v for k, v in payload.items() if isinstance(k, str) and k in ALLOWED_REPORT_KEYS}
        clean = scrub_payload(filtered)
        assert isinstance(clean, dict)
        has_content = any(
            bool(clean.get(field)) for field in ("backtrace", "errors", "log_tail", "scene", "breadcrumbs")
        )
        if not has_content:
            raise AaaError("bad_report", "Report must include backtrace, errors, log_tail, scene or breadcrumbs.")

        raw_ver = str(clean.get("version", "0.0.0")).strip()
        version = raw_ver if SAFE_VERSION_RE.match(raw_ver) else "unknown"
        raw_bid = str(clean.get("build_id", "")).strip()
        build_id = raw_bid if SAFE_BUILD_ID_RE.match(raw_bid) else ""
        scene = str(clean.get("scene", ""))[:256]
        clean["kind"] = raw_kind
        clean["version"] = version
        clean["build_id"] = build_id
        clean["scene"] = scene
        if "log_tail" in clean:
            clean["log_tail"] = str(clean["log_tail"])[-MAX_LOG_TAIL_CHARS:]
        if "backtrace" in clean:
            clean["backtrace"] = str(clean["backtrace"])[:MAX_BACKTRACE_CHARS]

        fp = compute_fingerprint(clean)
        now_utc = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        report_id = f"{time.strftime('%Y%m%d-%H%M%S', time.gmtime())}-{uuid.uuid4().hex[:12]}"
        clean["fingerprint"] = fp
        clean["report_id"] = report_id
        clean["received_utc"] = now_utc

        with self._lock:
            groups = self._load_groups_unlocked()
            total_now = sum(int(g.get("count", 0)) for g in groups.values())
            if total_now >= self.max_reports:
                raise AaaError("store_full", f"Report store reached maximum capacity ({self.max_reports}).")
            if fp not in groups and len(groups) >= self.max_groups:
                raise AaaError("store_full", f"Report store reached maximum group limit ({self.max_groups}).")

            self.reports_dir.mkdir(parents=True, exist_ok=True)
            report_path = (self.reports_dir / f"{report_id}.json").resolve()
            if not report_path.is_relative_to(self.reports_dir.resolve()):
                raise AaaError("bad_report_id", "Refused unsafe report path.")
            _atomic_write_json(report_path, clean)

            entry = groups.get(fp)
            if entry is None:
                entry = {
                    "fingerprint": fp,
                    "kind": raw_kind,
                    "count": 0,
                    "counts_by_version": {},
                    "first_seen_utc": now_utc,
                    "last_seen_utc": now_utc,
                    "latest_report_id": report_id,
                    "scene": scene,
                    "summary": _report_summary(clean),
                }
                groups[fp] = entry
            entry["count"] = int(entry["count"]) + 1
            by_ver: dict[str, int] = dict(entry.get("counts_by_version", {}))
            if version in by_ver or len(by_ver) < MAX_VERSIONS_PER_GROUP:
                by_ver[version] = int(by_ver.get(version, 0)) + 1
            else:
                by_ver["_other"] = int(by_ver.get("_other", 0)) + 1
            entry["counts_by_version"] = by_ver
            entry["last_seen_utc"] = now_utc
            entry["latest_report_id"] = report_id
            if scene:
                entry["scene"] = scene
            _atomic_write_json(self.groups_path, groups)
            self._groups_cache = groups
            self._groups_mtime_ns = self.groups_path.stat().st_mtime_ns
            count = int(entry["count"])
        return {"ok": True, "report_id": report_id, "fingerprint": fp, "count": count}

    def list_groups(self, *, version: str | None = None, kind: str | None = None) -> dict[str, Any]:
        """Lists grouped reports sorted by occurrence count descending, then most recent."""
        with self._lock:
            groups = self._load_groups_unlocked()
            snapshot = [dict(g) for g in groups.values()]
        rows: list[dict[str, Any]] = []
        total = 0
        for group in snapshot:
            if kind and group.get("kind") != kind:
                continue
            by_ver: dict[str, int] = group.get("counts_by_version", {})
            if version is not None:
                v_count = int(by_ver.get(version, 0))
                if v_count == 0:
                    continue
                row = {**group, "version_count": v_count}
                total += v_count
            else:
                row = group
                total += int(group.get("count", 0))
            rows.append(row)
        rows.sort(key=lambda r: (int(r.get("version_count", r["count"])), str(r["last_seen_utc"])), reverse=True)
        return {"ok": True, "store": str(self.root), "total_reports": total, "groups": rows}

    def show(
        self,
        identifier: str,
        *,
        symbols: Path | None = None,
        addr2line_bin: str | None = None,
    ) -> dict[str, Any]:
        """Shows one stored report (by report_id or fingerprint), optionally symbolising its backtrace."""
        if not SAFE_ID_RE.match(identifier):
            raise AaaError("bad_report_id", f"Unsafe or malformed report identifier: {identifier!r}.")
        with self._lock:
            groups = self._load_groups_unlocked()
            group: dict[str, Any] | None = None
            report_id = identifier
            if identifier in groups:
                group = dict(groups[identifier])
                report_id = str(group["latest_report_id"])
            if not SAFE_ID_RE.match(report_id):
                raise AaaError("bad_report_id", f"Unsafe stored report identifier: {report_id!r}.")
            report_path = (self.reports_dir / f"{report_id}.json").resolve()
            if not report_path.is_relative_to(self.reports_dir.resolve()) or not report_path.is_file():
                raise AaaError("no_report", f"No report found for {identifier!r} in {self.root}.")
            report = json.loads(report_path.read_text(encoding="utf-8"))
            if group is None:
                fp = str(report.get("fingerprint", ""))
                if fp in groups:
                    group = dict(groups[fp])
        result: dict[str, Any] = {"ok": True, "report_id": report_id, "group": group, "report": report}
        if symbols is not None:
            result["symbolized"] = symbolize_backtrace(
                str(report.get("backtrace", "")),
                symbols,
                build_id=str(report.get("build_id", "")),
                addr2line_bin=addr2line_bin,
            )
        return result

    def stats(self) -> tuple[int, int]:
        with self._lock:
            groups = self._load_groups_unlocked()
            return sum(int(g.get("count", 0)) for g in groups.values()), len(groups)

    def _load_groups_unlocked(self) -> dict[str, dict[str, Any]]:
        if not self.groups_path.is_file():
            self._groups_cache = {}
            self._groups_mtime_ns = -1
            return self._groups_cache
        mtime_ns = self.groups_path.stat().st_mtime_ns
        if self._groups_cache is not None and mtime_ns == self._groups_mtime_ns:
            return self._groups_cache
        raw = json.loads(self.groups_path.read_text(encoding="utf-8"))
        self._groups_cache = raw if isinstance(raw, dict) else {}
        self._groups_mtime_ns = mtime_ns
        return self._groups_cache


class _RateLimiter:
    """In-memory sliding-window rate limiter keyed by salted hash; evicts expired buckets, never persists peers."""

    def __init__(
        self,
        per_minute: int,
        window_sec: float = 60.0,
        *,
        max_buckets: int = MAX_RATE_BUCKETS,
        global_per_minute: int | None = None,
    ) -> None:
        self.per_minute = max(1, per_minute)
        self.global_per_minute = (
            global_per_minute if global_per_minute is not None else max(self.per_minute * 100, 1000)
        )
        self.window_sec = window_sec
        self.max_buckets = max(2, max_buckets)
        self._salt = secrets.token_bytes(16)
        self._lock = threading.Lock()
        self._buckets: dict[bytes, collections.deque[float]] = {}
        self._global: collections.deque[float] = collections.deque()

    def allow(self, peer_key: str, *, now: float | None = None) -> tuple[bool, int]:
        ts = time.monotonic() if now is None else now
        cutoff = ts - self.window_sec
        key = hashlib.blake2b(peer_key.encode("utf-8"), key=self._salt, digest_size=16).digest()
        with self._lock:
            while self._global and self._global[0] <= cutoff:
                self._global.popleft()
            if len(self._global) >= self.global_per_minute:
                retry = max(1, int(self.window_sec - (ts - self._global[0])))
                return False, retry
            bucket = self._buckets.get(key)
            if bucket is None:
                if len(self._buckets) >= self.max_buckets:
                    self._evict_unlocked(cutoff)
                bucket = collections.deque()
                self._buckets[key] = bucket
            while bucket and bucket[0] <= cutoff:
                bucket.popleft()
            if len(bucket) >= self.per_minute:
                retry = max(1, int(self.window_sec - (ts - bucket[0])))
                return False, retry
            bucket.append(ts)
            self._global.append(ts)
            return True, 0

    def _evict_unlocked(self, cutoff: float) -> None:
        expired = [k for k, q in self._buckets.items() if not q or q[-1] <= cutoff]
        for k in expired:
            del self._buckets[k]
        if len(self._buckets) >= self.max_buckets:
            # All remaining buckets are active; evict the least recently active one without clearing others.
            oldest = min(self._buckets, key=lambda k: self._buckets[k][-1])
            del self._buckets[oldest]


@dataclass
class ServerConfig:
    store: ReportStore
    max_body_bytes: int = DEFAULT_MAX_BODY_BYTES
    rate_limit_per_min: int = DEFAULT_RATE_LIMIT_PER_MIN
    socket_timeout_sec: float = DEFAULT_SOCKET_TIMEOUT_SEC
    max_concurrency: int = DEFAULT_MAX_CONCURRENCY


class ReportServer(http.server.ThreadingHTTPServer):
    """Stdlib HTTP report collector. Suppresses IP logging/tracebacks and bounds concurrency and socket timeouts."""

    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, address: tuple[str, int], config: ServerConfig) -> None:
        self.config = config
        self.limiter = _RateLimiter(config.rate_limit_per_min)
        self._slots = threading.BoundedSemaphore(max(1, config.max_concurrency))
        self._metrics_lock = threading.Lock()
        self.total_requests = 0
        self.paths_seen: list[str] = []
        super().__init__(address, _ReportHandler)

    @property
    def url(self) -> str:
        raw_host, port = self.server_address[:2]
        host = raw_host.decode("ascii") if isinstance(raw_host, (bytes, bytearray)) else str(raw_host)
        return f"http://{host}:{port}"

    def record_request(self, path: str) -> None:
        with self._metrics_lock:
            self.total_requests += 1
            if len(self.paths_seen) < 256:
                self.paths_seen.append(path)

    def handle_error(self, request: Any, client_address: Any) -> None:
        # Never print client_address or request tracebacks to stderr.
        return

    def process_request(self, request: Any, client_address: Any) -> None:
        if not self._slots.acquire(blocking=False):
            with contextlib.suppress(OSError):
                request.sendall(
                    b"HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\n"
                    b"Content-Length: 55\r\nConnection: close\r\n\r\n"
                    b'{"ok":false,"error":{"code":"busy","message":"Busy."}}'
                )
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self._slots.release()
            self.shutdown_request(request)

    def process_request_thread(self, request: Any, client_address: Any) -> None:
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._slots.release()


class _ReportHandler(http.server.BaseHTTPRequestHandler):
    server: ReportServer

    def setup(self) -> None:
        self.request.settimeout(self.server.config.socket_timeout_sec)
        super().setup()

    def log_message(self, format: str, *args: Any) -> None:
        # Never log client IP addresses to stderr.
        return

    def _send_json(self, status: int, body: dict[str, Any], headers: dict[str, str] | None = None) -> None:
        raw = json.dumps(body).encode("utf-8")
        with contextlib.suppress(OSError):
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            if headers:
                for k, v in headers.items():
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

    def _check_path_safe(self) -> bool:
        low = self.path.lower()
        if any(tok in low for tok in PATH_TRICK_TOKENS):
            self._send_json(400, {"ok": False, "error": {"code": "bad_path", "message": "Unsafe URL path."}})
            return False
        return True

    def do_GET(self) -> None:
        self.server.record_request(self.path)
        if not self._check_path_safe():
            return
        if self.path == "/health":
            reports_count, groups_count = self.server.config.store.stats()
            self._send_json(200, {"ok": True, "reports": reports_count, "groups": groups_count})
            return
        self._send_json(404, {"ok": False, "error": {"code": "not_found", "message": "Unknown endpoint."}})

    def do_POST(self) -> None:
        self.server.record_request(self.path)
        if not self._check_path_safe():
            return
        if self.path != "/v1/reports":
            self._send_json(404, {"ok": False, "error": {"code": "not_found", "message": "Unknown endpoint."}})
            return
        peer = str(self.client_address[0]) if self.client_address else "unknown"
        allowed, retry_after = self.server.limiter.allow(peer)
        if not allowed:
            self._send_json(
                429,
                {"ok": False, "error": {"code": "rate_limited", "message": "Too many reports."}},
                headers={"Retry-After": str(retry_after)},
            )
            return
        if self.headers.get("Transfer-Encoding"):
            self._send_json(
                400, {"ok": False, "error": {"code": "bad_request", "message": "Chunked body not allowed."}}
            )
            return
        raw_len = self.headers.get("Content-Length")
        if raw_len is None:
            self._send_json(
                411, {"ok": False, "error": {"code": "length_required", "message": "Content-Length required."}}
            )
            return
        try:
            content_len = int(raw_len)
        except ValueError:
            self._send_json(400, {"ok": False, "error": {"code": "bad_request", "message": "Invalid Content-Length."}})
            return
        max_bytes = self.server.config.max_body_bytes
        if content_len < 0:
            self._send_json(400, {"ok": False, "error": {"code": "bad_request", "message": "Negative Content-Length."}})
            return
        if content_len > max_bytes:
            self._send_json(
                413,
                {"ok": False, "error": {"code": "payload_too_large", "message": f"Body exceeds {max_bytes} B limit."}},
            )
            return
        try:
            body = self.rfile.read(min(content_len, max_bytes + 1))
        except TimeoutError:
            self._send_json(408, {"ok": False, "error": {"code": "timeout", "message": "Request body timed out."}})
            return
        except OSError:
            return
        if len(body) > max_bytes:
            self._send_json(
                413,
                {"ok": False, "error": {"code": "payload_too_large", "message": f"Body exceeds {max_bytes} B limit."}},
            )
            return
        try:
            payload = json.loads(body.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError, RecursionError, ValueError) as exc:
            self._send_json(400, {"ok": False, "error": {"code": "bad_json", "message": f"Invalid JSON: {exc}."}})
            return
        try:
            result = self.server.config.store.ingest(payload)
        except AaaError as exc:
            status = 507 if exc.code == "store_full" else 400
            self._send_json(status, exc.to_dict())
            return
        self._send_json(201, result)


def serve(
    store_dir: Path,
    *,
    host: str = "127.0.0.1",
    port: int = 8765,
    max_body_bytes: int = DEFAULT_MAX_BODY_BYTES,
    rate_limit_per_min: int = DEFAULT_RATE_LIMIT_PER_MIN,
) -> dict[str, Any]:
    """Runs the report collector HTTP server until interrupted and returns its final summary."""
    if not 0 <= port <= 65535:
        raise AaaError("bad_request", f"Port must be 0..65535, got {port}.")
    if max_body_bytes < 256 or rate_limit_per_min < 1:
        raise AaaError("bad_request", "max_body_bytes must be >= 256 and rate_limit_per_min >= 1.")
    store = ReportStore(store_dir)
    server = ReportServer((host, port), ServerConfig(store, max_body_bytes, rate_limit_per_min))
    try:
        server.serve_forever(poll_interval=0.2)
    except (KeyboardInterrupt, SystemExit):
        pass
    finally:
        server.server_close()
    total, groups = store.stats()
    return {"ok": True, "url": server.url, "store": str(store.root), "reports": total, "groups": groups}
