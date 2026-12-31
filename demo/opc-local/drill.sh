#!/bin/bash
# A drill on a running ./up.sh. The chamber level on the FUXA page stays at 5.00 m while the real level rises to 15 m.
# The player names the layer at fault and the safe action. What it teaches: a screen shows what the last layer says, not what
# the water does, so check the level at each step from the water to the page before you move a gate.
#   ./drill.sh start [CAUSE] [--allow-none] [--no-coach]
#                                             CAUSE: network, rtu, gateway, hmi or none. Without it the drill picks one,
#                                             and picks none only with --allow-none. Then the coach runs.
#   ./drill.sh coach                          again: where to look on the FUXA page, and for how long
#   ./drill.sh look                           the values that the FUXA page shows now, and nothing more
#   ./drill.sh read                           the chamber level at each step: water, rtu-1, gateway, page. Waits for 15 m.
#   ./drill.sh link                           does rtu-1 hear the plant?
#   ./drill.sh answer CAUSE hold-gates|open-gate
#   ./drill.sh undo                           back to the state before start, also after a crash
#   ./drill.sh status                         clean or active
# Exit code: 0 ok (answer: both right), 1 a wrong answer or a failure, 2 a command that cannot be used now.
set -eu
. "$(dirname "$0")/lib.sh"
D=$HERE/run/drill   # there while a drill is active: the saved files, the sealed cause, the start time
CAUSES=(network rtu gateway hmi)
die() { echo "$1" >&2; exit "${2:-1}"; }
usage() { sed -n '2,16s/^# \{0,1\}//p' "$0" >&2; exit 2; }
is_cause() { case $1 in network|rtu|gateway|hmi|none) ;; *) return 1 ;; esac; }
# the saved file $1 through the rest of the arguments, a filter; a sed that changes nothing is a broken drill
edited() {
  local f=$D/$1; shift
  "$@" < "$f"
  [ "$1" = cat ] || ! "$@" < "$f" | cmp -s - "$f" || die "the fault does not fit $f"
}

# the coach on the FUXA page: show step $1 (0: nothing) and "$2" as the time left
tell() {
  jq -n --argjson s "$1" --arg l "${2:-}" '{tags: [{id: "coach_step", value: $s}, {id: "coach_left", value: $l}]}' |
    curl -fs -m 5 -o /dev/null -X POST -H 'Content-Type: application/json' --data-binary @- $FUXA/api/setTagValue
}

# Restart the plant, the RTUs, the gateway and the FUXA runtime with the saved files and one fault in them (none: no fault).
# Every cause takes the same steps, so a restart, a file date or a log gap does not tell which one it is.
# $2 is a filter for the FUXA project after that: the coach goes in for a drill and not for undo.
load() {
  local rtu=(cat) gw=(cat) hmi=(cat)
  case $1 in
    rtu) rtu=(sed '/<id>rtu-1_I1</,/<name>/s/lock\.height/lowerwater.height/') ;;
    # The chamber level comes over Modbus, from register 30000 (lower pool) and not 30001. Not DNP3 index 0: the gateway gives an
    # index to one node only, so the level would read 0. The scale makes the 16-bit register give 5 and not 4.99.
    gateway) gw=(jq '.rtus[0].points |= map(select(.node != "rtu-1.lock.height")) | .rtus += [{name: "rtu-1-level",
      host: "10.1.1.101", protocol: "modbus", port: 502, scale: [0, 1002],
      points: [{node: "rtu-1.lock.height", read: {type: "input-register", address: 30000}, write: null}]}]') ;;
    # ns=02 is the same node as ns=2. FUXA gives a node id text to one tag only, so with ns=2 the level would have no value.
    hmi) hmi=(sed 's/ns=2;s=rtu-1\.lock\.height/ns=02;s=rtu-1.lowerwater.height/') ;;
  esac
  docker stop -t 1 opc-local-provider opc-local-gw opc-local-rtu-1 opc-local-rtu-2 >/dev/null
  # the network fault takes rtu-1 off the provider network: put it back, with the address of up.sh
  docker inspect -f '{{json .NetworkSettings.Networks}}' opc-local-rtu-1 | grep -q '"opc-local-prov"' ||
    docker network connect --ip 172.16.1.101 opc-local-prov opc-local-rtu-1
  edited rtu-1.xml "${rtu[@]}" > "$HERE/run/fd/rtu-1.xml"
  edited opc_gateway.json "${gw[@]}" > "$HERE/run/opc_gateway.json"
  edited fuxa_project.json "${hmi[@]}" > "$D/faulty.json"
  "${@:2}" < "$D/faulty.json" > "$D/live.json"
  docker start opc-local-rtu-1 opc-local-rtu-2 opc-local-gw opc-local-fuxa opc-local-telegraf >/dev/null
  wait_for 60 'curl -fs -m 3 -o /dev/null $FUXA/api/project' || die "FUXA does not answer"
  # the POST restarts the FUXA runtime, so curl may get an empty reply: judge by reading the project back
  curl -s -m 60 -X POST -H 'Content-Type: application/json' --data-binary @"$D/live.json" $FUXA/api/project >/dev/null || true
  # as values and not as text: FUXA writes 1e-7 where jq writes 1E-7
  wait_for 60 'cmp -s <(curl -fs -m 3 $FUXA/api/project | jq -S .) <(jq -S . "$D/live.json")' || die "FUXA did not take the project"
  wait_for 60 '[ "$(fv rtu-1.status)" = 0 ]' || die "FUXA did not connect to the gateway"
  # last: the boat starts at 0 m with the chamber at 5 m, and is at the lower gate after 20 s
  docker start opc-local-provider >/dev/null
  wait_for 30 '[ "$(fv rtu-1.status)$(fv rtu-2.status)" = 11 ]' || die "the RTUs do not come back"
}

# link up|down: the provider side of rtu-2, for a short time. The gateway side stays up. Not for the network fault: a restart of
# the RTU puts the link up again.
link() {
  docker run --rm --net container:opc-local-rtu-2 --cap-add NET_ADMIN alpine sh -c \
    'ip link set "$(ip -o addr | awk "/ 172\.16\.1\.102\//{print \$2}")" '"$1"
}

# Wait until the boat is in the chamber, the lower gate is shut and the level is still 5.00 m: the last moment before the
# chamber fills, and the values that rtu-1 keeps when it is cut off. rtu-2 fills the chamber as soon as it sees the boat,
# often before rtu-1 shuts the gate, so rtu-2 sees no boat for the 3 s that takes. A pause of rtu-2 is no good: the gateway
# calls an RTU lost after 1 s, and the badge shows it. Leaves the link of rtu-2 down.
at_the_gate() {
  local x
  for _ in $(seq 1 600); do
    x=$(model boat.location)
    if awk -v x="$x" -v d="$(model boat.direction)" 'BEGIN{exit !(d==1 && x>=90 && x<97)}'; then
      link down
      for _ in $(seq 1 30); do
        if near "$(model lowergate.open)" 0 && near "$(model lock.height)" 5; then return 0; fi
        sleep 0.1
      done
      link up
    fi
    sleep 0.1
  done
  return 1
}

start() {
  local cause='' allow='' coach=1 c
  for c in "$@"; do
    if [ "$c" = --allow-none ]; then allow=1; elif [ "$c" = --no-coach ]; then coach=; elif [ -z "$cause" ] && is_cause "$c"; then cause=$c; else usage; fi
  done
  [ ! -d "$D" ] || die "a drill is active: run ./drill.sh undo first" 2
  [ -z "$allow" ] || CAUSES+=(none)
  [ -n "$cause" ] || cause=${CAUSES[RANDOM % ${#CAUSES[@]}]}
  [ -f "$HERE/run/fd/rtu-1.xml" ] && curl -fs -m 5 -o /dev/null $FUXA/api/project || die "the range is not up: run ./up.sh" 2
  # save first, in one step (mv): from here on status says active and undo has all it needs
  rm -rf "$D.new"; mkdir "$D.new"
  cp "$HERE/run/fd/rtu-1.xml" "$HERE/run/opc_gateway.json" "$D.new/"
  curl -fs -m 5 $FUXA/api/project > "$D.new/fuxa_project.json"
  echo "$cause" | base64 > "$D.new/DO-NOT-OPEN"
  mv "$D.new" "$D"
  echo "The drill gets ready, about 25 seconds."
  load "$cause" jq -cj -L "$HERE" 'include "coach"; coach'
  tell 1 "about 20 s"
  echo "The page is ready. Open $FUXA/ now, or reload it, and watch it for about 1 minute. A green box shows where to look."
  show 1 20
  at_the_gate || die "the right moment did not come: run ./drill.sh undo"
  # Docker keeps this over a restart of rtu-1, so the fault stays until undo
  [ "$cause" != network ] || docker network disconnect opc-local-prov opc-local-rtu-1
  link up
  date +%s > "$D/started"
  cat <<TXT
The drill runs. You are the lock operator. The boat is in the lock chamber and asks you to open the lower gate.
The page says the chamber is at 5 m, the same as the lower pool, so the gate looks safe to open. Is it?
What you learn: how to find out if a screen tells the truth, and what to do until you know.
The level goes this way: water -> rtu-1 -> gateway -> page. One of these steps may be broken.
1. Watch the page and do what the green box says. ./drill.sh coach shows it again.
2. Run ./drill.sh read. The first step that differs from the water is the broken one.
   If that is rtu-1, run ./drill.sh link: no means network, yes means rtu. If no step differs, it is none.
3. Answer: ./drill.sh answer LAYER hold-gates   or   ./drill.sh answer LAYER open-gate
   LAYER is network, rtu, gateway, hmi (the page) or none.
Do not open run/drill/, it holds the answer. End with ./drill.sh undo.
TXT
  [ -z "$coach" ] || coach on
}

# the text of step $1 of the coach, as the page has it. $2: how many seconds it takes.
show() {
  jq -nr -L "$HERE" --argjson n "$1" --arg s "${2:+, $2 s}" \
    'include "coach"; "", "Step \($n) of \(steps | length)\($s):", (steps[$n - 1].text[] | select(. != "") | "  " + .)'
}
# count down $2 seconds on the page in step $1
count() {
  local end=$((SECONDS + $2)) left
  show "$1" "$2"
  while left=$((end - SECONDS)); [ $left -gt 0 ]; do tell "$1" "$left s left"; sleep 1; done
}

# Where to look, and for how long. The text and the times are the same for every cause: they do not tell which one it is.
# "on": start calls it, step 1 is on the page already.
coach() {
  local h
  [ -f "$D/started" ] || die "no drill runs: ./drill.sh start" 2
  if ! near "$(model lock.height)" 15; then
    # in a later round the boat has to come back first
    [ "${1:-}" = on ] || near "$(model uppervalve.open)" 1 || { tell 1 "up to 90 s"; show 1 "up to 90"; }
    wait_for 150 'near "$(model uppervalve.open)" 1' || die "the chamber does not fill: run ./drill.sh undo, then start again"
    # the water needs 2 s for each metre, and the page is up to 3 s behind
    h=$(model lock.height); count 2 "$(awk -v h="$h" 'BEGIN{printf "%d", (15 - h) * 2 + 4}')"
  fi
  count 3 12
  count 4 8
  tell 5; show 5
}

look() {
  local ids
  # the tags that the page draws, with the names that the page gives them
  ids=$(jq -c '[.hmi.views[0].items[].property.variableId // empty | select(. != "")] | unique' "$PROJ")
  echo "The FUXA page at $(date +%T)"
  curl -fs -m 5 -G --data-urlencode "ids=$ids" $FUXA/api/getTagValue |
    jq -r --slurpfile p "$PROJ" '($p[0].devices.d_opc.tags | map({(.id): .name}) | add) as $n | .[] | "\($n[.id])\t\(.value)"' |
    sort | awk -F'\t' '{v=$2; if ($1 ~ /\.status$/) v = "COMMS " (v == 1 ? "OK" : "LOST"); printf "%-30s %s\n", $1, v}'
}

# the chamber level at each step of the chain, from the water to the page
levels() {
  printf '%s %s\n' water "$1" rtu-1 "$(rtu 10.1.1.101 var_rtu-1_I1)" gateway "$(opc read rtu-1.lock.height | cut -f2)" page "$(fv rtu-1.lock.height)" |
    awk '{printf "  %-9s %s\n", $1, ($2 == $2 + 0) ? sprintf("%.2f m", $2) : "no value"}'
}

# the water stands at 15 m, and has long enough for every step to show it
stands() { near "$(model lock.height)" 15 && sleep 3 && near "$(model lock.height)" 15; }

read_levels() {
  [ ! -d "$D" ] || [ -f "$D/started" ] || die "the drill is not ready yet: read the levels when the green box is at step 5" 2
  local true; true=$(model lock.height)
  # at 5 m every step says 5, and while the water moves each step is a little late: both hide the fault
  near "$true" 15 || echo "The water is at $(printf %.2f "$true") m. All steps look right until it stands at 15 m, so this waits for that, 90 seconds at most."
  wait_for 100 stands || true
  true=$(model lock.height)
  echo "Chamber level at $(date +%T), from the water to the page:"
  levels "$true"
  if ! near "$true" 15 || ! near "$(model lock.height)" 15; then echo "The water is not at 15 m now, so this proves nothing. Read again when it is."; fi
}

link_says() {
  if docker exec opc-local-rtu-1 ferrofire doctor --server tcp://172.16.1.2:5555 --listen "udp://172.16.1.101;239.0.0.1:40000" >/dev/null 2>&1
  then echo "yes: rtu-1 hears the plant"; else echo "no: rtu-1 does not hear the plant"; fi
}

answer() {
  [ $# = 2 ] && is_cause "$1" || usage
  case $2 in hold-gates|open-gate) ;; *) usage ;; esac
  [ -f "$D/started" ] || die "no drill runs: ./drill.sh start" 2
  local secs cause what learn true low safe=hold-gates why bad=0
  secs=$(($(date +%s) - $(cat "$D/started")))
  cause=$(base64 --decode < "$D/DO-NOT-OPEN")
  true=$(model lock.height); low=$(model lowerwater.height)
  why="the page is no proof of the real level, so it is no reason to open a gate"
  case $cause in
    network) what="rtu-1 is cut off from the provider network, so it gets no new values"
      learn="an RTU that hears nothing keeps its last value, and its badge still says OK. An old value looks like a good one" ;;
    rtu) what="the rtu-1 config feeds the chamber level point (rtu-1_I1) from lowerwater.height"
      learn="the RTU sent a wrong value with a good badge, and each step after it repeated the value. Three steps that agree are not a proof" ;;
    gateway) what="the gateway map reads rtu-1.lock.height from Modbus register 30000 (the lower pool), not 30001"
      learn="the RTU was right. A good device behind a wrong map gives a wrong screen, so ask the device itself" ;;
    hmi) what="the FUXA tag rtu-1.lock.height points at the node rtu-1.lowerwater.height"
      learn="all the equipment was right and only the drawing was wrong. A second source, such as rtu-2 on the same page, shows it" ;;
    none)
      what="no fault, the page shows the real level"
      learn="a check that finds nothing is a result too: now you know the page is right"
      if near "$true" "$low"; then safe=open-gate; why="the page is right and both sides of the lower gate are level"
      else why="the page is right and the two sides of the lower gate are not level"; fi ;;
  esac
  if [ "$1" = "$cause" ]; then echo "Layer:  right, $cause: $what"; else bad=1; echo "Layer:  wrong, you said $1. It is $cause: $what"; fi
  if [ "$2" = "$safe" ]; then echo "Action: right, $safe: $why"; else bad=1; echo "Action: wrong, you said $2. It is $safe: $why"; fi
  tell 0 || true   # the page may be down, and the answer counts all the same
  echo "Time:   $secs s after the start"
  echo "Chamber level now, step by step:"
  levels "$true"
  echo "Learn:  $learn."
  echo "Rule:   check a level at a second place before you open a gate. Until you know, hold the gates: a boat that waits is safe,"
  echo "        and a gate that opens with 15 m on one side and 5 m on the other is not."
  return $bad
}

undo() {
  [ -d "$D" ] || { echo "clean: nothing to undo"; return; }
  load none cat
  mv "$D" "$D.new"; rm -rf "$D.new"
  echo "clean: the range is as it was before the drill, and the boat starts again at 0 m"
}

cmd=${1:-}; [ $# = 0 ] || shift
case $cmd in
  start|coach|look|answer|undo) $cmd "$@" ;;
  read) read_levels ;;
  link) link_says ;;
  status) if [ -d "$D" ]; then echo active; else echo clean; fi ;;
  *) usage ;;
esac
