"""Offline OKut port of the procedural-sfx motion and UI recipes.

Adapted from https://github.com/bianbianzhu/procedural-sfx (recipes.py and
sfxkit.py). Uses Python's standard library in place of NumPy and SciPy.

MIT License
Copyright (c) 2026 bianbianzhu

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
"""
from array import array
import argparse
import math
from pathlib import Path
import random
import sys
import wave


RATE = 48000
PEAK_DBFS = {
    "click": -9, "pop": -9, "impact": -9, "whoosh": -10, "chime": -11,
    "typing": -12, "paper": -11, "tear": -11, "error": -10,
}


def times(duration):
    return (i / RATE for i in range(round(duration * RATE)))


def normalize(samples, peak=1.):
    maximum = max(map(abs, samples), default=0.)
    return [s * (peak / maximum) for s in samples] if maximum else samples


def click(rng, pitch):
    # High-passed noise transient, three shell resonances, and a low body.
    poles = [(2900, .6, .012), (4600, .4, .008), (1500, .35, .018)]
    phase = [rng.uniform(0, math.tau) for _ in poles]
    decay = 1 - math.exp(-math.tau * 2500 / RATE)
    low = 0.
    samples = []
    for t in times(.06):
        noise = rng.gauss(0., 1.)
        low += (noise - low) * decay
        snap = .8 * (noise - low) * math.exp(-t / .0015)
        ring = sum(a * math.sin(math.tau * f * pitch * t + p) * math.exp(-t / tau)
                   for (f, a, tau), p in zip(poles, phase))
        body = .5 * math.sin(math.tau * 190 * pitch * t) * math.exp(-t / .01)
        samples.append(snap + ring + body)
    return samples


def whoosh(rng, duration, low, high):
    # Sweep the centre of a noise band up and down inside a soft envelope.
    upper = lower = 0.
    samples = []
    for t in times(duration):
        travel = math.sin(math.pi * t / duration)
        center = low + (high - low) * travel
        noise = rng.gauss(0., 1.)
        lower += (noise - lower) * (1 - math.exp(-math.tau * center * .7 / RATE))
        upper += (noise - upper) * (1 - math.exp(-math.tau * center * 1.3 / RATE))
        samples.append((upper - lower) * travel ** 2)
    return samples


def sweep(first, last, duration=.18):
    phase = 0.
    samples = []
    for t in times(duration):
        phase += math.tau * (first + (last - first) * t / duration) / RATE
        samples.append(math.sin(phase) * math.exp(-t / .05))
    return samples


def impact(rng, pitch):
    # Low falling oscillator with a brief filtered contact sound.
    lows = 0.
    decay = 1 - math.exp(-math.tau * 300 / RATE)
    samples = []
    for t in times(.23):
        lows += (rng.gauss(0., 1.) - lows) * decay
        body = math.sin(math.tau * 132 * pitch * t * (1 - .3 * t)) * math.exp(-t / .07)
        samples.append(body + .5 * lows * math.exp(-t / .02))
    return samples


def chime(pitch):
    partials = [(1., 1., .6), (2., .5, .35), (3., .3, .2), (1.5, .25, .5), (4., .15, .1)]
    return [sum(a * math.sin(math.tau * 850 * pitch * f * t) * math.exp(-t / decay)
                for f, a, decay in partials) for t in times(.24)]


def layer(destination, signal, offset, gain):
    start = round(offset * RATE)
    for i, sample in enumerate(signal[:len(destination) - start], start):
        destination[i] += sample * gain


def paper(rng, pitch, tearing):
    air = whoosh(rng, .15, 1100 * pitch, (3500 if tearing else 2350) * pitch)
    samples = [0.] * round(.21 * RATE)
    layer(samples, normalize(air), 0, .72)
    layer(samples, normalize(click(rng, .85 * pitch)), .026 if tearing else .059, .26)
    return samples


def typing(rng, pitch):
    samples = [0.] * round(.16 * RATE)
    for i, offset in enumerate((0., .046, .091)):
        layer(samples, normalize(click(rng, (.86 + .09 * i) * pitch)), offset, .84 - .16 * i)
    return samples


def synthesize(kind, seed):
    rng = random.Random(seed)
    pitch = rng.uniform(.94, 1.06)
    if kind == "click":
        samples = click(rng, pitch)
    elif kind == "typing":
        samples = typing(rng, pitch)
    elif kind == "whoosh":
        samples = whoosh(rng, .23, 350 * pitch, 1720 * pitch)
    elif kind == "impact":
        samples = impact(rng, pitch)
    elif kind == "chime":
        samples = chime(pitch)
    elif kind in {"paper", "tear"}:
        samples = paper(rng, pitch, kind == "tear")
    elif kind == "pop":
        samples = sweep(365 * pitch, 980 * pitch)
    elif kind == "error":
        samples = sweep(1000 * pitch, 360 * pitch)
    else:
        raise ValueError(f"Unknown procedural-sfx recipe: {kind}")
    return array("h", (round(s) for s in normalize(samples, 32767)))


def write_effect(path, samples, kind):
    faded = array("h", (round(s * min(1., (i + 1) / 96, (len(samples) - i) / 480))
                        for i, s in enumerate(samples)))
    peak = max(map(abs, faded), default=0)
    if not peak:
        return False
    gain = 32767 * 10 ** (PEAK_DBFS[kind] / 20) / peak
    output = array("h", (round(s * gain) for s in faded))
    if sys.byteorder == "big":
        output.byteswap()
    with wave.open(str(path), "wb") as out:
        out.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        out.writeframes(output.tobytes())
    return True


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Render one local procedural sound effect to a WAV.")
    parser.add_argument("kind", choices=PEAK_DBFS)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("-o", "--output", type=Path, required=True)
    args = parser.parse_args()
    write_effect(args.output, synthesize(args.kind, args.seed), args.kind)
