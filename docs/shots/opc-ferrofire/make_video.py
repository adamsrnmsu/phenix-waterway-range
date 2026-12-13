"""Record the local FUXA demo (demo/opc-local, after ./up.sh) as a captioned video and 2x stills.
usage: make_video.py <out-dir> <chromium-headless-shell> <ffmpeg> [transit|fault]
transit (default): one clean boat transit up through the lock, no fault -> <out-dir>/opc-fuxa-demo.mp4, stills 07, 08.
fault: rtu-1 stopped on purpose while the boat is in the lower pool (rtu-1's area), then started -> opc-fuxa-fault.mp4,
stills 09, 10. Host needs playwright (python) and jq-free Docker access."""
import json, os, subprocess, sys, time
from playwright.sync_api import sync_playwright

out, exe, ffmpeg = sys.argv[1:4]
mode = (sys.argv[4:] or ["transit"])[0]
here = os.path.dirname(os.path.abspath(__file__))
proj = json.load(open(os.path.join(here, "../../../demo/opc-local/run/fuxa_project.json")))
tid = {t["name"]: t["id"] for t in proj["devices"]["d_opc"]["tags"].values()}

def sh(*a):
    return subprocess.run(a, capture_output=True, text=True).stdout.strip()
def opcmany(nodes):
    o = {}
    for l in sh("docker", "exec", "opc-local-gw", "ferrofire", "opc", "read", *nodes).splitlines():
        i, v, st = l.split("\t"); o[i.split(";s=", 1)[1]] = (v, st)
    return o

CSS = """#cap{position:fixed;left:0;top:0;width:100%;height:46px;background:#10243f;color:#fff;font:600 19px/46px -apple-system,Helvetica,sans-serif;padding:0 16px;box-sizing:border-box;z-index:99999;white-space:nowrap}
#cap b{color:#7cc4ff;margin-right:10px}
#pan{position:fixed;right:30px;top:500px;width:392px;background:#0b1626;color:#d7e6f7;font:11px/1.55 Menlo,monospace;padding:10px 12px;border-radius:8px;z-index:99999;white-space:pre}
#ban{position:fixed;left:0;top:46px;width:100%;background:#b3261e;color:#fff;font:700 40px/64px -apple-system,Helvetica,sans-serif;text-align:center;z-index:99999}
#pan .bad{color:#ff6b6b;font-weight:700}#pan .ok{color:#6be08a}#pan .cmd{color:#ffd166}"""

PANEL = ("rtu-1.lowerwater.height", "rtu-1.lock.height", "rtu-2.upperwater.height", "rtu-1.boat.location",
         "rtu-1.lowergate.open", "rtu-2.uppervalve.open", "rtu-1.lowervalve.open", "rtu-2.uppergate.open")
state, bad = {}, set()  # bad: panel nodes seen with a status other than Good
# the drawn boat against its water: (zone, px the keel is under the surface), from the page itself. The boat sinks when the
# water is over its keel line (z9mh.27). Two samples in a row count: one may fall between the water and the boat update.
KEEL_JS = """()=>{for(const z of ['lower','chamber','upper']){const b=document.getElementById('BOATX_'+z);
 if(!b||getComputedStyle(b).display=='none')continue;
 const s=+document.getElementById('B-GXP_'+z).getAttribute('y'),t=+document.getElementById('BOATY_'+z).getAttribute('y');
 return [z,t+34-s]}return null}"""
keel, sunk = [None], []
def render(pg, cmd):
    k = pg.evaluate(KEEL_JS)
    if k and k[1] > 0.01 and keel[0] and keel[0][1] > 0.01: sunk.append((round(time.time(), 1), *k))
    keel[0] = k
    o = opcmany(PANEL); bad.update(k for k, v in o.items() if v[1] != "Good"); state.clear(); state.update({k: float(v[0]) for k, v in o.items() if v[1] == "Good" or True})
    rows = [f'{n:<24}{v[0]:>8}  <span class="{"ok" if v[1] == "Good" else "bad"}">{v[1]}</span>' for n, v in o.items()]
    pg.evaluate("h => document.getElementById('pan').innerHTML = h",
                '<span class="cmd">$ ' + cmd + "</span>\nferrofire opc read (OPC UA status)\n" + "\n".join(rows))

def caption(pg, text):
    pg.evaluate("t => document.getElementById('cap').innerHTML = t", text)

def hold(pg, secs, cmd, cap=None):
    end = time.time() + secs
    while time.time() < end:
        render(pg, cmd)
        if cap: caption(pg, cap())
        pg.wait_for_timeout(200)

def lock_caption():
    g = lambda k: state.get(k, 0)
    x = g("rtu-1.boat.location")
    if g("rtu-2.uppervalve.open"): return "<b>Lock</b>Upper valve opens. The boat waits in the chamber. Only the lock level rises. The pools stay at 5 m and 15 m."
    if g("rtu-1.lowervalve.open"): return "<b>Lock</b>Lower valve opens. The boat waits in the chamber. Only the lock level falls. The pools stay at 5 m and 15 m."
    if g("rtu-2.uppergate.open") and 150 <= x: return "<b>Lock</b>The lock level matches the pool. The RTU opens the upper gate. The boat passes."
    if g("rtu-1.lowergate.open"): return "<b>Lock</b>The boat arrives. The RTU opens the lower gate when the lock level matches."
    return "<b>Lock</b>The real waterway model runs. The boat moves. The RTUs run the real gate and valve logic."

# start recording at the right place (300 s at most): transit, the boat just below the lower gate heading up; fault, the
# boat just out of the lock heading down into the lower pool, so the stop freezes rtu-1's own area
for _ in range(600):
    o = opcmany(["rtu-1.boat.location", "rtu-1.boat.direction"])
    x, d = (float(o[k][0]) if o.get(k, ("-",))[0] != "-" else 0 for k in ("rtu-1.boat.location", "rtu-1.boat.direction"))
    if mode == "transit" and d == 1 and 60 <= x <= 85 or mode == "fault" and d == -1 and 75 <= x <= 95: break
    time.sleep(0.5)

with sync_playwright() as p:
    b = p.chromium.launch(executable_path=exe)
    ctx = b.new_context(viewport={"width": 1280, "height": 720}, device_scale_factor=2,
                        record_video_dir=os.path.join(out, "rec"), record_video_size={"width": 1280, "height": 720})
    pg = ctx.new_page()
    pg.goto("http://127.0.0.1:1881/", wait_until="load")
    pg.wait_for_timeout(3000)
    pg.add_style_tag(content=CSS)
    pg.evaluate("document.body.insertAdjacentHTML('beforeend','<div id=cap></div><div id=pan></div>')")
    shot = lambda n: pg.screenshot(path=os.path.join(out, n))
    try:
        if mode == "transit":
            caption(pg, "<b>Live</b>Real waterway model + real RTU logic. FUXA reads it over OPC UA (ferrofire opc).")
            hold(pg, 4, "ferrofire opc read ...")
            shot("07-local-live.png")
            # one transit up: until the boat is 50 m into the upper pool with the upper gate shut behind it (150 s at most)
            end = time.time() + 150; shot08 = False
            while time.time() < end:
                hold(pg, 1, "ferrofire opc read ...", lock_caption)
                if state.get("rtu-2.uppervalve.open") and not shot08 and 7 < state.get("rtu-1.lock.height", 5) < 13:
                    shot("08-local-gate-open.png"); shot08 = True
                if state.get("rtu-1.boat.location", 0) >= 250 and not state.get("rtu-2.uppergate.open"): break
            hold(pg, 1, "ferrofire opc read ...")
            if bad: sys.exit(f"not a clean transit: {sorted(bad)} were not Good")  # the caption below must be true
            if sunk: sys.exit(f"the drawn boat sank: keel under the water {len(sunk)} times, worst {max(sunk, key=lambda s: s[2])}")
            print("keel check: the keel was never under the water")
            caption(pg, "<b>Done</b>The boat is through. The pools stayed at 5 m and 15 m. The OPC status stayed Good.")
            hold(pg, 3, "ferrofire opc read ...")
        else:
            pg.evaluate("document.body.insertAdjacentHTML('beforeend','<div id=ban>FAULT TEST: rtu-1 stopped on purpose</div>')")
            pg.evaluate("document.getElementById('ban').style.display='none'")
            caption(pg, "<b>Fault test</b>The boat sails into the lower pool. rtu-1 serves the lower pool, the lock and the boat.")
            hold(pg, 4, "ferrofire opc read ...")
            pg.evaluate("document.getElementById('ban').style.display='block'")
            caption(pg, "<b>Fault test</b>rtu-1 stops. Its nodes turn BadCommunicationError. FUXA keeps their last values.")
            c = "docker stop opc-local-rtu-1"
            subprocess.run(["docker", "stop", "-t", "1", "opc-local-rtu-1"], capture_output=True)
            hold(pg, 8, c)
            shot("09-local-outage.png")
            caption(pg, "<b>Fault test</b>rtu-2 stays Good. The gateway and FUXA keep running.")
            hold(pg, 4, c)
            caption(pg, "<b>Recovery</b>rtu-1 starts again. The gateway waits for real values before it says Good.")
            c = "docker start opc-local-rtu-1"
            subprocess.run(["docker", "start", "opc-local-rtu-1"], capture_output=True)
            for _ in range(30):
                hold(pg, 1, c)
                r = subprocess.run(["docker", "exec", "opc-local-gw", "ferrofire", "opc", "read", "rtu-1.lock.height"], capture_output=True, text=True)
                if r.stdout.rstrip().endswith("Good"): break
            pg.evaluate("document.getElementById('ban').style.display='none'")
            caption(pg, "<b>Recovery</b>rtu-1 is Good. The boat shows where it really is. Nothing else restarted.")
            hold(pg, 6, c)
            shot("10-local-recovered.png")
    finally:
        subprocess.run(["docker", "start", "opc-local-rtu-1"], capture_output=True)
        ctx.close(); b.close()

rec = os.path.join(out, "rec")
webm = os.path.join(rec, os.listdir(rec)[0])
subprocess.run([ffmpeg, "-y", "-ss", "3.5", "-i", webm, "-vf", "scale=1280:-2,fps=15", "-c:v", "libx264", "-crf", "30",
                "-preset", "slow", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
                os.path.join(out, "opc-fuxa-demo.mp4" if mode == "transit" else "opc-fuxa-fault.mp4")], check=True)
