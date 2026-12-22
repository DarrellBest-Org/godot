"""A spectral reference for the `aaa_sky` add-on: sky radiance and sunlight computed on the CPU, wavelength by
wavelength.

The add-on's shaders carry four wavelengths and turn them into linear sRGB with one matrix. This module is where that
matrix comes from (`fit_matrix`) and what the shaders are tested against (`Atmosphere.radiance`): the same air solved
at 37 wavelengths from 380 to 740 nm, single scattering integrated along the ray plus the multiple scattering of
Hillaire 2020 ("A Scalable and Production Ready Sky and Atmosphere Rendering Technique").

Units: kilometres, and radiance scaled so that `SUN_SCALE` makes a white surface facing an unfiltered sun 1.0, which
is what a Godot `DirectionalLight3D` of energy 1 does.

The solar spectrum (ASTM G-173), ozone cross sections (233 K, University of Bremen) and CIE 1931 colour matching
functions are the tables published with Eric Bruneton's "Precomputed Atmospheric Scattering"
(https://github.com/ebruneton/precomputed_atmospheric_scattering, BSD 3-Clause, Copyright (c) 2017 Eric Bruneton).
"""

from __future__ import annotations

from dataclasses import dataclass, field

import numpy as np
from numpy.typing import NDArray

Array = NDArray[np.float64]

GROUND = 6360.0
TOP = 6460.0
RAYLEIGH_HEIGHT = 8.0

# nm, solar irradiance W/m2/nm, ozone cross section m2, CIE x, y, z
_TABLE = np.array([
    (380, 1.01249, 2.818e-28, 0.00137, 0.00004, 0.00645),
    (390, 1.14716, 6.636e-28, 0.00424, 0.00012, 0.02005),
    (400, 1.72765, 1.527e-27, 0.01431, 0.00040, 0.06785),
    (410, 1.73054, 2.763e-27, 0.04351, 0.00121, 0.20740),
    (420, 1.6887, 5.52e-27, 0.13438, 0.00400, 0.64560),
    (430, 1.61253, 8.451e-27, 0.28390, 0.01160, 1.38560),
    (440, 1.91198, 1.582e-26, 0.34828, 0.02300, 1.74706),
    (450, 2.03474, 2.316e-26, 0.33620, 0.03800, 1.77211),
    (460, 2.02042, 3.669e-26, 0.29080, 0.06000, 1.66920),
    (470, 2.02212, 4.924e-26, 0.19536, 0.09098, 1.28764),
    (480, 1.93377, 7.752e-26, 0.09564, 0.13902, 0.81295),
    (490, 1.95809, 9.016e-26, 0.03201, 0.20802, 0.46518),
    (500, 1.91686, 1.48e-25, 0.00490, 0.32300, 0.27200),
    (510, 1.8298, 1.602e-25, 0.00930, 0.50300, 0.15820),
    (520, 1.8685, 2.139e-25, 0.06327, 0.71000, 0.07825),
    (530, 1.8931, 2.755e-25, 0.16550, 0.86200, 0.04216),
    (540, 1.85149, 3.091e-25, 0.29040, 0.95400, 0.02030),
    (550, 1.8504, 3.5e-25, 0.43345, 0.99495, 0.00875),
    (560, 1.8341, 4.266e-25, 0.59450, 0.99500, 0.00390),
    (570, 1.8345, 4.672e-25, 0.76210, 0.95200, 0.00210),
    (580, 1.8147, 4.398e-25, 0.91630, 0.87000, 0.00165),
    (590, 1.78158, 4.701e-25, 1.02630, 0.75700, 0.00110),
    (600, 1.7533, 5.019e-25, 1.06220, 0.63100, 0.00080),
    (610, 1.6965, 4.305e-25, 1.00260, 0.50300, 0.00034),
    (620, 1.68194, 3.74e-25, 0.85445, 0.38100, 0.00019),
    (630, 1.64654, 3.215e-25, 0.64240, 0.26500, 0.00005),
    (640, 1.6048, 2.662e-25, 0.44790, 0.17500, 0.00002),
    (650, 1.52143, 2.238e-25, 0.28350, 0.10700, 0.00000),
    (660, 1.55622, 1.852e-25, 0.16490, 0.06100, 0.00000),
    (670, 1.5113, 1.473e-25, 0.08740, 0.03200, 0.00000),
    (680, 1.474, 1.209e-25, 0.04677, 0.01700, 0.00000),
    (690, 1.4482, 9.423e-26, 0.02270, 0.00821, 0.00000),
    (700, 1.41018, 7.455e-26, 0.01136, 0.00410, 0.00000),
    (710, 1.36775, 6.566e-26, 0.00579, 0.00209, 0.00000),
    (720, 1.34188, 5.105e-26, 0.00290, 0.00105, 0.00000),
    (730, 1.31429, 4.15e-26, 0.00144, 0.00052, 0.00000),
    (740, 1.28303, 4.228e-26, 0.00069, 0.00025, 0.00000),
])  # fmt: skip
_XYZ_TO_SRGB = np.array([[3.2406, -1.5372, -0.4986], [-0.9689, 1.8758, 0.0415], [0.0557, -0.2040, 1.0570]])

# The four wavelengths (nm) the shaders carry: the set of four on the 10 nm grid with the smallest error over
# clear to hazy skies with the sun from 5 degrees below the horizon to 85 above (see tests/test_sky.py).
SHADER_WAVELENGTHS = (440.0, 520.0, 580.0, 650.0)


@dataclass(frozen=True)
class Air:
    """What the sky is made of. `visibility_km` is the distance at which a black object fades into the horizon
    (Koschmieder, 2 percent contrast): 200 is alpine air, 60 a clear day, 20 a hazy city."""

    visibility_km: float = 60.0
    aerosol_height_km: float = 1.2
    aerosol_g: float = 0.55
    ozone_dobson: float = 300.0
    ground_albedo: float = 0.2

    @property
    def mist(self) -> float:
        """0 for dry haze, 1 for water: from 15 km of visibility down to 3."""
        return float(np.clip(np.log(15.0 / self.visibility_km) / np.log(5.0), 0.0, 1.0))

    @property
    def aerosol_albedo(self) -> float:
        return 0.94 + (0.999 - 0.94) * self.mist

    @property
    def aerosol_angstrom(self) -> float:
        return 1.2 * (1.0 - self.mist)


def _aerosol_phase(nu: Array, g: float) -> Array:
    """A broad lobe and a narrow one for the glow round the sun, as in air.glslinc."""
    broad = 3 / (8 * np.pi) * (1 - g * g) * (1 + nu**2) / ((2 + g * g) * (1 + g * g - 2 * g * nu) ** 1.5)
    k = 0.93
    narrow = (1 - k * k) / (4 * np.pi * (1 + k * k - 2 * k * nu) ** 1.5)
    return np.asarray(0.92 * broad + 0.08 * narrow)


def _density(height: Array, air: Air) -> Array:
    """Rayleigh, aerosol and ozone density (1 at the reference height) as the last axis."""
    ozone = np.where(height < 25.0, (height - 10.0) / 15.0, (40.0 - height) / 15.0).clip(0.0)
    return np.stack([np.exp(-height / RAYLEIGH_HEIGHT), np.exp(-height / air.aerosol_height_km), ozone], -1)


def _to_top(radius: Array, mu: Array) -> Array:
    return -radius * mu + np.sqrt(np.maximum(radius**2 * (mu**2 - 1.0) + TOP**2, 0.0))


def _to_ground(radius: Array, mu: Array) -> Array:
    """Distance to the ground, or infinity."""
    under = radius**2 * (mu**2 - 1.0) + GROUND**2
    hit = (under >= 0.0) & (mu < 0.0)
    return np.where(hit, -radius * mu - np.sqrt(np.maximum(under, 0.0)), np.inf)


@dataclass
class Atmosphere:
    air: Air = field(default_factory=Air)
    wavelengths: tuple[float, ...] = tuple(_TABLE[:, 0])

    def __post_init__(self) -> None:
        nm = np.asarray(self.wavelengths, float)
        um = nm / 1000.0
        self.solar: Array = np.interp(nm, _TABLE[:, 0], _TABLE[:, 1])
        rayleigh = 1.24062e-3 * um**-4  # per km at sea level
        aerosol = max(3.912 / self.air.visibility_km - 1.24062e-3 * 0.55**-4, 0.0) * (um / 0.55) ** (
            -self.air.aerosol_angstrom
        )
        ozone = np.interp(nm, _TABLE[:, 0], _TABLE[:, 2]) * self.air.ozone_dobson * 2.687e20 / 15000.0 * 1000.0
        self.scatter: Array = np.stack([rayleigh, aerosol * self.air.aerosol_albedo])
        self.extinct: Array = np.stack([rayleigh, aerosol, ozone])
        self._build_transmittance()
        self._build_multiple()

    # Transmittance to the top of the air over (height, sun zenith cosine), zero behind the ground.
    def _build_transmittance(self, heights: int = 48, cosines: int = 192, steps: int = 96) -> None:
        self._h = np.linspace(0.0, 1.0, heights) ** 2 * (TOP - GROUND)
        s = np.linspace(-1.0, 1.0, cosines)
        self._mu = np.sign(s) * np.abs(s) ** 2  # finer near the horizon
        r, mu = np.meshgrid(GROUND + self._h, self._mu, indexing="ij")
        r = np.maximum(r, GROUND + 1e-3)
        length = _to_top(r, mu)
        depth = np.zeros((heights, cosines, 3))
        for i in range(steps):
            # Quadratic steps: short ones near the eye, where the air is dense.
            a, b = (i / steps) ** 2, ((i + 1) / steps) ** 2
            t = length * (a + b) / 2
            height = np.sqrt(r**2 + t**2 + 2 * r * t * mu) - GROUND
            depth += _density(np.maximum(height, 0.0), self.air) * (length * (b - a))[..., None]
        self._t = np.exp(-(depth @ self.extinct))

    def transmittance(self, height: Array, mu: Array) -> Array:
        """Share of the sun left at `height` km when its zenith cosine is `mu`; the sun sets over its own width."""
        height, mu = np.broadcast_arrays(np.asarray(height, float), np.asarray(mu, float))
        i = np.sqrt(np.clip(height / (TOP - GROUND), 0.0, 1.0)) * (len(self._h) - 1)
        s = np.sign(mu) * np.sqrt(np.abs(mu))
        j = (s + 1.0) / 2.0 * (len(self._mu) - 1)
        i0 = np.minimum(i.astype(int), len(self._h) - 2)
        j0 = np.minimum(j.astype(int), len(self._mu) - 2)
        fi, fj = (i - i0)[..., None], (j - j0)[..., None]
        t = self._t
        value = (t[i0, j0] * (1 - fj) + t[i0, j0 + 1] * fj) * (1 - fi) + (
            t[i0 + 1, j0] * (1 - fj) + t[i0 + 1, j0 + 1] * fj
        ) * fi
        horizon = -np.sqrt(np.maximum(1.0 - (GROUND / (GROUND + np.maximum(height, 0.0))) ** 2, 0.0))
        visible = np.clip((mu - horizon) / 0.0047 * 0.5 + 0.5, 0.0, 1.0)  # 0.27 degrees: the sun's radius
        return np.asarray(value * visible[..., None])

    def _build_multiple(self, heights: int = 12, cosines: int = 24, rays: int = 64, steps: int = 24) -> None:
        self._mh = np.linspace(0.0, 1.0, heights) ** 2 * (TOP - GROUND)
        self._ms = np.linspace(-1.0, 1.0, cosines)
        k = np.arange(rays) + 0.5
        up = 1.0 - 2.0 * k / rays
        phi = np.pi * (1.0 + 5.0**0.5) * k
        side = np.sqrt(1.0 - up**2)
        radius = GROUND + np.maximum(self._mh, 1e-3)[:, None, None]
        sun_mu = self._ms[None, :, None]
        sun_side = np.sqrt(1.0 - sun_mu**2)
        mu = np.broadcast_to(up, (heights, cosines, rays))
        nu = up * sun_mu + side * np.cos(phi) * sun_side
        ground = _to_ground(radius, mu)
        length = np.minimum(_to_top(radius, mu), ground)
        light = np.zeros((heights, cosines, rays, len(self.solar)))
        feedback = np.zeros_like(light)
        through = np.ones_like(light)
        for i in range(steps):
            a, b = (i / steps) ** 2, ((i + 1) / steps) ** 2
            t, dt = length * (a + b) / 2, length * (b - a)
            r = np.sqrt(radius**2 + t**2 + 2 * radius * t * mu)
            density = _density(np.maximum(r - GROUND, 0.0), self.air)
            scatter, extinct = density[..., :2] @ self.scatter, density @ self.extinct
            step = np.exp(-extinct * dt[..., None])
            gain = scatter * (1.0 - step) / np.maximum(extinct, 1e-12) * through
            sun = self.transmittance(r - GROUND, (radius * sun_mu + t * nu) / r)
            light += gain * sun / (4 * np.pi)
            feedback += gain
            through *= step
        hit = np.isfinite(ground)
        cos_ground = (radius * sun_mu + np.where(hit, ground, 0.0) * nu) / GROUND
        bounce = self.transmittance(np.zeros_like(cos_ground), cos_ground) * np.maximum(cos_ground, 0.0)[..., None]
        light += np.where(hit[..., None], through * bounce * self.air.ground_albedo / np.pi, 0.0)
        self._m = light.mean(2) / (1.0 - feedback.mean(2))

    def multiple(self, height: Array, mu: Array) -> Array:
        """Light scattered more than once, the same from every side, per unit of scattering."""
        i = np.sqrt(np.clip(height / (TOP - GROUND), 0.0, 1.0)) * (len(self._mh) - 1)
        j = (np.clip(mu, -1.0, 1.0) + 1.0) / 2.0 * (len(self._ms) - 1)
        i0 = np.minimum(i.astype(int), len(self._mh) - 2)
        j0 = np.minimum(j.astype(int), len(self._ms) - 2)
        fi, fj = (i - i0)[..., None], (j - j0)[..., None]
        m = self._m
        return np.asarray(
            (m[i0, j0] * (1 - fj) + m[i0, j0 + 1] * fj) * (1 - fi)
            + (m[i0 + 1, j0] * (1 - fj) + m[i0 + 1, j0 + 1] * fj) * fi
        )

    def radiance(
        self, elevation: Array, azimuth: Array, sun_elevation: float, height: float = 0.05, steps: int = 64
    ) -> Array:
        """Spectral sky radiance toward `elevation` and `azimuth` from the sun (degrees), per unit of solar
        irradiance at the top of the air times the solar spectrum."""
        el, az, sun = np.radians(elevation), np.radians(azimuth), np.radians(sun_elevation)
        mu, sun_mu = np.sin(el), np.sin(sun)
        nu = mu * sun_mu + np.cos(el) * np.cos(sun) * np.cos(az)
        radius = np.full_like(mu, GROUND + height)
        length = np.minimum(_to_top(radius, mu), _to_ground(radius, mu))
        phase = np.stack([
            3 / (16 * np.pi) * (1 + nu**2),
            _aerosol_phase(nu, self.air.aerosol_g),
        ], -1)  # fmt: skip
        light = np.zeros((*mu.shape, len(self.solar)))
        through = np.ones_like(light)
        for i in range(steps):
            a, b = (i / steps) ** 2, ((i + 1) / steps) ** 2
            t, dt = length * (a + b) / 2, length * (b - a)
            r = np.sqrt(radius**2 + t**2 + 2 * radius * t * mu)
            density = _density(np.maximum(r - GROUND, 0.0), self.air)
            extinct = density @ self.extinct
            sun_here = (radius * sun_mu + t * nu) / r
            source = (density[..., :2] * phase) @ self.scatter * self.transmittance(r - GROUND, sun_here)
            source += density[..., :2] @ self.scatter * self.multiple(r - GROUND, sun_here)
            step = np.exp(-extinct * dt[..., None])
            light += through * source * (1.0 - step) / np.maximum(extinct, 1e-12)
            through *= step
        return np.asarray(light * self.solar)

    def sunlight(self, sun_elevation: float, height: float = 0.05) -> Array:
        """Spectral irradiance of the sun on a surface facing it at `height` km."""
        return np.asarray(
            self.transmittance(np.array([height]), np.array([np.sin(np.radians(sun_elevation))]))[0] * self.solar
        )


def spectrum_to_srgb(spectrum: Array) -> Array:
    """Linear sRGB of a spectrum on the 37 table wavelengths, scaled so the sun above the air has luminance 1."""
    cie = _TABLE[:, 3:6]
    white = float(_TABLE[:, 1] @ cie[:, 1])
    return np.asarray(spectrum @ cie @ _XYZ_TO_SRGB.T / white)


def fit_matrix() -> Array:
    """The matrix (four wavelengths by linear R, G, B) `AaaSkyAir.MATRIX` holds: the least squares fit of the colours
    of skies and suns from 5 degrees below the horizon to 85 above, through hazy to very clear air."""
    elevation, azimuth = (a.ravel() for a in np.meshgrid([1.0, 3, 8, 20, 45, 80], [0.0, 10, 40, 90, 180]))
    spectra = []
    for visibility in (15.0, 40.0, 120.0):
        air = Atmosphere(Air(visibility_km=visibility))
        for sun in (-5.0, -2, 0, 1, 3, 6, 12, 25, 45, 85):
            spectra.append(air.radiance(elevation, azimuth, sun))
            if sun >= 0:
                spectra.append(air.sunlight(sun)[None])
    spectrum = np.concatenate(spectra)
    colour = spectrum_to_srgb(spectrum)
    weight = 1.0 / np.abs(colour).max(1, keepdims=True)
    columns = [int(np.flatnonzero(_TABLE[:, 0] == nm)[0]) for nm in SHADER_WAVELENGTHS]
    return np.asarray(np.linalg.lstsq(spectrum[:, columns] * weight, colour * weight, rcond=None)[0])
