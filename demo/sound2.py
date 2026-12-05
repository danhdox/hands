#!/usr/bin/env python3
"""Score for film2.html (14 s, 120 bpm): a beat whose hits land on the cuts, plus UI sounds.

Reuses the voices in sound.py. Pure Python, the same file every run.
    python3 sound2.py score2.wav
    ffmpeg -i hands-launch.mp4 -i score2.wav -map 0:v -map 1:a -c:v copy -c:a aac -b:a 192k -shortest hands-launch-sound.mp4
Times come from film2.html; change them together.
"""
import math, random, sys
import sound as S

S.DUR = 14.0
S.N = int(S.SR * S.DUR)
S.L = [0.0] * S.N
S.R = [0.0] * S.N
S.rng = random.Random(23)
SR, TAU, db, put, hz = S.SR, S.TAU, S.db, S.put, S.hz
BEAT = 0.5


def kick(t, gain=db(-9)):
    n = int(0.35 * SR)
    ph, out = 0.0, []
    for k in range(n):
        x = k / SR
        ph += TAU * (45 + 120 * math.exp(-x / 0.035)) / SR
        out.append(math.sin(ph) * math.exp(-x / 0.16) + (S.rng.uniform(-1, 1) * math.exp(-x / 0.002) * 0.3))
    put(t, out, gain)


def clap(t, gain=db(-19)):
    n = int(0.2 * SR)
    src = S.highpass(S.noise(n), 900)
    out = []
    for k in range(n):
        x = k / SR
        env = sum(math.exp(-(x - o) / 0.006) for o in (0, 0.011, 0.022) if x >= o) * 0.5 + 0.6 * math.exp(-x / 0.06)
        out.append(src[k] * env)
    put(t, S.lowpass(out, 5000), gain, 0.05)


def hat(t, gain=db(-29), pan=0.2):
    n = int(0.05 * SR)
    src = S.highpass(S.noise(n), 7000)
    put(t, [s * math.exp(-k / SR / 0.012) for k, s in enumerate(src)], gain, pan)


def impact(t, gain=db(-12)):
    """A cut hit: a kick plus a short burst of air."""
    kick(t, gain)
    n = int(0.5 * SR)
    src = S.lowpass(S.noise(n), 3000)
    put(t, [s * math.exp(-k / SR / 0.12) for k, s in enumerate(src)], gain * db(-8))


def bass(t, note, dur, gain=db(-17)):
    """A round sub note, ducked under the kick (the pump)."""
    f = hz(note)
    n = int(dur * SR)
    out = []
    for k in range(n):
        x = k / SR
        s = math.sin(TAU * f * x) + 0.25 * math.sin(TAU * 2 * f * x)
        duck = 0.35 + 0.65 * min(1.0, (x % BEAT) / 0.12)
        env = min(1.0, x / 0.01) * min(1.0, (dur - x) / 0.03)
        out.append(s * duck * env)
    put(t, out, gain)


def riser(t, dur, gain=db(-22)):
    S.whoosh(t, dur, 300, 6000, gain)


def score():
    # chords per two-beat-bar block: (start, bass root, pad chord)
    prog = [(0.0, 41, [53, 57, 60, 64, 67]), (3.5, 38, [50, 57, 60, 64, 65]), (5.5, 46, [46 + 12, 57, 60, 62, 65]),
            (7.5, 48, [48, 58, 62, 64, 67]), (9.5, 43, [55, 58, 62, 65, 69]), (11.0, 41, [53, 57, 60, 64, 67, 72])]
    S.CHORDS = [(a, [r - 12] + c) for a, r, c in prog]
    S.pad()

    # intro: soft plucks into the first wipe, a riser into 1.5
    for i, note in enumerate([72, 76, 79]):
        S.pluck(0.0 + i * 0.25, note, db(-27), -0.3 + 0.3 * i)
    riser(0.6, 0.9)

    # the beat: 1.5 to 10.0
    t = 1.5
    while t < 10.0 - 1e-6:
        b = round((t - 1.5) / BEAT)
        kick(t)
        if t >= 3.5 and b % 2 == 1:
            clap(t)
        if t >= 2.5:
            hat(t + BEAT / 2)
            if t >= 5.0:
                hat(t + BEAT / 4, db(-34), -0.2)
                hat(t + 3 * BEAT / 4, db(-34), -0.2)
        t += BEAT
    for start, root, _ in prog:
        end = min(10.0, next((s for s, _, _ in prog if s > start), 10.0))
        x = max(start, 1.5)
        while x < end - 1e-6:
            bass(x, root - 12 if root > 40 else root, BEAT / 2 - 0.01)
            bass(x + BEAT / 2, root, BEAT / 2 - 0.01, db(-20))
            x += BEAT
    # arpeggio over the beat
    t, i = 2.5, 0
    while t < 10.0 - 1e-6:
        notes = S.chord_at(t)[2:]
        S.pluck(t, notes[(i * 3) % len(notes)] + 12, db(-30), -0.4 + 0.8 * ((i * 5) % 7) / 6)
        t += BEAT / 2
        i += 1

    # cuts and transitions
    S.click(1.1, 0.3, db(-16))                       # Claude clicks "Hands"
    S.whoosh(1.18, 0.42, 400, 3500, db(-20), 0.2)    # arrowhead wipe
    impact(1.5, db(-11))
    for i in range(14):                              # tool names rolling in
        S.tick(1.62 + i * 0.045, 2800 + 90 * (i % 5), 0.35, db(-36), 0.004)
    impact(2.5, db(-8))                              # ⌘⌥ slam
    for i in range(7):                               # yellow steps
        S.tick(3.0 + i * 0.033, 1400 + 160 * i, -0.3 + 0.1 * i, db(-27), 0.01)
    S.whoosh(3.28, 0.3, 3000, 600, db(-24))
    for i, p in enumerate([-0.7, 0.7, -0.6, 0.6]):   # agents fly in
        S.whoosh(3.45 + 0.06 * i, 0.35, 700, 2600, db(-29), p)
    for at, p in [(4.45, -0.5), (4.55, 0.4), (4.68, -0.5), (4.8, 0.45)]:
        S.click(at, p, db(-17))
    S.whoosh(4.8, 0.32, 400, 3500, db(-20), -0.3)   # arrowhead wipe into the sky
    impact(5.0, db(-14))
    for at in (5.0, 5.5, 6.0, 6.5):                  # word swaps
        S.pop(at, 600, 980, db(-24))
    S.click(5.3, -0.5, db(-17))
    S.click(5.58, 0.45, db(-17))
    for i in range(24):                              # typing in Notes
        S.key(6.0 + i / 26, -0.45, db(-26), 1.2)
    S.whoosh(6.5, 0.5, 300, 1200, db(-24))
    S.bell(7.0, 84, db(-21), 0.0, 0.8)              # the mark
    impact(7.0, db(-13))
    S.whoosh(7.42, 0.32, 500, 4000, db(-20))        # circle wipe to orange
    S.whoosh(8.3, 0.3, 3500, 500, db(-22))          # rows lift away
    for i in range(4):                               # cards pop in
        S.pop(8.55 + 0.09 * i, 520 + 80 * i, 900 + 80 * i, db(-24), [-0.5, 0.5, -0.4, 0.4][i])
    impact(8.85, db(-13))                            # headline
    S.pen(9.05, 0.45, db(-26), -0.4)
    S.pen(9.45, 0.3, db(-26), -0.35)
    # the drop out: the beat stops, marks swoop into the Hands mark
    riser(9.4, 0.6, db(-21))
    for i in range(5):
        S.whoosh(9.98 + 0.08 * i, 0.6, 2500, 500, db(-26), -0.6 + 0.3 * i)
        S.tick(9.98 + 0.08 * i + 0.65, 1800 + 200 * i, 0.0, db(-28), 0.02)
    S.bell(10.75, 81, db(-20), 0.0, 0.7)
    for i in range(5):                               # lockup letters
        S.tick(11.05 + 0.045 * i, 2200 + 120 * i, 0.0, db(-31), 0.01)
    for i, note in enumerate([65, 69, 72, 76, 79]):  # the end chord
        S.bell(11.0 + 0.04 * i, note, db(-19), -0.4 + 0.2 * i, 2.4)
    impact(11.0, db(-12))


if __name__ == '__main__':
    S.score = score
    S.main(sys.argv[1] if len(sys.argv) > 1 else 'score2.wav')
