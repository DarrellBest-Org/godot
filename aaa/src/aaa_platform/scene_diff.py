"""Human-readable semantic diff and three-way merge for Godot text scenes (``.tscn``).

Reads and writes Godot 4 ``.tscn`` files directly in Python without launching Godot. Resource IDs
(``ExtResource`` / ``SubResource``), declaration order, ``load_steps`` and regenerated node ``unique_id``s
are normalized away so re-saved scenes report zero diff and concurrent edits to different nodes or properties
merge cleanly into a valid ``.tscn`` with non-colliding IDs and topological resource order.
"""

from __future__ import annotations

import hashlib
import math
import re
import tempfile
import time
from collections import deque
from collections.abc import Callable
from dataclasses import dataclass, field
from graphlib import CycleError, TopologicalSorter
from itertools import pairwise
from pathlib import Path
from typing import Any

from aaa_platform.errors import AaaError

_STR_RE = re.compile(r'"(?:\\.|[^"\\])*"')
_END_STR_RE = re.compile(r'^(?:\\.|[^"\\])*"')
_SIMPLE_ATTR_RE = re.compile(r'(\w+)=("(?:\\.|[^"\\])*"|[^\s"=]+)')
_SIMPLE_HEADER_RE = re.compile(r'^(?:\s*\w+=(?:"(?:\\.|[^"\\])*"|[^\s"=]+))*\s*$')
_TOKEN_RE = re.compile(r'"(?:\\.|[^"\\])*"|\b(ExtResource|SubResource)\(\s*(?:"((?:\\.|[^"\\])*)"|(\d+))\s*\)')
_NODEPATH_TOKEN_RE = re.compile(r'"(?:\\.|[^"\\])*"|\bNodePath\(\s*"((?:\\.|[^"\\])*)"\s*\)')
_FLOAT_EPS = 1e-5
_BUCKET_PAIR_CAP = 64


@dataclass
class ExtResource:
    id: str
    type: str
    path: str
    uid: str | None = None
    extra: dict[str, str] = field(default_factory=dict)

    @property
    def key(self) -> tuple[str, str]:
        return (self.type, self.path)


@dataclass
class SubResource:
    id: str
    type: str
    properties: dict[str, str] = field(default_factory=dict)
    extra: dict[str, str] = field(default_factory=dict)


@dataclass
class SceneNode:
    name: str
    parent: str | None
    type: str | None = None
    instance: str | None = None
    unique_id: int | None = None
    groups: list[str] = field(default_factory=list)
    node_paths: list[str] = field(default_factory=list)
    header_attrs: dict[str, str] = field(default_factory=dict)
    properties: dict[str, str] = field(default_factory=dict)

    @property
    def path(self) -> str:
        if self.parent is None:
            return "."
        return self.name if self.parent == "." else f"{self.parent}/{self.name}"

    @property
    def is_override(self) -> bool:
        """True for editable-instance / inherited child overrides (no type and no instance)."""
        return self.parent is not None and self.type is None and self.instance is None


@dataclass
class Connection:
    signal: str
    from_path: str
    to_path: str
    method: str
    extra: dict[str, str] = field(default_factory=dict)

    @property
    def key(self) -> tuple[str, str, str, str, str]:
        return (self.signal, self.from_path, self.to_path, self.method, self.extra.get("binds", ""))


@dataclass
class Scene:
    format: int = 3
    uid: str | None = None
    load_steps: int | None = None
    header_extra: dict[str, str] = field(default_factory=dict)
    ext_resources: list[ExtResource] = field(default_factory=list)
    sub_resources: list[SubResource] = field(default_factory=list)
    nodes: list[SceneNode] = field(default_factory=list)
    connections: list[Connection] = field(default_factory=list)
    editables: list[str] = field(default_factory=list)


# --- String, header and multiline-value helpers ------------------------------------------------------------


def _unescape(raw: str) -> str:
    inner = raw[1:-1] if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"' else raw
    if "\\" not in inner:
        return inner
    escapes = {"n": "\n", "t": "\t", "r": "\r", '"': '"', "\\": "\\"}
    out: list[str] = []
    i, n = 0, len(inner)
    while i < n:
        if inner[i] == "\\" and i + 1 < n:
            out.append(escapes.get(inner[i + 1], inner[i + 1]))
            i += 2
        else:
            out.append(inner[i])
            i += 1
    return "".join(out)


def _quote(text: str) -> str:
    esc = text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")
    return f'"{esc}"'


def _bracket_delta(text: str) -> int:
    return (
        (text.count("(") - text.count(")")) + (text.count("[") - text.count("]")) + (text.count("{") - text.count("}"))
    )


def _parse_header_attrs(text: str, source: str, lineno: int) -> dict[str, str]:
    """Parses ``key=value`` attributes inside a ``[tag ...]`` section header strictly."""
    if "(" not in text and "[" not in text and "{" not in text and _SIMPLE_HEADER_RE.match(text):
        return dict(_SIMPLE_ATTR_RE.findall(text))
    attrs: dict[str, str] = {}
    i, n = 0, len(text)
    while i < n:
        while i < n and text[i].isspace():
            i += 1
        if i >= n:
            break
        ks = i
        while i < n and text[i] != "=" and not text[i].isspace():
            i += 1
        key = text[ks:i]
        while i < n and text[i].isspace():
            i += 1
        if not key or i >= n or text[i] != "=":
            raise AaaError("bad_scene", f"{source}:{lineno}: malformed section header attribute near {key!r}.")
        i += 1
        while i < n and text[i].isspace():
            i += 1
        vs, depth, in_str = i, 0, False
        while i < n:
            ch = text[i]
            if in_str:
                if ch == "\\":
                    i += 2
                    continue
                if ch == '"':
                    in_str = False
            elif ch == '"':
                in_str = True
            elif ch in "([{":
                depth += 1
            elif ch in ")]}":
                depth -= 1
                if depth < 0:
                    raise AaaError("bad_scene", f"{source}:{lineno}: unbalanced delimiter in header attribute {key!r}.")
            elif ch.isspace() and depth == 0:
                break
            i += 1
        if in_str or depth != 0 or i == vs:
            raise AaaError("bad_scene", f"{source}:{lineno}: malformed value for header attribute {key!r}.")
        attrs[key] = text[vs:i]
    return attrs


def _scan_value_line(chunk: str, in_string: bool, depth: int) -> tuple[bool, int]:
    """Updates multiline ``(in_string, depth)`` across one property value line."""
    if not in_string and '"' not in chunk:
        return False, depth + _bracket_delta(chunk)
    pos = 0
    if in_string:
        match = _END_STR_RE.match(chunk)
        if not match:
            return True, depth
        pos = match.end()
    stripped = _STR_RE.sub("", chunk[pos:])
    q = stripped.find('"')
    if q != -1:
        return True, depth + _bracket_delta(stripped[:q])
    return False, depth + _bracket_delta(stripped)


# --- Parser and serializer ---------------------------------------------------------------------------------


def parse_scene(text: str, *, source: str = "<scene>") -> Scene:
    """Parses a Godot 4 ``.tscn`` text scene into a ``Scene`` without launching Godot."""
    scene, saw_header = Scene(), False
    current_props: dict[str, str] | None = None
    lines = text.splitlines()
    idx, total = 0, len(lines)

    while idx < total:
        line = lines[idx]
        idx += 1
        if not line or line[0] == ";":
            continue
        if line[0] == "[":
            stripped = line.rstrip()
            if not stripped.endswith("]"):
                raise AaaError("bad_scene", f"{source}:{idx}: unclosed section header {stripped!r}.")
            body = stripped[1:-1].strip()
            space = body.find(" ")
            tag = body if space == -1 else body[:space]
            attrs = {} if space == -1 else _parse_header_attrs(body[space + 1 :], source, idx)
            current_props = None
            if tag == "gd_scene":
                saw_header = True
                try:
                    scene.format = int(attrs.pop("format", "3"))
                    if "load_steps" in attrs:
                        scene.load_steps = int(attrs.pop("load_steps"))
                except ValueError as err:
                    raise AaaError("bad_scene", f"{source}:{idx}: invalid gd_scene header: {err}.") from None
                scene.uid = _unescape(attrs.pop("uid")) if "uid" in attrs else None
                scene.header_extra = attrs
            elif tag == "ext_resource":
                rid, rtype, rpath = (
                    _unescape(attrs.pop("id", "")),
                    _unescape(attrs.pop("type", "")),
                    _unescape(attrs.pop("path", "")),
                )
                if not rid or not rpath:
                    raise AaaError("bad_scene", f"{source}:{idx}: ext_resource missing id or path.")
                uid = _unescape(attrs.pop("uid")) if "uid" in attrs else None
                scene.ext_resources.append(ExtResource(id=rid, type=rtype, path=rpath, uid=uid, extra=attrs))
            elif tag == "sub_resource":
                rid, rtype = _unescape(attrs.pop("id", "")), _unescape(attrs.pop("type", ""))
                if not rid or not rtype:
                    raise AaaError("bad_scene", f"{source}:{idx}: sub_resource missing id or type.")
                sub = SubResource(id=rid, type=rtype, extra=attrs)
                scene.sub_resources.append(sub)
                current_props = sub.properties
            elif tag == "node":
                name_raw = attrs.pop("name", None)
                if name_raw is None:
                    raise AaaError("bad_scene", f"{source}:{idx}: node missing name.")
                uid_int: int | None = None
                if "unique_id" in attrs:
                    try:
                        uid_int = int(attrs.pop("unique_id"))
                    except ValueError:
                        raise AaaError("bad_scene", f"{source}:{idx}: invalid unique_id.") from None
                groups = [_unescape(m.group(0)) for m in _STR_RE.finditer(attrs.pop("groups", ""))]
                node_paths = [_unescape(m.group(0)) for m in _STR_RE.finditer(attrs.pop("node_paths", ""))]
                node = SceneNode(
                    name=_unescape(name_raw),
                    parent=_unescape(attrs.pop("parent")) if "parent" in attrs else None,
                    type=_unescape(attrs.pop("type")) if "type" in attrs else None,
                    instance=attrs.pop("instance", None),
                    unique_id=uid_int,
                    groups=groups,
                    node_paths=node_paths,
                    header_attrs=attrs,
                )
                scene.nodes.append(node)
                current_props = node.properties
            elif tag == "connection":
                sig, frm, to, method = (_unescape(attrs.pop(k, "")) for k in ("signal", "from", "to", "method"))
                if not sig or not method:
                    raise AaaError("bad_scene", f"{source}:{idx}: connection missing signal or method.")
                scene.connections.append(Connection(signal=sig, from_path=frm, to_path=to, method=method, extra=attrs))
            elif tag == "editable":
                ep = _unescape(attrs.get("path", ""))
                if not ep:
                    raise AaaError("bad_scene", f"{source}:{idx}: editable missing path.")
                scene.editables.append(ep)
            else:
                raise AaaError("bad_scene", f"{source}:{idx}: unsupported section [{tag}].")
            continue

        if current_props is None:
            if line.strip():
                raise AaaError("bad_scene", f"{source}:{idx}: unexpected line outside a section: {line!r}.")
            continue
        sep = line.find(" = ")
        if sep == -1:
            if line.strip():
                raise AaaError("bad_scene", f"{source}:{idx}: malformed property line: {line!r}.")
            continue
        key, val_first = line[:sep].strip(), line[sep + 3 :]
        in_str, depth = _scan_value_line(val_first, False, 0)
        if not in_str and depth <= 0:
            current_props[key] = val_first
            continue
        chunks, start_line = [val_first], idx
        while in_str or depth > 0:
            if idx >= total:
                raise AaaError("bad_scene", f"{source}:{start_line}: unclosed multiline value for {key!r}.")
            nxt = lines[idx]
            idx += 1
            chunks.append(nxt)
            in_str, depth = _scan_value_line(nxt, in_str, depth)
        current_props[key] = "\n".join(chunks)

    if not saw_header:
        raise AaaError("bad_scene", f"{source}: missing [gd_scene ...] header.")
    return scene


def _header(tag: str, pairs: list[tuple[str, str]], extra: dict[str, str] | None = None) -> str:
    parts = [tag, *(f"{k}={v}" for k, v in pairs)]
    if extra:
        parts.extend(f"{k}={v}" for k, v in extra.items())
    return "[" + " ".join(parts) + "]"


def serialize_scene(scene: Scene) -> str:
    """Serializes a ``Scene`` back into a valid Godot 4 ``.tscn`` file."""
    blocks: list[str] = []
    hdr: list[tuple[str, str]] = []
    if scene.load_steps is not None:
        hdr.append(("load_steps", str(1 + len(scene.ext_resources) + len(scene.sub_resources))))
    hdr.append(("format", str(scene.format)))
    if scene.uid is not None:
        hdr.append(("uid", _quote(scene.uid)))
    blocks.append(_header("gd_scene", hdr, scene.header_extra))

    if scene.ext_resources:
        ext_lines = []
        for e in scene.ext_resources:
            p = [("type", _quote(e.type))]
            if e.uid is not None:
                p.append(("uid", _quote(e.uid)))
            p += [("path", _quote(e.path)), ("id", _quote(e.id))]
            ext_lines.append(_header("ext_resource", p, e.extra))
        blocks.append("\n".join(ext_lines))

    for s in scene.sub_resources:
        lines = [_header("sub_resource", [("type", _quote(s.type)), ("id", _quote(s.id))], s.extra)]
        lines.extend(f"{k} = {v}" for k, v in s.properties.items())
        blocks.append("\n".join(lines))

    for n in scene.nodes:
        p = [("name", _quote(n.name))]
        if n.type is not None:
            p.append(("type", _quote(n.type)))
        if n.parent is not None:
            p.append(("parent", _quote(n.parent)))
        if n.unique_id is not None:
            p.append(("unique_id", str(n.unique_id)))
        if n.groups:
            p.append(("groups", "[" + ", ".join(_quote(g) for g in n.groups) + "]"))
        if n.node_paths:
            p.append(("node_paths", "PackedStringArray(" + ", ".join(_quote(np) for np in n.node_paths) + ")"))
        if n.instance is not None:
            p.append(("instance", n.instance))
        lines = [_header("node", p, n.header_attrs)]
        lines.extend(f"{k} = {v}" for k, v in n.properties.items())
        blocks.append("\n".join(lines))

    if scene.connections:
        blocks.append(
            "\n".join(
                _header(
                    "connection",
                    [
                        ("signal", _quote(c.signal)),
                        ("from", _quote(c.from_path)),
                        ("to", _quote(c.to_path)),
                        ("method", _quote(c.method)),
                    ],
                    c.extra,
                )
                for c in scene.connections
            )
        )
    if scene.editables:
        blocks.append("\n".join(f"[editable path={_quote(p)}]" for p in scene.editables))
    return "\n\n".join(blocks) + "\n"


# --- Resource reference helpers, NodePath math & spatial parsing -------------------------------------------


def _rewrite_refs(
    value: str,
    ext_fn: Callable[[str], str] | None = None,
    sub_fn: Callable[[str], str] | None = None,
) -> str:
    if "Resource(" not in value:
        return value

    def _sub(m: re.Match[str]) -> str:
        kind = m.group(1)
        if kind is None:
            return m.group(0)
        rid = _unescape(m.group(2)) if m.group(2) is not None else m.group(3)
        if kind == "ExtResource" and ext_fn is not None:
            return ext_fn(rid)
        if kind == "SubResource" and sub_fn is not None:
            return sub_fn(rid)
        return m.group(0)

    return _TOKEN_RE.sub(_sub, value)


def _cached_rewriter(
    ext_fn: Callable[[str], str] | None = None,
    sub_fn: Callable[[str], str] | None = None,
) -> Callable[[str], str]:
    cache: dict[str, str] = {}

    def apply(value: str) -> str:
        if "Resource(" not in value:
            return value
        got = cache.get(value)
        if got is None:
            got = _rewrite_refs(value, ext_fn=ext_fn, sub_fn=sub_fn)
            cache[value] = got
        return got

    return apply


def _find_refs(value: str) -> tuple[list[str], list[str]]:
    if "Resource(" not in value:
        return [], []
    exts: list[str] = []
    subs: list[str] = []
    for m in _TOKEN_RE.finditer(value):
        if m.group(1) is None:
            continue
        rid = _unescape(m.group(2)) if m.group(2) is not None else m.group(3)
        (exts if m.group(1) == "ExtResource" else subs).append(rid)
    return exts, subs


def _ext_token(ext_by_id: dict[str, ExtResource], rid: str) -> str:
    ext = ext_by_id.get(rid)
    return f"Ext({ext.type}:{ext.path})" if ext is not None else f'ExtResource("{rid}")'


def _sub_digests(scene: Scene, ext_by_id: dict[str, ExtResource]) -> dict[str, str]:
    """Bottom-up SHA-256 digest of each sub-resource, invariant to IDs and declaration order."""
    sub_by_id = {s.id: s for s in scene.sub_resources}
    digests: dict[str, str] = {}
    visiting: set[str] = set()

    def compute(sid: str) -> str:
        if sid in digests:
            return digests[sid]
        sub = sub_by_id.get(sid)
        if sub is None or sid in visiting:
            return f"missing:{sid}"
        visiting.add(sid)
        h = hashlib.sha256()
        h.update(f"{sub.type}\0".encode())
        for k in sorted(sub.extra):
            h.update(f"@{k}={sub.extra[k]}\0".encode())
        for k in sorted(sub.properties):
            c = _rewrite_refs(
                sub.properties[k],
                ext_fn=lambda r: _ext_token(ext_by_id, r),
                sub_fn=lambda r: f"Sub({compute(r)})",
            )
            h.update(f"{k}={c}\0".encode())
        visiting.remove(sid)
        digests[sid] = h.hexdigest()[:16]
        return digests[sid]

    for sub in scene.sub_resources:
        compute(sub.id)
    return digests


def _resolve_node_path(owner_path: str, rel: str) -> tuple[str | None, str]:
    """Resolves a relative ``NodePath`` string from ``owner_path`` to ``(scene_node_path, :subprop)``."""
    colon = rel.find(":")
    node_part, subprop = (rel, "") if colon == -1 else (rel[:colon], rel[colon:])
    if not node_part or node_part.startswith("/") or node_part.startswith("%"):
        return None, subprop
    segs = [] if owner_path == "." else owner_path.split("/")
    for part in node_part.split("/"):
        if part in ("", "."):
            continue
        if part == "..":
            if not segs:
                return None, subprop
            segs.pop()
        else:
            segs.append(part)
    return ("." if not segs else "/".join(segs)), subprop


def _relative_node_path(from_path: str, to_path: str) -> str:
    fp = [] if from_path == "." else from_path.split("/")
    tp = [] if to_path == "." else to_path.split("/")
    k = 0
    while k < len(fp) and k < len(tp) and fp[k] == tp[k]:
        k += 1
    rel = "/".join([".."] * (len(fp) - k) + tp[k:])
    return rel or "."


def _join_path(base: str, sub: str) -> str:
    if not sub:
        return base
    return sub if base == "." else f"{base}/{sub}"


def _parse_floats_call(raw: str, prefix: str, count: int) -> tuple[float, ...] | None:
    s = raw.strip()
    if not (s.startswith(prefix + "(") and s.endswith(")")):
        return None
    parts = s[len(prefix) + 1 : -1].split(",")
    if len(parts) != count:
        return None
    try:
        return tuple(float(p) for p in parts)
    except ValueError:
        return None


def _parse_transform(
    raw: str | None, *, fallback_dim: int | None = None
) -> tuple[int, tuple[float, ...], tuple[float, ...]] | None:
    if raw is None:
        if fallback_dim == 3:
            return 3, (1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0), (0.0, 0.0, 0.0)
        return (2, (1.0, 0.0, 0.0, 1.0), (0.0, 0.0)) if fallback_dim == 2 else None
    t3 = _parse_floats_call(raw, "Transform3D", 12)
    if t3 is not None:
        return 3, t3[:9], t3[9:]
    t2 = _parse_floats_call(raw, "Transform2D", 6)
    return (2, t2[:4], t2[4:]) if t2 is not None else None


def _parse_vector(raw: str | None, *, fallback_dim: int | None = None) -> tuple[float, ...] | None:
    if raw is None:
        return (0.0,) * fallback_dim if fallback_dim in (2, 3) else None
    return _parse_floats_call(raw, "Vector3", 3) or _parse_floats_call(raw, "Vector2", 2)


def _floats_close(a: tuple[float, ...], b: tuple[float, ...]) -> bool:
    return len(a) == len(b) and all(abs(x - y) <= _FLOAT_EPS for x, y in zip(a, b, strict=True))


def _fmt_vec(vec: tuple[float, ...]) -> str:
    def num(v: float) -> str:
        if abs(v) < 1e-6:
            return "0"
        s = f"{v:.4f}".rstrip("0").rstrip(".")
        return "0" if s == "-0" else s

    return "(" + ", ".join(num(v) for v in vec) + ")"


# --- Semantic scene indexing and matching ------------------------------------------------------------------


@dataclass
class _SceneIndex:
    scene: Scene
    ext_by_id: dict[str, ExtResource]
    sub_by_id: dict[str, SubResource]
    sub_digests: dict[str, str]
    node_paths: list[str]
    path_to_idx: dict[str, int]
    parent_idx: list[int | None]
    parent_subpath: list[str]
    children: list[list[int]]
    depths: list[int]
    uid_to_idx: dict[int, int]
    canon_instances: list[str | None]
    canon_props: list[dict[str, str]]
    sub_users: dict[str, list[str]]


def _node_label(node: SceneNode) -> str:
    return node.name if node.parent is None else node.path


def _find_anchor(path: str, path_to_idx: dict[str, int]) -> tuple[int | None, str]:
    """Resolves ``path`` to ``(anchor_node_idx, relative_subpath)`` inside instanced/inherited sub-scenes."""
    if path in path_to_idx:
        return path_to_idx[path], ""
    if "/" in path:
        cur = path
        tail: list[str] = []
        while "/" in cur:
            cur, seg = cur.rsplit("/", 1)
            tail.append(seg)
            if cur in path_to_idx:
                return path_to_idx[cur], "/".join(reversed(tail))
    if "." in path_to_idx:
        return path_to_idx["."], path
    return None, path


def _index_scene(scene: Scene) -> _SceneIndex:
    ext_by_id = {e.id: e for e in scene.ext_resources}
    sub_by_id = {s.id: s for s in scene.sub_resources}
    digests = _sub_digests(scene, ext_by_id)
    canon_val = _cached_rewriter(
        ext_fn=lambda r: _ext_token(ext_by_id, r),
        sub_fn=lambda r: f"Sub({digests.get(r, r)})",
    )
    n = len(scene.nodes)
    node_paths: list[str] = []
    path_to_idx: dict[str, int] = {}
    parent_idx: list[int | None] = [None] * n
    parent_subpath: list[str] = [""] * n
    children: list[list[int]] = [[] for _ in range(n)]
    depths: list[int] = [0] * n
    uid_to_idx: dict[int, int] = {}
    dup_uids: set[int] = set()
    canon_instances: list[str | None] = [None] * n
    canon_props: list[dict[str, str]] = []
    sub_users: dict[str, list[str]] = {}

    for i, node in enumerate(scene.nodes):
        p = node.path
        node_paths.append(p)
        path_to_idx[p] = i
        # Override nodes share internal sub-scene unique_ids across instances; only index unique non-override IDs.
        if node.unique_id is not None and not node.is_override:
            if node.unique_id in uid_to_idx:
                dup_uids.add(node.unique_id)
            else:
                uid_to_idx[node.unique_id] = i
        if node.instance is not None:
            canon_instances[i] = canon_val(node.instance)
        cprops: dict[str, str] = {}
        lbl = _node_label(node)
        for k, v in node.properties.items():
            cprops[k] = canon_val(v)
            if "SubResource(" in v:
                for sid in _find_refs(v)[1]:
                    sub_users.setdefault(sid, []).append(f"{lbl}.{k}")
        canon_props.append(cprops)

    for uid in dup_uids:
        uid_to_idx.pop(uid, None)

    for sr in scene.sub_resources:
        parent_labels = sub_users.get(sr.id)
        if not parent_labels:
            continue
        for v in sr.properties.values():
            if "SubResource(" in v:
                for child_sid in _find_refs(v)[1]:
                    if child_sid not in sub_users:
                        sub_users[child_sid] = list(parent_labels)

    for i, node in enumerate(scene.nodes):
        if node.parent is not None:
            pidx, subp = _find_anchor(node.parent, path_to_idx)
            parent_idx[i] = pidx
            parent_subpath[i] = subp
            if pidx is not None:
                children[pidx].append(i)
                depths[i] = depths[pidx] + 1

    return _SceneIndex(
        scene,
        ext_by_id,
        sub_by_id,
        digests,
        node_paths,
        path_to_idx,
        parent_idx,
        parent_subpath,
        children,
        depths,
        uid_to_idx,
        canon_instances,
        canon_props,
        sub_users,
    )


@dataclass
class _SceneMatch:
    idx_a: _SceneIndex
    idx_b: _SceneIndex
    node_a_to_b: dict[int, int]
    node_b_to_a: dict[int, int]
    sub_a_to_b: dict[str, str]
    sub_b_to_a: dict[str, str]


def _nodes_compatible(ia: _SceneIndex, a: int, ib: _SceneIndex, b: int) -> bool:
    return (
        ia.scene.nodes[a].type == ib.scene.nodes[b].type
        and ia.canon_instances[a] == ib.canon_instances[b]
        and ia.parent_subpath[a] == ib.parent_subpath[b]
    )


def _pair_bucket(
    ia: _SceneIndex, ib: _SceneIndex, cand_a: list[int], cand_b: list[int], *, allow_empty_unique: bool
) -> list[tuple[int, int]]:
    if not cand_a or not cand_b:
        return []
    pairs: list[tuple[int, int]] = []
    used_a: set[int] = set()
    used_b: set[int] = set()

    def sig(ix: _SceneIndex, i: int) -> tuple[Any, ...] | None:
        props = ix.canon_props[i]
        ch = tuple(sorted((ix.parent_subpath[c], ix.scene.nodes[c].name) for c in ix.children[i]))
        gr = tuple(sorted(ix.scene.nodes[i].groups))
        if not props and not ch and not gr and ix.canon_instances[i] is None:
            return None
        return (tuple(sorted(props.items())), ch, gr)

    by_sig_b: dict[tuple[Any, ...], deque[int]] = {}
    for b in cand_b:
        s = sig(ib, b)
        if s is not None:
            by_sig_b.setdefault(s, deque()).append(b)
    for a in cand_a:
        s = sig(ia, a)
        if s is not None and s in by_sig_b and by_sig_b[s]:
            b = by_sig_b[s].popleft()
            pairs.append((a, b))
            used_a.add(a)
            used_b.add(b)

    rem_a = [a for a in cand_a if a not in used_a]
    rem_b = [b for b in cand_b if b not in used_b]
    if not rem_a or not rem_b:
        return pairs
    if allow_empty_unique and len(rem_a) == 1 and len(rem_b) == 1:
        a, b = rem_a[0], rem_b[0]
        if not ia.canon_props[a] and not ib.canon_props[b] and not ia.children[a] and not ib.children[b]:
            return [*pairs, (a, b)]
    if len(rem_a) > _BUCKET_PAIR_CAP or len(rem_b) > _BUCKET_PAIR_CAP:
        return pairs

    scored: list[tuple[float, int, int, int]] = []
    for a in rem_a:
        pa = ia.canon_props[a]
        ca = {(ia.parent_subpath[c], ia.scene.nodes[c].name) for c in ia.children[a]}
        ga = set(ia.scene.nodes[a].groups)
        for b in rem_b:
            pb = ib.canon_props[b]
            cb = {(ib.parent_subpath[c], ib.scene.nodes[c].name) for c in ib.children[b]}
            gb = set(ib.scene.nodes[b].groups)
            shared = sum(1 for k, v in pa.items() if pb.get(k) == v) + len(ca & cb) + len(ga & gb)
            total = len(pa) + len(pb) + len(ca) + len(cb) + len(ga) + len(gb)
            union = total - shared
            sim = (shared / union) if union else (1.0 if ia.canon_instances[a] is not None else 0.0)
            if (shared > 0 or ia.canon_instances[a] is not None) and sim >= 0.5:
                scored.append((sim, shared, a, b))
    scored.sort(key=lambda t: (-t[0], -t[1], t[2], t[3]))
    for _, _, a, b in scored:
        if a not in used_a and b not in used_b:
            pairs.append((a, b))
            used_a.add(a)
            used_b.add(b)
    return pairs


def _match_sub_resources(
    ia: _SceneIndex, ib: _SceneIndex, node_a_to_b: dict[int, int]
) -> tuple[dict[str, str], dict[str, str]]:
    a_to_b: dict[str, str] = {}
    b_to_a: dict[str, str] = {}

    def pair(sa: str, sb: str) -> None:
        if sa not in a_to_b and sb not in b_to_a:
            a_to_b[sa] = sb
            b_to_a[sb] = sa

    def more() -> bool:
        return len(a_to_b) < len(ia.scene.sub_resources) and len(b_to_a) < len(ib.scene.sub_resources)

    for s in ia.scene.sub_resources:
        sb = ib.sub_by_id.get(s.id)
        if sb is not None and ia.sub_digests[s.id] == ib.sub_digests[sb.id]:
            pair(s.id, sb.id)

    if more():
        by_b_site: dict[tuple[int, str, str], deque[str]] = {}
        for nb_idx, node in enumerate(ib.scene.nodes):
            for prop, val in node.properties.items():
                if "SubResource(" in val:
                    for sid in _find_refs(val)[1]:
                        if sid not in b_to_a and sid in ib.sub_by_id:
                            by_b_site.setdefault((nb_idx, prop, ib.sub_digests[sid]), deque()).append(sid)
        for na_idx, nb_idx in node_a_to_b.items():
            for prop, val in ia.scene.nodes[na_idx].properties.items():
                if "SubResource(" in val:
                    for sid in _find_refs(val)[1]:
                        if sid in a_to_b or sid not in ia.sub_by_id:
                            continue
                        q = by_b_site.get((nb_idx, prop, ia.sub_digests[sid]))
                        while q and q[0] in b_to_a:
                            q.popleft()
                        if q:
                            pair(sid, q.popleft())

    if more():
        by_dig_b: dict[str, deque[str]] = {}
        for s in ib.scene.sub_resources:
            if s.id not in b_to_a:
                by_dig_b.setdefault(ib.sub_digests[s.id], deque()).append(s.id)
        for s in ia.scene.sub_resources:
            if s.id in a_to_b:
                continue
            q = by_dig_b.get(ia.sub_digests[s.id])
            while q and q[0] in b_to_a:
                q.popleft()
            if q:
                pair(s.id, q.popleft())

    if more():
        prop_q: deque[tuple[dict[str, str], dict[str, str]]] = deque(
            (ia.scene.nodes[a].properties, ib.scene.nodes[b].properties) for a, b in node_a_to_b.items()
        )
        prop_q.extend((ia.sub_by_id[sa].properties, ib.sub_by_id[sb].properties) for sa, sb in a_to_b.items())

        def hint(ix: _SceneIndex, sid: str, with_script: bool) -> tuple[str, str | None]:
            sr = ix.sub_by_id[sid]
            scr = sr.properties.get("script") if with_script else None
            if scr is not None:
                scr = _rewrite_refs(scr, ext_fn=lambda r: _ext_token(ix.ext_by_id, r))
            return (sr.type, scr)

        while prop_q:
            pa, pb = prop_q.popleft()
            for prop, va in pa.items():
                vb = pb.get(prop)
                if vb is None or "SubResource(" not in va or "SubResource(" not in vb:
                    continue
                ua = [s for s in _find_refs(va)[1] if s not in a_to_b and s in ia.sub_by_id]
                ub = [s for s in _find_refs(vb)[1] if s not in b_to_a and s in ib.sub_by_id]
                if not ua or not ub:
                    continue
                for with_script in (True, False):
                    buckets: dict[tuple[str, str | None], deque[str]] = {}
                    for sb_id in ub:
                        if sb_id not in b_to_a:
                            buckets.setdefault(hint(ib, sb_id, with_script), deque()).append(sb_id)
                    for sa_id in ua:
                        if sa_id in a_to_b:
                            continue
                        q = buckets.get(hint(ia, sa_id, with_script))
                        while q and q[0] in b_to_a:
                            q.popleft()
                        if q:
                            sb_id = q.popleft()
                            pair(sa_id, sb_id)
                            prop_q.append((ia.sub_by_id[sa_id].properties, ib.sub_by_id[sb_id].properties))

    if more():
        for s in ia.scene.sub_resources:
            sb = ib.sub_by_id.get(s.id)
            if s.id not in a_to_b and sb is not None and sb.id not in b_to_a and s.type == sb.type:
                pair(s.id, sb.id)
    return a_to_b, b_to_a


def _match_scenes(
    scene_a: Scene, scene_b: Scene, *, idx_a: _SceneIndex | None = None, idx_b: _SceneIndex | None = None
) -> _SceneMatch:
    ia = idx_a if idx_a is not None else _index_scene(scene_a)
    ib = idx_b if idx_b is not None else _index_scene(scene_b)
    a_to_b: dict[int, int] = {}
    b_to_a: dict[int, int] = {}
    queue: deque[tuple[int, int]] = deque()

    def bind(a: int, b: int) -> None:
        if a not in a_to_b and b not in b_to_a:
            a_to_b[a] = b
            b_to_a[b] = a
            queue.append((a, b))

    def propagate() -> None:
        while queue:
            pa, pb = queue.popleft()
            b_by_child = {(ib.parent_subpath[c], ib.scene.nodes[c].name): c for c in ib.children[pb] if c not in b_to_a}
            for ca in ia.children[pa]:
                cb = b_by_child.get((ia.parent_subpath[ca], ia.scene.nodes[ca].name))
                if ca in a_to_b or cb is None or cb in b_to_a:
                    continue
                na_node = ia.scene.nodes[ca]
                uid_a = na_node.unique_id if not na_node.is_override else None
                if uid_a is not None and uid_a in ia.uid_to_idx and uid_a in ib.uid_to_idx:
                    ut = ib.uid_to_idx[uid_a]
                    if ut != cb and _nodes_compatible(ia, ca, ib, ut):
                        continue
                bind(ca, cb)

    if "." in ia.path_to_idx and "." in ib.path_to_idx:
        bind(ia.path_to_idx["."], ib.path_to_idx["."])
        propagate()

    for uid, a in ia.uid_to_idx.items():
        b = ib.uid_to_idx.get(uid)
        if a not in a_to_b and b is not None and b not in b_to_a and _nodes_compatible(ia, a, ib, b):
            bind(a, b)
    propagate()

    for mode in ("rename", "reparent"):
        rem_depths = sorted({ia.depths[i] for i in range(len(scene_a.nodes)) if i not in a_to_b})
        for depth in rem_depths:
            ba: dict[tuple[Any, ...], list[int]] = {}
            for a in range(len(scene_a.nodes)):
                if a in a_to_b or ia.depths[a] != depth or scene_a.nodes[a].is_override:
                    continue
                if mode == "rename":
                    pa = ia.parent_idx[a]
                    if pa is None or pa not in a_to_b:
                        continue
                    key: tuple[Any, ...] = (
                        a_to_b[pa],
                        ia.parent_subpath[a],
                        scene_a.nodes[a].type,
                        ia.canon_instances[a],
                    )
                else:
                    key = (scene_a.nodes[a].name, ia.parent_subpath[a], scene_a.nodes[a].type, ia.canon_instances[a])
                ba.setdefault(key, []).append(a)
            if not ba:
                continue
            bb: dict[tuple[Any, ...], list[int]] = {}
            for b in range(len(scene_b.nodes)):
                if b in b_to_a or scene_b.nodes[b].is_override:
                    continue
                if mode == "rename":
                    pb = ib.parent_idx[b]
                    if pb is None:
                        continue
                    key = (pb, ib.parent_subpath[b], scene_b.nodes[b].type, ib.canon_instances[b])
                else:
                    key = (scene_b.nodes[b].name, ib.parent_subpath[b], scene_b.nodes[b].type, ib.canon_instances[b])
                if key in ba:
                    bb.setdefault(key, []).append(b)
            for key, ca_list in ba.items():
                for a, b in _pair_bucket(ia, ib, ca_list, bb.get(key, []), allow_empty_unique=(mode == "reparent")):
                    bind(a, b)
            propagate()

    sub_a_to_b, sub_b_to_a = _match_sub_resources(ia, ib, a_to_b)
    return _SceneMatch(ia, ib, a_to_b, b_to_a, sub_a_to_b, sub_b_to_a)


# --- Human-readable semantic diff --------------------------------------------------------------------------


def _display_value(raw: str | None, idx: _SceneIndex) -> str:
    if raw is None:
        return "(unset)"
    text = _rewrite_refs(
        raw,
        ext_fn=lambda r: idx.ext_by_id[r].path if r in idx.ext_by_id else f'ExtResource("{r}")',
        sub_fn=lambda r: f"{idx.sub_by_id[r].type}({r})" if r in idx.sub_by_id else f'SubResource("{r}")',
    )
    return text if len(text) <= 120 else text[:117] + "..."


def _node_kind_label(node: SceneNode, idx: _SceneIndex) -> str:
    if node.type is not None:
        return node.type
    return f"instance {_display_value(node.instance, idx)}" if node.instance is not None else "override"


def _diff_spatial(path: str, prop: str, raw_a: str | None, raw_b: str | None) -> dict[str, Any] | None:
    if prop == "transform":
        probe = _parse_transform(raw_b) or _parse_transform(raw_a)
        if probe is None:
            return None
        ta, tb = _parse_transform(raw_a, fallback_dim=probe[0]), _parse_transform(raw_b, fallback_dim=probe[0])
        if ta is None or tb is None:
            return None
        dim, basis_a, pos_a = ta
        _, basis_b, pos_b = tb
        pos_same, basis_same = _floats_close(pos_a, pos_b), _floats_close(basis_a, basis_b)
        if pos_same and basis_same:
            return {"_no_change": True}
        if pos_same:
            return {"kind": "node_transformed", "path": path, "summary": f"Rotated/scaled node {path}"}
        dist = math.sqrt(sum((x - y) ** 2 for x, y in zip(pos_a, pos_b, strict=True)))
        unit, verb = ("m" if dim == 3 else "px"), ("Moved" if basis_same else "Moved and rotated/scaled")
        return {
            "kind": "node_moved",
            "path": path,
            "from": [round(v, 5) for v in pos_a],
            "to": [round(v, 5) for v in pos_b],
            "distance": round(dist, 4),
            "basis_changed": not basis_same,
            "summary": f"{verb} node {path} from {_fmt_vec(pos_a)} to {_fmt_vec(pos_b)} ({dist:.2f} {unit})",
        }
    probe_v = _parse_vector(raw_b) or _parse_vector(raw_a)
    if probe_v is None:
        return None
    va, vb = _parse_vector(raw_a, fallback_dim=len(probe_v)), _parse_vector(raw_b, fallback_dim=len(probe_v))
    if va is None or vb is None:
        return None
    if _floats_close(va, vb):
        return {"_no_change": True}
    dist = math.sqrt(sum((x - y) ** 2 for x, y in zip(va, vb, strict=True)))
    unit = "m" if len(probe_v) == 3 else "px"
    return {
        "kind": "node_moved",
        "path": path,
        "from": [round(v, 5) for v in va],
        "to": [round(v, 5) for v in vb],
        "distance": round(dist, 4),
        "summary": f"Moved node {path} from {_fmt_vec(va)} to {_fmt_vec(vb)} ({dist:.2f} {unit})",
    }


def diff_scenes(text_a: str, text_b: str, *, name_a: str = "A", name_b: str = "B") -> dict[str, Any]:
    """Computes a human-readable semantic diff between two Godot ``.tscn`` texts."""
    started = time.perf_counter()
    scene_a, scene_b = parse_scene(text_a, source=name_a), parse_scene(text_b, source=name_b)
    match = _match_scenes(scene_a, scene_b)
    ia, ib = match.idx_a, match.idx_b

    sub_key_a: dict[str, str] = {}
    sub_key_b: dict[str, str] = {}
    for pair_id, (sa, sb) in enumerate(match.sub_a_to_b.items()):
        sub_key_a[sa] = sub_key_b[sb] = f"pair:{pair_id}"
    for s in scene_a.sub_resources:
        sub_key_a.setdefault(s.id, f"a:{ia.sub_digests[s.id]}")
    for s in scene_b.sub_resources:
        sub_key_b.setdefault(s.id, f"b:{ib.sub_digests[s.id]}")

    rw_a = _cached_rewriter(
        ext_fn=lambda r: _ext_token(ia.ext_by_id, r), sub_fn=lambda r: f"Sub({sub_key_a.get(r, r)})"
    )
    rw_b = _cached_rewriter(
        ext_fn=lambda r: _ext_token(ib.ext_by_id, r), sub_fn=lambda r: f"Sub({sub_key_b.get(r, r)})"
    )
    changes: list[dict[str, Any]] = []

    for a, b in match.node_a_to_b.items():
        na, nb = scene_a.nodes[a], scene_b.nodes[b]
        la, lb = _node_label(na), _node_label(nb)
        pa, pb = ia.parent_idx[a], ib.parent_idx[b]
        reparented = (
            (pa is None) != (pb is None)
            or (pa is not None and match.node_a_to_b.get(pa) != pb)
            or ia.parent_subpath[a] != ib.parent_subpath[b]
        )
        if reparented:
            extra = f" (renamed {na.name} to {nb.name})" if na.name != nb.name else ""
            changes.append(
                {
                    "kind": "node_reparented",
                    "path": lb,
                    "old_path": la,
                    "old_parent": na.parent or "(root)",
                    "new_parent": nb.parent or "(root)",
                    "summary": f"Reparented node {la} to {lb}{extra}",
                }
            )
        elif na.name != nb.name:
            changes.append(
                {
                    "kind": "node_renamed",
                    "path": lb,
                    "old_path": la,
                    "old_name": na.name,
                    "new_name": nb.name,
                    "summary": f"Renamed node {la} to {lb}",
                }
            )
        if na.type != nb.type:
            ba_t, bb_t = na.type or "(none)", nb.type or "(none)"
            changes.append(
                {
                    "kind": "node_property_changed",
                    "path": lb,
                    "property": "type",
                    "before": ba_t,
                    "after": bb_t,
                    "summary": f"Changed node {lb} type: {ba_t} -> {bb_t}",
                }
            )
        if ia.canon_instances[a] != ib.canon_instances[b]:
            bi, ai = _display_value(na.instance, ia), _display_value(nb.instance, ib)
            changes.append(
                {
                    "kind": "node_property_changed",
                    "path": lb,
                    "property": "instance",
                    "before": bi,
                    "after": ai,
                    "summary": f"Changed node {lb} instance: {bi} -> {ai}",
                }
            )
        if sorted(na.groups) != sorted(nb.groups):
            added_g, rem_g = sorted(set(nb.groups) - set(na.groups)), sorted(set(na.groups) - set(nb.groups))
            parts = ([f"added {', '.join(added_g)}"] if added_g else []) + (
                [f"removed {', '.join(rem_g)}"] if rem_g else []
            )
            changes.append(
                {
                    "kind": "node_property_changed",
                    "path": lb,
                    "property": "groups",
                    "before": sorted(na.groups),
                    "after": sorted(nb.groups),
                    "summary": f"Changed node {lb} groups: {'; '.join(parts)}",
                }
            )
        for prop in dict.fromkeys((*na.properties, *nb.properties)):
            va, vb = na.properties.get(prop), nb.properties.get(prop)
            if (rw_a(va) if va is not None else None) == (rw_b(vb) if vb is not None else None):
                continue
            if prop in ("transform", "position"):
                spatial = _diff_spatial(lb, prop, va, vb)
                if spatial is not None:
                    if not spatial.get("_no_change"):
                        changes.append(spatial)
                    continue
            bs, as_ = _display_value(va, ia), _display_value(vb, ib)
            changes.append(
                {
                    "kind": "node_property_changed",
                    "path": lb,
                    "property": prop,
                    "before": bs,
                    "after": as_,
                    "summary": f"Changed {lb}.{prop}: {bs} -> {as_}",
                }
            )
        # Sibling child order check for common non-override children under this matched parent.
        seq_a = [
            match.node_a_to_b[c]
            for c in ia.children[a]
            if not scene_a.nodes[c].is_override
            and c in match.node_a_to_b
            and ib.parent_idx[match.node_a_to_b[c]] == b
            and ib.parent_subpath[match.node_a_to_b[c]] == ""
        ]
        seq_a_set = set(seq_a)
        seq_b = [c for c in ib.children[b] if c in seq_a_set]
        if len(seq_a) >= 2 and seq_a != seq_b:
            names_a = [scene_b.nodes[c].name for c in seq_a]
            names_b = [scene_b.nodes[c].name for c in seq_b]
            changes.append(
                {
                    "kind": "children_reordered",
                    "path": lb,
                    "before": names_a,
                    "after": names_b,
                    "summary": f"Reordered children of {lb}: {', '.join(names_a)} -> {', '.join(names_b)}",
                }
            )

    for b, nb in enumerate(scene_b.nodes):
        if b not in match.node_b_to_a:
            lbl = _node_label(nb)
            changes.append(
                {
                    "kind": "node_added",
                    "path": lbl,
                    "type": nb.type,
                    "summary": f"Added node {lbl} ({_node_kind_label(nb, ib)})",
                }
            )
    for a, na in enumerate(scene_a.nodes):
        if a not in match.node_a_to_b:
            lbl = _node_label(na)
            changes.append(
                {
                    "kind": "node_removed",
                    "path": lbl,
                    "type": na.type,
                    "summary": f"Removed node {lbl} ({_node_kind_label(na, ia)})",
                }
            )

    for sa_id, sb_id in match.sub_a_to_b.items():
        if ia.sub_digests[sa_id] == ib.sub_digests[sb_id]:
            continue
        sra, srb = ia.sub_by_id[sa_id], ib.sub_by_id[sb_id]
        prop_diffs = {
            p: {"before": _display_value(sra.properties.get(p), ia), "after": _display_value(srb.properties.get(p), ib)}
            for p in dict.fromkeys((*sra.properties, *srb.properties))
            if (rw_a(sra.properties[p]) if p in sra.properties else None)
            != (rw_b(srb.properties[p]) if p in srb.properties else None)
        }
        if prop_diffs:
            used_by = ib.sub_users.get(sb_id) or ia.sub_users.get(sa_id) or []
            where = ", ".join(used_by[:3]) if used_by else sb_id
            detail = ", ".join(f"{k} {d['before']} -> {d['after']}" for k, d in prop_diffs.items())
            changes.append(
                {
                    "kind": "resource_changed",
                    "resource_type": srb.type,
                    "id_before": sa_id,
                    "id_after": sb_id,
                    "used_by": used_by,
                    "changes": prop_diffs,
                    "summary": f"Changed resource {srb.type} ({where}): {detail}",
                }
            )
    for sr in scene_b.sub_resources:
        if sr.id not in match.sub_b_to_a and sr.id not in ib.sub_users:
            changes.append(
                {
                    "kind": "resource_added",
                    "resource_type": sr.type,
                    "id": sr.id,
                    "summary": f"Added unused resource {sr.type} ({sr.id})",
                }
            )
    for sr in scene_a.sub_resources:
        if sr.id not in match.sub_a_to_b and sr.id not in ia.sub_users:
            changes.append(
                {
                    "kind": "resource_removed",
                    "resource_type": sr.type,
                    "id": sr.id,
                    "summary": f"Removed unused resource {sr.type} ({sr.id})",
                }
            )

    def remap_a(p: str) -> str:
        anc, subp = _find_anchor(p, ia.path_to_idx)
        if anc is not None and anc in match.node_a_to_b:
            return _join_path(ib.node_paths[match.node_a_to_b[anc]], subp)
        return p

    # A connection can be the sole user of a resource. Compare the resources its binds point
    # to, even when the editor renumbers IDs or reuses an ID for a different resource.
    def connection_index(
        scene: Scene, rewrite: Callable[[str], str], remap: Callable[[str], str]
    ) -> dict[tuple[str, str, str, str, str], Connection]:
        index = {}
        for conn in scene.connections:
            extra = {name: rewrite(value) for name, value in conn.extra.items()}
            edge = Connection(conn.signal, remap(conn.from_path), remap(conn.to_path), conn.method, extra)
            index[edge.key] = edge
        return index

    conns_a = connection_index(scene_a, rw_a, remap_a)
    conns_b = connection_index(scene_b, rw_b, lambda path: path)
    for key, c in conns_b.items():
        edge = f"{c.from_path}.{c.signal} -> {c.to_path}.{c.method}"
        if key not in conns_a:
            changes.append({"kind": "connection_added", "summary": f"Added connection {edge}"})
        elif conns_a[key].extra != c.extra:
            changes.append({"kind": "connection_changed", "summary": f"Changed connection {edge}"})
    for key, c in conns_a.items():
        if key not in conns_b:
            edge = f"{c.from_path}.{c.signal} -> {c.to_path}.{c.method}"
            changes.append({"kind": "connection_removed", "summary": f"Removed connection {edge}"})

    edits_a, edits_b = {remap_a(p) for p in scene_a.editables}, set(scene_b.editables)
    for p in sorted(edits_b - edits_a):
        changes.append({"kind": "editable_added", "path": p, "summary": f"Marked {p} editable"})
    for p in sorted(edits_a - edits_b):
        changes.append({"kind": "editable_removed", "path": p, "summary": f"Unmarked {p} editable"})

    elapsed_ms = round((time.perf_counter() - started) * 1000.0, 2)
    return {
        "ok": True,
        "changed": bool(changes),
        "change_count": len(changes),
        "changes": changes,
        "summary": "\n".join(c["summary"] for c in changes) if changes else "No changes.",
        "stats": {"nodes_a": len(scene_a.nodes), "nodes_b": len(scene_b.nodes), "elapsed_ms": elapsed_ms},
    }


def diff_files(path_a: Path, path_b: Path) -> dict[str, Any]:
    """Reads two ``.tscn`` files from disk and returns their semantic diff."""
    for path in (path_a, path_b):
        if not path.is_file():
            raise AaaError("no_scene", f"No scene file at {path}.")
    return diff_scenes(
        path_a.read_text(encoding="utf-8"), path_b.read_text(encoding="utf-8"), name_a=str(path_a), name_b=str(path_b)
    )


# --- Three-way semantic merge ------------------------------------------------------------------------------


def _toposort_subs(subs: list[SubResource]) -> list[SubResource]:
    """Orders sub-resources so every dependency appears before any sub-resource that references it."""
    by_id = {s.id: s for s in subs}
    order = {s.id: i for i, s in enumerate(subs)}
    deps = {
        s.id: [
            r
            for v in s.properties.values()
            if "SubResource(" in v
            for r in _find_refs(v)[1]
            if r in by_id and r != s.id
        ]
        for s in subs
    }
    visited: set[str] = set()
    active: set[str] = set()
    out: list[SubResource] = []

    def visit(sid: str) -> None:
        if sid in visited or sid in active:
            return
        active.add(sid)
        for dep in sorted(deps[sid], key=lambda d: order[d]):
            visit(dep)
        active.remove(sid)
        visited.add(sid)
        out.append(by_id[sid])

    for s in subs:
        visit(s.id)
    return out


def _merge_set_list(base: list[str], ours: list[str], theirs: list[str]) -> list[str]:
    sb, so, st = set(base), set(ours), set(theirs)
    kept = (sb & so & st) | (so - sb) | (st - sb)
    return list(dict.fromkeys(g for g in (*ours, *theirs) if g in kept))


def _three_way(base: Any, ours: Any, theirs: Any) -> tuple[bool, Any]:
    """Returns ``(ok, chosen)`` for three-way scalar merge; ``ok=False`` means both sides diverged."""
    if ours == base and theirs != base:
        return True, theirs
    if theirs == base or ours == theirs:
        return True, ours
    return False, ours


def merge_scenes(base_text: str, ours_text: str, theirs_text: str) -> dict[str, Any]:
    """Three-way semantic merge of ``base``, ``ours`` and ``theirs`` Godot ``.tscn`` texts."""
    started = time.perf_counter()
    base = parse_scene(base_text, source="BASE")
    ours = parse_scene(ours_text, source="OURS")
    theirs = parse_scene(theirs_text, source="THEIRS")

    ib = _index_scene(base)
    m_ours = _match_scenes(base, ours, idx_a=ib)
    m_theirs = _match_scenes(base, theirs, idx_a=ib)
    io, it = m_ours.idx_b, m_theirs.idx_b
    conflicts: list[dict[str, Any]] = []

    # 1. Logical sub-resource IDs and ext-resource metadata across all three scenes.
    slid_b = {sr.id: f"sb:{i}" for i, sr in enumerate(base.sub_resources)}
    slid_o = {m_ours.sub_a_to_b[sr.id]: slid_b[sr.id] for sr in base.sub_resources if sr.id in m_ours.sub_a_to_b}
    slid_t = {m_theirs.sub_a_to_b[sr.id]: slid_b[sr.id] for sr in base.sub_resources if sr.id in m_theirs.sub_a_to_b}
    for i, sr in enumerate(ours.sub_resources):
        slid_o.setdefault(sr.id, f"so:{i}")
    ours_added_dig = {
        io.sub_digests[sr.id]: slid_o[sr.id] for sr in ours.sub_resources if slid_o[sr.id].startswith("so:")
    }
    for i, sr in enumerate(theirs.sub_resources):
        slid_t.setdefault(sr.id, ours_added_dig.get(it.sub_digests[sr.id], f"st:{i}"))

    ext_meta: dict[tuple[str, str], ExtResource] = {}
    for sc in (base, ours, theirs):
        for ext in sc.ext_resources:
            cur = ext_meta.get(ext.key)
            if cur is None:
                ext_meta[ext.key] = ExtResource(ext.id, ext.type, ext.path, ext.uid, dict(ext.extra))
            elif cur.uid is None and ext.uid is not None:
                cur.uid = ext.uid

    def make_side_rewriters(
        idx: _SceneIndex, slid_map: dict[str, str]
    ) -> tuple[Callable[[str], str], Callable[[str], str]]:
        canon = _cached_rewriter(
            ext_fn=lambda r: _ext_token(idx.ext_by_id, r), sub_fn=lambda r: f"Sub({slid_map.get(r, r)})"
        )
        logical = _cached_rewriter(
            ext_fn=lambda r: (
                f"ExtResource({_quote(idx.ext_by_id[r].type + '|' + idx.ext_by_id[r].path)})"
                if r in idx.ext_by_id
                else f'ExtResource("{r}")'
            ),
            sub_fn=lambda r: f"SubResource({_quote(slid_map.get(r, r))})",
        )
        return canon, logical

    canon_b, log_b = make_side_rewriters(ib, slid_b)
    canon_o, log_o = make_side_rewriters(io, slid_o)
    canon_t, log_t = make_side_rewriters(it, slid_t)

    # Node logical IDs needed early so NodePath values can compare by logical target node.
    nlid_b = {i: f"nb:{i}" for i in range(len(base.nodes))}
    nlid_o = {o: f"nb:{b}" for b, o in m_ours.node_a_to_b.items()}
    nlid_t = {t: f"nb:{b}" for b, t in m_theirs.node_a_to_b.items()}
    for i in range(len(ours.nodes)):
        nlid_o.setdefault(i, f"no:{i}")
    for i in range(len(theirs.nodes)):
        nlid_t.setdefault(i, f"nt:{i}")

    def _find_instanced_anchor(path: str, idx: _SceneIndex) -> tuple[int | None, str]:
        if path in idx.path_to_idx:
            return idx.path_to_idx[path], ""
        cur = path
        tail: list[str] = []
        while "/" in cur:
            cur, seg = cur.rsplit("/", 1)
            tail.append(seg)
            if cur in idx.path_to_idx and idx.scene.nodes[idx.path_to_idx[cur]].instance is not None:
                return idx.path_to_idx[cur], "/".join(reversed(tail))
        if "." in idx.path_to_idx and idx.scene.nodes[idx.path_to_idx["."]].instance is not None:
            return idx.path_to_idx["."], path
        return None, path

    def _canon_nodepaths(val: str, owner_path: str, idx: _SceneIndex, nlid: dict[int, str]) -> str:
        if "NodePath(" not in val:
            return val

        def _sub(m: re.Match[str]) -> str:
            if m.group(1) is None:
                return m.group(0)
            target, subp = _resolve_node_path(owner_path, _unescape(m.group(1)))
            if target is None:
                return m.group(0)
            anc, rem = _find_instanced_anchor(target, idx)
            if anc is None:
                return m.group(0)
            return f"NP({nlid[anc]}|{rem}{subp})"

        return _NODEPATH_TOKEN_RE.sub(_sub, val)

    def merge_prop(
        owner: str,
        prop: str,
        vb: str | None,
        vo: str | None,
        vt: str | None,
        *,
        kind: str = "property_conflict",
        extra: dict[str, Any] | None = None,
        owner_paths: tuple[str, str, str] | None = None,
    ) -> tuple[str | None, str]:
        """Returns ``(merged_logical_value, source_side)`` (``'base'``, ``'ours'`` or ``'theirs'``)."""
        cb = canon_b(vb) if vb is not None else None
        co = canon_o(vo) if vo is not None else None
        ct = canon_t(vt) if vt is not None else None
        if owner_paths is not None and (
            (cb is not None and "NodePath(" in cb)
            or (co is not None and "NodePath(" in co)
            or (ct is not None and "NodePath(" in ct)
        ):
            if vo == vb and vt == vb:
                return (log_o(vo) if vo is not None else None), "base"
            pb_path, po_path, pt_path = owner_paths
            if cb is not None and "NodePath(" in cb:
                cb = _canon_nodepaths(cb, pb_path, ib, nlid_b)
            if co is not None and "NodePath(" in co:
                co = _canon_nodepaths(co, po_path, io, nlid_o)
            if ct is not None and "NodePath(" in ct:
                ct = _canon_nodepaths(ct, pt_path, it, nlid_t)
        ok, _ = _three_way(cb, co, ct)
        if ok:
            if co == cb and ct != cb:
                return (log_t(vt) if vt is not None else None), "theirs"
            return (log_o(vo) if vo is not None else None), ("base" if co == cb and ct == cb and vo == vb else "ours")
        db, do, dt = _display_value(vb, ib), _display_value(vo, io), _display_value(vt, it)
        conflicts.append(
            {
                "kind": kind,
                "path": owner,
                "property": prop,
                "base": db,
                "ours": do,
                "theirs": dt,
                "summary": f"Conflict on {owner} property {prop}: base={db}, ours={do}, theirs={dt}",
                **(extra or {}),
            }
        )
        return (log_o(vo) if vo is not None else None), "ours"

    # 2. Merge sub-resources (three-way merge type, extra, properties; keep deleted_subs for revival if referenced).
    merged_subs: dict[str, tuple[str, SubResource]] = {}
    deleted_subs: dict[str, tuple[str, SubResource]] = {}
    for i, sb_sr in enumerate(base.sub_resources):
        lid = f"sb:{i}"
        o_sr = io.sub_by_id.get(m_ours.sub_a_to_b.get(sb_sr.id, ""))
        t_sr = it.sub_by_id.get(m_theirs.sub_a_to_b.get(sb_sr.id, ""))
        if o_sr is None and t_sr is None:
            continue
        if o_sr is None or t_sr is None:
            kept, kidx, klog = (o_sr, io, log_o) if o_sr is not None else (t_sr, it, log_t)
            assert kept is not None
            if kidx.sub_digests[kept.id] != ib.sub_digests[sb_sr.id]:
                where = ", ".join(ib.sub_users.get(sb_sr.id, [])[:2]) or sb_sr.id
                who_del, who_mod = ("ours", "theirs") if o_sr is None else ("theirs", "ours")
                conflicts.append(
                    {
                        "kind": "resource_conflict",
                        "path": where,
                        "resource_type": sb_sr.type,
                        "summary": (
                            f"Conflict on resource {sb_sr.type} ({where}): deleted by {who_del}, modified by {who_mod}"
                        ),
                    }
                )
            else:
                deleted_subs[lid] = (
                    kept.id,
                    SubResource(lid, kept.type, {k: klog(v) for k, v in kept.properties.items()}, dict(kept.extra)),
                )
            continue
        where_labels = io.sub_users.get(o_sr.id) or ib.sub_users.get(sb_sr.id) or []
        where = ", ".join(where_labels[:2]) or sb_sr.id
        ok_st, sr_type = _three_way(sb_sr.type, o_sr.type, t_sr.type)
        if not ok_st:
            conflicts.append(
                {
                    "kind": "resource_conflict",
                    "path": where,
                    "resource_type": sb_sr.type,
                    "summary": f"Conflict on resource ({where}) type: ours={o_sr.type}, theirs={t_sr.type}",
                }
            )
        sr_extra: dict[str, str] = {}
        for ak in dict.fromkeys((*sb_sr.extra, *o_sr.extra, *t_sr.extra)):
            av, _ = merge_prop(
                f"resource {sr_type} ({where})",
                ak,
                sb_sr.extra.get(ak),
                o_sr.extra.get(ak),
                t_sr.extra.get(ak),
                kind="resource_property_conflict",
            )
            if av is not None:
                sr_extra[ak] = av
        props: dict[str, str] = {}
        for p in dict.fromkeys((*sb_sr.properties, *o_sr.properties, *t_sr.properties)):
            val, _ = merge_prop(
                f"resource {sr_type} ({where})",
                p,
                sb_sr.properties.get(p),
                o_sr.properties.get(p),
                t_sr.properties.get(p),
                kind="resource_property_conflict",
                extra={"resource_type": sr_type, "used_by": where_labels},
            )
            if val is not None:
                props[p] = val
        merged_subs[lid] = (o_sr.id, SubResource(lid, sr_type, props, sr_extra))

    for sr in ours.sub_resources:
        lid = slid_o[sr.id]
        if lid.startswith("so:"):
            merged_subs[lid] = (
                sr.id,
                SubResource(lid, sr.type, {k: log_o(v) for k, v in sr.properties.items()}, dict(sr.extra)),
            )
    for sr in theirs.sub_resources:
        lid = slid_t[sr.id]
        if lid.startswith("st:") and lid not in merged_subs:
            merged_subs[lid] = (
                sr.id,
                SubResource(lid, sr.type, {k: log_t(v) for k, v in sr.properties.items()}, dict(sr.extra)),
            )

    # 3. Merge nodes (preserving anchored subpaths, node_paths, property origin sides, and child order).
    def node_changed(
        b_idx: int, sidx: _SceneIndex, s_idx: int, smatch: _SceneMatch, c_side: Callable[[str], str]
    ) -> bool:
        nb, ns = base.nodes[b_idx], sidx.scene.nodes[s_idx]
        if (
            nb.name != ns.name
            or nb.type != ns.type
            or sorted(nb.groups) != sorted(ns.groups)
            or sorted(nb.node_paths) != sorted(ns.node_paths)
        ):
            return True
        if ib.canon_instances[b_idx] != sidx.canon_instances[s_idx]:
            return True
        pb, ps = ib.parent_idx[b_idx], sidx.parent_idx[s_idx]
        if (
            (pb is None) != (ps is None)
            or (pb is not None and smatch.node_a_to_b.get(pb) != ps)
            or ib.parent_subpath[b_idx] != sidx.parent_subpath[s_idx]
        ):
            return True
        return any(
            (canon_b(nb.properties[k]) if k in nb.properties else None)
            != (c_side(ns.properties[k]) if k in ns.properties else None)
            for k in (set(nb.properties) | set(ns.properties))
        )

    merged_nodes: dict[str, SceneNode] = {}
    merged_parent: dict[str, str | None] = {}
    merged_subpath: dict[str, str] = {}
    prop_origin: dict[tuple[str, str], tuple[str, str]] = {}  # (lid, prop) -> (side, orig_owner_path)
    node_order: list[str] = []
    deleted_base: set[str] = set()

    for b_idx, nb in enumerate(base.nodes):
        lid = f"nb:{b_idx}"
        o_idx, t_idx = m_ours.node_a_to_b.get(b_idx), m_theirs.node_a_to_b.get(b_idx)
        if o_idx is None and t_idx is None:
            deleted_base.add(lid)
            continue
        if o_idx is None or t_idx is None:
            sidx, s_i, sm, cs, who_del, who_mod = (
                (io, o_idx, m_ours, canon_o, "theirs", "ours")
                if o_idx is not None
                else (it, t_idx, m_theirs, canon_t, "ours", "theirs")
            )
            assert s_i is not None
            if node_changed(b_idx, sidx, s_i, sm, cs):
                conflicts.append(
                    {
                        "kind": "delete_modify_conflict",
                        "path": _node_label(nb),
                        "summary": f"Conflict on node {_node_label(nb)}: deleted by {who_del}, modified by {who_mod}",
                    }
                )
            deleted_base.add(lid)
            continue

        no, nt, lbl = ours.nodes[o_idx], theirs.nodes[t_idx], _node_label(nb)
        ok_n, name = _three_way(nb.name, no.name, nt.name)
        if not ok_n:
            conflicts.append(
                {
                    "kind": "rename_conflict",
                    "path": lbl,
                    "base": nb.name,
                    "ours": no.name,
                    "theirs": nt.name,
                    "summary": f"Conflict renaming node {lbl}: ours={no.name}, theirs={nt.name}",
                }
            )
        pb_i, po_i, pt_i = ib.parent_idx[b_idx], io.parent_idx[o_idx], it.parent_idx[t_idx]
        pb_key = (nlid_b[pb_i] if pb_i is not None else None, ib.parent_subpath[b_idx])
        po_key = (nlid_o[po_i] if po_i is not None else None, io.parent_subpath[o_idx])
        pt_key = (nlid_t[pt_i] if pt_i is not None else None, it.parent_subpath[t_idx])
        ok_p, (p_lid, p_sub) = _three_way(pb_key, po_key, pt_key)
        if not ok_p:
            conflicts.append(
                {
                    "kind": "reparent_conflict",
                    "path": lbl,
                    "base": nb.parent or "(root)",
                    "ours": no.parent or "(root)",
                    "theirs": nt.parent or "(root)",
                    "summary": f"Conflict reparenting node {lbl}: ours={no.parent}, theirs={nt.parent}",
                }
            )
        ok_t, node_type = _three_way(nb.type, no.type, nt.type)
        if not ok_t:
            conflicts.append(
                {
                    "kind": "property_conflict",
                    "path": lbl,
                    "property": "type",
                    "base": nb.type or "(none)",
                    "ours": no.type or "(none)",
                    "theirs": nt.type or "(none)",
                    "summary": f"Conflict on node {lbl} type: ours={no.type}, theirs={nt.type}",
                }
            )
        instance, _ = merge_prop(f"node {lbl}", "instance", nb.instance, no.instance, nt.instance)
        groups = _merge_set_list(nb.groups, no.groups, nt.groups)
        hattrs: dict[str, str] = {}
        for a in dict.fromkeys((*nb.header_attrs, *no.header_attrs, *nt.header_attrs)):
            av, _ = merge_prop(f"node {lbl}", a, nb.header_attrs.get(a), no.header_attrs.get(a), nt.header_attrs.get(a))
            if av is not None:
                hattrs[a] = av
        owner_paths = (ib.node_paths[b_idx], io.node_paths[o_idx], it.node_paths[t_idx])
        props = {}
        for p in dict.fromkeys((*nb.properties, *no.properties, *nt.properties)):
            val, side = merge_prop(
                f"node {lbl}",
                p,
                nb.properties.get(p),
                no.properties.get(p),
                nt.properties.get(p),
                owner_paths=owner_paths,
            )
            if val is not None:
                props[p] = val
                if "NodePath(" in val:
                    orig_p = (
                        ib.node_paths[b_idx]
                        if side == "base"
                        else (io.node_paths[o_idx] if side == "ours" else it.node_paths[t_idx])
                    )
                    prop_origin[(lid, p)] = (side, orig_p)
        merged_np = [np for np in _merge_set_list(nb.node_paths, no.node_paths, nt.node_paths) if np in props]
        merged_nodes[lid] = SceneNode(
            name=name,
            parent=None,
            type=node_type,
            instance=instance,
            unique_id=no.unique_id if no.unique_id is not None else nt.unique_id,
            groups=groups,
            node_paths=merged_np,
            header_attrs=hattrs,
            properties=props,
        )
        merged_parent[lid] = p_lid
        merged_subpath[lid] = p_sub
        node_order.append(lid)

    for side_name, side_scene, sidx, slid_n, log_fn, pref in (
        ("ours", ours, io, nlid_o, log_o, "no:"),
        ("theirs", theirs, it, nlid_t, log_t, "nt:"),
    ):
        for i, node in enumerate(side_scene.nodes):
            lid = slid_n[i]
            if not lid.startswith(pref):
                continue
            p_idx = sidx.parent_idx[i]
            p_lid = slid_n[p_idx] if p_idx is not None else None
            if p_lid in deleted_base:
                conflicts.append(
                    {
                        "kind": "delete_modify_conflict",
                        "path": _node_label(node),
                        "summary": f"Conflict on node {_node_label(node)}: added by {side_name} under deleted parent",
                    }
                )
                continue
            props_new = {k: log_fn(v) for k, v in node.properties.items()}
            for k, v in props_new.items():
                if "NodePath(" in v:
                    prop_origin[(lid, k)] = (side_name, sidx.node_paths[i])
            merged_nodes[lid] = SceneNode(
                name=node.name,
                parent=None,
                type=node.type,
                instance=log_fn(node.instance) if node.instance is not None else None,
                unique_id=node.unique_id,
                groups=list(node.groups),
                node_paths=[np for np in node.node_paths if np in props_new],
                header_attrs=dict(node.header_attrs),
                properties=props_new,
            )
            merged_parent[lid] = p_lid
            merged_subpath[lid] = sidx.parent_subpath[i]
            node_order.append(lid)

    # Validate tree structure, deduplicate identical add-add containers (re-aliasing children), detect cycles.
    alias: dict[str, str] = {}

    def resolve_alias(lid: str | None) -> str | None:
        while lid is not None and lid in alias:
            lid = alias[lid]
        return lid

    children_map: dict[str | None, list[str]] = {}
    sibling_seen: dict[tuple[str | None, str, str], str] = {}
    for lid in node_order:
        p_lid = resolve_alias(merged_parent[lid])
        merged_parent[lid] = p_lid
        if p_lid is not None and p_lid not in merged_nodes:
            conflicts.append(
                {
                    "kind": "reparent_conflict",
                    "path": merged_nodes[lid].name,
                    "summary": f"Conflict on node {merged_nodes[lid].name}: target parent was removed",
                }
            )
            continue
        walk, seen_w = p_lid, {lid}
        while walk is not None and walk not in seen_w:
            seen_w.add(walk)
            walk = resolve_alias(merged_parent.get(walk))
        if walk is not None:
            conflicts.append(
                {
                    "kind": "cycle_conflict",
                    "path": merged_nodes[lid].name,
                    "summary": f"Conflict: reparenting created a cycle involving {merged_nodes[lid].name}",
                }
            )
            continue
        skey = (p_lid, merged_subpath[lid], merged_nodes[lid].name)
        if skey in sibling_seen:
            other = sibling_seen[skey]
            na_m, nb_m = merged_nodes[other], merged_nodes[lid]
            if (
                other.startswith("no:")
                and lid.startswith("nt:")
                and (na_m.type, na_m.instance, sorted(na_m.groups), sorted(na_m.node_paths), na_m.properties)
                == (nb_m.type, nb_m.instance, sorted(nb_m.groups), sorted(nb_m.node_paths), nb_m.properties)
            ):
                alias[lid] = other
                merged_nodes.pop(lid, None)
                continue
            ckind = (
                "add_add_conflict" if other.startswith("no:") and lid.startswith("nt:") else "path_collision_conflict"
            )
            conflicts.append(
                {
                    "kind": ckind,
                    "path": nb_m.name,
                    "summary": f"Conflict: two nodes claim the same name {nb_m.name!r} under the same parent",
                }
            )
            continue
        sibling_seen[skey] = lid
        children_map.setdefault(p_lid, []).append(lid)

    # Apply add-add container aliases to nlid_t so connections, editables and NodePaths map cleanly.
    if alias:
        for k_i, v_lid in list(nlid_t.items()):
            resolved = resolve_alias(v_lid)
            if resolved is not None:
                nlid_t[k_i] = resolved

    # Three-way merge sibling child order per parent (O(N) via pre-inverted lid->idx maps).
    lid_to_idx_b = {lid_n: idx_n for idx_n, lid_n in nlid_b.items()}
    lid_to_idx_o = {lid_n: idx_n for idx_n, lid_n in nlid_o.items()}
    lid_to_idx_t = {lid_n: idx_n for idx_n, lid_n in nlid_t.items()}

    def _side_child_pos(
        sidx: _SceneIndex, nlid: dict[int, str], lid_to_idx: dict[str, int], p_lid: str
    ) -> dict[str, int]:
        idx_n = lid_to_idx.get(p_lid)
        if idx_n is None:
            return {}
        pos: dict[str, int] = {}
        for rank, c_idx in enumerate(sidx.children[idx_n]):
            c_lid = resolve_alias(nlid[c_idx])
            if c_lid is not None and c_lid not in pos:
                pos[c_lid] = rank
        return pos

    for p_lid, kids in list(children_map.items()):
        if p_lid is None or len(kids) < 2:
            continue
        b_pos = _side_child_pos(ib, nlid_b, lid_to_idx_b, p_lid)
        o_pos = _side_child_pos(io, nlid_o, lid_to_idx_o, p_lid)
        t_pos = _side_child_pos(it, nlid_t, lid_to_idx_t, p_lid)
        common = [c for c in kids if c in b_pos and c in o_pos and c in t_pos]
        b_seq = sorted(common, key=lambda c: b_pos[c])
        o_seq = sorted(common, key=lambda c: o_pos[c])
        t_seq = sorted(common, key=lambda c: t_pos[c])
        ok_ord, chosen_seq = _three_way(b_seq, o_seq, t_seq)
        if ok_ord and len(common) < len(kids):
            # Keep the agreed order of surviving siblings. An insertion or reparenting also fixes
            # the order relative to its neighbors. Report incompatible anchors instead of moving a control.
            order: TopologicalSorter[str] = TopologicalSorter()
            for child in kids:
                order.add(child)
            for prev, child in pairwise(chosen_seq):
                order.add(child, prev)
            anchors = set(common)
            for positions in (o_pos, t_pos):
                present = sorted((c for c in kids if c in positions), key=positions.__getitem__)
                for prev, child in pairwise(present):
                    if prev not in anchors or child not in anchors:
                        order.add(child, prev)
            try:
                chosen_seq = list(order.static_order())
            except CycleError:
                ok_ord = False
        if not ok_ord:
            p_name = merged_nodes[p_lid].name
            conflicts.append(
                {
                    "kind": "child_order_conflict",
                    "path": p_name,
                    "base": [merged_nodes[c].name for c in b_seq],
                    "ours": [merged_nodes[c].name for c in o_seq],
                    "theirs": [merged_nodes[c].name for c in t_seq],
                    "summary": f"Conflict reordering children of {p_name}",
                }
            )
            continue
        children_map[p_lid] = chosen_seq

    # Three-way merge [gd_scene ...] header_extra.
    merged_header_extra: dict[str, str] = {}
    for hk in dict.fromkeys((*base.header_extra, *ours.header_extra, *theirs.header_extra)):
        ok_h, hv = _three_way(base.header_extra.get(hk), ours.header_extra.get(hk), theirs.header_extra.get(hk))
        if not ok_h:
            conflicts.append(
                {
                    "kind": "header_conflict",
                    "path": "gd_scene",
                    "property": hk,
                    "base": base.header_extra.get(hk, "(unset)"),
                    "ours": ours.header_extra.get(hk, "(unset)"),
                    "theirs": theirs.header_extra.get(hk, "(unset)"),
                    "summary": f"Conflict on gd_scene header attribute {hk}",
                }
            )
        elif hv is not None:
            merged_header_extra[hk] = hv

    def _fail() -> dict[str, Any]:
        return {
            "ok": False,
            "conflict_count": len(conflicts),
            "conflicts": conflicts,
            "summary": "\n".join(c["summary"] for c in conflicts),
            "stats": {"elapsed_ms": round((time.perf_counter() - started) * 1000.0, 2)},
        }

    if conflicts:
        return _fail()

    # 4. Pre-order node walk, anchored parent reconstruction, deduplicating unique_id ONLY on colliding added nodes.
    ordered_nodes: list[SceneNode] = []
    ordered_lids: list[str] = []
    lid_to_path: dict[str, str] = {}
    used_non_override_uids: set[int] = {
        n.unique_id
        for lid, n in merged_nodes.items()
        if lid.startswith("nb:") and not n.is_override and n.unique_id is not None
    }
    next_uid = 100_000_001

    def walk_tree(lid: str, parent_path: str | None) -> None:
        nonlocal next_uid
        node = merged_nodes[lid]
        subp = merged_subpath[lid]
        node.parent = None if parent_path is None else _join_path(parent_path, subp)
        if not lid.startswith("nb:") and not node.is_override and node.unique_id is not None:
            if node.unique_id in used_non_override_uids:
                while next_uid in used_non_override_uids:
                    next_uid += 1
                node.unique_id = next_uid
            used_non_override_uids.add(node.unique_id)
        ordered_nodes.append(node)
        ordered_lids.append(lid)
        lid_to_path[lid] = node.path
        for child_lid in children_map.get(lid, []):
            walk_tree(child_lid, node.path)

    for root_lid in children_map.get(None, []):
        walk_tree(root_lid, None)

    # Remap NodePath("...") tokens inside node properties to reflect renamed/reparented targets or owners.
    def _remap_target_path(target_path: str, sidx: _SceneIndex, nlid: dict[int, str]) -> tuple[bool, str]:
        if target_path in sidx.path_to_idx:
            t_lid = resolve_alias(nlid[sidx.path_to_idx[target_path]])
            if t_lid is not None and t_lid in lid_to_path:
                return True, lid_to_path[t_lid]
            return False, target_path
        anc, subp = _find_instanced_anchor(target_path, sidx)
        if anc is not None:
            a_lid = resolve_alias(nlid[anc])
            if a_lid is not None and a_lid in lid_to_path:
                return True, _join_path(lid_to_path[a_lid], subp)
            return False, target_path
        return True, target_path

    side_lookup = {"base": (ib, nlid_b), "ours": (io, nlid_o), "theirs": (it, nlid_t)}
    for lid, node in zip(ordered_lids, ordered_nodes, strict=True):
        cur_owner = node.path
        for prop, val in list(node.properties.items()):
            if "NodePath(" not in val:
                continue
            side_name, orig_owner = prop_origin.get((lid, prop), ("ours", cur_owner))
            sidx, nlid = side_lookup[side_name]

            def _rewrite_np(
                m: re.Match[str],
                _orig: str = orig_owner,
                _cur: str = cur_owner,
                _sidx: _SceneIndex = sidx,
                _nlid: dict[int, str] = nlid,
                _prop: str = prop,
                _node: SceneNode = node,
            ) -> str:
                if m.group(1) is None:
                    return m.group(0)
                raw_np = _unescape(m.group(1))
                resolved, subprop = _resolve_node_path(_orig, raw_np)
                if resolved is None:
                    return m.group(0)
                exists, new_target = _remap_target_path(resolved, _sidx, _nlid)
                if not exists:
                    conflicts.append(
                        {
                            "kind": "node_path_conflict",
                            "path": _node_label(_node),
                            "property": _prop,
                            "summary": (
                                f"Conflict on {_node_label(_node)}.{_prop}: NodePath target {resolved!r} was deleted"
                            ),
                        }
                    )
                    return m.group(0)
                if new_target == resolved and _cur == _orig:
                    return m.group(0)
                return f"NodePath({_quote(_relative_node_path(_cur, new_target) + subprop)})"

            node.properties[prop] = _NODEPATH_TOKEN_RE.sub(_rewrite_np, val)

    if conflicts:
        return _fail()

    # 5. Merge connections before allocating IDs. A bind can be the only reference to a resource.
    def norm_conns(
        sc: Scene, sidx: _SceneIndex, nlid: dict[int, str], logical: Callable[[str], str]
    ) -> dict[tuple[str, str, str, str, str], tuple[Connection, bool]]:
        out: dict[tuple[str, str, str, str, str], tuple[Connection, bool]] = {}
        for c in sc.connections:
            ok_f, fp = _remap_target_path(c.from_path, sidx, nlid)
            ok_t, tp = _remap_target_path(c.to_path, sidx, nlid)
            nc = Connection(c.signal, fp, tp, c.method, {k: logical(v) for k, v in c.extra.items()})
            out[nc.key] = (nc, ok_f and ok_t)
        return out

    cb_c = norm_conns(base, ib, nlid_b, log_b)
    co_c = norm_conns(ours, io, nlid_o, log_o)
    ct_c = norm_conns(theirs, it, nlid_t, log_t)
    merged_conns: list[Connection] = []
    for ck in dict.fromkeys((*cb_c, *co_c, *ct_c)):
        in_b, in_o, in_t = ck in cb_c, ck in co_c, ck in ct_c
        edge = f"{ck[1]}.{ck[0]} -> {ck[2]}.{ck[3]}"
        if in_o and in_t:
            base_ex = cb_c[ck][0].extra if in_b else None
            ok_c, chosen_ex = _three_way(base_ex, co_c[ck][0].extra, ct_c[ck][0].extra)
            if not ok_c:
                conflicts.append(
                    {"kind": "connection_conflict", "path": edge, "summary": f"Conflict on connection {edge}"}
                )
            elif not (co_c[ck][1] and ct_c[ck][1]):
                conflicts.append(
                    {
                        "kind": "connection_conflict",
                        "path": edge,
                        "summary": f"Conflict: connection {edge} references deleted node",
                    }
                )
            else:
                merged_conns.append(Connection(ck[0], ck[1], ck[2], ck[3], dict(chosen_ex)))
        elif in_o and in_b:
            if co_c[ck][0].extra != cb_c[ck][0].extra:
                conflicts.append(
                    {
                        "kind": "connection_conflict",
                        "path": edge,
                        "summary": f"Conflict on connection {edge}: deleted by theirs, modified by ours",
                    }
                )
        elif in_t and in_b:
            if ct_c[ck][0].extra != cb_c[ck][0].extra:
                conflicts.append(
                    {
                        "kind": "connection_conflict",
                        "path": edge,
                        "summary": f"Conflict on connection {edge}: deleted by ours, modified by theirs",
                    }
                )
        elif in_o:
            if not co_c[ck][1]:
                conflicts.append(
                    {
                        "kind": "connection_conflict",
                        "path": edge,
                        "summary": f"Conflict: connection {edge} references deleted node",
                    }
                )
            else:
                merged_conns.append(co_c[ck][0])
        elif in_t:
            if not ct_c[ck][1]:
                conflicts.append(
                    {
                        "kind": "connection_conflict",
                        "path": edge,
                        "summary": f"Conflict: connection {edge} references deleted node",
                    }
                )
            else:
                merged_conns.append(ct_c[ck][0])

    # 6. Revive referenced sub-resources and assign final IDs across nodes, resources and connections.
    sub_queue: deque[str] = deque()
    seen_srefs: set[str] = set()
    for conn in merged_conns:
        for value in conn.extra.values():
            for sid in _find_refs(value)[1]:
                if sid not in seen_srefs:
                    seen_srefs.add(sid)
                    sub_queue.append(sid)
    for node in ordered_nodes:
        for v in node.properties.values():
            if "SubResource(" in v:
                for sid in _find_refs(v)[1]:
                    if sid not in seen_srefs:
                        seen_srefs.add(sid)
                        sub_queue.append(sid)
    for _, sr in merged_subs.values():
        for v in sr.properties.values():
            if "SubResource(" in v:
                for sid in _find_refs(v)[1]:
                    if sid not in seen_srefs:
                        seen_srefs.add(sid)
                        sub_queue.append(sid)
    while sub_queue:
        sid = sub_queue.popleft()
        if sid in merged_subs:
            continue
        if sid in deleted_subs:
            merged_subs[sid] = deleted_subs[sid]
            for v in deleted_subs[sid][1].properties.values():
                if "SubResource(" in v:
                    for child_sid in _find_refs(v)[1]:
                        if child_sid not in seen_srefs:
                            seen_srefs.add(child_sid)
                            sub_queue.append(child_sid)
        elif sid.startswith(("sb:", "so:", "st:")):
            conflicts.append(
                {
                    "kind": "resource_conflict",
                    "path": sid,
                    "summary": f"Conflict: surviving scene references missing sub-resource {sid}",
                }
            )
    if conflicts:
        return _fail()

    # Allocate non-colliding SubResource and ExtResource IDs and rewrite all references.
    final_sub_id: dict[str, str] = {}
    used_sids: set[str] = set()
    for lid, (pref, _) in merged_subs.items():
        cid, suf = pref, 2
        while cid in used_sids:
            cid, suf = f"{pref}_{suf}", suf + 1
        final_sub_id[lid] = cid
        used_sids.add(cid)

    ext_keys: list[tuple[str, str]] = []
    ext_seen: set[tuple[str, str]] = set()
    for val in (
        *(v for _, sr in merged_subs.values() for v in sr.properties.values()),
        *(n.instance for n in ordered_nodes if n.instance is not None),
        *(v for n in ordered_nodes for v in n.properties.values()),
        *(v for conn in merged_conns for v in conn.extra.values()),
    ):
        if "ExtResource(" in val:
            for rk in _find_refs(val)[0]:
                if "|" in rk:
                    et, ep = rk.split("|", 1)
                    if (et, ep) not in ext_seen:
                        ext_seen.add((et, ep))
                        ext_keys.append((et, ep))

    final_ext_id: dict[tuple[str, str], str] = {}
    used_eids: set[str] = set()
    final_exts: list[ExtResource] = []
    for idx_e, ek in enumerate(ext_keys, start=1):
        meta = ext_meta.get(ek)
        cid, suf = (meta.id if meta is not None else str(idx_e)), 2
        while cid in used_eids:
            cid, suf = f"{idx_e}_{suf}", suf + 1
        used_eids.add(cid)
        final_ext_id[ek] = cid
        final_exts.append(ExtResource(cid, ek[0], ek[1], meta.uid if meta else None, dict(meta.extra) if meta else {}))

    finalize = _cached_rewriter(
        ext_fn=lambda rk: (
            f"ExtResource({_quote(final_ext_id.get((rk.split('|', 1)[0], rk.split('|', 1)[1]), rk))})"
            if "|" in rk
            else f"ExtResource({_quote(rk)})"
        ),
        sub_fn=lambda lid: f"SubResource({_quote(final_sub_id.get(lid, lid))})",
    )
    final_subs = _toposort_subs(
        [
            SubResource(final_sub_id[lid], sr.type, {k: finalize(v) for k, v in sr.properties.items()}, dict(sr.extra))
            for lid, (_, sr) in merged_subs.items()
        ]
    )
    for node in ordered_nodes:
        if node.instance is not None:
            node.instance = finalize(node.instance)
        node.properties = {k: finalize(v) for k, v in node.properties.items()}

    for conn in merged_conns:
        conn.extra = {k: finalize(v) for k, v in conn.extra.items()}

    def norm_edits(sc: Scene, sidx: _SceneIndex, nlid: dict[int, str]) -> tuple[list[str], dict[str, bool]]:
        paths: list[str] = []
        alive: dict[str, bool] = {}
        for ep in sc.editables:
            ok_e, new_p = _remap_target_path(ep, sidx, nlid)
            paths.append(new_p)
            alive[new_p] = ok_e
        return paths, alive

    eb_p, _ = norm_edits(base, ib, nlid_b)
    eo_p, eo_alive = norm_edits(ours, io, nlid_o)
    et_p, et_alive = norm_edits(theirs, it, nlid_t)
    merged_edits = _merge_set_list(eb_p, eo_p, et_p)
    for ep in merged_edits:
        if not eo_alive.get(ep, True) or not et_alive.get(ep, True):
            conflicts.append(
                {
                    "kind": "editable_conflict",
                    "path": ep,
                    "summary": f"Conflict: editable path {ep!r} targets a deleted node",
                }
            )
    if conflicts:
        return _fail()

    merged_text = serialize_scene(
        Scene(
            format=max(base.format, ours.format, theirs.format),
            uid=ours.uid or theirs.uid or base.uid,
            load_steps=1 if (base.load_steps is not None or ours.load_steps is not None) else None,
            header_extra=merged_header_extra,
            ext_resources=final_exts,
            sub_resources=final_subs,
            nodes=ordered_nodes,
            connections=merged_conns,
            editables=merged_edits,
        )
    )
    elapsed_ms = round((time.perf_counter() - started) * 1000.0, 2)
    return {
        "ok": True,
        "conflict_count": 0,
        "conflicts": [],
        "merged": merged_text,
        "summary": (
            f"Merged cleanly ({len(ordered_nodes)} nodes, {len(final_subs)} sub-resources, {len(final_exts)} ext)."
        ),
        "stats": {"nodes": len(ordered_nodes), "elapsed_ms": elapsed_ms},
    }


def merge_files(base_path: Path, ours_path: Path, theirs_path: Path, *, out: Path | None = None) -> dict[str, Any]:
    """Three-way merges three ``.tscn`` files on disk; writes ``out`` atomically only when conflict-free."""
    for path in (base_path, ours_path, theirs_path):
        if not path.is_file():
            raise AaaError("no_scene", f"No scene file at {path}.")
    result = merge_scenes(
        base_path.read_text(encoding="utf-8"),
        ours_path.read_text(encoding="utf-8"),
        theirs_path.read_text(encoding="utf-8"),
    )
    if out is not None and result["ok"]:
        out.parent.mkdir(parents=True, exist_ok=True)
        tmp_path: Path | None = None
        try:
            with tempfile.NamedTemporaryFile(
                mode="w", encoding="utf-8", dir=out.parent, prefix=f".{out.name}.", suffix=".tmp", delete=False
            ) as fh:
                tmp_path = Path(fh.name)
                fh.write(result["merged"])
            tmp_path.replace(out)
        except BaseException:
            if tmp_path is not None and tmp_path.exists():
                tmp_path.unlink()
            raise
        result["out"] = str(out)
    return result
