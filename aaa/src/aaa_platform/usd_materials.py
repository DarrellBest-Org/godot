"""UsdPreviewSurface networks as glTF materials (docs/COMMANDS.md, "USD import").

A network's inputs are constants, textures (with a channel, a scale, a bias and a colour space) or primvars; glTF wants
a base colour with alpha, one occlusion-roughness-metallic image and a normal map in a fixed encoding. Each texture is
therefore evaluated as the network says and written in glTF's layout, rather than passed on and hoped to match. What
cannot be carried over is a warning naming the material, and a material whose surface is no UsdPreviewSurface at all is
``unread``, as is one with a texture that cannot be read: the caller counts it as lost.
"""

from __future__ import annotations

import io
import math
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Any

import numpy as np
from numpy.typing import NDArray
from PIL import Image
from pxr import Ar, Sdf, Usd, UsdShade

Floats = NDArray[np.float64]
CHANNELS = {"r": 0, "g": 1, "b": 2, "a": 3}
REPEAT, CLAMP, MIRROR = 10497, 33071, 33648
WRAPS = {"repeat": REPEAT, "clamp": CLAMP, "mirror": MIRROR, "black": CLAMP, "useMetadata": REPEAT}
# UsdPreviewSurface inputs with no counterpart in Godot's glTF import, and the value that means "not used".
NOT_CARRIED = {"clearcoat": 0.0, "displacement": 0.0, "useSpecularWorkflow": 0, "ior": 1.5}
IDENTITY_UV = np.array([[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]])  # row vectors: (s, t, 1) @ matrix


@dataclass(frozen=True)
class Texture:
    file: str
    channel: str
    scale: tuple[float, ...]
    bias: tuple[float, ...]
    linear: bool
    wrap: tuple[int, int]
    uv_name: str
    uv_matrix: tuple[tuple[float, ...], ...]


@dataclass(frozen=True)
class Primvar:
    name: str
    fallback: Any


@dataclass
class Look:
    """One glTF material. Images are PNG bytes."""

    path: str
    name: str
    base_factor: tuple[float, float, float, float] = (1.0, 1.0, 1.0, 1.0)
    base_image: bytes | None = None
    metallic: float = 0.0
    roughness: float = 0.5
    orm_image: bytes | None = None
    occlusion: bool = False
    normal_image: bytes | None = None
    emissive: tuple[float, float, float] = (0.0, 0.0, 0.0)
    emissive_image: bytes | None = None
    alpha_mode: str = "OPAQUE"
    alpha_cutoff: float = 0.5
    double_sided: bool = False
    wrap: tuple[int, int] = (REPEAT, REPEAT)
    uv_name: str = "st"
    uv_matrix: Floats = field(default_factory=lambda: IDENTITY_UV.copy())
    color_primvar: str | None = None

    @property
    def textured(self) -> bool:
        return any((self.base_image, self.orm_image, self.normal_image, self.emissive_image))


class MaterialReader:
    """Reads materials of one stage. ``readable`` raises for a file outside the tools' scope."""

    def __init__(self, readable: Callable[[Path], Path]) -> None:
        self.readable = readable
        self.warnings: list[str] = []
        self.unread: dict[str, str] = {}
        self._pixels: dict[str, Floats | None] = {}

    def read(self, material: UsdShade.Material, path: str) -> Look:
        look = Look(path=path, name=path.rsplit("/", 1)[-1])
        surface = _surface(material)
        if surface is None:
            self.unread[path] = "no UsdPreviewSurface shader (MaterialX, MDL and other networks are not read)"
            return look
        inputs = {name: self._input(surface, name, path) for name in _INPUTS}
        for name, unused in NOT_CARRIED.items():
            value = self._input(surface, name, path)
            if value is not None and value != unused:
                self.warnings.append(f"{path}: {name} is not carried over")
        textures = [value for value in inputs.values() if isinstance(value, Texture)]
        if textures:
            first = textures[0]
            look.wrap, look.uv_name, look.uv_matrix = first.wrap, first.uv_name, np.array(first.uv_matrix)
            if any((t.wrap, t.uv_name, t.uv_matrix) != (first.wrap, first.uv_name, first.uv_matrix) for t in textures):
                self.warnings.append(f"{path}: its textures use different UVs or wrapping; all follow {first.file}")
        self._base(look, inputs["diffuseColor"], inputs["opacity"], inputs["opacityThreshold"])
        self._packed(look, inputs["occlusion"], inputs["roughness"], inputs["metallic"])
        self._normal(look, inputs["normal"])
        self._emission(look, inputs["emissiveColor"])
        return look

    # ---- the network

    def _input(self, shader: UsdShade.Shader, name: str, path: str) -> Any:
        """A constant, a Texture, a Primvar, or None when nothing is authored."""
        source = shader.GetInput(name)
        if not source:
            return None
        attributes = source.GetValueProducingAttributes()
        if not attributes:
            return None
        attribute = attributes[0]
        node = UsdShade.Shader(attribute.GetPrim())
        if UsdShade.Utils.GetType(attribute.GetName()) != UsdShade.AttributeType.Output or not node:
            return _plain(attribute.Get(Usd.TimeCode.EarliestTime()))
        kind = node.GetIdAttr().Get() or ""
        if kind == "UsdUVTexture":
            return self._texture(node, UsdShade.Utils.GetBaseNameAndType(attribute.GetName())[0], path)
        if kind.startswith("UsdPrimvarReader_"):
            return Primvar(_text(_value(node, "varname")), _value(node, "fallback"))
        self.warnings.append(f"{path}: {name} comes from a {kind or 'nameless'} node, which is not read")
        return None

    def _texture(self, node: UsdShade.Shader, channel: str, path: str) -> Any:
        asset = _value(node, "file")
        fallback = _value(node, "fallback")
        file = asset.resolvedPath if isinstance(asset, Sdf.AssetPath) else ""
        if not file or self._load(file, path) is None:
            named = asset.path if isinstance(asset, Sdf.AssetPath) else "no file"
            self.unread[path] = f"its texture {named} cannot be read; the fallback colour stands in"
            values = tuple(fallback) if fallback is not None else (0.0, 0.0, 0.0, 1.0)
            return values[:3] if channel == "rgb" else values[CHANNELS[channel]]
        uv_name, uv_matrix = self._coordinates(node, path)
        space = _value(node, "sourceColorSpace") or "auto"
        pixels = self._load(file, path)
        assert pixels is not None
        wraps = [str(_value(node, side) or "useMetadata") for side in ("wrapS", "wrapT")]
        if "black" in wraps:
            self.warnings.append(f"{path}: black outside the texture is not carried over; its edge is repeated")
        return Texture(
            file=file,
            channel=channel,
            scale=tuple(_value(node, "scale") or (1.0, 1.0, 1.0, 1.0)),
            bias=tuple(_value(node, "bias") or (0.0, 0.0, 0.0, 0.0)),
            linear=space == "raw" or (space == "auto" and pixels.shape[2] < 3),
            wrap=(WRAPS.get(wraps[0], REPEAT), WRAPS.get(wraps[1], REPEAT)),
            uv_name=uv_name,
            uv_matrix=tuple(tuple(float(v) for v in row) for row in uv_matrix),
        )

    def _coordinates(self, texture: UsdShade.Shader, path: str) -> tuple[str, Floats]:
        """The primvar a texture is laid out by, and the UsdTransform2d nodes on the way, as one matrix."""
        matrix = IDENTITY_UV.copy()
        source = texture.GetInput("st")
        while source:
            attributes = source.GetValueProducingAttributes()
            node = UsdShade.Shader(attributes[0].GetPrim()) if attributes else None
            kind = node.GetIdAttr().Get() if node else None
            if node and kind == "UsdTransform2d":
                matrix = _transform2d(node) @ matrix
                source = node.GetInput("in")
                continue
            if node and kind == "UsdPrimvarReader_float2":
                return _text(_value(node, "varname")) or "st", matrix
            break
        self.warnings.append(f"{path}: a texture has no readable UVs; the primvar st is used")
        return "st", matrix

    # ---- pixels

    def _load(self, file: str, path: str) -> Floats | None:
        """The image as floats in [0, 1], rows x columns x channels, or None. Also reads from inside a .usdz."""
        if file not in self._pixels:
            self.readable(Path(Ar.SplitPackageRelativePathOuter(file)[0]))
            self._pixels[file] = None
            asset = Ar.GetResolver().OpenAsset(Ar.ResolvedPath(file))
            if asset:
                with asset:
                    data = bytes(asset.GetBuffer())
                try:
                    self._pixels[file] = _decode(data)
                except (OSError, ValueError):
                    self.warnings.append(f"{path}: {Path(file).name} is not an image Pillow can read")
        return self._pixels[file]

    def _channel(self, texture: Texture, size: tuple[int, int] | None = None) -> Floats:
        """One channel of a texture with its scale and bias, as rows x columns."""
        pixels = self._pixels[texture.file]
        assert pixels is not None
        index = 0 if texture.channel == "rgb" else CHANNELS[texture.channel]
        plane = _rgba(pixels)[..., index]
        if not texture.linear and index < 3:
            plane = srgb_to_linear(plane)
        return _resized(np.clip(plane * texture.scale[index] + texture.bias[index], 0.0, 1.0), size)

    def _colour(self, texture: Texture) -> tuple[Floats, tuple[float, float, float]]:
        """sRGB-encoded pixels and a factor. A plain tint stays a factor, so its texture is kept as it was."""
        pixels = self._pixels[texture.file]
        assert pixels is not None
        rgb = _rgba(pixels)[..., :3]
        if texture.channel != "rgb":
            rgb = np.repeat(rgb[..., CHANNELS[texture.channel]][..., None], 3, axis=2)
        scale, bias = np.array(texture.scale[:3]), np.array(texture.bias[:3])
        if np.any(bias != 0) or np.any(scale < 0) or np.any(scale > 1):
            linear = rgb if texture.linear else srgb_to_linear(rgb)
            return linear_to_srgb(np.clip(linear * scale + bias, 0.0, 1.0)), (1.0, 1.0, 1.0)
        return (linear_to_srgb(rgb) if texture.linear else rgb), _triple(scale)

    # ---- glTF's layout

    def _base(self, look: Look, colour: Any, opacity: Any, threshold: Any) -> None:
        image: Floats | None = None
        factor = (0.18, 0.18, 0.18) if colour is None else (1.0, 1.0, 1.0)
        if isinstance(colour, Texture):
            image, factor = self._colour(colour)
        elif isinstance(colour, Primvar):
            look.color_primvar = colour.name
        elif colour is not None:
            factor = _triple(colour)
        alpha = 1.0
        if isinstance(opacity, Texture):
            mask = self._channel(opacity, image.shape[:2] if image is not None else None)
            rgb = image if image is not None else np.ones((*mask.shape, 3))
            image = np.dstack([rgb, mask])
        elif isinstance(opacity, Primvar):
            self.warnings.append(f"{look.path}: opacity from the primvar {opacity.name} is not carried over")
        elif opacity is not None:
            alpha = float(opacity)
        cutoff = float(threshold) if isinstance(threshold, (int, float)) else 0.0
        if isinstance(opacity, Texture) or alpha < 1.0:
            look.alpha_mode = "MASK" if cutoff > 0 else "BLEND"
            look.alpha_cutoff = cutoff if cutoff > 0 else 0.5
        look.base_factor = (*factor, alpha)
        look.base_image = _png(image) if image is not None else None

    def _packed(self, look: Look, occlusion: Any, roughness: Any, metallic: Any) -> None:
        sources = [occlusion, roughness, metallic]
        for index, (name, value) in enumerate(zip(("occlusion", "roughness", "metallic"), sources, strict=True)):
            if isinstance(value, Primvar):
                self.warnings.append(f"{look.path}: {name} from the primvar {value.name} is not carried over")
                sources[index] = value.fallback
        look.roughness = 0.5 if sources[1] is None else 1.0 if isinstance(sources[1], Texture) else float(sources[1])
        look.metallic = 0.0 if sources[2] is None else 1.0 if isinstance(sources[2], Texture) else float(sources[2])
        look.occlusion = isinstance(sources[0], Texture)
        textures = [value for value in sources if isinstance(value, Texture)]
        if not textures:
            return
        size = max((self._channel(texture).shape for texture in textures), key=math.prod)
        planes = [self._channel(v, size) if isinstance(v, Texture) else np.ones(size) for v in sources]
        look.orm_image = _png(np.dstack(planes))

    def _normal(self, look: Look, normal: Any) -> None:
        if normal is None or not isinstance(normal, Texture):
            return
        pixels = self._pixels[normal.file]
        assert pixels is not None
        rgb = _rgba(pixels)[..., :3]
        scale, bias = np.array(normal.scale[:3]), np.array(normal.bias[:3])
        if np.all(scale == 1) and np.all(bias == 0):
            # The specification asks for scale 2 and bias -1 with 8-bit maps, and many exporters leave them out.
            scale, bias = np.full(3, 2.0), np.full(3, -1.0)
        if np.any(scale != 2) or np.any(bias != -1):
            vector = rgb * scale + bias
            vector /= np.maximum(np.linalg.norm(vector, axis=2, keepdims=True), 1e-6)
            rgb = vector * 0.5 + 0.5
        look.normal_image = _png(rgb)

    def _emission(self, look: Look, emission: Any) -> None:
        if isinstance(emission, Texture):
            image, look.emissive = self._colour(emission)
            look.emissive_image = _png(image)
        elif isinstance(emission, Primvar):
            self.warnings.append(f"{look.path}: emission from the primvar {emission.name} is not carried over")
        elif emission is not None:
            look.emissive = _triple(emission)


_INPUTS = (
    "diffuseColor",
    "opacity",
    "opacityThreshold",
    "occlusion",
    "roughness",
    "metallic",
    "normal",
    "emissiveColor",
)


def with_sides(look: Look, double_sided: bool) -> Look:
    """glTF keeps "seen from both sides" on the material; USD keeps it on the mesh."""
    return replace(look, double_sided=double_sided)


def srgb_to_linear(value: Floats) -> Floats:
    result: Floats = np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)
    return result


def linear_to_srgb(value: Floats) -> Floats:
    result: Floats = np.where(value <= 0.0031308, value * 12.92, 1.055 * np.maximum(value, 0) ** (1 / 2.4) - 0.055)
    return result


def _surface(material: UsdShade.Material) -> UsdShade.Shader | None:
    shader = material.ComputeSurfaceSource()[0]
    return shader if shader and shader.GetIdAttr().Get() == "UsdPreviewSurface" else None


def has_preview_surface(material: UsdShade.Material) -> bool:
    return _surface(material) is not None


def _value(node: UsdShade.Shader, name: str) -> Any:
    """An input's value, through any connection to the material's own interface."""
    source = node.GetInput(name)
    attributes = source.GetValueProducingAttributes() if source else []
    return attributes[0].Get(Usd.TimeCode.EarliestTime()) if attributes else None


def _text(value: Any) -> str:
    return "" if value is None else str(value)


def _plain(value: Any) -> Any:
    return tuple(float(v) for v in value) if hasattr(value, "__len__") and not isinstance(value, str) else value


def _triple(values: Any) -> tuple[float, float, float]:
    r, g, b = (float(v) for v in values)
    return r, g, b


def _transform2d(node: UsdShade.Shader) -> Floats:
    """Scale, then rotate counter-clockwise, then move."""
    sx, sy = _value(node, "scale") or (1.0, 1.0)
    tx, ty = _value(node, "translation") or (0.0, 0.0)
    angle = math.radians(_value(node, "rotation") or 0.0)
    c, s = math.cos(angle), math.sin(angle)
    return np.array([[sx * c, sx * s, 0.0], [-sy * s, sy * c, 0.0], [tx, ty, 1.0]])


def _decode(data: bytes) -> Floats:
    with Image.open(io.BytesIO(data)) as image:
        if image.mode in ("I;16", "I;16B", "I"):
            return np.asarray(image, np.float64)[..., None] / 65535.0
        if image.mode not in ("L", "LA", "RGB", "RGBA"):
            mode = "RGBA" if "transparency" in image.info or image.mode == "PA" else "RGB"
            return np.asarray(image.convert(mode), np.float64) / 255.0
        pixels = np.asarray(image, np.float64) / 255.0
    return pixels if pixels.ndim == 3 else pixels[..., None]


def _rgba(pixels: Floats) -> Floats:
    """Grey spreads over red, green and blue, and a missing alpha is 1, as the UsdUVTexture specification says."""
    count = pixels.shape[2]
    if count == 4:
        return pixels
    alpha = pixels[..., 1:2] if count == 2 else np.ones((*pixels.shape[:2], 1))
    return np.dstack([pixels if count == 3 else np.repeat(pixels[..., :1], 3, axis=2), alpha])


def _resized(plane: Floats, size: tuple[int, ...] | None) -> Floats:
    if size is None or plane.shape == tuple(size):
        return plane
    image = Image.fromarray(plane.astype(np.float32)).resize((size[1], size[0]), Image.Resampling.BILINEAR)
    return np.asarray(image, np.float64)


def _png(pixels: Floats) -> bytes:
    out = io.BytesIO()
    Image.fromarray(np.round(np.clip(pixels, 0, 1) * 255).astype(np.uint8)).save(out, "PNG")
    return out.getvalue()


__all__ = ["Look", "MaterialReader", "has_preview_surface", "linear_to_srgb", "srgb_to_linear", "with_sides"]
