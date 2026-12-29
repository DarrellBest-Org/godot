"""Small delta updates and signed add-on content packs (T18: patch.py, addons/aaa_packs/)."""

from __future__ import annotations

import base64
import errno
import hashlib
import json
import os
import shutil
import stat
import struct
import zipfile
import zlib
from dataclasses import replace
from pathlib import Path
from typing import Any

import numpy as np
import pytest

from aaa_platform import cli, patch
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]


class _PowerLoss(Exception):
    """Simulated sudden power failure injected at a transactional boundary."""


@pytest.fixture(scope="module")
def keypair() -> tuple[str, str]:
    """Deterministic RSA-2048 keypair shared across tests in this module."""
    return patch.generate_keypair(bits=2048, seed=20261223)


@pytest.fixture(scope="module")
def other_keypair() -> tuple[str, str]:
    """Second RSA-2048 keypair to test wrong-key refusals."""
    return patch.generate_keypair(bits=2048, seed=99999999)


def _tree_snapshot(root: Path) -> dict[str, tuple[str, int, bool]]:
    """Independently hashes every non-tx file in ``root`` to compare builds without using patch.py."""
    snap: dict[str, tuple[str, int, bool]] = {}
    for dirpath, dirnames, filenames in os.walk(root):
        cur = Path(dirpath)
        if cur == root and patch.TX_DIR_NAME in dirnames:
            dirnames.remove(patch.TX_DIR_NAME)
        dirnames.sort()
        filenames.sort()
        for name in filenames:
            full = cur / name
            rel = full.relative_to(root).as_posix()
            h = hashlib.sha256()
            size = 0
            with full.open("rb") as fh:
                while blk := fh.read(1024 * 1024):
                    h.update(blk)
                    size += len(blk)
            exe = bool(full.stat().st_mode & 0o111) if os.name != "nt" else False
            snap[rel] = (h.hexdigest(), size, exe)
    return snap


def _copy_build(src: Path, dst: Path) -> None:
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(src, dst)


def _make_sample_builds(base: Path) -> tuple[Path, Path]:
    """Creates realistic old and new builds exercising edits, shifts, renames, additions, deletions and +x."""
    rng = np.random.default_rng(12345)
    old_dir = base / "old"
    new_dir = base / "new"
    (old_dir / "data").mkdir(parents=True)
    (old_dir / "obsolete" / "nested").mkdir(parents=True)
    (new_dir / "data").mkdir(parents=True)
    (new_dir / "added").mkdir(parents=True)

    # Executable launcher stub (kept in new, verifies +x preserved).
    exe_old = old_dir / "game.sh"
    exe_old.write_bytes(b"#!/bin/sh\necho old-game-ok\n")
    if os.name != "nt":
        exe_old.chmod(0o755)
    exe_new = new_dir / "game.sh"
    exe_new.write_bytes(b"#!/bin/sh\necho new-game-ok\n")
    if os.name != "nt":
        exe_new.chmod(0o755)

    # Unchanged binary blob.
    unchanged = rng.bytes(180_000)
    (old_dir / "data" / "unchanged.bin").write_bytes(unchanged)
    (new_dir / "data" / "unchanged.bin").write_bytes(unchanged)

    # Renamed file (content identical, moved path).
    moved = rng.bytes(95_000)
    (old_dir / "data" / "old_name.bin").write_bytes(moved)
    (new_dir / "added" / "moved_name.bin").write_bytes(moved)

    # Large binary file with a shifted edit in the middle + header and footer edits.
    blob = bytearray(rng.bytes(600_000))
    (old_dir / "data" / "world.pck").write_bytes(bytes(blob))
    blob_new = (
        b"HDR2"
        + bytes(blob[4:220_000])
        + rng.bytes(40_960)  # +40 KiB insertion / replacement shifting everything after it
        + bytes(blob[250_000:-32])
        + b"FOOTER_UPDATED_32_BYTES_01234567"
    )
    (new_dir / "data" / "world.pck").write_bytes(blob_new)

    # Empty file and text config.
    (old_dir / "data" / "empty.dat").write_bytes(b"")
    (new_dir / "data" / "empty.dat").write_bytes(b"")
    (old_dir / "config.json").write_text('{"version": "1.0.0", "difficulty": 1}\n', encoding="utf-8")
    (new_dir / "config.json").write_text('{"version": "1.0.1", "difficulty": 2}\n', encoding="utf-8")

    # Deleted file inside nested folder (folder should be pruned after apply).
    (old_dir / "obsolete" / "nested" / "old_level.dat").write_bytes(b"retired content")

    # Brand new file.
    (new_dir / "added" / "fresh.txt").write_text("brand new dlc note\n", encoding="utf-8")
    return old_dir, new_dir


def test_rsa_sign_verify_and_cryptography_interop(keypair: tuple[str, str], other_keypair: tuple[str, str]) -> None:
    priv_pem, pub_pem = keypair
    _, other_pub_pem = other_keypair

    # Determinism for the same seed.
    assert patch.generate_keypair(bits=2048, seed=20261223) == (priv_pem, pub_pem)

    priv = patch.load_private_key(priv_pem)
    pub = patch.load_public_key(pub_pem)
    other_pub = patch.load_public_key(other_pub_pem)

    digest = hashlib.sha256(b"aaa-platform T18 signed payload").digest()
    sig = patch.sign_digest(digest, priv)
    assert len(sig) == 256
    assert patch.verify_digest(digest, sig, pub)
    assert not patch.verify_digest(digest, sig, other_pub)
    assert not patch.verify_digest(hashlib.sha256(b"tampered").digest(), sig, pub)

    bad_sig = bytearray(sig)
    bad_sig[17] ^= 0x01
    assert not patch.verify_digest(digest, bytes(bad_sig), pub)

    # Independently verify PEM encoding and RSASSA-PKCS1-v1_5 signature with OpenSSL-backed `cryptography`
    # when available in the venv (proves standard RFC 8017 / Godot mbedTLS interoperability).
    cryptography = pytest.importorskip("cryptography")
    assert cryptography is not None
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import padding, rsa

    ext_pub = serialization.load_pem_public_key(pub_pem.encode("ascii"))
    ext_priv = serialization.load_pem_private_key(priv_pem.encode("ascii"), password=None)
    assert isinstance(ext_pub, rsa.RSAPublicKey) and isinstance(ext_priv, rsa.RSAPrivateKey)
    ext_pub.verify(sig, b"aaa-platform T18 signed payload", padding.PKCS1v15(), hashes.SHA256())
    ext_sig = ext_priv.sign(b"aaa-platform T18 signed payload", padding.PKCS1v15(), hashes.SHA256())
    assert ext_sig == sig
    assert patch.verify_digest(digest, ext_sig, pub)


def test_patch_byte_for_byte_determinism_and_edge_cases(tmp_path: Path, keypair: tuple[str, str]) -> None:
    priv_pem, pub_pem = keypair
    old_dir, new_dir = _make_sample_builds(tmp_path)
    patch_a = tmp_path / "update_a.aaapatch"
    patch_b = tmp_path / "update_b.aaapatch"

    res_a = patch.make_patch(
        old_dir, new_dir, patch_a, private_key_pem=priv_pem, from_version="1.0.0", to_version="1.0.1"
    )
    res_b = patch.make_patch(
        old_dir, new_dir, patch_b, private_key_pem=priv_pem, from_version="1.0.0", to_version="1.0.1"
    )
    assert res_a["ok"] and res_b["ok"]
    assert patch_a.read_bytes() == patch_b.read_bytes(), "same inputs must produce byte-identical patch"
    assert res_a["counts"]["kept"] >= 2
    assert res_a["counts"]["copied"] == 1  # renamed file copied with 0 payload bytes
    assert res_a["counts"]["deleted"] == 2  # old_name.bin + obsolete/nested/old_level.dat

    checked = patch.check_patch(patch_a, public_key_pem=pub_pem, build_dir=old_dir)
    assert checked["ok"] and checked["build_match"] == "old"

    work = tmp_path / "work"
    _copy_build(old_dir, work)
    applied = patch.apply_patch(patch_a, work, public_key_pem=pub_pem)
    assert applied["ok"]
    assert _tree_snapshot(work) == _tree_snapshot(new_dir)
    assert not (work / "obsolete").exists(), "empty parent folders of deleted files must be pruned"
    assert not (work / patch.TX_DIR_NAME).exists()

    # Empty build -> empty build works cleanly.
    empty_a, empty_b = tmp_path / "empty_a", tmp_path / "empty_b"
    empty_a.mkdir()
    empty_b.mkdir()
    empty_patch = tmp_path / "empty.aaapatch"
    assert patch.make_patch(empty_a, empty_b, empty_patch, private_key_pem=priv_pem)["ok"]
    assert patch.apply_patch(empty_patch, empty_a, public_key_pem=pub_pem)["ok"]


def test_cut_altered_wrong_version_and_path_traversal_refused(
    tmp_path: Path, keypair: tuple[str, str], other_keypair: tuple[str, str]
) -> None:
    priv_pem, pub_pem = keypair
    _, wrong_pub_pem = other_keypair
    old_dir, new_dir = _make_sample_builds(tmp_path)
    patch_file = tmp_path / "good.aaapatch"
    patch.make_patch(old_dir, new_dir, patch_file, private_key_pem=priv_pem, from_version="1.0.0", to_version="1.0.1")
    raw = patch_file.read_bytes()
    _magic, _ver, m_len, s_len = struct.unpack_from("<4sIII", raw, 0)

    work = tmp_path / "installed"
    _copy_build(old_dir, work)
    before_snap = _tree_snapshot(work)

    # 1. Cut (truncated) patches at header, manifest, signature and payload offsets.
    for cut_pos in (0, 8, 16 + m_len // 2, 16 + m_len + s_len // 2, len(raw) - 1):
        cut_file = tmp_path / f"cut_{cut_pos}.aaapatch"
        cut_file.write_bytes(raw[:cut_pos])
        with pytest.raises(AaaError) as exc_info:
            patch.apply_patch(cut_file, work, public_key_pem=pub_pem)
        assert exc_info.value.code == "truncated", (cut_pos, exc_info.value.code)
        assert _tree_snapshot(work) == before_snap

    # 2. Altered bytes in manifest, signature and payload, plus trailing garbage.
    tamper_cases = [
        ("manifest", 16 + m_len // 2, "bad_signature"),
        ("signature", 16 + m_len + 10, "bad_signature"),
        ("payload", len(raw) - 5, "bad_checksum"),
    ]
    for label, pos, expected_code in tamper_cases:
        mut = bytearray(raw)
        mut[pos] ^= 0xFF
        p = tmp_path / f"tamper_{label}.aaapatch"
        p.write_bytes(bytes(mut))
        with pytest.raises(AaaError) as exc_info:
            patch.apply_patch(p, work, public_key_pem=pub_pem)
        assert exc_info.value.code == expected_code, (label, exc_info.value.code)
        assert _tree_snapshot(work) == before_snap

    trailing = tmp_path / "trailing.aaapatch"
    trailing.write_bytes(raw + b"EXTRA")
    with pytest.raises(AaaError) as exc_info:
        patch.apply_patch(trailing, work, public_key_pem=pub_pem)
    assert exc_info.value.code == "truncated"
    assert _tree_snapshot(work) == before_snap

    # 3. Wrong signing key refused.
    with pytest.raises(AaaError) as exc_info:
        patch.apply_patch(patch_file, work, public_key_pem=wrong_pub_pem)
    assert exc_info.value.code == "bad_signature"
    assert _tree_snapshot(work) == before_snap

    # 4. Wrong build version (even a 1-byte difference in the target build) refused.
    wrong_ver_work = tmp_path / "wrong_ver_build"
    _copy_build(old_dir, wrong_ver_work)
    (wrong_ver_work / "config.json").write_text('{"version": "0.9.9", "difficulty": 1}\n', encoding="utf-8")
    wrong_snap = _tree_snapshot(wrong_ver_work)
    with pytest.raises(AaaError) as exc_info:
        patch.apply_patch(patch_file, wrong_ver_work, public_key_pem=pub_pem)
    assert exc_info.value.code == "version_mismatch"
    assert _tree_snapshot(wrong_ver_work) == wrong_snap

    # 5. Crafted signed patch trying to write outside the build directory (../escape.txt).
    priv_key = patch.load_private_key(priv_pem)
    evil_manifest = {
        "algorithm": patch.SIGN_ALGORITHM,
        "chunks": [],
        "delete_files": [],
        "format_version": 1,
        "from_version": "1.0.0",
        "key_id": patch.public_key_id(priv_key.public),
        "new_build_sha256": "0" * 64,
        "old_build_sha256": "0" * 64,
        "old_files": [],
        "ops": [{"kind": "delta", "path": "../escape.txt", "size": 0, "sha256": "e3b0c442" * 8, "steps": []}],
        "payload_sha256": hashlib.sha256(b"").hexdigest(),
        "payload_size": 0,
        "to_version": "1.0.1",
    }
    mb = json.dumps(evil_manifest, sort_keys=True, separators=(",", ":")).encode("utf-8")
    prefix = struct.pack("<4sII", patch.PATCH_MAGIC, 1, len(mb)) + mb
    sig = patch.sign_digest(hashlib.sha256(prefix).digest(), priv_key)
    evil_patch = tmp_path / "evil_escape.aaapatch"
    evil_patch.write_bytes(struct.pack("<4sIII", patch.PATCH_MAGIC, 1, len(mb), len(sig)) + mb + sig)
    with pytest.raises(AaaError) as exc_info:
        patch.apply_patch(evil_patch, work, public_key_pem=pub_pem)
    assert exc_info.value.code == "bad_path"
    assert not (tmp_path / "escape.txt").exists()
    assert _tree_snapshot(work) == before_snap


@pytest.mark.skipif(os.name == "nt", reason="Windows does not expose directory fsync through os.open")
def test_directory_sync_failure_stops_install(
    tmp_path: Path, keypair: tuple[str, str], monkeypatch: pytest.MonkeyPatch
) -> None:
    priv_pem, pub_pem = keypair
    old_dir, new_dir = _make_sample_builds(tmp_path)
    before = _tree_snapshot(old_dir)
    patch_file = tmp_path / "sync.aaapatch"
    patch.make_patch(old_dir, new_dir, patch_file, private_key_pem=priv_pem, from_version="1", to_version="2")
    real_sync = os.fsync

    def fail_directory(fd: int) -> None:
        if stat.S_ISDIR(os.fstat(fd).st_mode):
            raise OSError(errno.EIO, "directory write failed")
        real_sync(fd)

    with monkeypatch.context() as mp:
        mp.setattr(os, "fsync", fail_directory)
        with pytest.raises(OSError, match="directory write failed"):
            patch.apply_patch(patch_file, old_dir, public_key_pem=pub_pem)
    assert _tree_snapshot(old_dir) == before
    assert patch.recover_build(old_dir)["ok"]
    assert _tree_snapshot(old_dir) == before
    assert not (old_dir / patch.TX_DIR_NAME).exists()


@pytest.mark.skipif(os.name == "nt", reason="Windows does not expose directory fsync through os.open")
def test_directory_sync_unsupported_or_missing(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    def unsupported(fd: int) -> None:
        raise OSError(errno.EINVAL, "directory sync unsupported")

    monkeypatch.setattr(os, "fsync", unsupported)
    patch._fsync_dir(tmp_path)
    with pytest.raises(FileNotFoundError):
        patch._fsync_dir(tmp_path / "missing")


@pytest.mark.parametrize("tree", ["staged", "backup"])
def test_scan_failure_prevents_commit(
    tmp_path: Path, keypair: tuple[str, str], monkeypatch: pytest.MonkeyPatch, tree: str
) -> None:
    priv_pem, pub_pem = keypair
    old_dir, new_dir = _make_sample_builds(tmp_path)
    before = _tree_snapshot(old_dir)
    patch_file = tmp_path / "scan.aaapatch"
    patch.make_patch(old_dir, new_dir, patch_file, private_key_pem=priv_pem, from_version="1", to_version="2")
    real_scan = os.scandir
    target = old_dir / patch.TX_DIR_NAME / tree

    def fail_scan(path: Any) -> Any:
        if not isinstance(path, int) and Path(path) == target:
            raise OSError(errno.EIO, "directory scan failed")
        return real_scan(path)

    with monkeypatch.context() as mp:

        def after_backup(stage: str) -> None:
            if stage == "backup_done":
                mp.setattr(os, "scandir", fail_scan)

        with pytest.raises(OSError, match="directory scan failed"):
            patch.apply_patch(patch_file, old_dir, public_key_pem=pub_pem, _fault_hook=after_backup)
    assert _tree_snapshot(old_dir) == before
    assert patch.recover_build(old_dir)["ok"]
    assert _tree_snapshot(old_dir) == before


def test_power_loss_at_every_step_leaves_one_working_version(tmp_path: Path, keypair: tuple[str, str]) -> None:
    priv_pem, pub_pem = keypair
    old_dir, new_dir = _make_sample_builds(tmp_path)
    patch_file = tmp_path / "tx.aaapatch"
    patch.make_patch(old_dir, new_dir, patch_file, private_key_pem=priv_pem, from_version="1.0.0", to_version="1.0.1")

    old_snap = _tree_snapshot(old_dir)
    new_snap = _tree_snapshot(new_dir)

    pre_commit_stages = ("stage_start", "stage_mid", "stage_done", "backup_mid", "backup_done", "before_commit")
    post_commit_stages = ("after_commit", "apply_replace_0", "apply_replace_mid", "apply_delete_0", "before_cleanup")

    for stage in pre_commit_stages:
        work = tmp_path / f"crash_{stage}"
        _copy_build(old_dir, work)

        def _trip(cur: str, target: str = stage) -> None:
            if cur == target:
                raise _PowerLoss(cur)

        with pytest.raises(_PowerLoss):
            patch.apply_patch(patch_file, work, public_key_pem=pub_pem, _fault_hook=_trip)
        # Before the commit marker, the live build is IMMEDIATELY 100% the intact old version!
        assert _tree_snapshot(work) == old_snap, f"live build altered before commit at {stage}"
        rec = patch.recover_build(work)
        assert rec["ok"] and rec["recovered"]
        assert _tree_snapshot(work) == old_snap
        assert not (work / patch.TX_DIR_NAME).exists()

    for stage in post_commit_stages:
        # Forward recovery converges to exact new build.
        work_fwd = tmp_path / f"crash_fwd_{stage}"
        _copy_build(old_dir, work_fwd)

        def _trip_fwd(cur: str, target: str = stage) -> None:
            if cur == target:
                raise _PowerLoss(cur)

        with pytest.raises(_PowerLoss):
            patch.apply_patch(patch_file, work_fwd, public_key_pem=pub_pem, _fault_hook=_trip_fwd)
        rec = patch.recover_build(work_fwd, prefer="forward")
        assert rec["ok"] and rec["recovered"] and rec["action"] == "rolled_forward"
        assert _tree_snapshot(work_fwd) == new_snap, f"forward recovery mismatch at {stage}"
        assert not (work_fwd / patch.TX_DIR_NAME).exists()

        # Rollback recovery restores exact old build.
        work_rb = tmp_path / f"crash_rb_{stage}"
        _copy_build(old_dir, work_rb)
        with pytest.raises(_PowerLoss):
            patch.apply_patch(patch_file, work_rb, public_key_pem=pub_pem, _fault_hook=_trip_fwd)
        rec_rb = patch.recover_build(work_rb, prefer="rollback")
        assert rec_rb["ok"] and rec_rb["recovered"] and rec_rb["action"] == "rolled_back"
        assert _tree_snapshot(work_rb) == old_snap, f"rollback recovery mismatch at {stage}"
        assert not (work_rb / patch.TX_DIR_NAME).exists()

    # Double power loss: crash mid-apply, then crash AGAIN mid-recovery, then recover cleanly.
    work_dbl = tmp_path / "crash_double"
    _copy_build(old_dir, work_dbl)

    def _trip_on(target: str) -> Any:
        def _hook(stage_name: str) -> None:
            if stage_name == target:
                raise _PowerLoss(stage_name)

        return _hook

    with pytest.raises(_PowerLoss):
        patch.apply_patch(patch_file, work_dbl, public_key_pem=pub_pem, _fault_hook=_trip_on("apply_replace_0"))
    with pytest.raises(_PowerLoss):
        patch.recover_build(work_dbl, _fault_hook=_trip_on("apply_delete_0"))
    final_rec = patch.recover_build(work_dbl)
    assert final_rec["ok"] and _tree_snapshot(work_dbl) == new_snap


def test_pack_creation_verification_and_scope_sandbox(
    tmp_path: Path, keypair: tuple[str, str], other_keypair: tuple[str, str]
) -> None:
    priv_pem, pub_pem = keypair
    _, other_pub_pem = other_keypair

    src = tmp_path / "dlc_src"
    (src / "maps").mkdir(parents=True)
    (src / "info.txt").write_text("pack content\n", encoding="utf-8")
    (src / "maps" / "arena.bin").write_bytes(bytes(range(256)))

    pck_a = tmp_path / "packs" / "dlc_alpha.pck"
    pck_b = tmp_path / "packs_b" / "dlc_alpha.pck"
    res_a = patch.make_pack(src, pck_a, pack_id="dlc_alpha", version="1.0.0", private_key_pem=priv_pem)
    res_b = patch.make_pack(src, pck_b, pack_id="dlc_alpha", version="1.0.0", private_key_pem=priv_pem)
    assert res_a["ok"] and res_b["ok"]
    assert pck_a.read_bytes() == pck_b.read_bytes(), "pack archive must be deterministic"

    mf = Path(res_a["manifest"])
    verified = patch.verify_pack(mf, public_key_pem=pub_pem, game_version="1.0.0")
    assert verified["ok"] and verified["entry_count"] == 2 and verified["allowed_folder"] == "packs/dlc_alpha"

    with pytest.raises(AaaError) as e_ver:
        patch.verify_pack(mf, public_key_pem=pub_pem, game_version="2.0.0")
    assert e_ver.value.code == "version_mismatch"

    with pytest.raises(AaaError) as e_key:
        patch.verify_pack(mf, public_key_pem=other_pub_pem)
    assert e_key.value.code == "bad_signature"

    # Helper to craft a signed ZIP pack with arbitrary entry paths to test scope enforcement.
    priv_key = patch.load_private_key(priv_pem)

    def _signed_zip(name: str, pack_id: str, entries: dict[str, bytes]) -> Path:
        zpath = tmp_path / f"{name}.zip"
        with zipfile.ZipFile(zpath, "w") as zf:
            for k, v in entries.items():
                # Windows normalizes separators in ZipInfo.__init__. Preserve the supplied
                # entry verbatim so every platform tests the same archive.
                entry = zipfile.ZipInfo(k)
                entry.filename = k
                zf.writestr(entry, v)
        zbytes = zpath.read_bytes()
        assert all(k.encode("utf-8") in zbytes for k in entries)
        m_obj = {
            "allowed_folder": f"packs/{pack_id}",
            "archive": zpath.name,
            "archive_sha256": hashlib.sha256(zbytes).hexdigest(),
            "archive_size": len(zbytes),
            "entry_count": len(entries),
            "format_version": 1,
            "game_version": "1.0.0",
            "pack_id": pack_id,
            "version": "1.0.0",
        }
        mj = json.dumps(m_obj, sort_keys=True, separators=(",", ":"))
        sig = patch.sign_digest(hashlib.sha256(mj.encode("utf-8")).digest(), priv_key)
        env = {"algorithm": patch.SIGN_ALGORITHM, "manifest_json": mj, "signature_b64": base64.b64encode(sig).decode()}
        mpath = tmp_path / f"{name}.aaapack.json"
        mpath.write_text(json.dumps(env), encoding="utf-8")
        return mpath

    for bad_name, bad_entry in (
        ("outside", "main.gd"),
        ("traversal", "packs/evil/../main.gd"),
        ("sibling", "packs/evil_extra/sneak.gd"),
        ("abs", "/etc/passwd"),
        ("backslash", "packs\\evil\\a.txt"),
    ):
        bad_mf = _signed_zip(bad_name, "evil", {bad_entry: b"nope"})
        with pytest.raises(AaaError) as exc_info:
            patch.verify_pack(bad_mf, public_key_pem=pub_pem)
        assert exc_info.value.code == "scope_violation", (bad_name, exc_info.value.code)

    # Crafted PCK with PACK_FILE_REMOVAL flag is refused.
    rem_pck = tmp_path / "removal.pck"
    entry_p = b"packs/evil/x.txt"
    padded = entry_p + b"\x00" * ((4 - len(entry_p) % 4) % 4)
    pck_buf = (
        struct.pack("<IIIIIIQ", patch.PCK_MAGIC, patch.PCK_V2, 4, 0, 0, patch.PCK_FLAG_REL_FILEBASE, 160)
        + b"\x00" * 64
        + struct.pack("<II", 1, len(padded))
        + padded
        + struct.pack("<QQ16sI", 0, 0, b"\x00" * 16, patch.PCK_FILE_REMOVAL)
    )
    rem_pck.write_bytes(pck_buf)
    with pytest.raises(AaaError) as exc_info:
        patch.inspect_archive_entries(rem_pck)
    assert exc_info.value.code == "scope_violation"

    # Finding 1: ZIP/PCK polyglot with safe ZIP entries + trailing PCK + GDPC footer in ZIP comment is refused.
    poly_zip = tmp_path / "polyglot.zip"
    with zipfile.ZipFile(poly_zip, "w") as zf:
        zf.writestr("packs/poly/safe.txt", b"ok")
        hidden_pck = pck_buf  # any GDPC payload
        zf.comment = hidden_pck + struct.pack("<QI", len(hidden_pck), patch.PCK_MAGIC)
    poly_bytes = poly_zip.read_bytes()
    poly_m = {
        "allowed_folder": "packs/poly",
        "archive": poly_zip.name,
        "archive_sha256": hashlib.sha256(poly_bytes).hexdigest(),
        "archive_size": len(poly_bytes),
        "entry_count": 1,
        "format_version": 1,
        "game_version": "1.0.0",
        "pack_id": "poly",
        "version": "1.0.0",
    }
    poly_mj = json.dumps(poly_m, sort_keys=True, separators=(",", ":"))
    poly_sig = patch.sign_digest(hashlib.sha256(poly_mj.encode("utf-8")).digest(), priv_key)
    poly_mf = tmp_path / "polyglot.aaapack.json"
    poly_mf.write_text(
        json.dumps(
            {
                "algorithm": patch.SIGN_ALGORITHM,
                "manifest_json": poly_mj,
                "signature_b64": base64.b64encode(poly_sig).decode(),
            }
        ),
        encoding="utf-8",
    )
    with pytest.raises(AaaError) as e_poly:
        patch.verify_pack(poly_mf, public_key_pem=pub_pem)
    assert e_poly.value.code == "scope_violation"

    # Finding 2: Trailing-slash ZIP directory entry targeting an outside game file (project.godot/) is refused.
    tslash_zip = tmp_path / "tslash.zip"
    with zipfile.ZipFile(tslash_zip, "w") as zf:
        zf.writestr("packs/tslash/a.txt", b"ok")
        zf.writestr("project.godot/", b"")
    tslash_bytes = tslash_zip.read_bytes()
    tslash_m = {
        "allowed_folder": "packs/tslash",
        "archive": tslash_zip.name,
        "archive_sha256": hashlib.sha256(tslash_bytes).hexdigest(),
        "archive_size": len(tslash_bytes),
        "entry_count": 1,
        "format_version": 1,
        "game_version": "1.0.0",
        "pack_id": "tslash",
        "version": "1.0.0",
    }
    tslash_mj = json.dumps(tslash_m, sort_keys=True, separators=(",", ":"))
    tslash_sig = patch.sign_digest(hashlib.sha256(tslash_mj.encode("utf-8")).digest(), priv_key)
    tslash_mf = tmp_path / "tslash.aaapack.json"
    tslash_mf.write_text(
        json.dumps(
            {
                "algorithm": patch.SIGN_ALGORITHM,
                "manifest_json": tslash_mj,
                "signature_b64": base64.b64encode(tslash_sig).decode(),
            }
        ),
        encoding="utf-8",
    )
    with pytest.raises(AaaError) as e_tslash:
        patch.verify_pack(tslash_mf, public_key_pem=pub_pem)
    assert e_tslash.value.code == "scope_violation"

    # Finding 3: In-scope ZIP entry path >= 256 UTF-8 bytes is refused (avoids Godot ZipArchive stack over-read).
    long_mf = _signed_zip("longpath", "longpath", {"packs/longpath/" + "a" * 245 + ".txt": b"x"})
    with pytest.raises(AaaError) as e_long:
        patch.verify_pack(long_mf, public_key_pem=pub_pem)
    assert e_long.value.code == "limit_exceeded"

    # Finding 8 (bool-as-int in verify_pack): JSON boolean `true` for format_version / entry_count is refused.
    bool_zip = tmp_path / "bool_pack.zip"
    with zipfile.ZipFile(bool_zip, "w") as zf:
        zf.writestr("packs/boolp/a.txt", b"ok")
    bb = bool_zip.read_bytes()
    bool_m = {
        "allowed_folder": "packs/boolp",
        "archive": bool_zip.name,
        "archive_sha256": hashlib.sha256(bb).hexdigest(),
        "archive_size": len(bb),
        "entry_count": True,
        "format_version": 1,
        "game_version": "1.0.0",
        "pack_id": "boolp",
        "version": "1.0.0",
    }
    bmj = json.dumps(bool_m, sort_keys=True, separators=(",", ":"))
    bsig = patch.sign_digest(hashlib.sha256(bmj.encode("utf-8")).digest(), priv_key)
    bmf = tmp_path / "bool_pack.aaapack.json"
    bmf.write_text(
        json.dumps(
            {
                "algorithm": patch.SIGN_ALGORITHM,
                "manifest_json": bmj,
                "signature_b64": base64.b64encode(bsig).decode(),
            }
        ),
        encoding="utf-8",
    )
    with pytest.raises(AaaError) as e_bool:
        patch.verify_pack(bmf, public_key_pem=pub_pem)
    assert e_bool.value.code == "bad_pack"


def test_patch_file_dir_transitions_bounded_fds_fsync_order_and_crafted_manifests(
    tmp_path: Path, keypair: tuple[str, str], monkeypatch: pytest.MonkeyPatch
) -> None:
    """Regression tests for Findings 4, 5, 6 and 8c."""
    priv_pem, pub_pem = keypair
    priv_key = patch.load_private_key(priv_pem)

    # Finding 4: file -> directory (`data/swap_a` -> `data/swap_a/child.txt`) AND directory -> file
    # (`data/swap_b/inner.txt` -> `data/swap_b`) must succeed on apply, forward recovery and rollback recovery.
    old_td = tmp_path / "td_old"
    new_td = tmp_path / "td_new"
    (old_td / "data" / "swap_b").mkdir(parents=True)
    (old_td / "data" / "swap_a").write_bytes(b"was-a-file")
    (old_td / "data" / "swap_b" / "inner.txt").write_bytes(b"was-inside-dir")
    (new_td / "data" / "swap_a").mkdir(parents=True)
    (new_td / "data" / "swap_a" / "child.txt").write_bytes(b"now-inside-dir")
    (new_td / "data" / "swap_b").write_bytes(b"now-a-file")

    td_patch = tmp_path / "td.aaapatch"
    assert patch.make_patch(old_td, new_td, td_patch, private_key_pem=priv_pem)["ok"]

    td_work = tmp_path / "td_work"
    _copy_build(old_td, td_work)
    assert patch.apply_patch(td_patch, td_work, public_key_pem=pub_pem)["ok"]
    assert _tree_snapshot(td_work) == _tree_snapshot(new_td)

    # Crash during delete or mid-replace on file<->dir transition -> forward AND rollback both succeed cleanly.
    for crash_stage in ("apply_delete_0", "apply_replace_mid"):
        for prefer, expected_dir in (("forward", new_td), ("rollback", old_td)):
            td_crash = tmp_path / f"td_crash_{crash_stage}_{prefer}"
            _copy_build(old_td, td_crash)

            def _trip_stage(stage: str, want: str = crash_stage) -> None:
                if stage == want:
                    raise _PowerLoss(stage)

            with pytest.raises(_PowerLoss):
                patch.apply_patch(td_patch, td_crash, public_key_pem=pub_pem, _fault_hook=_trip_stage)
            assert patch.recover_build(td_crash, prefer=prefer)["ok"]
            assert _tree_snapshot(td_crash) == _tree_snapshot(expected_dir)

    # Finding 6: staged/, backup/ subdirs, tx_dir and root must all be fsynced BEFORE journal state="committed".
    fsynced_before_commit: list[Path] = []
    commit_seen = False
    real_fsync_dir = patch._fsync_dir
    real_write_atomic = patch._write_atomic

    def _spy_fsync_dir(p: Path) -> None:
        if not commit_seen:
            fsynced_before_commit.append(p.resolve())
        real_fsync_dir(p)

    def _spy_write_atomic(p: Path, data: bytes) -> None:
        nonlocal commit_seen
        if p.name == patch.JOURNAL_NAME and json.loads(data).get("state") == "committed":
            commit_seen = True
        real_write_atomic(p, data)

    td_sync = tmp_path / "td_sync"
    _copy_build(old_td, td_sync)
    monkeypatch.setattr(patch, "_fsync_dir", _spy_fsync_dir)
    monkeypatch.setattr(patch, "_write_atomic", _spy_write_atomic)
    assert patch.apply_patch(td_patch, td_sync, public_key_pem=pub_pem)["ok"]
    monkeypatch.setattr(patch, "_fsync_dir", real_fsync_dir)
    monkeypatch.setattr(patch, "_write_atomic", real_write_atomic)
    assert commit_seen
    tx = (td_sync / patch.TX_DIR_NAME).resolve()
    for must_sync in (
        tx / "staged",
        tx / "staged" / "data",
        tx / "staged" / "data" / "swap_a",
        tx / "backup",
        tx / "backup" / "data",
        tx / "backup" / "data" / "swap_b",
        tx,
        td_sync.resolve(),
    ):
        assert must_sync in fsynced_before_commit, f"{must_sync} was not fsynced before commit marker"

    # Finding 5: Repacking 1,100 deleted >= 16 KiB files into 1 combined file must stay within bounded open FDs.
    many_old = tmp_path / "many_old"
    many_new = tmp_path / "many_new"
    many_old.mkdir()
    many_new.mkdir()
    rng = np.random.default_rng(5050)
    combined_parts: list[bytes] = []
    for i in range(1100):
        # 16 KiB unique chunks so every deleted file is indexed and copied into the single combined output.
        chunk = struct.pack("<I", i) + rng.bytes(16 * 1024 - 4)
        (many_old / f"f_{i:04d}.bin").write_bytes(chunk)
        combined_parts.append(chunk)
    (many_new / "packed.bin").write_bytes(b"".join(combined_parts))
    many_patch = tmp_path / "repack.aaapatch"
    mp_res = patch.make_patch(many_old, many_new, many_patch, private_key_pem=priv_pem)
    assert mp_res["ok"]
    many_work = tmp_path / "many_work"
    _copy_build(many_old, many_work)
    assert patch.apply_patch(many_patch, many_work, public_key_pem=pub_pem)["ok"]
    assert _tree_snapshot(many_work) == _tree_snapshot(many_new)

    # Finding 8c: Zlib bomb (decompressed size > declared raw_size), delete_files referencing unknown file,
    # and bool-as-int in signed patch manifests are all rejected as AaaError (no raw exceptions / OOM).
    def _sign_crafted(manifest_obj: dict[str, Any], payload: bytes, name: str) -> Path:
        mb = json.dumps(manifest_obj, sort_keys=True, separators=(",", ":")).encode("utf-8")
        prefix = struct.pack("<4sII", patch.PATCH_MAGIC, 1, len(mb)) + mb
        sig = patch.sign_digest(hashlib.sha256(prefix).digest(), priv_key)
        out_p = tmp_path / name
        out_p.write_bytes(struct.pack("<4sIII", patch.PATCH_MAGIC, 1, len(mb), len(sig)) + mb + sig + payload)
        return out_p

    # Zlib bomb: claims raw_size=16, actually decompresses to 8 MiB of zeros.
    bomb_comp = zlib.compress(b"\x00" * (8 * 1024 * 1024), level=9)
    bomb_m = {
        "algorithm": patch.SIGN_ALGORITHM,
        "chunks": [
            {
                "offset": 0,
                "comp_size": len(bomb_comp),
                "raw_size": 16,
                "codec": patch.CODEC_ZLIB,
                "sha256": hashlib.sha256(b"\x00" * 16).hexdigest(),
            }
        ],
        "delete_files": [],
        "format_version": 1,
        "from_version": "1.0.0",
        "key_id": patch.public_key_id(priv_key.public),
        "new_build_sha256": "0" * 64,
        "old_build_sha256": "0" * 64,
        "old_files": [],
        "ops": [{"kind": "delta", "path": "a.bin", "size": 16, "sha256": "0" * 64, "steps": [["d", 0, 16]]}],
        "payload_sha256": hashlib.sha256(bomb_comp).hexdigest(),
        "payload_size": len(bomb_comp),
        "to_version": "1.0.1",
    }
    bomb_p = _sign_crafted(bomb_m, bomb_comp, "bomb.aaapatch")
    with pytest.raises(AaaError) as e_bomb:
        patch.check_patch(bomb_p, public_key_pem=pub_pem)
    assert e_bomb.value.code == "bad_checksum"

    # Unknown delete_files entry rejected as bad_patch (never KeyError/FileNotFoundError).
    unk_del_m = {
        "algorithm": patch.SIGN_ALGORITHM,
        "chunks": [],
        "delete_files": ["does_not_exist.bin"],
        "format_version": 1,
        "from_version": "1.0.0",
        "key_id": patch.public_key_id(priv_key.public),
        "new_build_sha256": "0" * 64,
        "old_build_sha256": "0" * 64,
        "old_files": [],
        "ops": [],
        "payload_sha256": hashlib.sha256(b"").hexdigest(),
        "payload_size": 0,
        "to_version": "1.0.1",
    }
    unk_del_p = _sign_crafted(unk_del_m, b"", "unk_del.aaapatch")
    with pytest.raises(AaaError) as e_del:
        patch.check_patch(unk_del_p, public_key_pem=pub_pem)
    assert e_del.value.code == "bad_patch"

    # JSON bool-as-int in format_version rejected as bad_patch.
    bool_patch_m = {**unk_del_m, "delete_files": [], "format_version": True}
    bool_patch_p = _sign_crafted(bool_patch_m, b"", "bool_patch.aaapatch")
    with pytest.raises(AaaError) as e_bp:
        patch.check_patch(bool_patch_p, public_key_pem=pub_pem)
    assert e_bp.value.code == "bad_patch"


def test_cli_patch_commands(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setenv("AAA_ARTIFACTS", str(tmp_path))
    old_dir, new_dir = _make_sample_builds(tmp_path)
    priv_path = tmp_path / "keys" / "priv.pem"
    pub_path = tmp_path / "keys" / "pub.pem"
    patch_path = tmp_path / "out.aaapatch"
    work_dir = tmp_path / "cli_work"
    _copy_build(old_dir, work_dir)

    assert cli.main(["patch", "keygen", str(priv_path), str(pub_path), "--bits", "1024"]) == 0
    kg = json.loads(capsys.readouterr().out)
    assert kg["ok"] and priv_path.is_file() and pub_path.is_file()

    assert (
        cli.main(
            [
                "patch",
                "make",
                str(old_dir),
                str(new_dir),
                str(patch_path),
                "--key",
                str(priv_path),
                "--from-version",
                "1.0.0",
                "--to-version",
                "1.0.1",
            ]
        )
        == 0
    )
    mk = json.loads(capsys.readouterr().out)
    assert mk["ok"] and patch_path.is_file()

    assert cli.main(["patch", "check", str(patch_path), "--key", str(pub_path), "--build", str(work_dir)]) == 0
    chk = json.loads(capsys.readouterr().out)
    assert chk["ok"] and chk["build_match"] == "old"

    assert cli.main(["patch", "apply", str(patch_path), str(work_dir), "--key", str(pub_path), "--dry-run"]) == 0
    dry = json.loads(capsys.readouterr().out)
    assert dry["ok"] and dry["dry_run"]

    assert cli.main(["patch", "apply", str(patch_path), str(work_dir), "--key", str(pub_path)]) == 0
    app = json.loads(capsys.readouterr().out)
    assert app["ok"] and _tree_snapshot(work_dir) == _tree_snapshot(new_dir)

    # Re-applying the same patch to the already-upgraded build must exit 1 (version_mismatch).
    assert cli.main(["patch", "apply", str(patch_path), str(work_dir), "--key", str(pub_path)]) == 1
    err = json.loads(capsys.readouterr().out)
    assert not err["ok"] and err["error"]["code"] == "version_mismatch"

    # Missing key file exits 2 (usage error).
    assert cli.main(["patch", "check", str(patch_path), "--key", str(tmp_path / "missing.pem")]) == 2
    capsys.readouterr()

    # Pack subcommand.
    pack_src = tmp_path / "pack_content"
    pack_src.mkdir()
    (pack_src / "data.txt").write_text("cli pack\n", encoding="utf-8")
    out_pck = tmp_path / "packs" / "cli_dlc.pck"
    assert (
        cli.main(
            [
                "patch",
                "pack",
                str(pack_src),
                str(out_pck),
                "--id",
                "cli_dlc",
                "--version",
                "1.0.0",
                "--key",
                str(priv_path),
            ]
        )
        == 0
    )
    pk = json.loads(capsys.readouterr().out)
    assert pk["ok"] and Path(pk["manifest"]).is_file()


def _write_deterministic_blob(path: Path, size_mb: int, seed: int) -> None:
    """Writes ``size_mb`` MiB of deterministic incompressible data in 16 MiB streaming blocks."""
    rng = np.random.default_rng(seed)
    block_mb = 16
    with path.open("wb") as fh:
        rem = size_mb
        while rem > 0:
            cur = min(block_mb, rem)
            fh.write(rng.bytes(cur * 1024 * 1024))
            rem -= cur


def test_one_gb_build_three_changes_and_3mb_limit(tmp_path: Path, keypair: tuple[str, str]) -> None:
    """Proves the < 3 MB limit for a 2 MB texture change in a 1 GB build and measures three change kinds."""
    priv_pem, pub_pem = keypair
    base_dir = tmp_path / "build_1gb_base"
    (base_dir / "packs").mkdir(parents=True)
    (base_dir / "config").mkdir(parents=True)

    # Real > 1 GB (1,040 MiB = 1,090.5 MB) build: 512 MiB monolithic game.pck + two 256 MiB world packs + 16 MiB exe.
    _write_deterministic_blob(base_dir / "game.pck", 512, seed=101)
    _write_deterministic_blob(base_dir / "packs" / "world_01.pck", 256, seed=102)
    _write_deterministic_blob(base_dir / "packs" / "world_02.pck", 256, seed=103)
    _write_deterministic_blob(base_dir / "game.x86_64", 16, seed=104)
    if os.name != "nt":
        (base_dir / "game.x86_64").chmod(0o755)
    (base_dir / "config" / "settings.json").write_text('{"version":"1.0.0","lod_bias":1.0}\n', encoding="utf-8")

    def _clone_hardlinked(dst: Path) -> None:
        if dst.exists():
            shutil.rmtree(dst)
        for dirpath, _dirnames, filenames in os.walk(base_dir):
            cur = Path(dirpath)
            rel_dir = cur.relative_to(base_dir)
            (dst / rel_dir).mkdir(parents=True, exist_ok=True)
            for name in filenames:
                os.link(cur / name, dst / rel_dir / name)

    rng_edit = np.random.default_rng(777)
    rows: list[dict[str, Any]] = []

    # Change 1: Replace one 2 MB (2,097,152 B) incompressible texture inside the 512 MiB game.pck,
    # shifting all remaining ~310 MiB by +4,096 B AND updating both the header and trailing directory.
    new_tex = tmp_path / "build_new_tex"
    _clone_hardlinked(new_tex)
    (new_tex / "game.pck").unlink()
    tex_offset = 200 * 1024 * 1024
    tex_size = 2 * 1024 * 1024
    with (base_dir / "game.pck").open("rb") as src_fh, (new_tex / "game.pck").open("wb") as dst_fh:
        head = bytearray(src_fh.read(64))
        head[0:8] = b"GDPC_V4!"  # simulate header update at start of PCK
        dst_fh.write(head)
        rem = tex_offset - 64
        while rem > 0:
            blk = src_fh.read(min(4 * 1024 * 1024, rem))
            dst_fh.write(blk)
            rem -= len(blk)
        src_fh.seek(tex_offset + tex_size)
        dst_fh.write(rng_edit.bytes(tex_size + 4096))  # 2 MiB new texture + 4 KiB size growth shifting the rest
        while blk := src_fh.read(4 * 1024 * 1024):
            dst_fh.write(blk)
        dst_fh.write(b"UPDATED_PCK_DIR_ENTRY_TAIL_32B!!")  # simulate trailing PCK directory change

    p1 = tmp_path / "change1_texture_2mb.aaapatch"
    m1 = patch.make_patch(base_dir, new_tex, p1, private_key_pem=priv_pem, from_version="1.0.0", to_version="1.0.1")
    assert m1["old_bytes"] >= 1024 * 1024 * 1024
    assert m1["patch_bytes"] < 3 * 1000 * 1000, f"2 MB texture patch exceeded 3 MB limit: {m1['patch_bytes']} B"
    work1 = tmp_path / "work_change1"
    _clone_hardlinked(work1)
    a1 = patch.apply_patch(p1, work1, public_key_pem=pub_pem)
    assert a1["ok"] and a1["new_build_sha256"] == m1["new_build_sha256"]
    assert patch.hash_build(work1)[0] == patch.hash_build(new_tex)[0]
    rows.append({"kind": "2 MiB texture swap (+4 KiB shift in 512 MiB PCK)", "make": m1, "apply": a1})
    shutil.rmtree(new_tex)
    shutil.rmtree(work1)

    # Change 2: Small script/config hotfix (16 KiB config edit + 32 KiB script patch inside game.pck).
    new_cfg = tmp_path / "build_new_cfg"
    _clone_hardlinked(new_cfg)
    (new_cfg / "config" / "settings.json").unlink()
    (new_cfg / "config" / "settings.json").write_text(
        json.dumps({"version": "1.0.2", "tuning": {f"k{i}": i * 0.25 for i in range(600)}}, sort_keys=True),
        encoding="utf-8",
    )
    (new_cfg / "game.pck").unlink()
    script_off = 50 * 1024 * 1024
    with (base_dir / "game.pck").open("rb") as src_fh, (new_cfg / "game.pck").open("wb") as dst_fh:
        rem = script_off
        while rem > 0:
            blk = src_fh.read(min(4 * 1024 * 1024, rem))
            dst_fh.write(blk)
            rem -= len(blk)
        src_fh.seek(script_off + 32_768)
        dst_fh.write(rng_edit.bytes(32_768 + 512))
        while blk := src_fh.read(4 * 1024 * 1024):
            dst_fh.write(blk)

    p2 = tmp_path / "change2_hotfix.aaapatch"
    m2 = patch.make_patch(base_dir, new_cfg, p2, private_key_pem=priv_pem, from_version="1.0.0", to_version="1.0.2")
    assert m2["patch_bytes"] < 512 * 1024
    work2 = tmp_path / "work_change2"
    _clone_hardlinked(work2)
    a2 = patch.apply_patch(p2, work2, public_key_pem=pub_pem)
    assert a2["ok"] and patch.hash_build(work2)[0] == patch.hash_build(new_cfg)[0]
    rows.append({"kind": "Script + config hotfix (32 KiB + 16 KiB)", "make": m2, "apply": a2})
    shutil.rmtree(new_cfg)
    shutil.rmtree(work2)

    # Change 3: Add a new 4 MiB signed add-on content pack to the 1 GB build.
    new_dlc = tmp_path / "build_new_dlc"
    _clone_hardlinked(new_dlc)
    dlc_src = tmp_path / "dlc_01_src"
    dlc_src.mkdir()
    (dlc_src / "level_mesh.bin").write_bytes(rng_edit.bytes(4 * 1024 * 1024))
    (dlc_src / "manifest_info.txt").write_text("Add-on level pack 01\n", encoding="utf-8")
    patch.make_pack(
        dlc_src,
        new_dlc / "packs" / "dlc_01.pck",
        pack_id="dlc_01",
        version="1.0.0",
        private_key_pem=priv_pem,
        game_version="1.0.3",
    )
    (new_dlc / "config" / "settings.json").unlink()
    (new_dlc / "config" / "settings.json").write_text('{"version":"1.0.3","packs":["dlc_01"]}\n', encoding="utf-8")

    p3 = tmp_path / "change3_addon_pack.aaapatch"
    m3 = patch.make_patch(base_dir, new_dlc, p3, private_key_pem=priv_pem, from_version="1.0.0", to_version="1.0.3")
    assert m3["patch_bytes"] < 4_500_000
    work3 = tmp_path / "work_change3"
    _clone_hardlinked(work3)
    a3 = patch.apply_patch(p3, work3, public_key_pem=pub_pem)
    assert a3["ok"] and patch.hash_build(work3)[0] == patch.hash_build(new_dlc)[0]
    rows.append({"kind": "New 4 MiB signed add-on pack", "make": m3, "apply": a3})
    shutil.rmtree(new_dlc)
    shutil.rmtree(work3)

    print("\n1 GB build patch proof table:")
    for r in rows:
        mk, ap = r["make"], r["apply"]
        print(
            f"  {r['kind']}: old={mk['old_bytes'] / 1e6:.1f} MB | patch={mk['patch_bytes'] / 1e6:.3f} MB "
            f"({mk['patch_bytes']} B) | make={mk['elapsed_ms']:.1f} ms | apply={ap['elapsed_ms']:.1f} ms"
        )


@pytest.mark.godot
def test_godot_pack_loader_check(tmp_path: Path, keypair: tuple[str, str]) -> None:
    """Runs Godot headless on addons/aaa_packs/pack_check.gd and verifies Python<->Godot signed PCK interop."""
    priv_pem, pub_pem = keypair
    work_dir = tmp_path / "pack_work"
    work_dir.mkdir(parents=True)
    (work_dir / "py_pub.pem").write_text(pub_pem, encoding="utf-8")

    py_src = tmp_path / "py_dlc_src"
    (py_src / "sub").mkdir(parents=True)
    (py_src / "hello.txt").write_text("hello from python signed pck", encoding="utf-8")
    (py_src / "sub" / "data.bin").write_bytes(bytes(range(256)))
    patch.make_pack(
        py_src,
        work_dir / "py_dlc.pck",
        pack_id="py_dlc",
        version="1.0.0",
        private_key_pem=priv_pem,
        game_version="1.0.0",
    )

    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=tmp_path / "artifacts")
    lines = Platform(settings).build("res://addons/aaa_packs/pack_check.gd", [str(work_dir)])["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD PACKS "))
    report = dict(json.loads(line[len("BUILD PACKS ") :]))

    assert report["ok"], report
    assert report["python_pack"]["ok"] and not report["python_pack"].get("skipped")
    assert report["python_pack"]["text"] == "hello from python signed pck"
    assert report["godot_pck"]["ok"] and report["godot_pck"]["content_ok"]
    assert report["zip_pack"]["ok"] and report["zip_pack"]["text"] == "zip pack ok"
    assert report["refusals"]["ok"]
    assert report["refusals"]["outside_not_mounted"]
    assert report["refusals"]["sibling_not_mounted"]
    assert report["refusals"]["trav_not_mounted"]
    assert report["refusals"]["poly_not_mounted"]
    assert report["reentrancy"]["ok"]
    assert report["two_instances"]["ok"]
    assert report["debug_view"]["ok"] and not report["debug_view"]["idle_processing"]
    # Budget: mounting a pack in 50 ms on a 2020 desktop core (test allows 2x = 100 ms).
    assert 0.0 <= float(report["load_ms"]) <= 100.0, report
    assert int(report["memory_bytes"]) >= 0


@pytest.mark.parametrize("operation", ["build", "pack"])
def test_incomplete_scan_cannot_produce_a_partial_release(
    tmp_path: Path, keypair: tuple[str, str], monkeypatch: pytest.MonkeyPatch, operation: str
) -> None:
    src = tmp_path / "content"
    nested = src / "levels"
    nested.mkdir(parents=True)
    (src / "intro.txt").write_bytes(b"intro")
    (nested / "one.txt").write_bytes(b"level")
    scan = os.scandir

    def unreadable(path: Any) -> Any:
        if path == nested or path == str(nested):
            raise PermissionError("unreadable levels")
        return scan(path)

    monkeypatch.setattr(os, "scandir", unreadable)
    with pytest.raises(PermissionError, match="unreadable levels"):
        if operation == "build":
            patch.hash_build(src)
        else:
            patch.make_pack(src, tmp_path / "dlc.pck", pack_id="dlc", version="1", private_key_pem=keypair[0])


def _interrupt_install(tmp_path: Path, keypair: tuple[str, str], stage: str) -> tuple[Path, Path]:
    old, new = tmp_path / "old", tmp_path / "new"
    for root in (old, new):
        root.mkdir()
        (root / "app").write_text(root.name)
        (root / ".app.aaa_swap").write_text("keep the nearby file")
        (root / "notes.aaa_swap").write_text("keep the user's notes")
    pf = tmp_path / "update.aaapatch"
    patch.make_patch(old, new, pf, private_key_pem=keypair[0], from_version="1", to_version="2")

    def stop(current: str) -> None:
        if current == stage:
            raise _PowerLoss(stage)

    with pytest.raises(_PowerLoss):
        patch.apply_patch(pf, old, public_key_pem=keypair[1], _fault_hook=stop)
    return old, new


@pytest.mark.parametrize("damage", ["missing", "broken", "shape", "digest", "paths", "state"])
def test_bad_journal_preserves_recovery_material(tmp_path: Path, keypair: tuple[str, str], damage: str) -> None:
    old, _ = _interrupt_install(tmp_path, keypair, "before_cleanup")
    tx = old / patch.TX_DIR_NAME
    path = tx / patch.JOURNAL_NAME
    data = json.loads(path.read_bytes())
    if damage == "missing":
        path.unlink()
    elif damage == "broken":
        path.write_bytes(b"{")
    elif damage == "shape":
        path.write_bytes(b"[]")
    else:
        if damage == "digest":
            del data["old_build_sha256"]
        elif damage == "paths":
            data["backed_up"] = [{}]
        else:
            data["state"] = "invalid"
        path.write_text(json.dumps(data))
    before = _tree_snapshot(tx)
    with pytest.raises(AaaError) as exc:
        patch.recover_build(old)
    assert exc.value.code == "tx_dirty"
    assert _tree_snapshot(tx) == before
    assert (tx / "backup" / "app").read_text() == "old"
    assert (old / "app").read_text() == "new"


@pytest.mark.parametrize("prefer", ["forward", "rollback"])
def test_verify_before_removing_backups(tmp_path: Path, keypair: tuple[str, str], prefer: str) -> None:
    old, new = _interrupt_install(tmp_path, keypair, "before_cleanup")
    unexpected = old / "unexpected"
    unexpected.write_text("intervening edit")
    with pytest.raises(AaaError) as exc:
        patch.recover_build(old, prefer=prefer)
    assert exc.value.code == "tx_dirty"
    tx = old / patch.TX_DIR_NAME
    assert (tx / "backup" / "app").read_text() == "old"
    assert (tx / patch.JOURNAL_NAME).is_file()
    unexpected.unlink()
    assert patch.recover_build(old, prefer=prefer)["ok"]
    assert (old / "app").read_text() == ("new" if prefer == "forward" else "old")
    if prefer == "forward":
        assert _tree_snapshot(old) == _tree_snapshot(new)
    assert not tx.exists()


def test_install_and_recovery_leave_unrelated_swap_files_alone(tmp_path: Path, keypair: tuple[str, str]) -> None:
    old, new = _interrupt_install(tmp_path, keypair, "after_commit")
    assert patch.recover_build(old)["ok"]
    assert _tree_snapshot(old) == _tree_snapshot(new)


def test_new_install_keeps_original_until_final_hash_passes(tmp_path: Path, keypair: tuple[str, str]) -> None:
    old, new = tmp_path / "old", tmp_path / "new"
    for root in (old, new):
        root.mkdir()
        (root / "app").write_text(root.name)
    pf = tmp_path / "install.aaapatch"
    patch.make_patch(old, new, pf, private_key_pem=keypair[0], from_version="1", to_version="2")

    def interfere(stage: str) -> None:
        if stage == "before_cleanup":
            (old / "extra").write_text("not in the release")

    with pytest.raises(AaaError) as exc:
        patch.apply_patch(pf, old, public_key_pem=keypair[1], _fault_hook=interfere)
    assert exc.value.code == "tx_dirty"
    assert (old / patch.TX_DIR_NAME / "backup" / "app").read_text() == "old"
    (old / "extra").unlink()
    assert patch.recover_build(old, prefer="rollback")["ok"]
    assert (old / "app").read_text() == "old"


@pytest.mark.parametrize("direction", ["forward", "rollback"])
@pytest.mark.parametrize("removed", [0, 1])
def test_resume_pruning_a_directory_becoming_a_file(
    tmp_path: Path, keypair: tuple[str, str], monkeypatch: pytest.MonkeyPatch, direction: str, removed: int
) -> None:
    old, new = tmp_path / "old", tmp_path / "new"
    folder, flat = (old, new) if direction == "forward" else (new, old)
    (folder / "data" / "sub").mkdir(parents=True)
    (folder / "data" / "sub" / "leaf").write_bytes(b"leaf")
    flat.mkdir()
    (flat / "data").write_bytes(b"flat")
    pf = tmp_path / "step.aaapatch"
    patch.make_patch(old, new, pf, private_key_pem=keypair[0], from_version="1", to_version="2")

    def interrupt(stage: str) -> None:
        if stage == ("after_commit" if direction == "forward" else "before_cleanup"):
            raise _PowerLoss(stage)

    with pytest.raises(_PowerLoss):
        patch.apply_patch(pf, old, public_key_pem=keypair[1], _fault_hook=interrupt)
    sync = patch._fsync_dir
    stop = old / "data" if removed else old / "data" / "sub"

    def fail_once(path: Path) -> None:
        if path == stop.resolve():
            raise OSError("sync interrupted")
        sync(path)

    with monkeypatch.context() as context:
        context.setattr(patch, "_fsync_dir", fail_once)
        with pytest.raises(OSError, match="sync interrupted"):
            patch.recover_build(old, prefer=direction)
    assert (old / "data").is_dir()
    assert not (old / "data" / "sub" / "leaf").exists()
    assert patch.recover_build(old, prefer=direction)["ok"]
    assert (old / "data").read_bytes() == b"flat"
