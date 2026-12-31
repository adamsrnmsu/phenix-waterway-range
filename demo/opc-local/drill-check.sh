#!/bin/bash
# Scripted proof of drill.sh against a running ./up.sh. Exit non-zero on the first failed check. All runs are live.
# Usage: ./drill-check.sh [blind runs, default 20] [clean runs, default 5]   (about 50 minutes with the defaults)
set -u
. "$(dirname "$0")/lib.sh"
RUNS=${1:-20}; CLEAN=${2:-5}
CAUSES="network rtu gateway hmi"
ALL="opc-local-provider opc-local-rtu-1 opc-local-rtu-2 opc-local-gw opc-local-fuxa opc-local-telegraf"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
drill() { "$HERE/drill.sh" "$@"; }
within() { awk -v a="$1" -v b="$2" -v d="$3" 'BEGIN{exit !(a!="" && a-b<=d && b-a<=d)}'; }
# rtu-$1 reaches the provider and gets its multicast
hears() { docker exec "opc-local-rtu-$1" ferrofire doctor --server tcp://172.16.1.2:5555 --listen "udp://172.16.1.10$1;239.0.0.1:40000" >/dev/null 2>&1; }
# everything a drill may change: the files, the project that FUXA runs, the containers and their addresses, the RTU inputs
state() {
  (cd "$HERE/run" && find . -type f -exec shasum {} + | sort)
  curl -fs -m 5 $FUXA/api/project | shasum
  docker inspect -f '{{.Name}} {{.State.Status}}{{range $n, $e := .NetworkSettings.Networks}} {{$n}}={{$e.IPAddress}}{{end}}' $ALL
  local n; for n in 1 2; do if hears $n; then echo "rtu-$n hears the provider"; else echo "rtu-$n is deaf"; fi; done
}
coach_step() { curl -fs -m 5 -G --data-urlencode 'ids=["coach_step"]' $FUXA/api/getTagValue | jq -r '.[0].value'; }
started() { docker inspect -f '{{.Name}} {{.State.StartedAt}}' $ALL; }
undo() {
  drill undo >/dev/null || fail "$1: undo failed"
  [ "$(drill status)" = clean ] || fail "$1: status after undo is $(drill status)"
  local s; s=$(state); [ "$s" = "$before" ] || fail "$1: undo did not restore the start state: $(diff <(echo "$before") <(echo "$s"))"
}
# Name the layer from the levels alone, with the method of the README: the first layer that differs from the model. The sealed
# file is not read. The real level must stand at 15 m until the last read: at 5 m no layer differs, and while it moves the lag
# between two reads looks like a fault.
diagnose() {
  local m r g h
  while :; do
    wait_for 150 'near "$(model lock.height)" 15' || fail "the chamber never filled"
    sleep 4
    m=$(model lock.height); r=$(rtu 10.1.1.101 var_rtu-1_I1); g=$(opc read rtu-1.lock.height | cut -f2); h=$(fv rtu-1.lock.height)
    ! near "$(model lock.height)" 15 || break
  done
  if ! near "$m" "$r"; then if hears 1; then echo rtu; else echo network; fi
  elif ! near "$r" "$g"; then echo gateway
  elif ! near "$g" "$h"; then echo hmi
  else echo none; fi
}

[ "$(drill status)" = clean ] || fail "a drill is active: run ./drill.sh undo first"
wait_for 30 '[ "$(fv rtu-1.status)$(fv rtu-2.status)" = 11 ]' || fail "the range is not up"
before=$(state)
! echo "$before" | grep -q deaf || fail "an RTU does not hear the provider before the first drill"

# 1. what a player may type wrong, and the commands that need a drill
drill undo | grep -q "nothing to undo" || fail "undo with no drill"
drill answer hmi hold-gates 2>/dev/null; [ $? = 2 ] || fail "answer with no drill must exit 2"
drill start valve 2>/dev/null; [ $? = 2 ] || fail "start with an unknown cause must exit 2"
[ "$(drill status)" = clean ] && [ "$(state)" = "$before" ] || fail "a refused command changed something"
ok "refused commands change nothing"

# 2. every cause shows the same symptom, gives no sign of itself, and is graded; undo restores the start state
said=
for c in $CAUSES; do
  s0=$(started); t=$SECONDS
  # start goes on with the coach, which moves over the page while this looks at the values
  drill start "$c" > "$HERE/out/start.txt" 2>&1 & p=$!
  wait_for 90 '[ -f "$HERE/run/drill/started" ] || ! kill -0 $p 2>/dev/null'
  [ "$(drill status)" = active ] && kill -0 $p || fail "$c: start failed: $(cat "$HERE/out/start.txt")"
  took=$((SECONDS - t))
  restarted=$(diff <(echo "$s0") <(started) | sed -n 's/^> .*opc-local-\([a-z0-9-]*\) .*/\1/p' | tr '\n' ' ')
  [ "$restarted" = "provider rtu-1 rtu-2 gw " ] || fail "$c: restarted: $restarted"
  drill start "$c" 2>/dev/null; [ $? = 2 ] || fail "$c: a second start must exit 2"
  max=0; n=0; steps=; t=$SECONDS
  while [ $((SECONDS - t)) -lt 60 ]; do
    h=$(fv rtu-1.lock.height); m=$(model lock.height); n=$((n + 1))
    within "$h" 5 0.02 || fail "$c: the page shows $h after $((SECONDS - t)) s, the model has $m"
    b=$(fv rtu-1.status)$(fv rtu-2.status); [ "$b" = 11 ] || fail "$c: the comms badges are $b, not 11, after $((SECONDS - t)) s"
    max=$(awk -v a="$max" -v b="$m" 'BEGIN{print (b>a)?b:a}')
    k=$(coach_step); case "$steps" in *"$k ") ;; *) steps="$steps$k " ;; esac
    sleep 0.5
  done
  within "$max" 15 1 || fail "$c: the model level reached only $max m"
  wait $p || fail "$c: start failed: $(cat "$HERE/out/start.txt")"
  out=$(cat "$HERE/out/start.txt"); [ -n "$said" ] || said=$out
  [ "$out" = "$said" ] || fail "$c: start prints something else than for the first cause: $out"
  [ "${steps#1 }" = "2 3 4 5 " ] || fail "$c: the coach on the page showed the steps $steps"
  read=$(drill read); echo "$read" | grep -q '^  water *15.00 m$' && echo "$read" | grep -q '^  page *5.00 m$' || fail "$c: read says $read"
  look=$(drill look); echo "$look" | grep -q '^rtu-1.lock.height *5$' || fail "$c: look does not show 5: $look"
  for w in $CAUSES none; do
    [ "$w" = "$c" ] || ! drill answer "$w" hold-gates >/dev/null || fail "$c: the answer $w was graded right"
  done
  ! drill answer "$c" open-gate >/dev/null || fail "$c: open-gate was graded right"
  a=$(drill answer "$c" hold-gates) || fail "$c: the right answer was graded wrong: $a"
  [ "$(coach_step)" = 0 ] || fail "$c: the coach is still on the page after the answer"
  # a player may restart the broken part: the fault must stay, or the grader names a fault that is gone
  case $c in gateway) k=gw ;; hmi) k=fuxa ;; *) k=rtu-1 ;; esac
  docker restart -t 1 opc-local-$k >/dev/null; sleep 20
  d=$(diagnose); h=$(fv rtu-1.lock.height)
  [ "$d" = "$c" ] && within "$h" 5 0.02 || fail "$c: after a restart of $k the levels name $d and the page shows $h"
  undo "$c"
  ok "$c: start took $took s; 60 s, $n samples: page at 5.00 m, both badges OK, model up to $max m; coached; graded; still there after a restart of $k; undone"
done

# 3. undo after a crash: start is killed at different moments, and once with the links of both RTUs down
for t in 1 3 8 20; do
  "$HERE/drill.sh" start network >/dev/null 2>&1 & p=$!
  sleep $t; kill -9 $p; wait $p 2>/dev/null
  [ "$(drill status)" = active ] || fail "start killed after $t s: status is $(drill status)"
  drill answer network hold-gates >/dev/null 2>&1; [ $? = 2 ] || fail "start killed after $t s: answer must exit 2"
  drill read >/dev/null 2>&1; [ $? = 2 ] || fail "start killed after $t s: read must exit 2"
  undo "start killed after $t s"
done
drill start network --no-coach >/dev/null || fail "start failed"
docker run --rm --net container:opc-local-rtu-2 --cap-add NET_ADMIN alpine sh -c 'for i in /sys/class/net/eth*; do ip link set "${i##*/}" down; done'
if hears 2; then fail "the link of rtu-2 is still up"; fi
undo "both links down"
ok "undo after start was killed at 1, 3, 8 and 20 s, and with the links of both RTUs down"

# 4. blind runs: drill.sh picks, this script names the layer from the levels, and the grader must agree
seen=
for i in $(seq 1 "$RUNS"); do
  drill start --no-coach >/dev/null || fail "blind run $i: start failed"
  d=$(diagnose); a=$(drill answer "$d" hold-gates) || fail "blind run $i: named $d, the grader says: $a"
  seen="$seen$d "; undo "blind run $i"
done
ok "$RUNS of $RUNS blind runs named right: $(echo "$seen" | tr ' ' '\n' | sed '/^$/d' | sort | uniq -c | tr -s ' \n' ' ')"
[ "$RUNS" -lt 20 ] || [ "$(echo "$seen" | tr ' ' '\n' | sed '/^$/d' | sort -u | wc -l)" -ge 2 ] || fail "start always picks the same cause"

# 5. clean runs: no fault, the page follows the model, and the answer is none
for i in $(seq 1 "$CLEAN"); do
  out=$(drill start none --no-coach) || fail "clean run $i: start failed"
  case "$said" in "$out"*) ;; *) false ;; esac || fail "clean run $i: start prints something else than with a fault: $out"
  d=$(diagnose); [ "$d" = none ] || fail "clean run $i: named $d"
  within "$(fv rtu-1.lock.height)" 15 0.02 || fail "clean run $i: the page shows $(fv rtu-1.lock.height), not 15"
  a=$(drill answer none hold-gates) || fail "clean run $i: the grader says: $a"
  ! drill answer none open-gate >/dev/null || fail "clean run $i: open-gate with the chamber at 15 m was graded right"
  if [ "$i" = 1 ]; then # with no fault and the chamber down at the lower pool, the gate may open
    wait_for 150 'near "$(model lock.height)" 5' || fail "the chamber never drained"
    drill answer none open-gate >/dev/null || fail "clean run: open-gate with the chamber at 5 m was graded wrong"
  fi
  undo "clean run $i"
done
ok "$CLEAN of $CLEAN clean runs named none"

# 6. the demo is still whole
"$HERE/check.sh" || fail "check.sh fails after the drills"
echo "ALL DRILL CHECKS PASSED"
