#!/usr/bin/env python3
"""Score for film5.html (the brand cut): a licensed music bed plus recorded and designed effects, placed on the film's picture changes.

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

Usage: python3 sound5.py out.wav   (needs ffmpeg)
Each effect is placed so its loudest moment (PEAK) lands on the film time given.
"""
import subprocess, sys, os, re, json

ES = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'audio', 'es')
LEN = 15.5
MUSIC_AT = 59.1           # music time at film 0: the track's drop (64 s) lands as you come back from "no, make it 8."
MUSIC_CUT = 11.52         # the second esc cuts the music
PEAK = {'click': 0.01, 'key1': 0.0, 'key2': 0.01, 'whoosh_airy': 1.28, 'whoosh_big': 0.57, 'riser': 1.17,
        'impact_dark': 0.41, 'lowhit': 0.08, 'confirm': 0.03, 'shutdown': 0.0}

# (film time, sound, gain dB, pan -1..1)
EV = [
    (0.30, 'whoosh_airy', -16, 0),                                    # the lid opens
    (1.45, 'key1', -6, -0.15), (1.52, 'key1', -8, 0.15),              # hold command and option
    (2.70, 'whoosh_airy', -18, 0.2),                                  # into the screen
    (3.10, 'click', -2, 0.2), (3.37, 'click', -3, 0.25),              # 7:00, the note
    (5.08, 'whoosh_big', -9, 0),                                      # changing course
    (5.60, 'click', 0, 0.2), (6.55, 'click', 0, 0.2), (6.60, 'confirm', -10, 0.2),   # 8:00; yes, reserved
    (7.95, 'click', 0, 0.15),                                         # the pointer lands on "over"
    (8.20, 'whoosh_airy', -16, 0),                                    # back out to the Mac
    (9.00, 'whoosh_airy', -21, -0.3), (9.50, 'whoosh_airy', -21, 0.3), (10.00, 'whoosh_airy', -21, -0.3), (10.50, 'whoosh_airy', -21, 0.3),
    (9.16, 'click', -6, 0.1), (9.27, 'confirm', -16, 0.1),            # Codex: tests pass
    (10.57, 'click', -8, 0.3), (10.86, 'confirm', -16, 0.3),          # Antigravity: the total
    (11.00, 'lowhit', -3, 0),                                         # the orange card
    (11.20, 'key1', 2, -0.2), (11.20, 'lowhit', 0, 0),                # esc
    (11.52, 'key1', 3, 0.2), (11.52, 'impact_dark', 3, 0), (11.55, 'shutdown', -12, 0),   # esc: everything stops
    (12.40, 'whoosh_airy', -12, 0), (12.48, 'impact_dark', 2, 0), (13.10, 'confirm', -14, 0),
]
for i in range(13):                                                   # the note being typed, soft and uneven
    EV.append((3.42 + i / 14 + (0.012 if i % 3 == 1 else 0), 'key2', 1 - (i % 4) * 1.5, 0.25))
for i in range(10):                                                   # Gemini typing the reply
    EV.append((9.52 + i * 0.045, 'key2', -10 - (i % 3), -0.3))
for i in range(8):                                                    # Cursor renaming photos
    EV.append((10.04 + i * 0.055, 'click', -15, -0.2))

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
    build(sys.argv[1] if len(sys.argv) > 1 else 'score5.wav')
