#!/usr/bin/env python3
"""SkyDrive's seven cues: one soft felt-plucked family, synthesized here and nowhere else.

    python3 scripts/ux_sounds.py            # write Resources/Sounds/*.wav, then measure them
    python3 scripts/ux_sounds.py --check    # measure what is there; exit 1 if a file is out of bounds
    python3 scripts/ux_sounds.py --reel X   # all cues in a row, for listening

Standard library only, fixed seed: the same script gives the same bytes.
"""
import argparse
import array
import math
import random
import sys
import wave
from pathlib import Path

SR = 48_000
ROOT = Path(__file__).resolve().parent.parent
SOUNDS = ROOT / "Resources" / "Sounds"

# D major, the range a laptop speaker carries well.
D4, F4 = 293.66, 349.23
B4, D5, E5, A5, D6, FS5 = 493.88, 587.33, 659.26, 880.00, 1174.66, 739.99

# (harmonic, level, decay relative to the fundamental)
FELT = ((1, 1.00, 1.00), (2, 0.28, 0.55), (3, 0.09, 0.35), (4.2, 0.03, 0.18))
DARK = ((1, 1.00, 1.00), (2, 0.16, 0.50), (3, 0.04, 0.30))


def silence(seconds):
    return [0.0] * int(round(SR * seconds))


def add(mix, part, at=0.0, gain=1.0):
    start = int(round(SR * at))
    for i, v in enumerate(part[: max(0, len(mix) - start)]):
        mix[start + i] += v * gain


def fade(x, head, tail):
    """Raised-cosine edges: the first and the last sample are exactly zero."""
    for edge, n in ((1, int(SR * head)), (-1, int(SR * tail))):
        n = min(n, len(x))
        for i in range(n):
            g = 0.5 - 0.5 * math.cos(math.pi * i / max(1, n - 1))
            x[i if edge == 1 else len(x) - 1 - i] *= g
    return x


def lowpass(x, hz):
    a, y, out = 1 - math.exp(-2 * math.pi * hz / SR), 0.0, []
    for v in x:
        y += a * (v - y)
        out.append(y)
    return out


def highpass(x, hz):
    low = lowpass(x, hz)
    return [v - l for v, l in zip(x, low)]


def pluck(freq, dur, tau, partials=FELT, attack=0.005, bend=0.0, felt=0.10, seed=1):
    """A felt-hammered string: decaying harmonics and a breath of filtered noise at the touch."""
    out = silence(dur)
    n = len(out)
    for harmonic, level, scale in partials:
        phase = 0.0
        for i in range(n):
            t = i / SR
            phase += 2 * math.pi * freq * harmonic * (1 + bend * t / dur) / SR
            out[i] += level * math.exp(-t / (tau * scale)) * math.sin(phase)
    rng = random.Random(seed)
    touch = lowpass([rng.uniform(-1, 1) for _ in range(int(SR * 0.008))], 2400)
    fade(touch, 0.001, 0.006)
    add(out, touch, 0.0, felt)
    fade(out, attack, 0.004)
    return out


def paper(dur=0.09, seed=7):
    """A card laid flat on a table: two dry taps of band-limited noise, no pitch."""
    rng = random.Random(seed)
    out = silence(dur)
    for at, gain, tau in ((0.0, 1.0, 0.0075), (0.021, 0.45, 0.0110)):
        noise = [rng.uniform(-1, 1) for _ in range(int(SR * 0.055))]
        body = highpass(lowpass(lowpass(noise, 3800), 3800), 700)
        tap = [v * math.exp(-i / SR / tau) for i, v in enumerate(body)]
        add(out, fade(tap, 0.0012, 0.008), at, gain)
    return out


def finish(x, peak_db, tail=0.06):
    x = highpass(x, 25)                      # no DC
    fade(x, 0.0015, tail)
    top = max(abs(v) for v in x)
    g = 10 ** (peak_db / 20) / top
    return [v * g for v in x]


def call_start():
    mix = silence(0.28)
    add(mix, pluck(D5, 0.19, 0.055), 0.000, 0.85)
    add(mix, pluck(A5, 0.19, 0.060, seed=2), 0.090)
    return finish(mix, -8.0)


def call_end():
    mix = silence(0.30)
    add(mix, pluck(A5, 0.18, 0.050), 0.000, 0.75)
    add(mix, pluck(D5, 0.20, 0.060, seed=2), 0.095)
    return finish(mix, -8.5)


def heard():
    return finish(pluck(D6, 0.048, 0.010, attack=0.002, felt=0.22, seed=3), -13.0, tail=0.012)


def question():
    """Up a fourth and still rising: it waits for an answer."""
    mix = silence(0.30)
    add(mix, pluck(B4, 0.17, 0.055), 0.000, 0.80)
    add(mix, pluck(E5, 0.19, 0.090, bend=0.022, seed=4), 0.105)
    return finish(mix, -7.6, tail=0.045)


def done():
    """Up to the tonic and at rest."""
    mix = silence(0.28)
    add(mix, pluck(A5, 0.16, 0.040), 0.000, 0.65)
    add(mix, pluck(D6, 0.21, 0.058, seed=5), 0.070, 0.85)
    add(mix, pluck(D5, 0.21, 0.070, partials=DARK, felt=0.0), 0.070, 0.45)
    return finish(mix, -8.0)


def error():
    """Lower, darker, a step down: noticed without alarm."""
    mix = silence(0.30)
    add(mix, pluck(F4, 0.17, 0.060, partials=DARK, attack=0.009, felt=0.06), 0.000, 0.90)
    add(mix, pluck(D4, 0.19, 0.075, partials=DARK, attack=0.009, felt=0.06, seed=6), 0.105)
    return finish(mix, -8.8)


def sticker():
    return finish(paper(), -7.0, tail=0.02)


CUES = {
    "call_start": call_start, "call_end": call_end, "heard": heard, "done": done,
    "error": error, "question": question, "sticker": sticker,
}


def write(path, x):
    data = array.array("h", (max(-32767, min(32767, int(round(v * 32767)))) for v in x))
    if sys.byteorder == "big":
        data.byteswap()
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(data.tobytes())


# MARK: measurement

def read(path):
    with wave.open(str(path), "rb") as w:
        channels, width, rate, frames = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
        data = array.array("h", w.readframes(frames)) if width == 2 else array.array("h")
    if sys.byteorder == "big":
        data.byteswap()
    mono = [sum(data[i:i + channels]) / channels / 32768 for i in range(0, len(data), channels)]
    return channels, width, rate, mono, max((abs(v) for v in data), default=0) / 32768


def biquad(x, b, a):
    x1 = x2 = y1 = y2 = 0.0
    out = []
    for v in x:
        y = b[0] * v + b[1] * x1 + b[2] * x2 - a[0] * y1 - a[1] * y2
        x1, x2, y1, y2 = v, x1, y, y1
        out.append(y)
    return out


def loudness(x, window=0.1):
    """Loudest 100 ms, K-weighted (ITU-R BS.1770 filters at 48 kHz)."""
    k = biquad(x, (1.53512485958697, -2.69169618940638, 1.19839281085285), (-1.69065929318241, 0.73248077421585))
    k = biquad(k, (1.0, -2.0, 1.0), (-1.99004745483398, 0.99007225036621))
    k += [0.0] * max(0, int(SR * window) - len(k))
    n, step = int(SR * window), int(SR * 0.005)
    best = max(sum(v * v for v in k[i:i + n]) / n for i in range(0, len(k) - n + 1, step))
    return -0.691 + 10 * math.log10(best + 1e-12)


def true_peak(x):
    """4x oversampled peak (windowed sinc)."""
    taps = []
    for phase in (1, 2, 3):
        row = []
        for k in range(-12, 13):
            t = k - phase / 4
            row.append(math.sin(math.pi * t) / (math.pi * t) * (0.5 + 0.5 * math.cos(math.pi * t / 13)))
        taps.append(row)
    top = max(abs(v) for v in x)
    padded = [0.0] * 12 + x + [0.0] * 12
    for i in range(len(x)):
        window = padded[i:i + 25]
        for row in taps:
            top = max(top, abs(sum(c * v for c, v in zip(row, window))))
    return top


def db(v):
    return 20 * math.log10(v) if v > 0 else -120.0


def measure(path):
    channels, width, rate, x, peak = read(path)
    rms = math.sqrt(sum(v * v for v in x) / len(x))
    return {
        "channels": channels, "bits": width * 8, "rate": rate, "ms": len(x) / rate * 1000,
        "peak": db(peak), "true_peak": db(true_peak(x)), "rms": db(rms), "lufs": loudness(x),
        "dc": sum(x) / len(x), "first": x[0], "last": x[-1],
        "tail": db(max(abs(v) for v in x[-int(rate * 0.005):])),
    }


def problems(name, m):
    out = []
    if (m["bits"], m["rate"]) != (16, SR):
        out.append("not 16-bit/48 kHz PCM")
    if not 40 <= m["ms"] <= 300:
        out.append(f"duration {m['ms']:.0f} ms outside 40...300")
    if m["true_peak"] > -3:
        out.append("less than 3 dB of headroom")
    if abs(m["dc"]) > 0.0005:
        out.append("DC offset")
    if abs(m["first"]) > 0.001 or abs(m["last"]) > 0.001:
        out.append("does not start and end at zero")
    if m["tail"] > -40:
        out.append("audible at the very end")
    return [f"{name}: {p}" for p in out]


def report(folder):
    bad = []
    print(f"{'cue':<11}{'ms':>5}{'ch':>3}{'peak':>7}{'true':>7}{'rms':>7}{'LUFS':>7}{'DC':>10}{'first':>7}{'last':>6}{'tail':>7}")
    for name in CUES:
        path = folder / f"{name}.wav"
        if not path.exists():
            bad.append(f"{name}: missing")
            continue
        m = measure(path)
        print(f"{name:<11}{m['ms']:>5.0f}{m['channels']:>3}{m['peak']:>7.1f}{m['true_peak']:>7.1f}{m['rms']:>7.1f}"
              f"{m['lufs']:>7.1f}{m['dc']:>10.5f}{m['first']:>7.3f}{m['last']:>6.3f}{m['tail']:>7.0f}")
        bad += problems(name, m)
    for line in bad:
        print("FAIL", line)
    print(f"{len(CUES) - len({b.split(':')[0] for b in bad})}/{len(CUES)} cues within bounds")
    return not bad


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--out", type=Path, default=SOUNDS)
    ap.add_argument("--reel", type=Path)
    args = ap.parse_args()
    if args.reel:
        reel = silence(0.2)
        for name in CUES:
            reel += read(args.out / f"{name}.wav")[3] + silence(0.6)
        write(args.reel, reel)
        print("reel:", args.reel)
        return 0
    if not args.check:
        args.out.mkdir(parents=True, exist_ok=True)
        for name, make in CUES.items():
            write(args.out / f"{name}.wav", make())
    return 0 if report(args.out) else 1


if __name__ == "__main__":
    sys.exit(main())
