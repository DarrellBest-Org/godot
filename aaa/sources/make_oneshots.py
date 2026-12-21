"""Makes the one-shot takes the pool scatters (game/audio/oneshots): water drips and slow structural creaks.

Synthesised here, not recorded, so they are ours outright (no licence to track): a drip is a bubble's rising
resonance after a tiny impact click; a creak is stick-slip friction (a pulse train with a wandering rate) through
a few wooden/metal body resonances. Same seed, same files.

    python sources/make_oneshots.py            # writes game/audio/oneshots/{drip,creak}_NN.wav

Mono, 48 kHz, 16-bit, each take peaking at -3 dBFS (the scatter's SoundSet sets the level in the mix).
"""

from __future__ import annotations

import wave
from pathlib import Path

import numpy as np
from scipy.signal import lfilter

RATE = 48_000
PEAK = 10 ** (-3 / 20)
OUT = Path(__file__).resolve().parents[1] / "game" / "audio" / "oneshots"


def _resonator(signal: np.ndarray, frequency: float, q: float) -> np.ndarray:
    """A two-pole band-pass at `frequency` with quality `q` (constant peak gain)."""
    w = 2 * np.pi * frequency / RATE
    r = np.exp(-w / (2 * q))
    b = [1 - r, 0, -(1 - r)]
    a = [1, -2 * r * np.cos(w), r * r]
    return np.asarray(lfilter(b, a, signal))


def drip(rng: np.random.Generator) -> np.ndarray:
    """A drop into water: a click, then a bubble ringing upward in pitch as it closes (Minnaert resonance)."""
    seconds = 0.35
    t = np.arange(int(RATE * seconds)) / RATE
    start = rng.uniform(700, 1300)
    end = start * rng.uniform(1.6, 2.4)
    rise = rng.uniform(0.02, 0.05)
    frequency = start + (end - start) * np.clip(t / rise, 0, 1) ** 0.5
    phase = 2 * np.pi * np.cumsum(frequency) / RATE
    bubble = np.sin(phase) * np.exp(-t / rng.uniform(0.03, 0.06))
    click = rng.normal(0, 1, t.size) * np.exp(-t / 0.0015) * 0.4
    tail = _resonator(rng.normal(0, 1, t.size), end * 1.1, 8) * np.exp(-t / 0.08) * 0.05
    return bubble + click + tail


def creak(rng: np.random.Generator) -> np.ndarray:
    """Stick-slip friction: pulses at a rate that wanders and slows, through a few body resonances."""
    seconds = rng.uniform(0.8, 1.4)
    n = int(RATE * seconds)
    t = np.arange(n) / RATE
    rate = rng.uniform(55, 110) * (1 + 0.35 * np.sin(2 * np.pi * rng.uniform(0.6, 1.4) * t + rng.uniform(0, 6)))
    rate *= np.linspace(1.0, rng.uniform(0.6, 0.85), n)  # slowing as the load settles
    phase = np.cumsum(rate) / RATE
    pulses = np.zeros(n)
    pulses[np.flatnonzero(np.diff(np.floor(phase), prepend=0) > 0)] = 1.0
    pulses *= rng.uniform(0.6, 1.0, n)  # each slip a little different
    pulses = np.convolve(pulses, np.hanning(int(RATE * 0.002)), mode="same")  # a slip takes ~2 ms, not one sample
    body = sum(
        _resonator(pulses, f * rng.uniform(0.9, 1.1), q) * g
        for f, q, g in ((310, 12, 1.0), (870, 18, 0.7), (2150, 25, 0.35), (4300, 30, 0.12))
    )
    envelope = np.minimum(1, t / 0.08) * np.minimum(1, (seconds - t) / 0.25) ** 1.5
    return np.asarray(body) * envelope


def write(path: Path, signal: np.ndarray) -> None:
    signal = signal / np.max(np.abs(signal)) * PEAK
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(RATE)
        out.writeframes((signal * 32767).astype("<i2").tobytes())


def main() -> None:
    rng = np.random.default_rng(1)
    for name, make, count in (("drip", drip, 6), ("creak", creak, 4)):
        for index in range(1, count + 1):
            write(OUT / f"{name}_{index:02d}.wav", make(rng))
            print(OUT / f"{name}_{index:02d}.wav")


if __name__ == "__main__":
    main()
