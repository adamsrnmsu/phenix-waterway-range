#!/bin/bash
# Scripted proof against a running ./up.sh (the real waterway model and the real sceptre RTU logic). Exit non-zero on the first failed check.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
PROJ=$HERE/run/fuxa_project.json
OUT=$HERE/out/metrics.influx
FUXA=http://127.0.0.1:1881
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
opc() { docker exec opc-local-gw ferrofire opc "$@"; }
tid() { jq -r --arg n "$1" '.devices.d_opc.tags[] | select(.name==$n) | .id' "$PROJ"; }
# one FUXA value by tag name (REST, the runtime's current value)
fv() { curl -fs -m 5 -G --data-urlencode "ids=[\"$(tid "$1")\"]" $FUXA/api/getTagValue | jq -r '.[0].value'; }
# the HMI path: socket device-values cmd set
fset() { docker exec -e NODE_PATH=/opt/fuxa/node_modules opc-local-fuxa node /demo/fuxa-io.js set "$(tid "$1")" "$2" >/dev/null; }
rtu() { docker exec opc-local-gw ferrofire probe --server "tcp://$1:1340" read "$2" | sed 's/.*=//'; }
near() { awk -v a="$1" -v b="$2" 'BEGIN{d=a-b; exit !(d<0.01 && d>-0.01)}'; }
status() { opc read "$1" | awk -F'\t' '{print $3}'; }
# DNP3 commands at analog output 3 with value $1 in the rtu-1 event log. grep -c prints 0 and exits 1 when nothing
# matches: no '|| echo 0', or the count reads "0 0".
cmds() { local n; n=$(docker exec opc-local-rtu-1 grep -c "command at address 3 with value $1\\." /tmp/rtu-1-dnp3-outstation.log 2>/dev/null); echo "${n:-0}"; }
wait_for() { local n=$1; for _ in $(seq 1 "$n"); do eval "$2" && return 0; sleep 1; done; return 1; }
# load the FUXA project with this sampling time (ms) and wait until FUXA runs it. The POST restarts the FUXA runtime, so curl
# may get an empty reply: judge by reading the project back.
sampling() {
  jq --argjson ms "$1" '.devices.d_opc.polling = $ms' "$PROJ" | curl -s -m 60 -X POST -H 'Content-Type: application/json' --data-binary @- $FUXA/api/project >/dev/null
  wait_for 60 '[ "$(curl -fs -m 3 $FUXA/api/project | jq .devices.d_opc.polling)" = '"$1"' ] && near "$(fv rtu-1.lowerwater.height)" 5'
}
# a step that stops the provider starts it again on any exit, and step 8 puts the FUXA project back
slow=
trap 'docker start opc-local-provider >/dev/null 2>&1; [ -z "$slow" ] || sampling "$slow"' EXIT

# the 18 point tags; the 2 comms tags <rtu>.status (1 ok, 0 lost, always Good; ferrofire-z9mh.17) are apart
NODES=$(jq -r '.devices.d_opc.tags[].name | select(endswith(".status") | not)' "$PROJ")
[ "$(echo "$NODES" | wc -l)" -eq 18 ] || fail "project does not hold 18 point tags"
[ "$(jq '[.devices.d_opc.tags[]] | length' "$PROJ")" -eq 20 ] || fail "project does not hold 20 tags (18 points, 2 comms)"
[ "$(jq -r '[.devices.d_opc.tags[].type] | unique | join(",")' "$PROJ")" = Double ] || fail "a tag type is not Double (ferrofire-z9mh.29)"
for r in rtu-1 rtu-2; do
  [ "$(jq -r --arg i "COMMS_$r" '.hmi.views[0].items[$i].property.variableId' "$PROJ")" = "$(tid $r.status)" ] || fail "no comms badge for $r in the view"
done

# 1. FUXA: 18 point tags and 2 comms tags, all Double
wait_for 60 '[ "$(status rtu-1.lock.height)" = Good ] && [ "$(status rtu-2.lock.height)" = Good ]' || fail "the gateway does not have both RTUs Good"
wait_for 60 'near "$(fv rtu-1.lowerwater.height)" 5' || fail "FUXA has no live value for rtu-1.lowerwater.height"
sleep 3  # FUXA needs a moment to take socket writes after its device connects
ok "FUXA: 18 point tags and 2 comms tags (type Double), a comms badge for each RTU"

# 2. a FUXA write reaches the RTU (DNP3 analog output 3 = var_rtu-1_O3). The real RTU logic sets the gate and valve
# outputs again every 1000 ms cycle, so a write lives for about 1 s. The check asserts the write ARRIVED, not that it stays:
# the proof is the DNP3 command line in the RTU's event log, because a poll of the output can miss the 1 s (ferrofire-897w).
o3() { docker exec opc-local-gw ferrofire probe --server tcp://10.1.1.101:1340 read var_rtu-1_O3 | sed 's/.*=//'; }
c=$(o3 | awk '{printf "%d", $1+0.5}'); w=$((1 - c))
n0=$(cmds $w)
fset rtu-1.lowergate.open $w
wait_for 10 '[ "$(cmds $w)" -gt "$n0" ]' || fail "the FUXA write rtu-1.lowergate.open=$w did not reach the RTU: no DNP3 command at address 3 with value $w in its event log (output was $c)"
ok "FUXA write rtu-1.lowergate.open=$w -> DNP3 analog output 3 command in the rtu-1 event log (output was $c)"
sleep 3; echo "info: 3 s later var_rtu-1_O3 = $(o3) (the RTU logic owns the gate and valve outputs; a write is overwritten within about 1 cycle)"
st=$(opc write rtu-2.uppergate.open 0); echo "$st" | grep -q Good || fail "opc write: $st"
opc ls | grep -c Good | grep -qx 20 || fail "opc ls: not 20 Good nodes"
ok "ferrofire opc ls (20 Good), write rtu-2.uppergate.open accepted (Good)"

# 3. the real waterway: pools never change, only the lock level moves (only while a valve is open, toward that pool),
# the boat moves, and one full transit happens (gates open in turn). Samples OPC and FUXA about every second.
python3 -I - "$PROJ" $FUXA 300 <<'PY' || fail "waterway physics check failed"
import json, subprocess, sys, time, urllib.parse, urllib.request
proj, fuxa, limit = sys.argv[1], sys.argv[2], float(sys.argv[3])
tags = {t["name"]: t["id"] for t in json.load(open(proj))["devices"]["d_opc"]["tags"].values()}
names = list(tags)
LOW, UP, RATE = 5.0, 15.0, 0.5
def sample():
    out = subprocess.run(["docker", "exec", "opc-local-gw", "ferrofire", "opc", "read", *names], capture_output=True, text=True, timeout=20).stdout
    o = {}
    for line in out.splitlines():
        nid, v, st = line.split("\t")
        o[nid.split(";s=", 1)[1]] = (float(v), st)
    url = fuxa + "/api/getTagValue?" + urllib.parse.urlencode({"ids": json.dumps(list(tags.values()))})
    byid = {r["id"]: float(r["value"]) for r in json.load(urllib.request.urlopen(url, timeout=5))}
    return o, {n: byid[i] for n, i in tags.items()}
zone = lambda x: 0 if x <= 100 else 1 if x <= 200 else 2
t0 = time.time(); n = 0; prev = None; pend = None; hist = []; seq = []; lock = []; opened = {}
while time.time() - t0 < limit:
    o, f = sample(); n += 1; t = time.time() - t0
    for src, vals in (("OPC", {k: v[0] for k, v in o.items()}), ("FUXA", f)):
        for k, v in vals.items():
            if k.endswith("lowerwater.height") and v != LOW: sys.exit(f"{src} {k} = {v}, not {LOW} (t={t:.0f}s)")
            if k.endswith("upperwater.height") and v != UP: sys.exit(f"{src} {k} = {v}, not {UP} (t={t:.0f}s)")
    bad = [k for k, v in o.items() if v[1] != "Good"]
    if bad: sys.exit(f"nodes not Good: {bad}")
    h = o["rtu-1.lock.height"][0]; lock.append(h)
    if not LOW - 0.01 <= h <= UP + 0.01: sys.exit(f"lock.height {h} outside the pools")
    # The gateway polls rtu-1 (level, lower valve) and rtu-2 (upper valve) on their own 1 s scans, so a sample can show the
    # level move before the valve that moves it (ferrofire-65bk). A move is judged with the valve flags of the 2 samples
    # before it, its own, and the one after it.
    hist = (hist + [(o["rtu-1.lowervalve.open"][0] == 1, o["rtu-2.uppervalve.open"][0] == 1)])[-4:]
    allowed = ({-1} if any(a for a, _ in hist) else set()) | ({1} if any(b for _, b in hist) else set())
    if pend and pend[0] not in allowed: sys.exit(pend[1] + f", next {hist[-1]}")
    pend = None
    if prev is not None and abs(h - prev) > 0.05:
        d = 1 if h > prev else -1
        if d not in allowed: pend = (d, f"lock.height moved {prev} -> {h} with valves {hist} (t={t:.0f}s): wrong direction or no valve open")
    prev = h
    for g in ("rtu-1.lowergate.open", "rtu-2.uppergate.open"):
        if o[g][0] == 1: opened.setdefault(g, t)
    z = zone(o["rtu-1.boat.location"][0])
    if not seq or seq[-1] != z: seq.append(z)
    done = any(seq[i:i + 3] in ([0, 1, 2], [2, 1, 0]) for i in range(len(seq))) and len(opened) == 2 and max(lock) - min(lock) >= 9
    if done: break
    time.sleep(1)
else:
    sys.exit(f"no full transit in {limit:.0f} s: zones {seq}, gates seen open {opened}, lock {min(lock)}..{max(lock)}")
print(f"ok: pools 5 and 15 in all {n} samples (OPC and FUXA, {t:.0f} s)")
print(f"ok: lock.height {min(lock)}..{max(lock)}, moved only with a valve open and toward that pool")
print(f"ok: boat zones {seq}; lower gate first seen open at {opened.get('rtu-1.lowergate.open')}, upper gate at {opened.get('rtu-2.uppergate.open')} (s)")
PY

# 4. stop rtu-1: its nodes go Bad (last value kept), rtu-2 stays Good; start it: values recover, nothing restarts.
# The comms badge: rtu-1.status 0 (LOST) while it is down, rtu-2.status stays 1, rtu-1.status 1 (OK) after the start.
# stop rtu-1 while the lock level moves (a valve is open), so rtu-2 has something to show during the outage
lockmoving() { local a b; a=$(fv rtu-2.lock.height); sleep 1; b=$(fv rtu-2.lock.height); ! near "$a" "$b" && awk -v h="$b" 'BEGIN{exit !(h>=6.5 && h<=13.5)}'; }
wait_for 150 lockmoving || fail "the lock level never moved in 150 s"
start_fuxa=$(docker inspect -f '{{.State.StartedAt}}' opc-local-fuxa); start_gw=$(docker inspect -f '{{.State.StartedAt}}' opc-local-gw)
docker stop -t 1 opc-local-rtu-1 >/dev/null
r0=$(for n in $(echo "$NODES" | grep "^rtu-2"); do echo "$n $(fv "$n")"; done)
bad() { [ "$(status rtu-1.lock.height)" = "BadCommunicationError" ]; }
wait_for 30 bad || fail "rtu-1 nodes never went BadCommunicationError (now: $(status rtu-1.lock.height))"
for n in $(echo "$NODES" | grep '^rtu-1'); do [ "$(status "$n")" = BadCommunicationError ] || fail "$n status $(status "$n")"; done
for n in $(echo "$NODES" | grep '^rtu-2'); do [ "$(status "$n")" = Good ] || fail "$n not Good: $(status "$n")"; done
[ "$(opc read rtu-1.status | cut -f2-)" = "$(printf '0\tGood')" ] || fail "OPC rtu-1.status is not 0 Good: $(opc read rtu-1.status)"
wait_for 15 '[ "$(fv rtu-1.status)" = 0 ]' || fail "FUXA rtu-1.status is $(fv rtu-1.status), not 0: the badge does not show LOST"
[ "$(fv rtu-2.status)" = 1 ] || fail "FUXA rtu-2.status is $(fv rtu-2.status), not 1"
ok "comms badge: rtu-1.status 0 (LOST) in OPC (Good) and FUXA, rtu-2.status 1 (OK)"
last=$(opc read rtu-1.lock.height | cut -f2)
case "$last" in 0|"") fail "last value of rtu-1.lock.height not kept ($last)";; esac
snap() { for n in $(echo "$NODES" | grep "^$1"); do echo "$n $(fv "$n")"; done; }
f1=$(fv rtu-1.lock.height); s1=$(snap rtu-1); r1=$(snap rtu-2); sleep 4; f2=$(fv rtu-1.lock.height); s2=$(snap rtu-1)
[ "$s1" = "$s2" ] || fail "FUXA rtu-1 values moved while the RTU was down: $s1 -> $s2"
[ "$(snap rtu-2)" != "$r0" ] || fail "FUXA rtu-2 values stopped moving"
near "$f2" "$last" || fail "FUXA kept $f2, OPC kept $last"
near "$(fv rtu-2.upperwater.height)" 15 && near "$(fv rtu-1.lowerwater.height)" 5 || fail "pool heights changed during the outage"
ok "rtu-1 down: OPC BadCommunicationError, last value $last kept; FUXA frozen at $f2; rtu-2 Good and moving; pools still 5 and 15"
# telegraf: no rtu-1 points while down (it logs an error per node), rtu-2 keeps flowing
sleep 7; n1=$(grep -c 'rtu=rtu-1' "$OUT"); n2=$(grep -c 'rtu=rtu-2' "$OUT"); sleep 11
[ "$(grep -c 'rtu=rtu-1' "$OUT")" = "$n1" ] || fail "telegraf still wrote rtu-1 points while the RTU was down"
[ "$(grep -c 'rtu=rtu-2' "$OUT")" -gt "$n2" ] || fail "telegraf stopped writing rtu-2"
docker logs --since 20s opc-local-telegraf 2>&1 | grep -q 'StatusBadCommunicationError' || fail "telegraf did not log StatusBadCommunicationError"
ok "telegraf: no rtu-1 points during the outage (error logged per node), rtu-2 continues"
docker start opc-local-rtu-1 >/dev/null
good() { [ "$(status rtu-1.lock.height)" = "Good" ]; }
wait_for 30 good || fail "rtu-1 nodes did not recover"
wait_for 15 '[ "$(fv rtu-1.status)" = 1 ]' || fail "FUXA rtu-1.status is $(fv rtu-1.status), not 1: the badge does not show OK"
g1=$(snap rtu-1)
wait_for 60 '[ "$(snap rtu-1)" != "$g1" ]' || fail "FUXA rtu-1 values do not move after recovery"
wait_for 20 '[ "$(grep -c rtu=rtu-1 "$OUT")" != "$n1" ]' || fail "telegraf did not resume rtu-1 points"
[ "$(docker inspect -f '{{.State.StartedAt}}' opc-local-fuxa)" = "$start_fuxa" ] && [ "$(docker inspect -f '{{.State.StartedAt}}' opc-local-gw)" = "$start_gw" ] || fail "FUXA or the gateway restarted"
ok "rtu-1 up: OPC Good, comms badge OK, FUXA moving again, telegraf resumed; FUXA and gateway not restarted"

# 5. a restarted RTU answers 0 with the DNP3 RESTART flag until its first provider update. The gateway must not take that 0
# as a value (ferrofire-z9mh.20). Hold the RTU in that state: start rtu-1 while the provider is stopped.
# Its status must stay down until real values come, or the old values show as Good (ferrofire-z9mh.24).
conns() { docker logs opc-local-gw 2>&1 | grep -c 'connection 1 (.*): connected'; }
docker stop -t 1 opc-local-rtu-1 opc-local-provider >/dev/null
c0=$(conns)
docker start opc-local-rtu-1 >/dev/null
wait_for 30 '[ "$(conns)" -gt "$c0" ]' || { docker start opc-local-provider >/dev/null; fail "the gateway did not reconnect to rtu-1 while the provider was stopped"; }
sleep 5  # five 1 s scans, each answered with every point RESTART
st=$(status rtu-1.lock.height)
v=$(opc read rtu-1.lowerwater.height | cut -f2)
docker start opc-local-provider >/dev/null
[ "$st" != "Good" ] || fail "restarted rtu-1 without provider data: the gateway says Good for old values"
near "$v" 5 || fail "restarted rtu-1 without provider data: the gateway shows lowerwater.height $v (a power-up 0 taken as a value)"
wait_for 30 good || fail "rtu-1 not Good after the provider came back"
wait_for 30 'near "$(fv rtu-1.lowerwater.height)" 5' || fail "FUXA lost the lower pool after the provider came back"
ok "restarted RTU with no provider data yet: gateway reconnected, kept the last value (lower pool $v) with status $st, Good once real values came"

# 6. a FUXA write before the first Good read reaches the RTU (ferrofire-z9mh.29). With tag type "number", FUXA takes the data
# type of a write from the last value it read; a node that never had a value gives none, FUXA sends a write with no value and
# the gateway answers BadTypeMismatch. Hold rtu-1 with no Good read: the provider stops and rtu-1 restarts (it answers RESTART,
# step 5), then the gateway restarts while FUXA runs. FUXA clears its values (null) when the connection drops; rtu-1.status 0
# after that means FUXA is subscribed to the new gateway. var_rtu-1_O3 comes back through the provider, which is stopped, so
# the proof is the DNP3 command line in the RTU's event log. The new gateway's write tag starts at 0, so a write of 1 goes down.
docker stop -t 1 opc-local-rtu-1 opc-local-provider >/dev/null
docker start opc-local-rtu-1 >/dev/null
docker restart -t 1 opc-local-gw >/dev/null
wait_for 30 '[ "$(fv rtu-1.status)" = null ]' || fail "FUXA did not see the gateway restart (rtu-1.status $(fv rtu-1.status))"
wait_for 60 '[ "$(fv rtu-1.status)" = 0 ]' || fail "FUXA did not connect to the restarted gateway (rtu-1.status $(fv rtu-1.status))"
st=$(status rtu-1.lowergate.open); f=$(fv rtu-1.lowergate.open); n0=$(cmds 1)
[ "$st" = BadWaitingForInitialData ] && [ "$f" = null ] || fail "rtu-1.lowergate.open had a read before the write: OPC $st, FUXA $f"
fset rtu-1.lowergate.open 1
wait_for 10 '[ "$(cmds 1)" -gt "$n0" ]' || fail "a FUXA write before the first Good read did not reach the RTU: no DNP3 command at address 3 in its event log (OPC $st, FUXA $f)"
docker start opc-local-provider >/dev/null
wait_for 30 good || fail "rtu-1 not Good after the provider came back"
ok "FUXA write rtu-1.lowergate.open=1 before the first Good read (OPC $st, FUXA $f) -> DNP3 command at address 3 in the rtu-1 event log"

# 7. telegraf output: every field is a float (line protocol: no integer 'i' suffix, no string value apart from Quality)
python3 -I - "$OUT" <<'PY' || fail "telegraf output has a non-float field"
import re, sys
ids = set(); rows = 0
for line in open(sys.argv[1]):
    m = re.search(r'rtu=(\S+) (?:Quality="[^"]*",)?([a-z]+\.[a-z]+)=([^,\s]+)(?:,Quality="[^"]*")? \d+$', line.rstrip())
    if not m or not re.fullmatch(r'-?\d+(\.\d+)?([eE][-+]?\d+)?', m.group(3)):
        sys.exit(f"bad line: {line!r}")
    ids.add(m.group(1) + "." + m.group(2)); rows += 1
assert len(ids) == 18, f"{len(ids)} distinct fields: {sorted(ids)}"
print(f"ok: telegraf: {rows} points, 18 distinct float fields")
PY

# 8. FUXA shows the gateway value when the lock level or the boat stands still (ferrofire-z9mh.30). A change that comes sooner
# than the sampling time after the last one is held. ferrofire before the fix for ferrofire-z9mh.28 lost a held change when
# no new change came, and FUXA kept the old value for up to 51 s. The RTUs give a new value every 1 s, so at the normal
# sampling time of 1000 ms a change is held only by chance (17 stops in a row showed no fault with the old binary). At
# 3000 ms the old binary was wrong at 9 stops of 9.
slow=$(jq .devices.d_opc.polling "$PROJ")
sampling 3000 || fail "FUXA did not load the project with a sampling time of 3000 ms"
sleep 5  # the first values after the reload
python3 -I "$HERE/stale.py" "$PROJ" $FUXA || fail "FUXA kept an old value while the gateway value stood still"
echo "ALL CHECKS PASSED"
