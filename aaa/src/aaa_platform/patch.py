"""Small delta updates and signed add-on content packs (T18).

Builds are patched byte-for-byte using content-defined chunking (4-byte multiplicative hash in NumPy with
16 KiB..128 KiB bounds), coalesced copy spans, optional per-chunk zlib compression, SHA-256 checksums,
and RSA-2048 RSASSA-PKCS1-v1_5 signatures (pure stdlib ASN.1/PEM, directly verifiable by Godot 4's
``Crypto.verify`` with ``HashingContext.HASH_SHA256``).

Applying a patch is crash-safe: every new file is staged and fsynced inside ``.aaa_patch_tx/staged/``,
every replaced or deleted file is backed up inside ``.aaa_patch_tx/backup/``, and ``journal.json`` is
atomically committed before any live file is touched. Power loss before the commit marker leaves the old
build untouched; power loss at or after the commit marker converges to the exact new build on recovery.
"""

from __future__ import annotations

import base64
import errno
import hashlib
import hmac
import json
import math
import os
import re
import secrets
import shutil
import struct
import time
import zipfile
import zlib
from collections import OrderedDict
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np

from aaa_platform.errors import AaaError

# --- format constants -------------------------------------------------------------------------------------------

PATCH_MAGIC = b"AAAP"
PATCH_FORMAT_VERSION = 1
PACK_MANIFEST_VERSION = 1
SIGN_ALGORITHM = "rsa-sha256-pkcs1v15"

CODEC_RAW = 0
CODEC_ZLIB = 1

TX_DIR_NAME = ".aaa_patch_tx"
JOURNAL_NAME = "journal.json"

MAX_MANIFEST_BYTES = 64 * 1024 * 1024  # 64 MiB safety cap before allocating
MAX_SIGNATURE_BYTES = 4096
MAX_PACK_MANIFEST_BYTES = 256 * 1024
MAX_PACK_ENTRIES = 100_000
MAX_PATH_BYTES = 1024
ZIP_MAX_PATH_BYTES = 255  # Godot ZipArchive::try_open_pack uses char filename_inzip[256]
MAX_OPEN_OLD_FILES = 32  # Bounded LRU handle cache during delta reconstruction

# Godot PCK binary format constants (matches core/io/file_access_pack.h).
PCK_MAGIC = 0x43504447  # "GDPC"
PCK_V2 = 2
PCK_V3 = 3
PCK_V4 = 4
PCK_FLAG_DIR_ENCRYPTED = 1 << 0
PCK_FLAG_REL_FILEBASE = 1 << 1
PCK_FLAG_SPARSE_BUNDLE = 1 << 2
PCK_FILE_REMOVAL = 1 << 1
PCK_FILE_DELTA = 1 << 2
PCK_ALIGNMENT = 32

# Content-defined chunking parameters: 4-byte Knuth multiplicative hash with non-zero top-16 target so
# runs of zero bytes never trigger false cuts and both binary and ASCII inputs resync within ~80 KiB.
CDC_MIN_CHUNK = 16 * 1024
CDC_MAX_CHUNK = 128 * 1024
CDC_WINDOW = 8 * 1024 * 1024
CDC_MULT = np.uint32(2654435761)
CDC_MASK = np.uint32(0xFFFF0000)
CDC_TARGET = np.uint32(0x5A5A0000)
IO_BLOCK = 1024 * 1024

# RFC 8017 Section 9.2 DigestInfo prefix for SHA-256.
_SHA256_DIGEST_INFO_PREFIX = bytes.fromhex("3031300d060960864801650304020105000420")
# OID 1.2.840.113549.1.1.1 (rsaEncryption) + NULL, wrapped in AlgorithmIdentifier SEQUENCE.
_RSA_ALG_ID_DER = bytes.fromhex("300d06092a864886f70d0101010500")
_SAFE_PACK_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$")
_SMALL_PRIMES = (
    3,
    5,
    7,
    11,
    13,
    17,
    19,
    23,
    29,
    31,
    37,
    41,
    43,
    47,
    53,
    59,
    61,
    67,
    71,
    73,
    79,
    83,
    89,
    97,
    101,
    103,
    107,
    109,
    113,
    127,
    131,
    137,
    139,
    149,
    151,
    157,
    163,
    167,
    173,
    179,
    181,
    191,
    193,
    197,
    199,
    211,
    223,
    227,
    229,
    233,
    239,
    241,
    251,
    257,
    263,
    269,
    271,
    277,
    281,
    283,
    293,
    307,
    311,
    313,
    317,
    331,
    337,
    347,
    349,
    353,
    359,
    367,
    373,
    379,
    383,
    389,
    397,
    401,
    409,
    419,
    421,
    431,
    433,
    439,
    443,
    449,
    457,
    461,
    463,
    467,
    479,
    487,
    491,
    499,
)


# --- pure-stdlib RSA-2048 RSASSA-PKCS1-v1_5 + PEM/DER -----------------------------------------------------------


@dataclass(frozen=True)
class RsaPublicKey:
    n: int
    e: int

    @property
    def byte_length(self) -> int:
        return (self.n.bit_length() + 7) // 8


@dataclass(frozen=True)
class RsaPrivateKey:
    n: int
    e: int
    d: int
    p: int
    q: int
    dp: int
    dq: int
    qinv: int

    @property
    def public(self) -> RsaPublicKey:
        return RsaPublicKey(self.n, self.e)

    @property
    def byte_length(self) -> int:
        return (self.n.bit_length() + 7) // 8


class _SeededDrbg:
    """Deterministic SHA-256 counter DRBG used only when a caller passes an explicit test seed."""

    def __init__(self, seed: int) -> None:
        self._key = hashlib.sha256(f"aaa-rsa-seed:{seed}".encode()).digest()
        self._counter = 0

    def randbytes(self, n: int) -> bytes:
        out = bytearray()
        while len(out) < n:
            self._counter += 1
            out.extend(hashlib.sha256(self._key + self._counter.to_bytes(8, "big")).digest())
        return bytes(out[:n])

    def randbits(self, bits: int) -> int:
        nbytes = (bits + 7) // 8
        val = int.from_bytes(self.randbytes(nbytes), "big")
        excess = nbytes * 8 - bits
        return val >> excess if excess else val


def _is_probable_prime(n: int, randbits: Callable[[int], int], rounds: int = 40) -> bool:
    if n < 2:
        return False
    for p in _SMALL_PRIMES:
        if n == p:
            return True
        if n % p == 0:
            return False
    d = n - 1
    r = 0
    while (d & 1) == 0:
        d >>= 1
        r += 1
    bits = n.bit_length()
    for _ in range(rounds):
        while True:
            a = randbits(bits)
            if 2 <= a <= n - 2:
                break
        x = pow(a, d, n)
        if x in (1, n - 1):
            continue
        for _ in range(r - 1):
            x = pow(x, 2, n)
            if x == n - 1:
                break
        else:
            return False
    return True


def _random_prime(bits: int, randbits: Callable[[int], int]) -> int:
    top_mask = (1 << (bits - 1)) | (1 << (bits - 2)) | 1
    while True:
        cand = randbits(bits) | top_mask
        if _is_probable_prime(cand, randbits):
            return cand


def _der_len(n: int) -> bytes:
    if n < 0x80:
        return bytes([n])
    raw = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(raw)]) + raw


def _der_tlv(tag: int, body: bytes) -> bytes:
    return bytes([tag]) + _der_len(len(body)) + body


def _der_int(val: int) -> bytes:
    if val < 0:
        raise AaaError("bad_key", "RSA ASN.1 integer must be non-negative.")
    raw = b"\x00" if val == 0 else val.to_bytes((val.bit_length() + 7) // 8, "big")
    if raw[0] & 0x80:
        raw = b"\x00" + raw
    return _der_tlv(0x02, raw)


def _der_read(data: bytes, pos: int) -> tuple[int, bytes, int]:
    if pos >= len(data):
        raise AaaError("bad_key", "Truncated DER structure.")
    tag = data[pos]
    pos += 1
    if pos >= len(data):
        raise AaaError("bad_key", "Truncated DER length.")
    first = data[pos]
    pos += 1
    if first < 0x80:
        length = first
    else:
        nlen = first & 0x7F
        if nlen == 0 or pos + nlen > len(data):
            raise AaaError("bad_key", "Invalid DER length encoding.")
        length = int.from_bytes(data[pos : pos + nlen], "big")
        pos += nlen
    if pos + length > len(data):
        raise AaaError("bad_key", "DER element exceeds buffer.")
    return tag, data[pos : pos + length], pos + length


def _der_parse_ints(seq_body: bytes, expected: int) -> list[int]:
    pos = 0
    out: list[int] = []
    while pos < len(seq_body):
        tag, body, pos = _der_read(seq_body, pos)
        if tag != 0x02 or not body:
            raise AaaError("bad_key", "Expected DER INTEGER in RSA key.")
        out.append(int.from_bytes(body, "big"))
    if len(out) != expected:
        raise AaaError("bad_key", f"Expected {expected} integers in RSA key, got {len(out)}.")
    return out


def _pem_encode(label: str, der: bytes) -> str:
    b64 = base64.b64encode(der).decode("ascii")
    lines = [b64[i : i + 64] for i in range(0, len(b64), 64)]
    return f"-----BEGIN {label}-----\n" + "\n".join(lines) + f"\n-----END {label}-----\n"


def _pem_decode(pem: str) -> tuple[str, bytes]:
    lines = [line.strip() for line in pem.strip().splitlines() if line.strip()]
    if len(lines) < 3 or not lines[0].startswith("-----BEGIN ") or not lines[-1].startswith("-----END "):
        raise AaaError("bad_key", "Invalid PEM block.")
    label = lines[0].removeprefix("-----BEGIN ").removesuffix("-----")
    if lines[-1] != f"-----END {label}-----":
        raise AaaError("bad_key", "Mismatched PEM header and footer.")
    try:
        der = base64.b64decode("".join(lines[1:-1]), validate=True)
    except Exception as exc:
        raise AaaError("bad_key", f"Invalid base64 in PEM key: {exc}") from None
    return label, der


def public_key_der(key: RsaPublicKey) -> bytes:
    """Encodes an RSA public key as SubjectPublicKeyInfo DER (RFC 5280)."""
    rsa_pub = _der_tlv(0x30, _der_int(key.n) + _der_int(key.e))
    bit_str = _der_tlv(0x03, b"\x00" + rsa_pub)
    return _der_tlv(0x30, _RSA_ALG_ID_DER + bit_str)


def public_key_id(key: RsaPublicKey) -> str:
    """Short stable identifier (first 16 hex chars of SHA-256 of SPKI DER)."""
    return hashlib.sha256(public_key_der(key)).hexdigest()[:16]


def generate_keypair(bits: int = 2048, *, seed: int | None = None) -> tuple[str, str]:
    """Generates an RSA keypair and returns ``(private_pem, public_pem)`` compatible with Godot ``CryptoKey``.

    Uses ``secrets.randbits`` by default; ``seed`` is for reproducible tests only.
    """
    if bits < 1024 or bits % 256 != 0:
        raise AaaError("bad_key", "RSA key size must be at least 1024 bits and a multiple of 256.")
    randbits: Callable[[int], int] = secrets.randbits if seed is None else _SeededDrbg(seed).randbits
    e = 65537
    half = bits // 2
    while True:
        p = _random_prime(half, randbits)
        q = _random_prime(bits - half, randbits)
        if p == q:
            continue
        if p < q:
            p, q = q, p
        n = p * q
        if n.bit_length() != bits:
            continue
        phi = (p - 1) * (q - 1)
        if math.gcd(e, phi) != 1:
            continue
        d = pow(e, -1, phi)
        dp = d % (p - 1)
        dq = d % (q - 1)
        qinv = pow(q, -1, p)
        break
    priv_der = _der_tlv(
        0x30,
        _der_int(0)
        + _der_int(n)
        + _der_int(e)
        + _der_int(d)
        + _der_int(p)
        + _der_int(q)
        + _der_int(dp)
        + _der_int(dq)
        + _der_int(qinv),
    )
    pub_der = public_key_der(RsaPublicKey(n, e))
    return _pem_encode("RSA PRIVATE KEY", priv_der), _pem_encode("PUBLIC KEY", pub_der)


def load_private_key(pem: str) -> RsaPrivateKey:
    """Loads an RSA private key from PKCS#1 (``RSA PRIVATE KEY``) or PKCS#8 (``PRIVATE KEY``) PEM."""
    label, der = _pem_decode(pem)
    tag, seq, end = _der_read(der, 0)
    if tag != 0x30 or end != len(der):
        raise AaaError("bad_key", "Expected top-level DER SEQUENCE in private key.")
    if label == "PRIVATE KEY":
        # PKCS#8: SEQUENCE { version INTEGER(0), alg AlgorithmIdentifier, privateKey OCTET STRING }
        t0, _v0, p = _der_read(seq, 0)
        t1, _alg, p = _der_read(seq, p)
        t2, inner_der, p = _der_read(seq, p)
        if t0 != 0x02 or t1 != 0x30 or t2 != 0x04 or p != len(seq):
            raise AaaError("bad_key", "Malformed PKCS#8 private key.")
        tag, seq, end = _der_read(inner_der, 0)
        if tag != 0x30 or end != len(inner_der):
            raise AaaError("bad_key", "Malformed inner RSAPrivateKey.")
    elif label != "RSA PRIVATE KEY":
        raise AaaError("bad_key", f"Unsupported private key PEM label {label!r}.")
    ver, n, e, d, p_val, q_val, dp, dq, qinv = _der_parse_ints(seq, 9)
    if ver != 0 or n.bit_length() < 1024 or e < 3 or p_val * q_val != n:
        raise AaaError("bad_key", "Invalid RSA private key parameters.")
    return RsaPrivateKey(n=n, e=e, d=d, p=p_val, q=q_val, dp=dp, dq=dq, qinv=qinv)


def load_public_key(pem: str) -> RsaPublicKey:
    """Loads an RSA public key from SPKI (``PUBLIC KEY``) or PKCS#1 (``RSA PUBLIC KEY``) PEM."""
    label, der = _pem_decode(pem)
    tag, seq, end = _der_read(der, 0)
    if tag != 0x30 or end != len(der):
        raise AaaError("bad_key", "Expected top-level DER SEQUENCE in public key.")
    if label == "PUBLIC KEY":
        t0, alg_body, p = _der_read(seq, 0)
        t1, bits_body, p = _der_read(seq, p)
        if t0 != 0x30 or t1 != 0x03 or p != len(seq) or not bits_body or bits_body[0] != 0:
            raise AaaError("bad_key", "Malformed SubjectPublicKeyInfo public key.")
        if _der_tlv(0x30, alg_body) != _RSA_ALG_ID_DER:
            raise AaaError("bad_key", "Public key is not an RSA key.")
        tag, seq, end = _der_read(bits_body[1:], 0)
        if tag != 0x30 or end != len(bits_body) - 1:
            raise AaaError("bad_key", "Malformed RSAPublicKey inside SPKI.")
    elif label != "RSA PUBLIC KEY":
        raise AaaError("bad_key", f"Unsupported public key PEM label {label!r}.")
    n, e = _der_parse_ints(seq, 2)
    if n.bit_length() < 1024 or e < 3 or (e & 1) == 0:
        raise AaaError("bad_key", "Invalid RSA public key parameters.")
    return RsaPublicKey(n=n, e=e)


def _emsa_pkcs1_v15_sha256(digest: bytes, k: int) -> bytes:
    if len(digest) != 32:
        raise AaaError("bad_signature", "Expected 32-byte SHA-256 digest.")
    t = _SHA256_DIGEST_INFO_PREFIX + digest
    ps_len = k - len(t) - 3
    if ps_len < 8:
        raise AaaError("bad_key", "RSA modulus too small for SHA-256 PKCS#1 v1.5.")
    return b"\x00\x01" + (b"\xff" * ps_len) + b"\x00" + t


def sign_digest(digest: bytes, key: RsaPrivateKey) -> bytes:
    """Signs a 32-byte SHA-256 digest using RSASSA-PKCS1-v1_5 (CRT-accelerated, deterministic)."""
    k = key.byte_length
    em = int.from_bytes(_emsa_pkcs1_v15_sha256(digest, k), "big")
    m1 = pow(em, key.dp, key.p)
    m2 = pow(em, key.dq, key.q)
    h = (key.qinv * (m1 - m2)) % key.p
    s = m2 + h * key.q
    return s.to_bytes(k, "big")


def verify_digest(digest: bytes, signature: bytes, key: RsaPublicKey) -> bool:
    """Verifies an RSASSA-PKCS1-v1_5 signature over a 32-byte SHA-256 digest."""
    k = key.byte_length
    if len(digest) != 32 or len(signature) != k:
        return False
    s = int.from_bytes(signature, "big")
    if s >= key.n:
        return False
    em = pow(s, key.e, key.n).to_bytes(k, "big")
    expected = _emsa_pkcs1_v15_sha256(digest, k)
    return hmac.compare_digest(em, expected)


# --- path & I/O safety helpers ----------------------------------------------------------------------------------


def _strict_json_loads(raw: bytes | str) -> Any:
    def _reject_constant(token: str) -> Any:
        raise AaaError("bad_patch", f"Invalid JSON numeric constant {token!r} (NaN/Infinity refused).")

    try:
        return json.loads(raw, parse_constant=_reject_constant)
    except AaaError:
        raise
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise AaaError("bad_patch", f"Invalid JSON: {exc}") from None


def _validate_relpath(relpath: str) -> str:
    """Ensures a manifest-relative POSIX path cannot escape the build root or touch reserved tx files."""
    if not isinstance(relpath, str) or not relpath or len(relpath.encode("utf-8")) > MAX_PATH_BYTES:
        raise AaaError("bad_path", f"Invalid manifest file path {relpath!r}.")
    if "\x00" in relpath or "\\" in relpath or relpath.startswith("/") or ":" in relpath:
        raise AaaError("bad_path", f"Unsafe manifest file path {relpath!r}.")
    parts = relpath.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise AaaError("bad_path", f"Path traversal or empty segment in {relpath!r}.")
    if parts[0] == TX_DIR_NAME:
        raise AaaError("bad_path", f"Manifest may not touch reserved directory {TX_DIR_NAME!r}.")
    return relpath


def _fsync_file(path: Path) -> None:
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _fsync_dir(path: Path) -> None:
    if os.name == "nt":
        return
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(fd)
    except OSError as exc:
        # Some filesystems reject directory sync. Never treat a failed write as an unsupported operation.
        if exc.errno not in (errno.EINVAL, errno.ENOTSUP, errno.EOPNOTSUPP):
            raise
    finally:
        os.close(fd)


def _write_atomic(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    with tmp.open("wb") as fh:
        fh.write(data)
        fh.flush()
        os.fsync(fh.fileno())
    tmp.replace(path)
    _fsync_dir(path.parent)


def _link_or_copy(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists():
        dst.unlink()
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)
        _fsync_file(dst)


def _sha256_file(path: Path) -> tuple[str, int]:
    h = hashlib.sha256()
    total = 0
    with path.open("rb") as fh:
        while True:
            block = fh.read(IO_BLOCK)
            if not block:
                break
            h.update(block)
            total += len(block)
    return h.hexdigest(), total


def _build_digest(records: list[dict[str, Any]]) -> str:
    h = hashlib.sha256()
    for rec in records:
        exe = "1" if rec.get("executable") else "0"
        h.update(f"{rec['path']}\0{rec['size']}\0{rec['sha256']}\0{exe}\n".encode())
    return h.hexdigest()


def _fail_scan(error: OSError) -> None:
    # Never mistake a failed directory read for an empty part of a release.
    raise error


def hash_build(build_dir: Path) -> tuple[str, list[dict[str, Any]]]:
    """Walks a build directory deterministically (ignoring ``.aaa_patch_tx/``) and hashes every file."""
    root = build_dir.resolve()
    if not root.is_dir():
        raise AaaError("bad_path", f"Build directory does not exist: {build_dir}")
    records: list[dict[str, Any]] = []
    for dirpath, dirnames, filenames in os.walk(root, onerror=_fail_scan):
        cur = Path(dirpath)
        if cur == root and TX_DIR_NAME in dirnames:
            dirnames.remove(TX_DIR_NAME)
        dirnames.sort()
        filenames.sort()
        for name in filenames:
            full = cur / name
            if full.is_symlink():
                raise AaaError("bad_path", f"Symlinks are not permitted inside patched builds: {full}")
            rel = full.relative_to(root).as_posix()
            _validate_relpath(rel)
            sha, size = _sha256_file(full)
            executable = bool(full.stat().st_mode & 0o111) if os.name != "nt" else False
            records.append({"path": rel, "size": size, "sha256": sha, "executable": executable})
    records.sort(key=lambda r: str(r["path"]))
    return _build_digest(records), records


# --- content-defined chunking (CDC) -----------------------------------------------------------------------------


def _find_cdc_marks(data: memoryview) -> list[int]:
    n = len(data)
    if n < 4:
        return []
    hits: list[np.ndarray] = []
    with np.errstate(over="ignore"):
        for rem in range(4):
            count = (n - rem) // 4
            if count <= 0:
                continue
            words = np.frombuffer(data, dtype="<u4", count=count, offset=rem)
            matched = np.flatnonzero(((words * CDC_MULT) & CDC_MASK) == CDC_TARGET)
            if matched.size:
                hits.append(matched * 4 + rem + 4)
    if not hits:
        return []
    merged = np.concatenate(hits)
    merged.sort()
    return [int(x) for x in merged.tolist()]


def _iter_cdc_chunks(path: Path, start: int = 0, end: int | None = None) -> Iterator[tuple[int, bytes]]:
    """Streams deterministic content-defined chunks ``(file_offset, chunk_bytes)`` over ``[start, end)``."""
    file_size = path.stat().st_size
    limit = file_size if end is None else min(end, file_size)
    if start >= limit:
        return
    with path.open("rb") as fh:
        fh.seek(start)
        remaining_file = limit - start
        buf = b""
        base_offset = start
        while remaining_file > 0 or buf:
            if remaining_file > 0 and len(buf) < CDC_MAX_CHUNK + 4:
                to_read = min(CDC_WINDOW, remaining_file)
                buf += fh.read(to_read)
                remaining_file -= to_read
            at_eof = remaining_file == 0
            marks = _find_cdc_marks(memoryview(buf))
            pos = 0
            m_idx = 0
            n = len(buf)
            while (at_eof and pos < n) or (not at_eof and n - pos >= CDC_MAX_CHUNK + 4):
                rem = n - pos
                if rem <= CDC_MIN_CHUNK:
                    yield base_offset + pos, buf[pos:]
                    pos = n
                    break
                lo = pos + CDC_MIN_CHUNK
                hi = min(pos + CDC_MAX_CHUNK, n)
                while m_idx < len(marks) and marks[m_idx] < lo:
                    m_idx += 1
                if m_idx < len(marks) and marks[m_idx] <= hi:
                    cut = marks[m_idx]
                    m_idx += 1
                else:
                    cut = hi
                yield base_offset + pos, buf[pos:cut]
                pos = cut
            buf = buf[pos:]
            base_offset += pos


def _common_prefix_suffix(old_path: Path, new_path: Path, old_size: int, new_size: int) -> tuple[int, int]:
    """Returns ``(prefix_bytes, suffix_bytes)`` identical at the start and end of two files."""
    max_common = min(old_size, new_size)
    prefix = 0
    with old_path.open("rb") as fa, new_path.open("rb") as fb:
        while prefix < max_common:
            step = min(IO_BLOCK, max_common - prefix)
            ba, bb = fa.read(step), fb.read(step)
            if ba == bb:
                prefix += len(ba)
                continue
            arr_a = np.frombuffer(ba, dtype=np.uint8)
            arr_b = np.frombuffer(bb, dtype=np.uint8)
            diff = np.flatnonzero(arr_a != arr_b)
            prefix += int(diff[0])
            break
        max_suffix = max_common - prefix
        suffix = 0
        while suffix < max_suffix:
            step = min(IO_BLOCK, max_suffix - suffix)
            fa.seek(old_size - suffix - step)
            fb.seek(new_size - suffix - step)
            ba, bb = fa.read(step), fb.read(step)
            if ba == bb:
                suffix += len(ba)
                continue
            arr_a = np.frombuffer(ba, dtype=np.uint8)
            arr_b = np.frombuffer(bb, dtype=np.uint8)
            diff = np.flatnonzero(arr_a != arr_b)
            suffix += len(ba) - 1 - int(diff[-1])
            break
    return prefix, suffix


def _append_copy_step(steps: list[list[Any]], old_idx: int, old_offset: int, length: int) -> None:
    if length <= 0:
        return
    if steps and steps[-1][0] == "c" and steps[-1][1] == old_idx and steps[-1][2] + steps[-1][3] == old_offset:
        steps[-1][3] += length
    else:
        steps.append(["c", old_idx, old_offset, length])


# --- patch make / check / apply / recover -----------------------------------------------------------------------


def make_patch(
    old_dir: Path,
    new_dir: Path,
    out_patch: Path,
    *,
    private_key_pem: str,
    from_version: str = "1.0.0",
    to_version: str = "1.0.1",
) -> dict[str, Any]:
    """Creates a signed, checksummed binary delta patch from ``old_dir`` to ``new_dir``."""
    t0 = time.perf_counter()
    if not from_version or not to_version:
        raise AaaError("bad_patch", "from_version and to_version must be non-empty.")
    priv_key = load_private_key(private_key_pem)
    old_root = old_dir.resolve()
    new_root = new_dir.resolve()
    old_build_sha, old_records = hash_build(old_root)
    new_build_sha, new_records = hash_build(new_root)

    old_by_path: dict[str, tuple[int, dict[str, Any]]] = {
        str(rec["path"]): (idx, rec) for idx, rec in enumerate(old_records)
    }
    old_by_sha: dict[str, str] = {}
    for rec in old_records:
        old_by_sha.setdefault(str(rec["sha256"]), str(rec["path"]))

    new_paths = {str(rec["path"]) for rec in new_records}
    delete_files = sorted(str(rec["path"]) for rec in old_records if str(rec["path"]) not in new_paths)

    # Identify which old files participate in delta chunking (modified or deleted files).
    chunk_index: dict[bytes, tuple[int, int, int]] = {}
    indexed_old: set[int] = set()

    def _index_old_file(old_idx: int, start: int = 0, end: int | None = None) -> None:
        if old_idx in indexed_old and start == 0 and end is None:
            return
        old_path = old_root / str(old_records[old_idx]["path"])
        for off, chunk in _iter_cdc_chunks(old_path, start, end):
            digest = hashlib.sha256(chunk).digest()
            chunk_index.setdefault(digest, (old_idx, off, len(chunk)))
        if start == 0 and end is None:
            indexed_old.add(old_idx)

    # Deleted old files are indexed once so content moved across files deduplicates.
    deleted_indices = [old_by_path[p][0] for p in delete_files]

    chunks_meta: list[dict[str, Any]] = []
    chunk_dedup: dict[bytes, int] = {}
    payload_hash = hashlib.sha256()
    payload_offset = 0

    out_patch = out_patch.resolve()
    out_patch.parent.mkdir(parents=True, exist_ok=True)
    payload_tmp = out_patch.with_name(f".{out_patch.name}.payload.{os.getpid()}")

    ops: list[dict[str, Any]] = []
    counts = {"kept": 0, "copied": 0, "delta": 0, "added": 0, "deleted": len(delete_files)}

    try:
        with payload_tmp.open("wb") as payload_fh:

            def _store_chunk(raw: bytes, digest: bytes) -> int:
                nonlocal payload_offset
                existing = chunk_dedup.get(digest)
                if existing is not None:
                    return existing
                comp = zlib.compress(raw, level=6)
                if len(comp) < len(raw):
                    codec = CODEC_ZLIB
                    stored = comp
                else:
                    codec = CODEC_RAW
                    stored = raw
                idx = len(chunks_meta)
                payload_fh.write(stored)
                payload_hash.update(stored)
                chunks_meta.append(
                    {
                        "offset": payload_offset,
                        "comp_size": len(stored),
                        "raw_size": len(raw),
                        "codec": codec,
                        "sha256": digest.hex(),
                    }
                )
                payload_offset += len(stored)
                chunk_dedup[digest] = idx
                return idx

            deleted_indexed = False
            for rec in new_records:
                rel = str(rec["path"])
                new_size = int(rec["size"])
                new_sha = str(rec["sha256"])
                new_exe = bool(rec["executable"])
                old_hit = old_by_path.get(rel)

                if old_hit is not None and old_hit[1]["sha256"] == new_sha and old_hit[1]["executable"] == new_exe:
                    ops.append(
                        {"kind": "keep", "path": rel, "size": new_size, "sha256": new_sha, "executable": new_exe}
                    )
                    counts["kept"] += 1
                    continue

                if new_sha in old_by_sha:
                    ops.append(
                        {
                            "kind": "copy_file",
                            "path": rel,
                            "from_path": old_by_sha[new_sha],
                            "size": new_size,
                            "sha256": new_sha,
                            "executable": new_exe,
                        }
                    )
                    counts["copied"] += 1
                    continue

                if not deleted_indexed and deleted_indices:
                    for del_idx in deleted_indices:
                        _index_old_file(del_idx)
                    deleted_indexed = True

                new_file = new_root / rel
                steps: list[list[Any]] = []

                if old_hit is not None:
                    old_idx, old_rec = old_hit
                    old_file = old_root / rel
                    old_size = int(old_rec["size"])
                    prefix, suffix = _common_prefix_suffix(old_file, new_file, old_size, new_size)
                    _append_copy_step(steps, old_idx, 0, prefix)

                    old_mid_end = old_size - suffix
                    new_mid_end = new_size - suffix
                    if new_mid_end > prefix:
                        if old_mid_end > prefix:
                            # Index the changed middle region of old_file (plus a small overlap for CDC resync).
                            idx_start = max(0, prefix - CDC_MAX_CHUNK)
                            idx_end = min(old_size, old_mid_end + CDC_MAX_CHUNK)
                            _index_old_file(old_idx, idx_start, idx_end)
                        for _off, chunk in _iter_cdc_chunks(new_file, prefix, new_mid_end):
                            digest = hashlib.sha256(chunk).digest()
                            found = chunk_index.get(digest)
                            if found is not None:
                                _append_copy_step(steps, found[0], found[1], found[2])
                            else:
                                c_idx = _store_chunk(chunk, digest)
                                steps.append(["d", c_idx, len(chunk)])
                    _append_copy_step(steps, old_idx, old_size - suffix, suffix)
                    counts["delta"] += 1
                else:
                    for _off, chunk in _iter_cdc_chunks(new_file, 0, new_size):
                        digest = hashlib.sha256(chunk).digest()
                        found = chunk_index.get(digest)
                        if found is not None:
                            _append_copy_step(steps, found[0], found[1], found[2])
                        else:
                            c_idx = _store_chunk(chunk, digest)
                            steps.append(["d", c_idx, len(chunk)])
                    counts["added"] += 1

                ops.append(
                    {
                        "kind": "delta",
                        "path": rel,
                        "size": new_size,
                        "sha256": new_sha,
                        "executable": new_exe,
                        "steps": steps,
                    }
                )

        manifest: dict[str, Any] = {
            "algorithm": SIGN_ALGORITHM,
            "chunks": chunks_meta,
            "delete_files": delete_files,
            "format_version": PATCH_FORMAT_VERSION,
            "from_version": from_version,
            "key_id": public_key_id(priv_key.public),
            "new_build_sha256": new_build_sha,
            "old_build_sha256": old_build_sha,
            "old_files": old_records,
            "ops": ops,
            "payload_sha256": payload_hash.hexdigest(),
            "payload_size": payload_offset,
            "to_version": to_version,
        }
        manifest_bytes = json.dumps(manifest, sort_keys=True, separators=(",", ":")).encode("utf-8")
        if len(manifest_bytes) > MAX_MANIFEST_BYTES:
            raise AaaError("bad_patch", "Patch manifest exceeds size limit.")
        signed_prefix = struct.pack("<4sII", PATCH_MAGIC, PATCH_FORMAT_VERSION, len(manifest_bytes)) + manifest_bytes
        signature = sign_digest(hashlib.sha256(signed_prefix).digest(), priv_key)

        final_tmp = out_patch.with_name(f".{out_patch.name}.final.{os.getpid()}")
        patch_hash = hashlib.sha256()
        with final_tmp.open("wb") as out_fh, payload_tmp.open("rb") as pay_fh:
            hdr = struct.pack("<4sIII", PATCH_MAGIC, PATCH_FORMAT_VERSION, len(manifest_bytes), len(signature))
            for part in (hdr, manifest_bytes, signature):
                out_fh.write(part)
                patch_hash.update(part)
            while True:
                blk = pay_fh.read(IO_BLOCK)
                if not blk:
                    break
                out_fh.write(blk)
                patch_hash.update(blk)
            out_fh.flush()
            os.fsync(out_fh.fileno())
        final_tmp.replace(out_patch)
        _fsync_dir(out_patch.parent)
    finally:
        if payload_tmp.exists():
            payload_tmp.unlink()

    elapsed_ms = round((time.perf_counter() - t0) * 1000.0, 2)
    old_total_bytes = sum(int(r["size"]) for r in old_records)
    new_total_bytes = sum(int(r["size"]) for r in new_records)
    patch_bytes = out_patch.stat().st_size
    return {
        "ok": True,
        "patch": str(out_patch),
        "patch_bytes": patch_bytes,
        "patch_sha256": patch_hash.hexdigest(),
        "manifest_bytes": len(manifest_bytes),
        "payload_bytes": payload_offset,
        "chunk_count": len(chunks_meta),
        "old_bytes": old_total_bytes,
        "new_bytes": new_total_bytes,
        "from_version": from_version,
        "to_version": to_version,
        "old_build_sha256": old_build_sha,
        "new_build_sha256": new_build_sha,
        "key_id": public_key_id(priv_key.public),
        "counts": counts,
        "elapsed_ms": elapsed_ms,
    }


def _read_and_verify_patch(patch_path: Path, pub_key: RsaPublicKey) -> tuple[dict[str, Any], int]:
    """Parses and cryptographically verifies a ``.aaapatch`` header, signature, payload hash and all chunks."""
    if not patch_path.is_file():
        raise AaaError("bad_patch", f"Patch file not found: {patch_path}")
    file_size = patch_path.stat().st_size
    if file_size < 16:
        raise AaaError("truncated", "Patch file is smaller than the 16-byte header.")
    with patch_path.open("rb") as fh:
        magic, fmt_ver, manifest_len, sig_len = struct.unpack("<4sIII", fh.read(16))
        if magic != PATCH_MAGIC:
            raise AaaError("bad_patch", f"Invalid patch magic {magic!r}.")
        if fmt_ver != PATCH_FORMAT_VERSION:
            raise AaaError("bad_patch", f"Unsupported patch format version {fmt_ver}.")
        if manifest_len == 0 or manifest_len > MAX_MANIFEST_BYTES:
            raise AaaError("bad_patch", f"Manifest length {manifest_len} out of bounds.")
        if sig_len == 0 or sig_len > MAX_SIGNATURE_BYTES:
            raise AaaError("bad_signature", f"Signature length {sig_len} out of bounds.")
        payload_start = 16 + manifest_len + sig_len
        if payload_start > file_size:
            raise AaaError("truncated", "Patch file truncated inside manifest or signature.")
        manifest_bytes = fh.read(manifest_len)
        signature = fh.read(sig_len)

        signed_prefix = struct.pack("<4sII", magic, fmt_ver, manifest_len) + manifest_bytes
        digest = hashlib.sha256(signed_prefix).digest()
        if not verify_digest(digest, signature, pub_key):
            raise AaaError("bad_signature", "Patch RSA signature verification failed.")

        manifest = _strict_json_loads(manifest_bytes)
        if not isinstance(manifest, dict):
            raise AaaError("bad_patch", "Patch manifest must be a JSON object.")
        _validate_patch_manifest(manifest, file_size - payload_start)

        # Verify whole payload SHA-256 and every chunk's SHA-256 and decompression before touching any build.
        payload_hash = hashlib.sha256()
        chunks: list[dict[str, Any]] = manifest["chunks"]
        actual_payload_len = file_size - payload_start
        expected_offset = 0
        for idx, chunk in enumerate(chunks):
            c_off = _require_nonneg_int(chunk.get("offset"), f"chunks[{idx}].offset")
            c_comp = _require_nonneg_int(chunk.get("comp_size"), f"chunks[{idx}].comp_size")
            c_raw = _require_nonneg_int(chunk.get("raw_size"), f"chunks[{idx}].raw_size")
            c_codec = _require_nonneg_int(chunk.get("codec"), f"chunks[{idx}].codec")
            c_sha = chunk.get("sha256")
            if not isinstance(c_sha, str) or len(c_sha) != 64:
                raise AaaError("bad_patch", f"Invalid chunk {idx} sha256.")
            if c_off != expected_offset:
                raise AaaError("bad_patch", f"Invalid chunk {idx} offset.")
            if c_off + c_comp > actual_payload_len:
                raise AaaError("truncated", f"Patch payload truncated inside chunk {idx}.")
            stored = fh.read(c_comp)
            if len(stored) != c_comp:
                raise AaaError("truncated", f"Patch payload truncated inside chunk {idx}.")
            payload_hash.update(stored)
            if c_codec == CODEC_ZLIB:
                raw = _decompress_bounded(stored, c_raw, idx)
            elif c_codec == CODEC_RAW:
                if len(stored) != c_raw:
                    raise AaaError("bad_checksum", f"Raw chunk {idx} length mismatch.")
                raw = stored
            else:
                raise AaaError("bad_patch", f"Unknown chunk codec {c_codec}.")
            if hashlib.sha256(raw).hexdigest() != c_sha:
                raise AaaError("bad_checksum", f"Chunk {idx} checksum mismatch.")
            expected_offset += c_comp

        if expected_offset != manifest["payload_size"]:
            raise AaaError("truncated", "Patch payload length does not match manifest.")
        if fh.read(1):
            raise AaaError("bad_patch", "Unexpected trailing bytes after patch payload.")
        if not hmac.compare_digest(payload_hash.hexdigest(), str(manifest["payload_sha256"])):
            raise AaaError("bad_checksum", "Patch payload SHA-256 mismatch.")

    return manifest, payload_start


def _require_nonneg_int(val: Any, label: str, code: str = "bad_patch") -> int:
    if not isinstance(val, int) or isinstance(val, bool) or val < 0:
        raise AaaError(code, f"Field {label} must be a non-negative integer.")
    return val


def _decompress_bounded(stored: bytes, expected_len: int, idx: int) -> bytes:
    """Decompresses a zlib chunk without allowing output to exceed ``expected_len`` bytes."""
    decomp = zlib.decompressobj()
    try:
        raw = decomp.decompress(stored, expected_len + 1)
        if decomp.unconsumed_tail or len(raw) > expected_len:
            raise AaaError("bad_checksum", f"Chunk {idx} decompressed size exceeds declared {expected_len} bytes.")
        tail = decomp.flush()
    except zlib.error as exc:
        raise AaaError("bad_checksum", f"Corrupt zlib stream in chunk {idx}: {exc}") from None
    raw += tail
    if not decomp.eof or decomp.unused_data or len(raw) != expected_len:
        raise AaaError("bad_checksum", f"Chunk {idx} zlib stream length or framing mismatch.")
    return raw


def _validate_patch_manifest(manifest: dict[str, Any], actual_payload_len: int) -> None:
    fmt_ver = _require_nonneg_int(manifest.get("format_version"), "format_version")
    if fmt_ver != PATCH_FORMAT_VERSION:
        raise AaaError("bad_patch", "Manifest format_version mismatch.")
    if manifest.get("algorithm") != SIGN_ALGORITHM:
        raise AaaError("bad_patch", f"Unsupported signing algorithm {manifest.get('algorithm')!r}.")
    payload_size = _require_nonneg_int(manifest.get("payload_size"), "payload_size")
    if payload_size != actual_payload_len:
        raise AaaError("truncated", f"Payload size mismatch: expected {payload_size}, got {actual_payload_len}.")

    old_files = manifest.get("old_files")
    ops = manifest.get("ops")
    delete_files = manifest.get("delete_files")
    chunks = manifest.get("chunks")
    if not (
        isinstance(old_files, list)
        and isinstance(ops, list)
        and isinstance(delete_files, list)
        and isinstance(chunks, list)
    ):
        raise AaaError("bad_patch", "Manifest is missing required list fields.")

    old_paths: set[str] = set()
    old_sizes: list[int] = []
    for idx, entry in enumerate(old_files):
        if not isinstance(entry, dict):
            raise AaaError("bad_patch", "Invalid old_files entry.")
        p = _validate_relpath(str(entry.get("path", "")))
        if p in old_paths:
            raise AaaError("bad_patch", f"Duplicate old_files path {p!r}.")
        old_paths.add(p)
        old_sizes.append(_require_nonneg_int(entry.get("size"), f"old_files[{idx}].size"))

    chunk_raw_sizes: list[int] = []
    expected_off = 0
    for idx, chunk in enumerate(chunks):
        if not isinstance(chunk, dict):
            raise AaaError("bad_patch", f"Invalid chunks[{idx}] entry.")
        c_off = _require_nonneg_int(chunk.get("offset"), f"chunks[{idx}].offset")
        c_comp = _require_nonneg_int(chunk.get("comp_size"), f"chunks[{idx}].comp_size")
        c_raw = _require_nonneg_int(chunk.get("raw_size"), f"chunks[{idx}].raw_size")
        c_codec = _require_nonneg_int(chunk.get("codec"), f"chunks[{idx}].codec")
        if c_off != expected_off or c_off + c_comp > payload_size or c_codec not in (CODEC_RAW, CODEC_ZLIB):
            raise AaaError("bad_patch", f"Invalid chunks[{idx}] metadata.")
        expected_off += c_comp
        chunk_raw_sizes.append(c_raw)
    if expected_off != payload_size:
        raise AaaError("truncated", "Chunk sizes do not sum to payload_size.")

    seen_ops: set[str] = set()
    for op in ops:
        if not isinstance(op, dict):
            raise AaaError("bad_patch", "Invalid op entry.")
        p = _validate_relpath(str(op.get("path", "")))
        if p in seen_ops:
            raise AaaError("bad_patch", f"Duplicate op path {p!r}.")
        seen_ops.add(p)
        op_size = _require_nonneg_int(op.get("size"), f"ops[{p!r}].size")
        kind = op.get("kind")
        if kind == "copy_file":
            fp = _validate_relpath(str(op.get("from_path", "")))
            if fp not in old_paths:
                raise AaaError("bad_patch", f"copy_file references unknown old file {fp!r}.")
        elif kind == "delta":
            steps = op.get("steps")
            if not isinstance(steps, list):
                raise AaaError("bad_patch", f"delta op for {p!r} has invalid steps.")
            total_step_bytes = 0
            for step in steps:
                if not isinstance(step, list) or not step:
                    raise AaaError("bad_patch", f"Malformed delta step for {p!r}.")
                if step[0] == "c":
                    if len(step) != 4:
                        raise AaaError("bad_patch", f"Malformed copy step for {p!r}.")
                    o_idx = _require_nonneg_int(step[1], f"ops[{p!r}].copy.idx")
                    o_off = _require_nonneg_int(step[2], f"ops[{p!r}].copy.offset")
                    o_len = _require_nonneg_int(step[3], f"ops[{p!r}].copy.length")
                    if o_idx >= len(old_files) or o_len == 0 or o_off + o_len > old_sizes[o_idx]:
                        raise AaaError("bad_patch", f"Out-of-bounds copy step for {p!r}.")
                    total_step_bytes += o_len
                elif step[0] == "d":
                    if len(step) != 3:
                        raise AaaError("bad_patch", f"Malformed data step for {p!r}.")
                    c_idx = _require_nonneg_int(step[1], f"ops[{p!r}].data.idx")
                    d_len = _require_nonneg_int(step[2], f"ops[{p!r}].data.length")
                    if c_idx >= len(chunks) or d_len == 0 or d_len != chunk_raw_sizes[c_idx]:
                        raise AaaError("bad_patch", f"Out-of-bounds data step for {p!r}.")
                    total_step_bytes += d_len
                else:
                    raise AaaError("bad_patch", f"Unknown step kind {step[0]!r}.")
            if total_step_bytes != op_size:
                raise AaaError("bad_patch", f"Delta steps sum to {total_step_bytes}, expected {op_size} for {p!r}.")
        elif kind != "keep":
            raise AaaError("bad_patch", f"Unknown op kind {kind!r}.")

    seen_deletes: set[str] = set()
    for dpath in delete_files:
        if not isinstance(dpath, str):
            raise AaaError("bad_patch", "delete_files entry must be a string.")
        dp = _validate_relpath(dpath)
        if dp not in old_paths:
            raise AaaError("bad_patch", f"delete_files references unknown old file {dp!r}.")
        if dp in seen_deletes:
            raise AaaError("bad_patch", f"Duplicate delete_files path {dp!r}.")
        seen_deletes.add(dp)


def check_patch(patch_path: Path, *, public_key_pem: str, build_dir: Path | None = None) -> dict[str, Any]:
    """Verifies a patch's signature, manifest and payload; optionally checks compatibility with ``build_dir``."""
    t0 = time.perf_counter()
    pub_key = load_public_key(public_key_pem)
    manifest, _ = _read_and_verify_patch(patch_path.resolve(), pub_key)
    out: dict[str, Any] = {
        "ok": True,
        "patch": str(patch_path.resolve()),
        "from_version": manifest["from_version"],
        "to_version": manifest["to_version"],
        "old_build_sha256": manifest["old_build_sha256"],
        "new_build_sha256": manifest["new_build_sha256"],
        "payload_size": manifest["payload_size"],
        "chunk_count": len(manifest["chunks"]),
        "op_count": len(manifest["ops"]),
        "delete_count": len(manifest["delete_files"]),
        "key_id": manifest["key_id"],
    }
    if build_dir is not None:
        root = build_dir.resolve()
        tx_dir = root / TX_DIR_NAME
        if tx_dir.exists():
            out["build_match"] = "dirty_tx"
            out["ok"] = False
        else:
            cur_sha, _ = hash_build(root)
            out["current_build_sha256"] = cur_sha
            if cur_sha == manifest["old_build_sha256"]:
                out["build_match"] = "old"
            elif cur_sha == manifest["new_build_sha256"]:
                out["build_match"] = "new"
            else:
                out["build_match"] = "mismatch"
                out["ok"] = False
    out["elapsed_ms"] = round((time.perf_counter() - t0) * 1000.0, 2)
    return out


def _prune_empty_parents(path: Path, stop_at: Path) -> None:
    cur = path.parent
    while cur != stop_at and cur.is_relative_to(stop_at):
        try:
            cur.rmdir()
        except FileNotFoundError:
            # A previous try removed this level before it could prune the next.
            cur = cur.parent
            continue
        except OSError:
            break
        _fsync_dir(cur.parent)
        cur = cur.parent


def _set_executable(path: Path, executable: bool) -> None:
    if os.name == "nt":
        return
    mode = path.stat().st_mode
    new_mode = (mode | 0o111) if executable else (mode & ~0o111)
    if new_mode != mode:
        path.chmod(new_mode)


def _atomic_install_from(src: Path, dst: Path, executable: bool, tx_dir: Path) -> None:
    """Atomically places ``src`` at ``dst`` while keeping ``src`` intact (safe across POSIX same-inode links)."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists() and dst.samefile(src):
        _set_executable(dst, executable)
        return
    swap = tx_dir / "installing"
    _link_or_copy(src, swap)
    _set_executable(swap, executable)
    swap.replace(dst)
    _fsync_dir(dst.parent)
    _fsync_dir(tx_dir)


def _fsync_tree_dirs(root_dir: Path) -> None:
    """Fsyncs every directory inside ``root_dir`` (bottom-up) so newly linked/staged entries survive power loss."""

    for dirpath, _dirnames, _filenames in os.walk(root_dir, topdown=False, onerror=_fail_scan):
        _fsync_dir(Path(dirpath))


def _finish_transaction(root: Path, tx_dir: Path, journal: dict[str, Any], state: str) -> str:
    """Keep the only usable backup until the installed tree has passed verification."""
    actual, _ = hash_build(root)
    expected = journal["new_build_sha256" if state == "done" else "old_build_sha256"]
    if actual != expected:
        raise AaaError("tx_dirty", "Installed build hash mismatch. Recovery material retained.")
    if journal["state"] != state:
        journal["state"] = state
        _write_atomic(tx_dir / JOURNAL_NAME, json.dumps(journal, sort_keys=True).encode("utf-8"))
    shutil.rmtree(tx_dir)
    _fsync_dir(root)
    return actual


def _apply_from_journal(
    root: Path,
    tx_dir: Path,
    journal: dict[str, Any],
    fault: Callable[[str], None],
) -> str:
    staged_dir = tx_dir / "staged"
    replace_items: list[dict[str, Any]] = journal["replace"]
    delete_items: list[str] = journal["delete"]
    # Delete obsolete files and prune empty parent dirs BEFORE installing replacements so file<->dir transitions
    # (e.g., regular file `data/foo` -> directory `data/foo/bar.txt` and vice versa) succeed atomically.
    for idx, rel_raw in enumerate(delete_items):
        rel = _validate_relpath(str(rel_raw))
        if idx == 0:
            fault("apply_delete_0")
        target = root / rel
        if target.is_file():
            target.unlink()
            _fsync_dir(target.parent)
        # An interrupted attempt may have already unlinked the child.
        _prune_empty_parents(target, root)
    for idx, item in enumerate(replace_items):
        rel = _validate_relpath(str(item["path"]))
        if idx == 0:
            fault("apply_replace_0")
        elif idx == len(replace_items) // 2:
            fault("apply_replace_mid")
        _atomic_install_from(staged_dir / rel, root / rel, bool(item.get("executable", False)), tx_dir)
    fault("before_cleanup")
    return _finish_transaction(root, tx_dir, journal, "done")


def _rollback_from_journal(root: Path, tx_dir: Path, journal: dict[str, Any]) -> str:
    backup_dir = tx_dir / "backup"
    for item in journal.get("added", []):
        rel = _validate_relpath(str(item))
        target = root / rel
        if target.is_file():
            target.unlink()
            _fsync_dir(target.parent)
        # An interrupted attempt may have already unlinked the child.
        _prune_empty_parents(target, root)
    for item in journal.get("backed_up", []):
        rel = _validate_relpath(str(item["path"]))
        src = backup_dir / rel
        if not src.is_file():
            raise AaaError("tx_dirty", f"Missing backup file {rel!r} during rollback.")
        _atomic_install_from(src, root / rel, bool(item.get("executable", False)), tx_dir)
    return _finish_transaction(root, tx_dir, journal, "rolled_back")


def _read_journal(path: Path) -> dict[str, Any]:
    """Validate the complete operation list before changing any live file."""
    if not path.is_file():
        raise AaaError("tx_dirty", "Missing transaction journal. Recovery material retained.")
    try:
        data = _strict_json_loads(path.read_bytes())
        if not isinstance(data, dict) or data.get("state") not in (
            "staging",
            "backup",
            "committed",
            "done",
            "rolled_back",
        ):
            raise ValueError
        for field in ("old_build_sha256", "new_build_sha256"):
            if not isinstance(data.get(field), str) or not re.fullmatch(r"[0-9a-f]{64}", data[field]):
                raise ValueError
        paths: dict[str, set[str]] = {}
        for field in ("replace", "backed_up", "added", "delete"):
            if not isinstance(data.get(field), list):
                raise ValueError
            paths[field] = set()
            for item in data[field]:
                if field in ("replace", "backed_up"):
                    if not isinstance(item, dict) or not isinstance(item.get("executable"), bool):
                        raise ValueError
                    item = item.get("path")
                rel = _validate_relpath(item)
                if rel in paths[field]:
                    raise ValueError
                paths[field].add(rel)
        if data["state"] in ("committed", "done", "rolled_back") and (
            not paths["added"] <= paths["replace"]
            or paths["delete"] & paths["replace"]
            or paths["backed_up"] != (paths["replace"] - paths["added"]) | paths["delete"]
        ):
            raise ValueError
        return data
    except (AaaError, ValueError, RecursionError) as exc:
        raise AaaError("tx_dirty", "Invalid transaction journal. Recovery material retained.") from exc


def recover_build(
    build_dir: Path,
    *,
    prefer: str = "forward",
    _fault_hook: Callable[[str], None] | None = None,
) -> dict[str, Any]:
    """Recovers a build directory after an interrupted ``apply_patch``.

    Before the journal's ``committed`` state, no live file was touched so recovery simply deletes the
    staging folder (leaving the old version intact). At or after ``committed``, ``prefer="forward"``
    finishes applying all staged files (exact new version) and ``prefer="rollback"`` restores every
    replaced/deleted file from ``backup/`` (exact old version).
    """
    if prefer not in ("forward", "rollback"):
        raise AaaError("bad_patch", "prefer must be 'forward' or 'rollback'.")
    root = build_dir.resolve()
    tx_dir = root / TX_DIR_NAME
    if not tx_dir.exists():
        return {"ok": True, "recovered": False, "action": "clean"}
    journal = _read_journal(tx_dir / JOURNAL_NAME)
    state = journal["state"]
    if state != "committed":
        _finish_transaction(root, tx_dir, journal, state)
        return {"ok": True, "recovered": True, "action": "cleaned_" + state}

    if prefer == "rollback":
        cur_sha = _rollback_from_journal(root, tx_dir, journal)
        return {"ok": True, "recovered": True, "action": "rolled_back", "build_sha256": cur_sha}

    fault = _fault_hook or (lambda _stage: None)
    cur_sha = _apply_from_journal(root, tx_dir, journal, fault)
    return {"ok": True, "recovered": True, "action": "rolled_forward", "build_sha256": cur_sha}


def apply_patch(
    patch_path: Path,
    build_dir: Path,
    *,
    public_key_pem: str,
    dry_run: bool = False,
    _fault_hook: Callable[[str], None] | None = None,
) -> dict[str, Any]:
    """Verifies and atomically applies a signed ``.aaapatch`` to ``build_dir``."""
    t0 = time.perf_counter()
    fault = _fault_hook or (lambda _stage: None)
    pub_key = load_public_key(public_key_pem)
    patch_file = patch_path.resolve()
    root = build_dir.resolve()
    if not root.is_dir():
        raise AaaError("bad_path", f"Build directory does not exist: {build_dir}")

    # Recover any leftover interrupted transaction before evaluating the build.
    if (root / TX_DIR_NAME).exists() and not dry_run:
        recover_build(root)

    manifest, payload_start = _read_and_verify_patch(patch_file, pub_key)
    cur_sha, cur_records = hash_build(root)
    if cur_sha != manifest["old_build_sha256"]:
        raise AaaError(
            "version_mismatch",
            f"Build does not match patch source {manifest['from_version']} "
            f"(expected {manifest['old_build_sha256'][:12]}, found {cur_sha[:12]}).",
            expected_sha256=manifest["old_build_sha256"],
            actual_sha256=cur_sha,
            from_version=manifest["from_version"],
            to_version=manifest["to_version"],
        )

    ops: list[dict[str, Any]] = manifest["ops"]
    delete_files: list[str] = manifest["delete_files"]
    if dry_run:
        return {
            "ok": True,
            "dry_run": True,
            "from_version": manifest["from_version"],
            "to_version": manifest["to_version"],
            "files_to_update": sum(1 for o in ops if o["kind"] != "keep"),
            "files_to_delete": len(delete_files),
            "files_kept": sum(1 for o in ops if o["kind"] == "keep"),
            "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 2),
        }

    tx_dir = root / TX_DIR_NAME
    staged_dir = tx_dir / "staged"
    backup_dir = tx_dir / "backup"
    staged_dir.mkdir(parents=True, exist_ok=True)
    backup_dir.mkdir(parents=True, exist_ok=True)

    journal: dict[str, Any] = {
        "state": "staging",
        "from_version": manifest["from_version"],
        "to_version": manifest["to_version"],
        "old_build_sha256": manifest["old_build_sha256"],
        "new_build_sha256": manifest["new_build_sha256"],
        "replace": [],
        "delete": list(delete_files),
        "added": [],
        "backed_up": [],
    }
    _write_atomic(tx_dir / JOURNAL_NAME, json.dumps(journal, sort_keys=True).encode("utf-8"))
    fault("stage_start")

    old_files_meta: list[dict[str, Any]] = manifest["old_files"]
    chunks_meta: list[dict[str, Any]] = manifest["chunks"]
    cur_by_path = {str(r["path"]): r for r in cur_records}
    update_ops = [o for o in ops if o["kind"] != "keep"]

    # Phase 1: Stage every modified/added file inside .aaa_patch_tx/staged and verify its SHA-256.
    with patch_file.open("rb") as patch_fh:
        for idx, op in enumerate(update_ops):
            if idx == len(update_ops) // 2 and update_ops:
                fault("stage_mid")
            rel = _validate_relpath(str(op["path"]))
            dst = staged_dir / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            h = hashlib.sha256()
            written = 0
            with dst.open("wb") as out_fh:
                if op["kind"] == "copy_file":
                    src_file = root / _validate_relpath(str(op["from_path"]))
                    with src_file.open("rb") as in_fh:
                        while True:
                            blk = in_fh.read(IO_BLOCK)
                            if not blk:
                                break
                            out_fh.write(blk)
                            h.update(blk)
                            written += len(blk)
                else:
                    open_old: OrderedDict[int, Any] = OrderedDict()
                    try:
                        for step in op["steps"]:
                            if step[0] == "c":
                                o_idx, o_off, length = int(step[1]), int(step[2]), int(step[3])
                                fh_old = open_old.get(o_idx)
                                if fh_old is not None:
                                    open_old.move_to_end(o_idx)
                                else:
                                    if len(open_old) >= MAX_OPEN_OLD_FILES:
                                        _evict_idx, evict_fh = open_old.popitem(last=False)
                                        evict_fh.close()
                                    fh_old = (root / str(old_files_meta[o_idx]["path"])).open("rb")
                                    open_old[o_idx] = fh_old
                                fh_old.seek(o_off)
                                rem = length
                                while rem > 0:
                                    blk = fh_old.read(min(IO_BLOCK, rem))
                                    if not blk:
                                        raise AaaError("bad_patch", f"Unexpected EOF copying old file {o_idx}.")
                                    out_fh.write(blk)
                                    h.update(blk)
                                    written += len(blk)
                                    rem -= len(blk)
                            else:
                                c_idx, expected_raw = int(step[1]), int(step[2])
                                cm = chunks_meta[c_idx]
                                patch_fh.seek(payload_start + int(cm["offset"]))
                                stored = patch_fh.read(int(cm["comp_size"]))
                                raw = (
                                    _decompress_bounded(stored, expected_raw, c_idx)
                                    if int(cm["codec"]) == CODEC_ZLIB
                                    else stored
                                )
                                if len(raw) != expected_raw:
                                    raise AaaError("bad_checksum", f"Chunk {c_idx} decoded length mismatch.")
                                out_fh.write(raw)
                                h.update(raw)
                                written += len(raw)
                    finally:
                        for fh_old in open_old.values():
                            fh_old.close()
                out_fh.flush()
                os.fsync(out_fh.fileno())
            _set_executable(dst, bool(op.get("executable", False)))
            if written != int(op["size"]) or h.hexdigest() != str(op["sha256"]):
                raise AaaError("bad_checksum", f"Staged output file {rel!r} failed SHA-256 verification.")
            journal["replace"].append({"path": rel, "executable": bool(op.get("executable", False))})
            if rel not in cur_by_path:
                journal["added"].append(rel)

    fault("stage_done")

    # Phase 2: Back up every existing file that will be overwritten or deleted (still never mutating live files).
    journal["state"] = "backup"
    _write_atomic(tx_dir / JOURNAL_NAME, json.dumps(journal, sort_keys=True).encode("utf-8"))

    to_backup = sorted({item["path"] for item in journal["replace"] if item["path"] in cur_by_path} | set(delete_files))
    for idx, rel in enumerate(to_backup):
        if idx == len(to_backup) // 2 and to_backup:
            fault("backup_mid")
        _link_or_copy(root / rel, backup_dir / rel)
        journal["backed_up"].append({"path": rel, "executable": bool(cur_by_path[rel]["executable"])})
    fault("backup_done")

    # Phase 3: Fsync every staged/backup directory, tx_dir and root before persisting the commit marker.
    _fsync_tree_dirs(staged_dir)
    _fsync_tree_dirs(backup_dir)
    _fsync_dir(tx_dir)
    _fsync_dir(root)
    fault("before_commit")
    journal["state"] = "committed"
    _write_atomic(tx_dir / JOURNAL_NAME, json.dumps(journal, sort_keys=True).encode("utf-8"))
    fault("after_commit")

    final_sha = _apply_from_journal(root, tx_dir, journal, fault)

    return {
        "ok": True,
        "build": str(root),
        "from_version": manifest["from_version"],
        "to_version": manifest["to_version"],
        "files_updated": len(update_ops),
        "files_deleted": len(delete_files),
        "files_kept": len(ops) - len(update_ops),
        "new_build_sha256": final_sha,
        "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 2),
    }


# --- signed add-on packs (Godot .pck V2 + .aaapack.json) --------------------------------------------------------


def validate_pack_scope(raw_path: str, allowed_folder: str) -> str:
    """Validates that an archive entry path stays strictly inside ``allowed_folder/``."""
    folder = allowed_folder.strip("/")
    if not folder or ".." in folder.split("/") or "\\" in folder or ":" in folder:
        raise AaaError("scope_violation", f"Invalid allowed_folder {allowed_folder!r}.")
    if not raw_path or len(raw_path.encode("utf-8")) > MAX_PATH_BYTES:
        raise AaaError("scope_violation", f"Empty or oversized pack entry path {raw_path!r}.")
    if "\x00" in raw_path or "\\" in raw_path or any(ord(c) < 32 for c in raw_path):
        raise AaaError("scope_violation", f"Control characters or backslash in pack entry {raw_path!r}.")
    stripped = raw_path.removeprefix("res://")
    if "://" in stripped or ":" in stripped or stripped.startswith("/"):
        raise AaaError("scope_violation", f"Forbidden scheme or absolute path in pack entry {raw_path!r}.")
    parts = stripped.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise AaaError("scope_violation", f"Path traversal or empty segment in pack entry {raw_path!r}.")
    prefix = folder + "/"
    if not stripped.startswith(prefix) or len(stripped) <= len(prefix):
        raise AaaError("scope_violation", f"Pack entry {raw_path!r} escapes allowed folder {prefix!r}.")
    return stripped


def _validate_pack_dir_scope(raw_dir: str, allowed_folder: str) -> str:
    """Validates a trailing-slash ZIP directory entry against ``allowed_folder``."""
    folder = allowed_folder.strip("/")
    if not folder or ".." in folder.split("/") or "\\" in folder or ":" in folder:
        raise AaaError("scope_violation", f"Invalid allowed_folder {allowed_folder!r}.")
    if not raw_dir.endswith("/"):
        raise AaaError("scope_violation", f"Expected trailing slash on directory entry {raw_dir!r}.")
    if len(raw_dir.encode("utf-8")) > ZIP_MAX_PATH_BYTES:
        raise AaaError("limit_exceeded", f"ZIP directory entry exceeds {ZIP_MAX_PATH_BYTES} UTF-8 bytes.")
    if "\x00" in raw_dir or "\\" in raw_dir or any(ord(c) < 32 for c in raw_dir):
        raise AaaError("scope_violation", f"Control characters or backslash in ZIP directory entry {raw_dir!r}.")
    trimmed = raw_dir[:-1]
    if "://" in trimmed or ":" in trimmed or trimmed.startswith("/"):
        raise AaaError("scope_violation", f"Forbidden scheme or absolute path in ZIP directory entry {raw_dir!r}.")
    parts = trimmed.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise AaaError("scope_violation", f"Path traversal or empty segment in ZIP directory entry {raw_dir!r}.")
    if trimmed != folder and not trimmed.startswith(folder + "/"):
        raise AaaError("scope_violation", f"ZIP directory entry {raw_dir!r} escapes allowed folder {folder + '/'!r}.")
    return trimmed


def _inspect_archive_full(archive_path: Path) -> tuple[list[str], list[str]]:
    """Reads all file and directory entry paths from a Godot ``.pck`` (V2/V3/V4) or ``.zip`` archive."""
    if not archive_path.is_file():
        raise AaaError("bad_pack", f"Pack archive not found: {archive_path}")
    size = archive_path.stat().st_size
    if size < 4:
        raise AaaError("bad_pack", "Pack archive is truncated.")
    with archive_path.open("rb") as fh:
        magic = fh.read(4)
        if magic in (b"PK\x03\x04", b"PK\x05\x06"):
            if archive_path.suffix.lower() not in (".zip", ".pcz"):
                raise AaaError("bad_pack", f"ZIP pack must have .zip or .pcz extension, got {archive_path.name!r}.")
            fh.seek(size - 4)
            if struct.unpack("<I", fh.read(4))[0] == PCK_MAGIC:
                raise AaaError("scope_violation", "ZIP/PCK polyglot with trailing GDPC footer is refused.")
            try:
                with zipfile.ZipFile(archive_path, "r") as zf:
                    entries: list[str] = []
                    dir_entries: list[str] = []
                    for info in zf.infolist():
                        # zipfile may normalize Windows separators or truncate embedded NULs.
                        # Validate the exact name the pack declares on every host.
                        if info.orig_filename != info.filename:
                            raise AaaError("scope_violation", "ZIP entry name changed during decoding.")
                        if len(info.filename.encode("utf-8")) > ZIP_MAX_PATH_BYTES:
                            raise AaaError(
                                "limit_exceeded",
                                f"ZIP entry path exceeds {ZIP_MAX_PATH_BYTES} UTF-8 bytes.",
                            )
                        if info.is_dir():
                            dir_entries.append(info.filename)
                        else:
                            entries.append(info.filename)
                            if len(entries) > MAX_PACK_ENTRIES:
                                raise AaaError("bad_pack", "ZIP pack exceeds maximum entry count.")
            except zipfile.BadZipFile as exc:
                raise AaaError("bad_pack", f"Corrupt ZIP pack: {exc}") from None
            return entries, dir_entries

        if struct.unpack("<I", magic)[0] != PCK_MAGIC:
            raise AaaError("bad_pack", f"Unsupported pack archive format (magic {magic!r}).")
        if size < 100:
            raise AaaError("truncated", "PCK header truncated.")
        fmt_ver, _maj, _min, _pat, flags = struct.unpack("<IIIII", fh.read(20))
        if fmt_ver not in (PCK_V2, PCK_V3, PCK_V4):
            raise AaaError("bad_pack", f"Unsupported PCK format version {fmt_ver}.")
        if flags & PCK_FLAG_DIR_ENCRYPTED:
            raise AaaError("scope_violation", "Encrypted PCK directories cannot be scope-checked and are refused.")
        if flags & PCK_FLAG_SPARSE_BUNDLE:
            raise AaaError("scope_violation", "Sparse bundle PCKs are refused.")
        _file_base = struct.unpack("<Q", fh.read(8))[0]
        if fmt_ver in (PCK_V3, PCK_V4):
            dir_offset = struct.unpack("<Q", fh.read(8))[0]
            if dir_offset > size - 4:
                raise AaaError("truncated", "PCK directory offset out of bounds.")
            fh.seek(dir_offset)
        else:
            fh.seek(64, os.SEEK_CUR)
        raw_count = fh.read(4)
        if len(raw_count) != 4:
            raise AaaError("truncated", "PCK truncated before file_count.")
        (count,) = struct.unpack("<I", raw_count)
        if count > MAX_PACK_ENTRIES:
            raise AaaError("bad_pack", f"PCK entry count {count} exceeds cap {MAX_PACK_ENTRIES}.")
        entries = []
        for _ in range(count):
            raw_sl = fh.read(4)
            if len(raw_sl) != 4:
                raise AaaError("truncated", "PCK truncated inside directory.")
            (sl,) = struct.unpack("<I", raw_sl)
            if sl == 0 or sl > MAX_PATH_BYTES:
                raise AaaError("bad_pack", f"PCK path length {sl} out of bounds.")
            path_bytes = fh.read(sl)
            if len(path_bytes) != sl:
                raise AaaError("truncated", "PCK truncated inside entry path.")
            stripped_nul = path_bytes.rstrip(b"\x00")
            if b"\x00" in stripped_nul:
                raise AaaError("scope_violation", "Embedded NUL byte inside PCK entry path.")
            try:
                entry_path = stripped_nul.decode("utf-8")
            except UnicodeDecodeError:
                raise AaaError("bad_pack", "Invalid UTF-8 in PCK entry path.") from None
            meta = fh.read(36)
            if len(meta) != 36:
                raise AaaError("truncated", "PCK truncated inside entry metadata.")
            _ofs, _fsize, _md5, fflags = struct.unpack("<QQ16sI", meta)
            if fflags & PCK_FILE_REMOVAL:
                raise AaaError("scope_violation", f"PCK removal entry {entry_path!r} is forbidden in add-on packs.")
            if fflags & PCK_FILE_DELTA:
                raise AaaError("scope_violation", f"PCK delta entry {entry_path!r} is forbidden in add-on packs.")
            entries.append(entry_path)
        return entries, []


def inspect_archive_entries(archive_path: Path) -> list[str]:
    """Reads all file entry paths from a Godot ``.pck`` (V2/V3/V4) or ``.zip`` archive without mounting it."""
    entries, _dirs = _inspect_archive_full(archive_path)
    return entries


def _pad_to(n: int, align: int) -> int:
    rem = n % align
    return align - rem if rem else 0


def _md5_file_stream(path: Path) -> tuple[bytes, int]:
    h = hashlib.md5()
    total = 0
    with path.open("rb") as fh:
        while True:
            blk = fh.read(IO_BLOCK)
            if not blk:
                break
            h.update(blk)
            total += len(blk)
    return h.digest(), total


def make_pack(
    source_dir: Path,
    out_pck: Path,
    *,
    pack_id: str,
    version: str,
    private_key_pem: str,
    game_version: str = "1.0.0",
    allowed_folder: str | None = None,
) -> dict[str, Any]:
    """Builds a deterministic Godot ``.pck`` (V2) archive scoped to ``allowed_folder`` by streaming, and signs it."""
    t0 = time.perf_counter()
    if not _SAFE_PACK_ID.fullmatch(pack_id):
        raise AaaError("bad_pack", f"Invalid pack_id {pack_id!r}: use 1..64 ASCII letters, digits, '-' or '_'.")
    if not version:
        raise AaaError("bad_pack", "Pack version must be non-empty.")
    folder = (allowed_folder or f"packs/{pack_id}").strip("/")
    if not folder or ".." in folder.split("/") or "\\" in folder or ":" in folder:
        raise AaaError("scope_violation", f"Invalid allowed_folder {folder!r}.")
    priv_key = load_private_key(private_key_pem)
    src_root = source_dir.resolve()
    if not src_root.is_dir():
        raise AaaError("bad_path", f"Pack source directory does not exist: {source_dir}")

    # Pass 1: stream each source file to compute size and MD5 without loading whole packs into RAM.
    files: list[tuple[str, Path, int, bytes]] = []  # (pck_path, src_path, size, md5)
    for dirpath, dirnames, filenames in os.walk(src_root, onerror=_fail_scan):
        cur = Path(dirpath)
        dirnames.sort()
        filenames.sort()
        for name in filenames:
            full = cur / name
            if full.is_symlink():
                raise AaaError("bad_path", f"Symlinks are not allowed inside packs: {full}")
            rel = full.relative_to(src_root).as_posix()
            entry_path = validate_pack_scope(f"{folder}/{rel}", folder)
            md5_bytes, fsize = _md5_file_stream(full)
            files.append((entry_path, full, fsize, md5_bytes))
    files.sort(key=lambda item: item[0])

    # Build Godot PCK V2: header (96B) + file_count (4B) + directory entries + alignment pad + streamed payloads.
    dir_entries_size = 0
    encoded_paths: list[bytes] = []
    for entry_path, _src, _fsize, _md5 in files:
        raw_p = entry_path.encode("utf-8")
        padded_p = raw_p + (b"\x00" * _pad_to(len(raw_p), 4))
        encoded_paths.append(padded_p)
        dir_entries_size += 4 + len(padded_p) + 8 + 8 + 16 + 4

    header_and_dir = 100 + dir_entries_size
    file_base = header_and_dir + _pad_to(header_and_dir, PCK_ALIGNMENT)

    rel_offsets: list[int] = []
    cur_rel = 0
    for _entry_path, _src, fsize, _md5 in files:
        rel_offsets.append(cur_rel)
        cur_rel += fsize
        cur_rel += _pad_to(cur_rel, PCK_ALIGNMENT)

    # Pass 2: stream header, directory and file payloads directly to a temp file while hashing SHA-256.
    out_pck = out_pck.resolve()
    out_pck.parent.mkdir(parents=True, exist_ok=True)
    tmp_pck = out_pck.with_name(f".{out_pck.name}.tmp.{os.getpid()}")
    pck_hash = hashlib.sha256()
    pck_size = 0

    def _emit(fh: Any, data: bytes) -> None:
        nonlocal pck_size
        if not data:
            return
        fh.write(data)
        pck_hash.update(data)
        pck_size += len(data)

    try:
        with tmp_pck.open("wb") as out_fh:
            _emit(out_fh, struct.pack("<IIIIIIQ", PCK_MAGIC, PCK_V2, 4, 0, 0, PCK_FLAG_REL_FILEBASE, file_base))
            _emit(out_fh, b"\x00" * 64)  # 16 reserved u32
            _emit(out_fh, struct.pack("<I", len(files)))
            for padded_p, (_entry_path, _src, fsize, md5_bytes), rel_ofs in zip(
                encoded_paths, files, rel_offsets, strict=True
            ):
                _emit(out_fh, struct.pack("<I", len(padded_p)))
                _emit(out_fh, padded_p)
                _emit(out_fh, struct.pack("<QQ16sI", rel_ofs, fsize, md5_bytes, 0))
            _emit(out_fh, b"\x00" * (file_base - pck_size))
            for _entry_path, src_path, fsize, _md5 in files:
                copied = 0
                with src_path.open("rb") as in_fh:
                    while True:
                        blk = in_fh.read(IO_BLOCK)
                        if not blk:
                            break
                        _emit(out_fh, blk)
                        copied += len(blk)
                if copied != fsize:
                    raise AaaError("io_error", f"Source file changed while packing: {src_path}")
                _emit(out_fh, b"\x00" * _pad_to(fsize, PCK_ALIGNMENT))
            out_fh.flush()
            os.fsync(out_fh.fileno())
        tmp_pck.replace(out_pck)
        _fsync_dir(out_pck.parent)
    finally:
        if tmp_pck.exists():
            tmp_pck.unlink()

    pck_sha = pck_hash.hexdigest()

    manifest_obj: dict[str, Any] = {
        "allowed_folder": folder,
        "archive": out_pck.name,
        "archive_sha256": pck_sha,
        "archive_size": pck_size,
        "entry_count": len(files),
        "format_version": PACK_MANIFEST_VERSION,
        "game_version": game_version,
        "key_id": public_key_id(priv_key.public),
        "pack_id": pack_id,
        "version": version,
    }
    manifest_json = json.dumps(manifest_obj, sort_keys=True, separators=(",", ":"))
    sig = sign_digest(hashlib.sha256(manifest_json.encode("utf-8")).digest(), priv_key)
    envelope = {
        "algorithm": SIGN_ALGORITHM,
        "manifest_json": manifest_json,
        "signature_b64": base64.b64encode(sig).decode("ascii"),
    }
    manifest_path = out_pck.with_suffix(".aaapack.json")
    _write_atomic(manifest_path, (json.dumps(envelope, sort_keys=True, indent=2) + "\n").encode("utf-8"))

    return {
        "ok": True,
        "pack_id": pack_id,
        "version": version,
        "game_version": game_version,
        "allowed_folder": folder,
        "archive": str(out_pck),
        "manifest": str(manifest_path),
        "archive_size": pck_size,
        "archive_sha256": pck_sha,
        "entry_count": len(files),
        "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 2),
    }


def verify_pack(
    manifest_path: Path,
    *,
    public_key_pem: str,
    game_version: str | None = None,
    allowed_root: str = "packs",
) -> dict[str, Any]:
    """Verifies a signed ``.aaapack.json`` manifest, its archive SHA-256 and strict folder sandboxing."""
    t0 = time.perf_counter()
    pub_key = load_public_key(public_key_pem)
    mpath = manifest_path.resolve()
    if not mpath.is_file():
        raise AaaError("bad_pack", f"Pack manifest not found: {manifest_path}")
    if mpath.stat().st_size > MAX_PACK_MANIFEST_BYTES:
        raise AaaError("bad_pack", "Pack manifest exceeds size cap.")
    envelope = _strict_json_loads(mpath.read_bytes())
    if not isinstance(envelope, dict) or envelope.get("algorithm") != SIGN_ALGORITHM:
        raise AaaError("bad_pack", "Invalid pack manifest envelope.")
    manifest_json = envelope.get("manifest_json")
    sig_b64 = envelope.get("signature_b64")
    if not isinstance(manifest_json, str) or not isinstance(sig_b64, str):
        raise AaaError("bad_pack", "Missing manifest_json or signature_b64.")
    try:
        sig = base64.b64decode(sig_b64, validate=True)
    except Exception:
        raise AaaError("bad_signature", "Invalid base64 signature.") from None
    digest = hashlib.sha256(manifest_json.encode("utf-8")).digest()
    if not verify_digest(digest, sig, pub_key):
        raise AaaError("bad_signature", "Pack manifest RSA signature verification failed.")

    manifest = _strict_json_loads(manifest_json)
    if not isinstance(manifest, dict):
        raise AaaError("bad_pack", "Signed manifest_json must be a JSON object.")
    fmt_ver = _require_nonneg_int(manifest.get("format_version"), "format_version", code="bad_pack")
    if fmt_ver != PACK_MANIFEST_VERSION:
        raise AaaError("bad_pack", "Unsupported pack manifest version.")
    pack_id = str(manifest.get("pack_id", ""))
    if not _SAFE_PACK_ID.fullmatch(pack_id):
        raise AaaError("bad_pack", f"Invalid pack_id {pack_id!r}.")
    if game_version is not None and str(manifest.get("game_version", "")) != game_version:
        raise AaaError(
            "version_mismatch",
            f"Pack targets game version {manifest.get('game_version')!r}, expected {game_version!r}.",
        )
    allowed_folder = str(manifest.get("allowed_folder", "")).strip("/")
    expected_prefix = f"{allowed_root.strip('/')}/{pack_id}" if allowed_root.strip("/") else pack_id
    if allowed_folder != expected_prefix:
        raise AaaError(
            "scope_violation",
            f"Pack allowed_folder {allowed_folder!r} does not match expected {expected_prefix!r}.",
        )

    archive_name = str(manifest.get("archive", ""))
    if not archive_name or "/" in archive_name or "\\" in archive_name or ".." in archive_name:
        raise AaaError("scope_violation", f"Unsafe archive filename {archive_name!r}.")
    expected_size = _require_nonneg_int(manifest.get("archive_size"), "archive_size", code="bad_pack")
    expected_entries = _require_nonneg_int(manifest.get("entry_count"), "entry_count", code="bad_pack")
    archive_path = mpath.parent / archive_name
    if not archive_path.is_file():
        raise AaaError("bad_pack", f"Pack archive missing: {archive_path}")
    actual_sha, actual_size = _sha256_file(archive_path)
    if actual_size != expected_size or not hmac.compare_digest(actual_sha, str(manifest.get("archive_sha256", ""))):
        raise AaaError("bad_checksum", "Pack archive size or SHA-256 mismatch.")

    entries, dir_entries = _inspect_archive_full(archive_path)
    if len(entries) != expected_entries:
        raise AaaError("bad_pack", "Pack entry count mismatch.")
    for entry in entries:
        validate_pack_scope(entry, allowed_folder)
    for dentry in dir_entries:
        _validate_pack_dir_scope(dentry, allowed_folder)

    return {
        "ok": True,
        "pack_id": pack_id,
        "version": str(manifest.get("version", "")),
        "game_version": str(manifest.get("game_version", "")),
        "allowed_folder": allowed_folder,
        "archive": str(archive_path),
        "archive_size": actual_size,
        "archive_sha256": actual_sha,
        "entry_count": len(entries),
        "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 2),
    }
