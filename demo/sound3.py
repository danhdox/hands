#!/usr/bin/env python3
"""Score for film3.html ("talk over it", 15 s, 120 bpm).

The beat drops out the moment the user talks over the agent, their words land as hits, the beat comes
back when the agent changes course, and esc, esc cuts everything. Reuses the voices in sound.py and
sound2.py. Pure Python, the same file every run.
    python3 sound3.py score3.wav
    ffmpeg -i hands-talk.mp4 -i score3.wav -map 0:v -map 1:a -c:v copy -c:a aac -b:a 192k -shortest hands-talk-sound.mp4
Times come from film3.html; change them together.
"""
import random, sys
import sound as S
import sound2 as K   # kick, clap, hat, impact, bass, riser

S.DUR = 15.0
S.N = int(S.SR * S.DUR)
S.L = [0.0] * S.N
S.R = [0.0] * S.N
S.rng = random.Random(31)
db = S.db
BEAT = 0.5


def pan(x):
    return max(-0.8, min(0.8, (x - 960) / 960 * 0.8))


def beat(start, end, claps=True, hats=True):
    t = start
    while t < end - 1e-6:
        b = round((t - start) / BEAT)
        K.kick(t)
        if claps and b % 2 == 1:
            K.clap(t)
        if hats:
            K.hat(t + BEAT / 2)
            K.hat(t + BEAT / 4, db(-35), -0.2)
        t += BEAT


def bassline(start, end, prog):
    for s, root in prog:
        e = min(end, next((x for x, _ in prog if x > s), end))
        x = max(s, start)
        while x < e - 1e-6:
            K.bass(x, root - 12 if root > 40 else root, BEAT / 2 - 0.01)
            K.bass(x + BEAT / 2, root, BEAT / 2 - 0.01, db(-20))
            x += BEAT


def score():
    prog = [(0.0, 41, [53, 57, 60, 64, 67]), (3.5, 38, [50, 57, 60, 62, 65]), (5.0, 46, [58, 62, 65, 69]),
            (7.0, 48, [55, 60, 64, 67]), (8.2, 43, [55, 58, 62, 65]), (11.1, 41, [53, 57, 60, 64, 67, 72])]
    S.CHORDS = [(a, [r - 12] + c) for a, r, c in prog]
    S.pad()

    # A: the ask. Soft ticks as each word lands, the "planning" chip pops
    for i in range(6):
        at = -0.5 + 0.19 * i
        if at >= 0:
            S.tick(at, 1500 + 120 * i, 0.0, db(-30), 0.015)
    for i, note in enumerate([72, 76, 79]):
        S.pluck(0.05 + i * 0.25, note, db(-28), -0.3 + 0.3 * i)
    S.pop(0.85, 700, 1100, db(-25))
    K.riser(0.7, 0.9)
    S.whoosh(1.6, 0.38, 400, 3500, db(-20), 0.3)      # arrowhead wipe into the windows

    # B: the agent works on the beat
    beat(1.5, 3.5, claps=False)
    bassline(1.5, 3.5, [(0.0, 41)])
    K.impact(1.5, db(-12))
    S.whoosh(1.95, 0.6, 800, 2400, db(-30), 0.4)       # pointer glides in
    S.click(2.62, pan(438), db(-15))                   # 7:00

    # C: talked over. The beat stops dead; each word is a hit
    for i, at in enumerate([3.5, 3.75, 4.0, 4.25]):
        K.impact(at, db(-5 if i in (0, 3) else -7))
        S.pluck(at, [62, 65, 69, 74][i], db(-24), 0.0)
    S.whoosh(4.5, 0.3, 4000, 500, db(-20), pan(560))   # orange closes onto the stopped pointer
    S.pop(4.62, 560, 880, db(-24), -0.1)               # the words drop under the work

    # back to work: the beat returns as it changes course
    beat(5.0, 8.2)
    bassline(5.0, 8.2, [(5.0, 46), (7.0, 48)])
    K.impact(5.0, db(-13))
    S.whoosh(4.95, 0.5, 700, 2600, db(-28), pan(700))
    S.click(5.5, pan(714), db(-15))                    # 8:00
    S.click(6.55, pan(405), db(-15))                   # Reserve
    S.bell(6.62, 84, db(-24), pan(405), 0.6)
    S.pop(6.85, 620, 1000, db(-23), pan(1430))         # the Calendar event
    S.pop(7.15, 520, 900, db(-25), pan(1400))          # "Changed course"
    t, i = 5.0, 0
    while t < 8.2 - 1e-6:                              # arpeggio over the second half
        notes = S.chord_at(t)[2:]
        S.pluck(t, notes[(i * 3) % len(notes)] + 12, db(-31), -0.4 + 0.8 * ((i * 5) % 7) / 6)
        t += BEAT / 2
        i += 1
    S.whoosh(8.2, 0.36, 400, 3500, db(-20), -0.3)     # arrowhead wipe

    # E: three agents, then esc, esc, and everything stops
    beat(8.5, 9.5, claps=False)
    for i, p in enumerate([-0.7, 0.7, 0.4]):
        S.whoosh(8.3 + 0.05 * i, 0.45, 700, 2600, db(-29), p)
    for at, p in [(9.25, -0.7), (9.3, 0.3), (9.35, 0.4)]:
        S.click(at, p, db(-18))
    K.impact(9.5, db(-8))
    K.impact(9.75, db(-7))
    S.whoosh(9.85, 0.4, 2500, 300, db(-24))            # the agents fall away
    S.pop(10.0, 480, 760, db(-22))                     # "Stopped all 3 agents."
    S.bell(10.12, 76, db(-25), 0.0, 0.9)

    # J: the lockup
    S.whoosh(11.1, 0.4, 500, 4000, db(-20))
    S.bell(11.4, 81, db(-21), 0.0, 0.7)
    for i in range(5):
        S.tick(11.55 + 0.045 * i, 2200 + 120 * i, 0.0, db(-31), 0.01)
    for i, note in enumerate([65, 69, 72, 76, 79]):
        S.bell(11.55 + 0.04 * i, note, db(-19), -0.4 + 0.2 * i, 2.6)
    K.impact(11.55, db(-12))


if __name__ == '__main__':
    S.score = score
    S.main(sys.argv[1] if len(sys.argv) > 1 else 'score3.wav')
