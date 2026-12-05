#!/usr/bin/env python3
"""Sound score for film.html, synthesized from the film's own timings.

Pure Python (no numpy), deterministic: the same file every run.
    python3 sound.py out.wav
    ffmpeg -i hands-film.mp4 -i out.wav -c:v copy -c:a aac -b:a 192k -shortest hands-film-sound.mp4

Every time below comes from film.html; if the timeline changes, change it here too.
"""
import math, random, struct, sys, wave

SR = 48000
DUR = 31.0
N = int(SR * DUR)
L = [0.0] * N
R = [0.0] * N
rng = random.Random(7)
TAU = 2 * math.pi


def db(x):
    return 10 ** (x / 20)


def put(t0, samples, gain=1.0, pan=0.0):
    """Add mono samples at t0 seconds, equal-power pan (-1 left, +1 right)."""
    a = (pan + 1) * math.pi / 4
    gl, gr = math.cos(a) * gain, math.sin(a) * gain
    i0 = int(t0 * SR)
    for k, s in enumerate(samples):
        i = i0 + k
        if 0 <= i < N:
            L[i] += s * gl
            R[i] += s * gr


def hz(note):
    """MIDI note number to Hz."""
    return 440 * 2 ** ((note - 69) / 12)


def lowpass(xs, cutoff):
    a = 1 - math.exp(-TAU * cutoff / SR)
    y, out = 0.0, []
    for x in xs:
        y += a * (x - y)
        out.append(y)
    return out


def highpass(xs, cutoff):
    lp = lowpass(xs, cutoff)
    return [x - l for x, l in zip(xs, lp)]


def noise(n):
    return [rng.uniform(-1, 1) for _ in range(n)]


# ---------- sounds ----------

def click(t, pan, gain=db(-18)):
    """A soft trackpad click: a short bright tick over a small low thump."""
    n = int(0.06 * SR)
    tick = highpass(noise(n), 2500)
    out = []
    for k in range(n):
        x = k / SR
        s = tick[k] * math.exp(-x / 0.0025) * 0.9
        s += math.sin(TAU * 1900 * x) * math.exp(-x / 0.006) * 0.35
        s += math.sin(TAU * (150 - 400 * x) * x) * math.exp(-x / 0.018) * 0.6
        out.append(s)
    put(t, out, gain, pan)


def key(t, pan, gain, bright=1.0):
    """One keystroke: a filtered noise snap with a small woody body, varied each time."""
    n = int(0.05 * SR)
    body = 380 + rng.uniform(-60, 140)
    snap = highpass(noise(n), 1500 * bright)
    g = gain * db(rng.uniform(-3, 1))
    out = []
    for k in range(n):
        x = k / SR
        s = snap[k] * math.exp(-x / 0.003) * 0.8
        s += math.sin(TAU * body * x) * math.exp(-x / 0.012) * 0.35
        # the key bottoming out a few ms later
        if x > 0.018:
            y = x - 0.018
            s += snap[k] * math.exp(-y / 0.002) * 0.25
        out.append(s)
    put(t + rng.uniform(-0.012, 0.012), out, g, pan + rng.uniform(-0.05, 0.05))


def typing(start, text, cps, pan, gain, bright=1.0):
    for i, ch in enumerate(text):
        if ch == '\n':
            continue
        key(start + i / cps, pan, gain * (1.25 if ch == ' ' else 1.0), bright)


def tick(t, freq, pan, gain, decay=0.02):
    n = int(decay * 6 * SR)
    out = [math.sin(TAU * freq * k / SR) * math.exp(-k / SR / decay) for k in range(n)]
    put(t, out, gain, pan)


def scroll(t, pan):
    """A trackpad scroll: a short ratchet of soft ticks that slows down (power2.out over 0.45 s)."""
    for j in range(7):
        u = j / 7
        at = t + 0.45 * (1 - math.sqrt(1 - u))
        tick(at, 2600 + 120 * j, pan, db(-30 - 2 * j), 0.004)


def whoosh(t, dur, f0, f1, gain, pan=0.0):
    """Band-passed noise whose centre sweeps f0 -> f1, rising then falling."""
    n = int(dur * SR)
    src = noise(n)
    low = band = 0.0
    out = []
    for k in range(n):
        u = k / n
        f = f0 * (f1 / f0) ** u
        c = 2 * math.sin(math.pi * min(f, SR / 6) / SR)
        high = src[k] - low - 0.6 * band
        band += c * high
        low += c * band
        env = math.sin(math.pi * u) ** 2
        out.append(band * env)
    put(t, out, gain, pan)


def pop(t, f0, f1, gain, pan=0.0, dur=0.09):
    """A glass bubble opening: a quick pitch glide with a soft tail."""
    n = int(dur * 3 * SR)
    ph, out = 0.0, []
    for k in range(n):
        x = k / SR
        f = f1 + (f0 - f1) * math.exp(-x / (dur / 3))
        ph += TAU * f / SR
        env = (1 - math.exp(-x / 0.003)) * math.exp(-x / dur)
        out.append((math.sin(ph) + 0.25 * math.sin(2 * ph)) * env)
    put(t, out, gain, pan)


def bell(t, note, gain, pan=0.0, decay=1.2):
    """A soft glassy bell (inharmonic partials)."""
    f = hz(note)
    parts = [(1.0, 1.0, decay), (2.0, 0.28, decay * 0.6), (2.76, 0.18, decay * 0.4), (5.4, 0.06, decay * 0.2)]
    n = int(decay * 4 * SR)
    out = []
    for k in range(n):
        x = k / SR
        s = sum(a * math.sin(TAU * f * r * x) * math.exp(-x / d) for r, a, d in parts)
        out.append(s * (1 - math.exp(-x / 0.002)))
    put(t, out, gain, pan)


def pen(t, dur, gain, pan):
    """A marker stroke: soft band noise that swells and fades with the line being drawn."""
    whoosh(t, dur, 3200, 4200, gain, pan)
    whoosh(t, dur, 900, 1300, gain * 0.5, pan)


def pluck(t, note, gain, pan):
    """Felt-piano-like pluck for the pulse."""
    f = hz(note)
    n = int(1.6 * SR)
    out = []
    for k in range(n):
        x = k / SR
        s = math.sin(TAU * f * x) + 0.3 * math.sin(TAU * 2 * f * x) * math.exp(-x / 0.25) + 0.1 * math.sin(TAU * 3 * f * x) * math.exp(-x / 0.12)
        out.append(s * (1 - math.exp(-x / 0.004)) * math.exp(-x / 0.45))
    put(t, out, gain, pan)


# ---------- music bed ----------
# Chords (MIDI), each with when it is fully in. The pad crossfades between them.
F, D, Bb, G, C = 53, 50, 46, 43, 48
CHORDS = [
    (0.0, [F - 12, F, 57, 60, 64, 67]),        # Fmaj9: the hero
    (7.6, [D - 12, D, 57, 60, 64, 65]),        # Dm9: the agents start working
    (15.0, [Bb - 12, Bb, 57, 60, 62, 65]),     # Bbmaj7: show me
    (19.6, [G - 12, G, 58, 62, 65, 69]),       # Gm9: from Claude Code
    (24.2, [C - 12, C, 58, 62, 64, 67]),       # C9sus: Claude waits for you
    (27.2, [F - 12, F, 57, 60, 64, 67, 72]),   # Fmaj9 again: home, the end card
]


def chord_at(t):
    cur = CHORDS[0][1]
    for at, notes in CHORDS:
        if t >= at:
            cur = notes
    return cur


def pad():
    """A slow, warm pad: two slightly detuned sines per note, crossfaded over 0.8 s at each change."""
    fade = 0.8
    for idx, (at, notes) in enumerate(CHORDS):
        end = CHORDS[idx + 1][0] + fade if idx + 1 < len(CHORDS) else DUR
        start = max(0.0, at - (fade if idx else 0))
        n = int((end - start) * SR)
        out = [0.0] * n
        for j, note in enumerate(notes):
            f = hz(note)
            amp = 0.3 if j == 0 else (0.26 if j == 1 else 0.2)
            for det in (-0.12, 0.12):
                ff = f * 2 ** (det / 12 / 8)
                ph0 = rng.uniform(0, TAU)
                w = TAU * ff / SR
                for k in range(n):
                    out[k] += amp * math.sin(ph0 + w * k)
        for k in range(n):
            x = start + k / SR
            fi = min(1.0, (x - start) / fade) if idx else 1.0
            fo = min(1.0, (end - x) / fade) if idx + 1 < len(CHORDS) else 1.0
            out[k] *= math.sin(fi * math.pi / 2) * math.sin(fo * math.pi / 2)
        out = lowpass(out, 1400)
        # slow movement: a gentle swell every 4 s
        out = [s * (0.85 + 0.15 * math.sin(TAU * (start + k / SR) / 4.0)) for k, s in enumerate(out)]
        # left/right spread: tiny delay on the right
        put(start, out, db(-32), -0.25)
        put(start + 0.011, out, db(-32), 0.25)


def pulse():
    """A light arpeggio while the agents work, at 100 bpm in eighths, stepping through the chord."""
    beat = 0.6
    for start, end, every in [(3.8, 7.5, 2), (7.6, 14.9, 1), (15.0, 19.5, 2), (19.6, 25.5, 1)]:
        t, i = start, 0
        while t < end:
            if i % every == 0:
                notes = chord_at(t)[2:]
                note = notes[(i * 3) % len(notes)] + 12
                pluck(t, note, db(-31 if every == 2 else -29), -0.35 + 0.7 * ((i * 5) % 7) / 6)
            t += beat / 2
            i += 1


# ---------- score ----------

def score():
    pad()
    pulse()

    # hero: a soft rise into the dive, then the screen arrives
    whoosh(2.35, 1.3, 300, 2400, db(-19))
    bell(3.35, 72, db(-30), 0.1, 0.8)

    # you keep typing in Notes the whole time (centre, a little back)
    note_text = 'Write the release notes for 0.2\n• Reply to Sam about Friday\n• Share the beta link with the team\n• Book the dentist\n• '
    typing(3.9, note_text, 6.2, 0.05, db(-25))

    # ask: the bubble opens, the "Thinking" turn, the bubble closes
    pop(4.15, 520, 880, db(-21), 0.15)
    tick(7.15, 1760, 0.15, db(-30), 0.05)
    pop(7.55, 760, 480, db(-27), 0.15, 0.07)

    # split into two agents: two notes leaning apart
    bell(7.6, 76, db(-27), -0.45, 0.6)
    bell(7.68, 79, db(-27), 0.45, 0.6)

    # the read sweeps
    whoosh(8.1, 0.75, 1500, 5000, db(-31), -0.4)
    whoosh(8.2, 0.7, 1500, 5000, db(-31), 0.4)

    # Claude in Safari (left), Codex in Calendar (right)
    for t in (8.95, 9.65, 10.35):
        scroll(t, -0.4)
    click(10.95, 0.4)
    typing(11.2, 'Dinner with Sam', 14, 0.4, db(-27), 1.3)
    click(12.95, -0.4)
    whoosh(13.25, 0.5, 600, 2000, db(-30), -0.3)            # booking form opens
    typing(13.75, ' · Lucia’s', 14, 0.4, db(-27), 1.3)

    # camera moves between the apps
    for t, d, p in [(7.7, 1.2, -0.3), (10.35, 1.0, 0.3), (12.05, 0.9, -0.3), (13.55, 1.2, 0.0)]:
        whoosh(t, d, 250, 900, db(-31), p)

    # show me: bubble, answer, ring and arrow drawn by Codex
    pop(15.1, 520, 880, db(-21), 0.2)
    whoosh(15.55, 1.1, 250, 900, db(-31), 0.3)
    bell(17.2, 81, db(-25), 0.3, 0.9)
    bell(17.32, 88, db(-30), 0.3, 0.7)
    pen(17.35, 0.62, db(-28), 0.35)
    pen(17.9, 0.47, db(-28), 0.3)
    pop(19.3, 760, 480, db(-27), 0.2, 0.07)

    # from Claude Code: the terminal slides in, its lines print, Claude fills the form
    whoosh(19.6, 1.2, 250, 900, db(-31), -0.2)
    whoosh(19.85, 0.6, 500, 1800, db(-29), -0.4)
    for t in (20.3, 20.75, 21.35, 22.1, 24.2):
        tick(t, 2350, -0.45, db(-29), 0.012)
        tick(t + 0.035, 3520, -0.45, db(-35), 0.008)
    click(22.15, -0.35)
    typing(22.3, 'Alex Rivera', 15, -0.35, db(-27), 1.3)
    click(23.5, -0.35)
    key(23.75, -0.35, db(-26), 1.3)
    bell(23.9, 74, db(-29), -0.3, 0.9)    # "Book it? I'll wait for you."

    # outro: the agents come home and merge, the screen recedes, the end card lands
    whoosh(25.6, 0.9, 250, 900, db(-31))
    bell(26.85, 77, db(-26), 0.0, 0.5)
    whoosh(27.1, 1.0, 2200, 250, db(-21))
    for i, note in enumerate([65, 69, 72, 76]):
        bell(27.75 + 0.05 * i, note, db(-29), -0.3 + 0.2 * i, 2.2)


def reverb(src_l, src_r, mix=0.22):
    """A small Schroeder room so the sounds sit in one space."""
    combs = [(1557, 0.82), (1617, 0.81), (1491, 0.83), (1422, 0.84)]
    aps = [(225, 0.5), (556, 0.5)]
    out = []
    for ch, spread in ((src_l, 0), (src_r, 23)):
        acc = [0.0] * N
        for d, g in combs:
            d += spread
            buf = [0.0] * d
            lp = 0.0
            p = 0
            for i in range(N):
                y = buf[p]
                lp = y * 0.6 + lp * 0.4
                buf[p] = ch[i] + lp * g
                p = (p + 1) % d
                acc[i] += y
        for d, g in aps:
            buf = [0.0] * d
            p = 0
            for i in range(N):
                b = buf[p]
                y = -acc[i] + b
                buf[p] = acc[i] + b * g
                p = (p + 1) % d
                acc[i] = y
        out.append(acc)
    for i in range(N):
        src_l[i] += out[0][i] * mix * 0.25
        src_r[i] += out[1][i] * mix * 0.25


def main(path):
    score()
    reverb(L, R)
    # fade in/out at the very ends, then normalise peaks to -2 dBFS (headroom for AAC)
    for i in range(int(0.05 * SR)):
        g = i / (0.05 * SR)
        L[i] *= g; R[i] *= g
    tail = int(1.5 * SR)
    for i in range(tail):
        g = (1 - i / tail) ** 2
        L[N - tail + i] *= g; R[N - tail + i] *= g
    peak = max(max(abs(x) for x in L), max(abs(x) for x in R))
    k = db(-2) / peak
    with wave.open(path, 'wb') as w:
        w.setnchannels(2); w.setsampwidth(2); w.setframerate(SR)
        frames = bytearray()
        for a, b in zip(L, R):
            frames += struct.pack('<hh', int(max(-1, min(1, a * k)) * 32767), int(max(-1, min(1, b * k)) * 32767))
        w.writeframes(bytes(frames))
    print(f'wrote {path}: {DUR}s, peak gain {20 * math.log10(k):+.1f} dB')


if __name__ == '__main__':
    main(sys.argv[1] if len(sys.argv) > 1 else 'score.wav')
