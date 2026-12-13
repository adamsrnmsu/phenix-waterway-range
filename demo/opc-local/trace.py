#!/usr/bin/env python3
"""Report on one trace.sh run from its logs: <dir>/model.csv (+ model.t0) and <dir>/opc.tsv.

Prints, and exits 1 when any of 1, 3, 4 or 5 fails:
  1. Bad windows: spans where an RTU's OPC nodes are not Good.
  2. Model events: gate and valve changes, and where the boat waits.
  3. Lag: for each moving value, how long ago the model had the value that OPC shows (median, p90, max).
  4. Frozen nodes: a Good OPC value that stays the same for FREEZE s while the model value moves.
  5. Basin changes: when the boat that FUXA draws moves to the next basin, the water under it does not jump (STEP m).
`python3 trace.py --selftest` checks the lag and freeze rules on made-up logs.
"""
import bisect
import csv
import os
import statistics
import sys

MAX_LAG = float(os.environ.get("MAX_LAG", "3"))  # s, model -> OPC; the chain polls at 1 Hz three times
FREEZE = 4.0  # s a Good value may stay flat while the model moves
SEARCH = 10.0  # s back in the model log to look for the value OPC shows
STEP = 0.75  # m the water under the boat may differ across a gate (a valve may open 0.6 s after the boat enters)
# the tags FUXA draws the boat from (scada/lock_view.py): x, and the level of the basin the boat is in
BOAT, LEVEL = "rtu-1.boat.location", {"L": "rtu-1.lowerwater.height", "C": "rtu-1.lock.height", "U": "rtu-2.upperwater.height"}


def load_model(d):
    t0 = float(open(os.path.join(d, "model.t0")).read())
    rows = list(csv.DictReader(open(os.path.join(d, "model.csv"))))
    tags = [c for c in rows[0] if c not in ("cycle", "t") and not c.endswith("_stale")]
    t = [t0 + float(r["t"]) for r in rows]
    return t, {k: [float(r[k]) for r in rows] for k in tags}


def load_opc(d):
    """{node: [(t, value or None, status)]}, node = rtu-N.<tag>."""
    out = {}
    for line in open(os.path.join(d, "opc.tsv")):
        f = line.rstrip("\n").split("\t")
        if len(f) < 4:
            continue
        node = f[1].split(";s=", 1)[-1]
        v = None if f[2] == "-" else float(f[2])
        out.setdefault(node, []).append((float(f[0]), v, f[3]))
    return out


def step(vals):
    """Tolerance for "the same value": the largest change between two model rows."""
    return max([abs(b - a) for a, b in zip(vals, vals[1:])] + [1e-6])


def lags(mt, mv, samples):
    """Per Good sample taken while the model moved in the last 3 s: seconds since the model last had that value.
    None = the model did not have it in the last SEARCH s (a stale or wrong value)."""
    # a moving number: the RTU may sample between two recorded model rows; a switch (0, 1, -1): exact
    tol, out = (1e-9 if all(x == int(x) for x in mv) else step(mv) + 1e-9), []
    for t, v, st in samples:
        i = bisect.bisect_right(mt, t) - 1
        if st != "Good" or v is None or i < 0:
            continue
        k = bisect.bisect_left(mt, t - 3)
        if max(mv[k : i + 1]) - min(mv[k : i + 1]) < 1e-9:
            continue  # steady: nothing to lag
        j = i
        while j >= 0 and mt[j] >= t - SEARCH and abs(mv[j] - v) > tol:
            j -= 1
        if j < 0:
            continue  # the value may be from before the model log started
        out.append(t - mt[j] if mt[j] >= t - SEARCH else None)
    return out


def freezes(mt, mv, samples):
    """(start, end) of Good runs with one value for FREEZE s or more while the model moved by more than one step."""
    tol, out, run = step(mv), [], []
    for s in samples + [(float("inf"), None, "end")]:
        if run and (s[2] != "Good" or s[1] != run[0][1]):
            a, b = run[0][0], run[-1][0]
            if b - a >= FREEZE:
                i, k = bisect.bisect_left(mt, a), bisect.bisect_right(mt, b - MAX_LAG)
                seg = mv[i:k]
                if seg and max(seg) - min(seg) > tol:
                    out.append((a, b))
            run = []
        if s[2] == "Good":
            run.append(s)
    return out


def basin(x, was):
    """The basin FUXA shows the boat in: lower up to 100, chamber to 200, upper above (lock_view.py show ranges)."""
    return "L" if x <= 100 else "C" if 100.0005 <= x <= 200 else "U" if x >= 200.0005 else was


def basin_jumps(opc):
    """(t, from, to, level before, level after) for each basin change between two samples where the boat and the three
    levels are Good, that skips a basin or changes the water under the boat by more than STEP. A Bad sample resets."""
    by_t = {}
    for node in (BOAT, *LEVEL.values()):
        for t, v, st in opc.get(node, []):
            by_t.setdefault(t, {})[node] = v if st == "Good" else None
    out, prev = [], None
    for t in sorted(by_t):
        s = by_t[t]
        if len(s) < 4 or None in s.values():
            prev = None
            continue
        z = basin(s[BOAT], prev[0] if prev else None)
        if prev and z != prev[0]:
            before, after = prev[1][LEVEL[prev[0]]], s[LEVEL[z]]
            if {prev[0], z} == {"L", "U"} or abs(after - before) > STEP:
                out.append((t, prev[0], z, before, after))
        prev = (z, s)
    return out


def bad_windows(opc):
    """{rtu: [(start, end, statuses)]} over the samples where any of its nodes is not Good."""
    out = {}
    for rtu in sorted({n.split(".")[0] for n in opc}):
        times = sorted({t for n, ss in opc.items() if n.startswith(rtu + ".") for t, _, st in ss if st != "Good"})
        sts = sorted({st for n, ss in opc.items() if n.startswith(rtu + ".") for _, _, st in ss if st != "Good"})
        w = []
        for t in times:
            if w and t - w[-1][1] < 2.0:
                w[-1][1] = t
            else:
                w.append([t, t])
        out[rtu] = [(a, b, sts) for a, b in w]
    return out


def report(d):
    mt, model = load_model(d)
    opc = load_opc(d)
    t0, ok = mt[0], True
    rel = lambda t: f"{t - t0:6.1f}s"
    print(f"trace {d}: {mt[-1] - t0:.0f} s, {len(mt)} model rows, {sum(map(len, opc.values()))} OPC samples")

    print("\n1. Bad windows (OPC status not Good)")
    for rtu, ws in bad_windows(opc).items():
        for a, b, sts in ws:
            ok = False
            print(f"  {rtu}: {rel(a)} .. {rel(b)} ({b - a + 0.5:.1f} s) {' '.join(sts)}")
        if not ws:
            print(f"  {rtu}: none")

    print("\n2. Model events")
    edges = [k for k in model if k.endswith(".open")]
    prev = None
    for i in range(len(mt)):
        cur = tuple(int(model[k][i]) for k in edges)
        if cur != prev:
            on = [k for k, c in zip(edges, cur) if c] or ["all closed"]
            print(f"  {rel(mt[i])} {', '.join(on):40} lock {model['lock.height'][i]:6.2f}  boat {model['boat.location'][i]:6.1f}")
            prev = cur
    x, i = model["boat.location"], 0
    while i < len(x) - 1:
        j = i
        while j + 1 < len(x) and x[j + 1] == x[i]:
            j += 1
        if mt[j] - mt[i] >= 1.0:
            print(f"  {rel(mt[i])} boat waits {mt[j] - mt[i]:5.1f} s at {x[i]:.1f}")
        i = j + 1

    print(f"\n3. Lag model -> OPC while the value moves (limit {MAX_LAG} s)")
    for node in sorted(opc):
        tag = node.split(".", 1)[1]
        if tag not in model:
            continue
        L = lags(mt, model[tag], opc[node])
        miss = L.count(None)
        L = sorted(x for x in L if x is not None)
        if not L and not miss:
            continue
        worst = L[-1] if L else float("nan")
        bad = miss > 0 or worst > MAX_LAG
        ok &= not bad
        med = statistics.median(L) if L else float("nan")
        p90 = L[int(len(L) * 0.9)] if L else float("nan")
        print(f"  {'FAIL' if bad else 'ok  '} {node:28} n={len(L):3} median {med:4.2f}  p90 {p90:4.2f}  max {worst:4.2f}"
              + (f"  {miss} values the model never had in {SEARCH:.0f} s" if miss else ""))

    print(f"\n4. Frozen nodes (Good, flat for {FREEZE:.0f} s or more while the model moves)")
    n = 0
    for node in sorted(opc):
        tag = node.split(".", 1)[1]
        for a, b in freezes(mt, model[tag], opc[node]) if tag in model else []:
            ok, n = False, n + 1
            print(f"  FAIL {node}: {rel(a)} .. {rel(b)}")
    if not n:
        print("  none")

    print(f"\n5. Basin changes of the drawn boat (the water under it may change by {STEP} m at most)")
    jumps = basin_jumps(opc)
    for t, a, b, x, y in jumps:
        ok = False
        print(f"  FAIL {rel(t)}: {a} -> {b}, water under the boat {x} -> {y}")
    if not jumps:
        print("  none")
    print("\nPASS" if ok else "\nFAIL")
    return 0 if ok else 1


def selftest():
    mt = [i * 0.1 for i in range(300)]  # model moves 1/s for 30 s
    mv = [t for t in mt]
    on_time = [(t, round(t - 1.5, 1), "Good") for t in mt[20::5]]
    assert all(abs(x - 1.5) < 0.11 for x in lags(mt, mv, on_time)), lags(mt, mv, on_time)
    assert freezes(mt, mv, on_time) == []
    stuck = [(t, 5.0, "Good") for t in mt[60:200:5]]
    assert freezes(mt, mv, stuck) == [(stuck[0][0], stuck[-1][0])]
    assert freezes(mt, [1.0] * 300, stuck) == []  # flat model: flat OPC is right
    assert lags(mt, mv, [(25.0, 99.0, "Good")]) == [None]
    assert lags(mt, mv, [(25.0, 99.0, "BadCommunicationError")]) == []
    sw = [float(t >= 10) for t in mt]  # a switch that turns on at 10 s, seen 1.2 s late
    late = [(t, float(t >= 11.2), "Good") for t in mt[50:200:5]]
    assert 0.7 <= max(lags(mt, sw, late)) <= 1.2, lags(mt, sw, late)  # the old 0 shown up to 1.2 s late
    ok_cross = {BOAT: [(1, 99.0, "Good"), (2, 101.0, "Good")], LEVEL["L"]: [(1, 5.0, "Good"), (2, 5.0, "Good")],
                LEVEL["C"]: [(1, 5.0, "Good"), (2, 5.2, "Good")], LEVEL["U"]: [(1, 15.0, "Good"), (2, 15.0, "Good")]}
    assert basin_jumps(ok_cross) == []
    sunk = dict(ok_cross, **{LEVEL["C"]: [(1, 5.0, "Good"), (2, 9.0, "Good")]})  # the chamber 4 m up as the boat enters
    assert basin_jumps(sunk) == [(2, "L", "C", 5.0, 9.0)]
    gap = dict(sunk, **{BOAT: [(1, 99.0, "BadCommunicationError"), (2, 101.0, "Good")]})  # recovery after Bad: no pair
    assert basin_jumps(gap) == []
    print("selftest ok")


if __name__ == "__main__":
    if sys.argv[1:] == ["--selftest"]:
        selftest()
    else:
        sys.exit(report(sys.argv[1]))
