#!/usr/bin/env python3
"""Writes Beam Home's interface sounds, NX 18's own, into beam/Resources/Sounds (16-bit mono WAV, 48 kHz):

    python3 beam/scripts/make_sounds.py

Every sound is made here from sine partials and envelopes, with no recording and no sample from anywhere else. Bell-like voices,
soft attacks, kept quiet (peaks near -14 dBFS) so a held D-pad's repeats never grate:
  move    a short, high tick (a move along the row or through the actions)
  select  a rounded two-partial pop (A on an action, a sheet opening)
  back    the same voice a fourth lower, falling (B, a sheet closing)
  play    four notes rising, C-E-G-C (A on Play: the game starts)
  home    two soft notes, the NX 18 pair: a fifth that swells in and fades (Home opens)
  ready   three notes rising, lighter than play (a build or install finished while Home shows)
HomeSounds (HomePad.swift) plays them; the files are generated, so change them here and run the script again."""
import math
import struct
import wave
from pathlib import Path

RATE = 48000
OUT = Path(__file__).resolve().parents[1] / 'Resources' / 'Sounds'


def note(freq, start, length, gain, attack=0.004, decay=None, partials=((1, 1.0), (2.0, 0.18), (3.01, 0.06)), glide=0.0):
    """One bell-like note: sine partials under an attack and an exponential fall (decay: the fall's time constant, default a third of the length)"""
    decay = decay or length / 3
    return (freq, start, length, gain, attack, decay, partials, glide)


def render(notes, total):
    n = int(total * RATE)
    buf = [0.0] * n
    for freq, start, length, gain, attack, decay, partials, glide in notes:
        s0, ln = int(start * RATE), int(length * RATE)
        phase = [0.0] * len(partials)
        for i in range(ln):
            if s0 + i >= n: break
            t = i / RATE
            env = (min(1.0, t / attack) if attack > 0 else 1.0) * math.exp(-t / decay)
            tail = max(0.0, min(1.0, (length - t) / 0.006))   # a 6 ms fade at the end: no click
            f = freq * (1 + glide * t / length)
            v = 0.0
            for k, (mult, amp) in enumerate(partials):
                phase[k] += 2 * math.pi * f * mult / RATE
                v += amp * math.sin(phase[k])
            buf[s0 + i] += gain * env * tail * v
    return buf


def write(name, samples, peak_db=-14.0):
    top = max(1e-9, max(abs(s) for s in samples))
    scale = 10 ** (peak_db / 20) / top
    OUT.mkdir(parents=True, exist_ok=True)
    with wave.open(str(OUT / f'{name}.wav'), 'wb') as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(RATE)
        w.writeframes(b''.join(struct.pack('<h', int(max(-1, min(1, s * scale)) * 32767)) for s in samples))


C5, E5, G5, C6, E6, G6 = 523.25, 659.25, 783.99, 1046.5, 1318.5, 1568.0
SOUNDS = {
    'move': (render([note(2093.0, 0, 0.035, 1.0, attack=0.001, decay=0.008, partials=((1, 1.0), (1.5, 0.25)))], 0.04), -20.0),
    'select': (render([note(C6, 0, 0.09, 1.0, attack=0.003, decay=0.03, glide=0.04)], 0.1), -15.0),
    'back': (render([note(G5, 0, 0.09, 1.0, attack=0.003, decay=0.03, glide=-0.06)], 0.1), -16.0),
    'play': (render([note(f, i * 0.055, 0.32 - i * 0.03, 1.0 - i * 0.08, decay=0.09) for i, f in enumerate((C5, E5, G5, C6))]
                    + [note(E6, 0.22, 0.25, 0.25, attack=0.01, decay=0.08)], 0.5), -13.0),
    'home': (render([note(G5, 0, 1.1, 1.0, attack=0.12, decay=0.45, partials=((1, 1.0), (2.0, 0.08))),
                     note(1174.66, 0.09, 1.0, 0.6, attack=0.14, decay=0.4, partials=((1, 1.0), (2.0, 0.05)))], 1.2), -16.0),
    'ready': (render([note(f, i * 0.07, 0.26, 0.9 - i * 0.12, decay=0.08) for i, f in enumerate((G5, C6, E6))], 0.45), -15.0),
}

if __name__ == '__main__':
    for name, (samples, peak) in SOUNDS.items():
        write(name, samples, peak)
        print(f'{OUT / name}.wav: {len(samples) / RATE * 1000:.0f} ms')
