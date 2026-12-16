#!/usr/bin/env python3
"""Score for film4.html: a licensed music bed plus recorded and designed effects, placed on the film's picture changes.

The audio files are not in the repo (Epidemic Sound licence). Download these into demo/audio/es/ under the names below:
  music_theories.wav  Theories, Out To The World (120 bpm; its breakdown at 62-64 s and drop at 64 s line up with the film's talk-over)
  click.wav           Mouse, Apple, Mighty Mouse, Click
  key1.wav            Keyboard, Apple, Key Press, Single
  key2.wav            Keyboard, Apple Magic, Key Press
  whoosh_airy.wav     Whoosh, Classic, Airy, Cinematic
  whoosh_big.wav      Whoosh, Big, Cinematic
  riser.wav           Whoosh, Transition, Riser, Fast, Deep, Mysterious
  impact_dark.wav     Boom, Impact, Dark, Cinematic, Low Hit
  lowhit.wav          Boom, Low Hit
  confirm.wav         UI, Alert, Tonal, Soft Digital Confirm
  shutdown.wav        UI, Glitch, Shut Down

Usage: python3 sound4.py out.wav   (needs ffmpeg)
Each effect is placed so its loudest moment (PEAK) lands on the film time given.
"""
import subprocess, sys, os, re, json

ES = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'audio', 'es')
LEN = 15.5
MUSIC_AT = 59.0           # music time at film 0: film 3.0-5.0 is the track's breakdown, film 5.0 its drop
MUSIC_CUT = 11.5          # the second esc cuts the music
PEAK = {'click': 0.01, 'key1': 0.0, 'key2': 0.01, 'whoosh_airy': 1.28, 'whoosh_big': 0.57, 'riser': 1.17,
        'impact_dark': 0.41, 'lowhit': 0.08, 'confirm': 0.03, 'shutdown': 0.0}

# (film time, sound, gain dB, pan -1..1). After the booking everything sits half a second later than the first cut.
EV = [
    (0.00, 'key1', -14, -0.15), (0.07, 'key1', -16, 0.15),          # ⌘⌥ go down
    (1.62, 'whoosh_airy', -14, 0),                                    # the pill drops as Lucia's comes up
    (2.00, 'click', 0, 0.2),                                          # 7:00
    (2.50, 'click', -2, 0.25),                                        # into Notes
    (4.95, 'riser', -8, 0),                                           # your words build into the drop at 5.0
    (4.92, 'whoosh_big', -8, 0),                                      # the pill moves to the pointer: changing course
    (5.50, 'click', 0, 0.2),                                          # 8:00
    (6.50, 'click', 0, 0.2), (6.53, 'confirm', -10, 0.2),             # Reserve, reserved (held half a second)
    (7.00, 'whoosh_airy', -16, 0.3),                                  # swipe to Desktop 2: Calendar
    (7.50, 'click', -2, 0.35), (7.52, 'confirm', -14, 0.35),          # the event lands
    (7.80, 'whoosh_airy', -18, 0.2), (8.35, 'whoosh_airy', -19, -0.2),  # swipe to the code, then Mail
    (8.90, 'whoosh_airy', -19, 0.2), (9.45, 'whoosh_airy', -19, -0.2),  # then Finder, then Numbers
    (7.98, 'click', -9, 0.1), (8.08, 'confirm', -18, 0.1),            # Codex: the test passes
    (8.10, 'click', -9, -0.3),                                        # Gemini: into the reply
    (9.30, 'click', -10, 0.3), (9.97, 'click', -10, 0.3),             # Antigravity: the budget
    (10.00, 'whoosh_big', -16, 0),                                    # Any agent.
    (10.70, 'whoosh_airy', -14, 0),                                   # Mission Control: every desktop
    (11.00, 'key1', -4, -0.1), (11.00, 'lowhit', 2, 0),              # esc
    (11.50, 'key1', -3, 0.1), (11.50, 'impact_dark', 4, 0), (11.53, 'shutdown', -10, 0),   # esc: everything stops
    (12.05, 'whoosh_airy', -12, 0), (12.14, 'impact_dark', 5, 0),    # the mark lands
    (12.55, 'confirm', -12, 0),
]
# typing in Notes (2.62-4.5), soft and uneven
for i, t in enumerate([2.62 + k / 10.6 for k in range(20)]):
    EV.append((t + (0.012 if i % 3 == 1 else 0), 'key2', 2 - (i % 4) * 1.5, 0.25))
for i in range(8):                                                    # Cursor renaming photos
    EV.append((8.45 + i * 0.13, 'click', -14, -0.2))

def build(out):
    args, chains, labels = ['ffmpeg', '-y', '-v', 'error'], [], []
    # music bed: the section from MUSIC_AT, in at -3 dB, sitting under the ask, cut on the second esc
    args += ['-i', os.path.join(ES, 'music_theories.wav')]
    chains.append(f"[0:a]atrim={MUSIC_AT}:{MUSIC_AT + MUSIC_CUT + 0.05},asetpts=N/SR/TB,aformat=sample_rates=48000:channel_layouts=stereo,"
                  f"volume='if(lt(t,1.6),0.45+0.3*t/1.6,0.75)':eval=frame,afade=in:d=0.25,afade=out:st={MUSIC_CUT - 0.02}:d=0.06[m]")
    labels.append('[m]')
    for i, (t, name, db, pan) in enumerate(EV):
        args += ['-i', os.path.join(ES, name + '.wav')]
        start = t - PEAK[name]
        cut = max(0.0, -start); start = max(0.0, start)
        l, r = min(1, 1 - pan), min(1, 1 + pan)
        chains.append(f"[{i + 1}:a]aformat=sample_rates=48000:channel_layouts=stereo,atrim=start={cut},asetpts=N/SR/TB,"
                      f"volume={db}dB,pan=stereo|c0={l:.2f}*c0|c1={r:.2f}*c1,adelay={int(start * 1000)}|{int(start * 1000)}[e{i}]")
        labels.append(f'[e{i}]')
    chains.append(f"{''.join(labels)}amix=inputs={len(labels)}:normalize=0:dropout_transition=0,"
                  f"aecho=0.8:0.5:90|170:0.12|0.07,apad,atrim=0:{LEN}[mix]")
    graph = ';'.join(chains)
    tmp = out + '.raw.wav'
    subprocess.run(args + ['-filter_complex', graph, '-map', '[mix]', '-c:a', 'pcm_s24le', tmp], check=True)
    # level: measure, then bring to -16 LUFS integrated with a -1.5 dBTP ceiling
    m = subprocess.run(['ffmpeg', '-i', tmp, '-af', 'loudnorm=I=-16:TP=-1.5:LRA=11:print_format=json', '-f', 'null', '-'],
                       capture_output=True, text=True).stderr
    j = json.loads(m[m.rindex('{'):m.rindex('}') + 1])
    gain = -16 - float(j['input_i'])
    subprocess.run(['ffmpeg', '-y', '-v', 'error', '-i', tmp, '-af', f'volume={gain:.2f}dB,alimiter=limit=0.84:attack=2:release=60:level=false',
                    '-c:a', 'pcm_s24le', '-ar', '48000', out], check=True)
    os.remove(tmp)
    print(f'{out}: input {j["input_i"]} LUFS, gain {gain:+.1f} dB')

if __name__ == '__main__':
    build(sys.argv[1] if len(sys.argv) > 1 else 'score4.wav')
