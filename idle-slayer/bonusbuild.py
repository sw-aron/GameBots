#!/usr/bin/env python3
"""Build a Bonus Stage timeline from the user's hand-played run (bonusHandoff recording).

    python3 bonusbuild.py <recording base> <out dir> [isb binary]

<recording base> is shots/user-bonus-<time> (its .events touch log and -1.mp4 / .mp4 film).
Writes <out dir>/bonus.timeline.json (each section's presses: seconds after its orb counter
appeared, hold ms) and <out dir>/bonus.track<k>.bin / bonus.strip<k>.bin (the scenery of the
user's run, which the bot follows to send each press at the user's place). For stage 1 the out
dir is maps/stage1; maps/ itself holds stage 2's run and is never written by default.
"""
import os, re, subprocess, sys, json

base, out = sys.argv[1], sys.argv[2]
isb = sys.argv[3] if len(sys.argv) > 3 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "isb")
film = next((f for f in (base + "-1.mp4", base + ".mp4") if os.path.exists(f)), None)
if not film: sys.exit("no film for " + base)
os.makedirs(out, exist_ok=True)

w, h = map(int, subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                                         "stream=width,height", "-of", "csv=p=0", film]).decode().strip().split(","))

def frames():
    return subprocess.Popen(["ffmpeg", "-loglevel", "error", "-i", film, "-vf", "fps=30", "-f", "rawvideo",
                             "-pix_fmt", "rgba", "-"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)   # (trackbuild stops reading at the section's end)

# the sections: when each one's orb counter appears in the film
p = frames()
txt = subprocess.run([isb, "sections", str(w), str(h)], stdin=p.stdout, capture_output=True, text=True).stdout
starts = [float(m) for m in re.findall(r"section starts ([0-9.]+)", txt)]
dur = float(subprocess.check_output(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", film]).decode())
if not starts: sys.exit("no section counter found in the film")

# the touches: getevent -lt timestamps are the device's uptime; the recording's first line is the uptime
# when it started, the film's 0
ev = open(base + ".events", errors="replace").read().splitlines()
t0 = float(ev[0].split()[1])
presses, down = [], None
for l in ev:
    m = re.match(r"\[\s*([0-9.]+)\].*ABS_MT_TRACKING_ID\s+(\w+)", l)
    if not m: continue
    t = float(m.group(1)) - t0
    if m.group(2) != "ffffffff": down = t
    elif down is not None: presses.append((down, (t - down) * 1000)); down = None

secs = {}
for k, s in enumerate(starts):
    e = starts[k + 1] if k + 1 < len(starts) else dur
    ps = [[round(t - s, 3), round(hold)] for t, hold in presses if s <= t < e]
    secs[str(k + 1)] = ps
    p = frames()
    r = subprocess.run([isb, "trackbuild", str(w), str(h), str(s), str(e), os.path.join(out, f"bonus.track{k + 1}.bin")],
                       stdin=p.stdout, capture_output=True, text=True).stdout.strip()
    print(f"section {k + 1}: starts {s:.2f} s, {len(ps)} presses, track {r}")
json.dump({"sections": secs}, open(os.path.join(out, "bonus.timeline.json"), "w"))
print("wrote", os.path.join(out, "bonus.timeline.json"))
