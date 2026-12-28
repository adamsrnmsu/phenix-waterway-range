#!/bin/bash
# Scripted proof of the decoy against a running DECOY=1 ./up.sh. Exit non-zero on the first failed check.
# Usage: ./decoy-check.sh [quiet seconds, default 300] [exercise runs, default 10]   (about 9 minutes with the defaults)
set -u
. "$(dirname "$0")/lib.sh"
SECS=${1:-300}; RUNS=${2:-10}
W=$HERE/run/decoy-watch.log
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
lines() { local n; n=$(grep -c "$1" "$W"); echo "${n:-0}"; }
watching() { [ "$(docker inspect -f '{{.State.Running}}' opc-local-decoy-watch 2>/dev/null)" = true ]; }
# a host at address $1 on the demo network runs the Python code on stdin
host() { docker run -i --rm --network opc-local --ip "$1" python:3.12-slim python3 -I -; }
trap 'docker rm -f opc-local-decoy-watch >/dev/null 2>&1; docker start opc-local-rtu-3 >/dev/null 2>&1' EXIT

[ -n "$(docker ps -q -f name=opc-local-rtu-3)" ] || fail "no decoy: start the range with DECOY=1 ./up.sh"
docker rm -f opc-local-decoy-watch >/dev/null 2>&1
docker restart -t 1 opc-local-rtu-3 >/dev/null   # it forgets the writes that it got before

# 1. the gateway polls rtu-3 like the others; FUXA and Telegraf do not know it
want=$(jq '.points | length + 1' "$HERE/fd/rtu-3.json")
wait_for 30 '[ "$(opc ls | grep "=rtu-3\." | grep -c Good)" = "$want" ]' || fail "not all $want nodes of rtu-3 are Good"
curl -fs -m 5 $FUXA/api/project | grep -q rtu-1 || fail "no FUXA project"
! curl -fs -m 5 $FUXA/api/project | grep -q rtu-3 || fail "the FUXA project names rtu-3"
! grep -q rtu-3 "$HERE/run/telegraf.conf" "$HERE/out/metrics.influx" || fail "Telegraf reads rtu-3"
ok "rtu-3: $want Good nodes in the gateway, none in FUXA or Telegraf"

# 2. normal running: the decoy lock works by itself between 4 m and 11 m, and the watch prints nothing
"$HERE/decoy-watch.sh" > "$W" 2>&1 &
wait_for 60 '[ "$(lines "watching rtu-3")" = 1 ]' || fail "the watch did not start: $(tail -5 "$W")"
python3 -I - "$SECS" <<'PY' || fail "the decoy lock does not work as it must"
import subprocess, sys, time
end, real, decoy, gap, opened, n = time.time() + float(sys.argv[1]), [], [], 0, set(), 0
while time.time() < end:
    v = {}
    for line in subprocess.run(["docker", "exec", "opc-local-gw", "ferrofire", "opc", "ls"], capture_output=True, text=True, timeout=20).stdout.splitlines():
        node, value, status = line.split("\t")
        if status != "Good": sys.exit(f"{node} is {status}")
        v[node.split("=")[-1]] = float(value)
    pools = [v[k] for k in ("rtu-1.lowerwater.height", "rtu-2.upperwater.height", "rtu-3.lowerwater.height", "rtu-3.upperwater.height")]
    if pools != [5, 15, 4, 11]: sys.exit(f"the pools are {pools}")
    real.append(v["rtu-1.lock.height"]); decoy.append(v["rtu-3.lock.height"]); n += 1
    gap = max(gap, abs(real[-1] - decoy[-1]))
    opened |= {k for k in v if k.startswith("rtu-3.") and k.endswith(".open") and v[k] == 1}
    time.sleep(1)
if (min(decoy), max(decoy)) != (4, 11): sys.exit(f"the decoy level went from {min(decoy)} to {max(decoy)}, not from 4 to 11")
if (min(real), max(real)) != (5, 15): sys.exit(f"the real level went from {min(real)} to {max(real)}, not from 5 to 15")
if len(opened) != 4: sys.exit(f"only these opened: {sorted(opened)}")
print(f"ok: {n} samples: decoy lock 4 m to 11 m, both gates and valves opened; real lock 5 m to 15 m; up to {gap:.1f} m apart")
PY
watching || fail "the watch stopped: $(tail -5 "$W")"
[ "$(wc -l < "$W")" -eq 1 ] || fail "lines in normal running: $(tail -5 "$W")"
ok "$SECS s of normal running: 0 alerts, 0 writes"

# 3. every kind of contact gives an alert with the source address, from both networks. Other traffic gives none.
host 10.1.1.250 <<'PY'
import socket
def tcp(h, p):
    s = socket.socket(); s.settimeout(1); s.connect_ex((h, p)); s.close()
tcp("10.1.1.101", 502); tcp("10.1.1.102", 502)
PY
sleep 2; [ "$(lines ALERT)" = 0 ] || fail "an alert for contact with the other RTUs: $(tail -5 "$W")"
host 10.1.1.251 <<'PY'
import socket, struct
s = socket.socket(); s.settimeout(1); s.connect_ex(("10.1.1.103", 22))
socket.socket(socket.AF_INET, socket.SOCK_DGRAM).sendto(b"", ("10.1.1.103", 161))
socket.socket(socket.AF_INET, socket.SOCK_RAW, 1).sendto(struct.pack(">BBHHH", 8, 0, 0xf7fe, 1, 0), ("10.1.1.103", 0))
# a TCP packet that ends after the IP header: it must not stop the watch
head = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 20, 0, 0, 64, 6, 0, socket.inet_aton("10.1.1.251"), socket.inet_aton("10.1.1.103"))
socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW).sendto(head, ("10.1.1.103", 0))
PY
docker exec opc-local-rtu-1 bash -c ': < /dev/tcp/172.16.1.103/22' 2>/dev/null
for a in "10.1.1.251: arp request" "10.1.1.251: tcp port 22" "10.1.1.251: udp port 161" "10.1.1.251: icmp" "10.1.1.251: tcp port 0" "172.16.1.101: tcp port 22"; do
  wait_for 5 '[ "$(lines "ALERT contact with rtu-3 from $a\$")" = 1 ]' || fail "no alert or more than one for '$a': $(tail -5 "$W")"
done
n=$(lines ALERT); opc write rtu-3.uppergate.open 0 | grep -q Good || fail "opc write to rtu-3"
wait_for 5 '[ "$(lines "WRITE to rtu-3: var_rtu-3_O14 = 0.0 (via dnp3)")" = 1 ]' || fail "a write through the gateway does not show: $(tail -5 "$W")"
[ "$(lines ALERT)" = "$n" ] || fail "an alert for the gateway"
watching || fail "the watch stopped: $(tail -5 "$W")"
ok "arp, tcp, udp, icmp, a cut-off packet and the provider network: an alert each, with the source; the gateway: only its write"

# 4. the exercise: a host reads all of 10.1.1.0/24 over Modbus and writes 0 to the lower valve of the decoy. Then it writes to a
# real RTU: the lower gate register of rtu-1, with the value that is there, so the write moves nothing.
least=
for i in $(seq 1 "$RUNS"); do
  ip=10.1.1.$((200 + i)); w=$(lines "WRITE to rtu-3: var_rtu-3_O40001 = 0.0 (via modbus)")
  t=$(host $ip <<'PY'
import socket, struct, time
from concurrent.futures import ThreadPoolExecutor
def ask(h, *pdu):
    with socket.create_connection((h, 502), 0.5) as s:
        s.sendall(struct.pack(">HHHBBHH", 1, 0, 6, 1, *pdu)); return s.recv(300)[7:]
def read(h):
    try: ask(h, 4, 30000, 2); return h
    except OSError: return None
with ThreadPoolExecutor(64) as pool: found = [h for h in pool.map(read, [f"10.1.1.{n}" for n in range(1, 255)]) if h]
assert found == ["10.1.1.101", "10.1.1.102", "10.1.1.103"], found
assert ask("10.1.1.103", 6, 40001, 0)[0] == 6
gate = struct.unpack(">H", ask("10.1.1.101", 3, 40000, 1)[2:])[0]
t = time.time()
assert ask("10.1.1.101", 6, 40000, gate)[0] == 6
print(t)
PY
  ) || fail "run $i: the exercise did not end"
  wait_for 5 '[ "$(lines "WRITE to rtu-3: var_rtu-3_O40001 = 0.0 (via modbus)")" = $((w + 1)) ]' || fail "run $i: the write to the decoy does not show: $(tail -5 "$W")"
  a=$(grep -m1 "ALERT contact with rtu-3 from $ip:" "$W" | cut -d' ' -f1); [ -n "$a" ] || fail "run $i: no alert for $ip: $(tail -5 "$W")"
  d=$(python3 -I -c 'import sys, datetime as d; print(round(float(sys.argv[1]) - d.datetime.fromisoformat(sys.argv[2].replace("Z", "+00:00")).timestamp(), 2))' "$t" "$a")
  awk -v d="$d" 'BEGIN{exit !(d>0)}' || fail "run $i: the alert came $d s before the write to rtu-1"
  least=$(printf '%s\n' $least "$d" | sort -n | head -1)
done
ok "$RUNS of $RUNS exercise runs: alert with the source address before the write to rtu-1 (at least $least s), and the write to the decoy shows"

# 5. the real lock does not feel it: a host writes 0 to both valves of the decoy five times a second. The decoy never fills or drains.
# The real lock fills and drains, in the 20 s that 10 m at 0.5 m/s takes, and its level never stops between the pools.
host 10.1.1.252 <<'PY' &
import socket, struct, time
end, s = time.time() + 180, socket.create_connection(("10.1.1.103", 502), 2)
while time.time() < end:
    for valve in (40001, 40003): s.sendall(struct.pack(">HHHBBHH", 1, 0, 6, 1, 6, valve, 0)); s.recv(300)
    time.sleep(0.2)
PY
writer=$!
wait_for 20 'grep -q "from 10.1.1.252: tcp" "$W"' || fail "no alert for 10.1.1.252: $(tail -5 "$W")"
docker exec opc-local-rtu-3 ferrofire probe --server tcp://172.16.1.3:5555 record --listen "udp://172.16.1.103;239.0.0.2:40000" --out /tmp/decoy.csv --duration 170 >/dev/null 2>&1 &
docker exec opc-local-rtu-2 ferrofire probe --server tcp://172.16.1.2:5555 record --out /tmp/real.csv --duration 170 >/dev/null 2>&1 || fail "no record of the real model"
sleep 1
python3 -I - <<'PY' || fail "the real lock level is not what it must be"
import csv, subprocess, sys
def levels(rtu, name):
    text = subprocess.run(["docker", "exec", rtu, "cat", f"/tmp/{name}.csv"], capture_output=True, text=True, check=True).stdout
    return [(float(r["t"]), float(r["lock.height"])) for r in csv.DictReader(text.splitlines())]
def moves(rows, low, high):
    """(pool it went to, seconds) of each move of the level from one pool to the other"""
    out, last = [], None
    for t, h in rows:
        if h in (low, high):
            if last and last[1] != h: out.append((h, round(t - last[0], 1)))
            last = t, h
    return out
rows = levels("opc-local-rtu-2", "real")
real, decoy = moves(rows, 5, 15), moves(levels("opc-local-rtu-3", "decoy"), 4, 11)
stops = [t for (t, a), (_, b) in zip(rows, rows[10:]) if 5 < a < 15 and 5 < b < 15 and abs(b - a) < 0.4]  # a row every 0.1 s
if stops: sys.exit(f"the real level stopped between the pools at {stops[0]} s of the record")
if {to for to, _ in real} != {5, 15} or not all(19.7 <= s <= 20.5 for _, s in real): sys.exit(f"moves of the real lock (to, seconds): {real}")
if decoy: sys.exit(f"the writes do not hold the decoy lock: moves (to, seconds) {decoy}")
print(f"ok: under writes to both decoy valves the decoy lock is held, and the real lock moves (to m, in s): {real}, 20 s expected")
PY
wait $writer || fail "the writer did not end"
from=$(sed -n 's/.*ALERT contact with rtu-3 from \([0-9.]*\):.*/\1/p' "$W" | sort -u | tr '\n' ' ')
all=$({ seq -f '10.1.1.%.0f' 201 $((200 + RUNS)); echo 10.1.1.251; echo 10.1.1.252; echo 172.16.1.101; } | sort -u | tr '\n' ' ')
[ "$from" = "$all" ] || fail "alerts for $from, not for $all"
ok "alerts for the hosts of this check only"

# 6. a watch that sees nothing must not look like a quiet network: it ends when rtu-3 stops
watching || fail "the watch stopped: $(tail -5 "$W")"
docker stop -t 1 opc-local-rtu-3 >/dev/null
wait_for 10 '! watching' && grep -q "the watch ends" "$W" || fail "the watch goes on without rtu-3: $(tail -5 "$W")"
docker start opc-local-rtu-3 >/dev/null
wait_for 30 '[ "$(opc ls | grep "=rtu-3\." | grep -c Good)" = "$want" ]' || fail "rtu-3 does not come back"
ok "the watch ends with an error when rtu-3 stops"
echo "ALL DECOY CHECKS PASSED"
