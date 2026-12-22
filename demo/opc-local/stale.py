"""FUXA must not keep an old value while the gateway value stands still (ferrofire-z9mh.28, ferrofire-z9mh.30).

The model and the gateway stand still in that fault and only FUXA is wrong, so the other checks do not see it.
When a gateway value stays the same for 3 s, FUXA must show it: a difference over 0.01 for 3 s is a failure.
Run it while FUXA samples at 3000 ms (check.sh step 8). It needs 2 good stops of each node, about 1 lock cycle.
Usage: stale.py <fuxa_project.json> <fuxa url>
"""
import json, subprocess, sys, time, urllib.parse, urllib.request

NODES = ["rtu-1.lock.height", "rtu-2.lock.height", "rtu-1.boat.location"]
STILL, WRONG, NEAR, STOPS, LIMIT = 3.0, 3.0, 0.01, 2, 300.0


class Stop:
    """One node: how long the gateway value stands still, and how long FUXA differs from it."""

    def __init__(self):
        self.value = self.since = self.wrong = None
        self.good = 0
        self.counted = False

    def add(self, t, opc, fuxa):
        """Take one sample. Return an error text when FUXA keeps an old value."""
        if opc != self.value:
            self.value, self.since, self.wrong, self.counted = opc, t, None, False
        if t - self.since < STILL:
            return None
        if fuxa is None or abs(fuxa - opc) > NEAR:
            self.wrong = t if self.wrong is None else self.wrong
            if t - self.wrong >= WRONG:
                return f"the gateway stands at {opc} for {t - self.since:.0f} s, FUXA shows {fuxa}"
        else:
            self.wrong = None
            if t - self.since >= STILL + WRONG and not self.counted:
                self.good, self.counted = self.good + 1, True
        return None


def selftest():
    s = Stop()
    assert not any(s.add(t, 5 + t, 0) for t in range(10)), "a moving value is not judged"
    s = Stop()
    assert not any(s.add(t, 15, 15 if t >= 5 else 14.5) for t in range(20)) and s.good == 1, "late but in time, one stop"
    s = Stop()
    assert [bool(s.add(t, 15, 14.5)) for t in range(7)] == [False] * 6 + [True], "3 s still, then 3 s wrong"
    assert s.good == 0 and Stop().add(0, 15, None) is None


def count(stops):
    return {n: s.good for n, s in stops.items()}


def main(proj, fuxa):
    ids = {t["name"]: t["id"] for t in json.load(open(proj))["devices"]["d_opc"]["tags"].values()}
    url = fuxa + "/api/getTagValue?" + urllib.parse.urlencode({"ids": json.dumps([ids[n] for n in NODES])})
    stops = {n: Stop() for n in NODES}
    t0 = time.monotonic()
    while min(s.good for s in stops.values()) < STOPS:
        t = time.monotonic() - t0
        if t > LIMIT:
            sys.exit(f"not {STOPS} stops of each node in {LIMIT:.0f} s: {count(stops)}")
        out = subprocess.run(["docker", "exec", "opc-local-gw", "ferrofire", "opc", "read", *NODES], capture_output=True, text=True, timeout=20, check=True).stdout
        opc = {line.split("\t")[0].split(";s=", 1)[1]: float(line.split("\t")[1]) for line in out.splitlines()}
        shown = {r["id"]: r["value"] for r in json.load(urllib.request.urlopen(url, timeout=5))}
        for n, s in stops.items():
            v = shown.get(ids[n])
            err = s.add(t, opc[n], None if v is None else float(v))
            if err:
                sys.exit(f"{n}: {err} (t={t:.0f}s, good stops before it: {count(stops)})")
        time.sleep(0.5)
    print(f"ok: FUXA showed the gateway value at each stop of the lock level and the boat ({t:.0f} s, stops: {count(stops)})")


if __name__ == "__main__":
    selftest()
    if len(sys.argv) == 3:
        main(*sys.argv[1:])
