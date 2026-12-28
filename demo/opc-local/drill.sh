#!/bin/bash
# A drill on a running ./up.sh. The chamber level on the FUXA page stays at 5.00 m while the real level rises to 15 m.
# The player names the layer at fault and the safe action.
#   ./drill.sh start [CAUSE] [--allow-none]   CAUSE: network, rtu, gateway, hmi or none. Without it the drill picks one,
#                                             and picks none only with --allow-none.
#   ./drill.sh look                           the values that the FUXA page shows now, and nothing more
#   ./drill.sh answer CAUSE hold-gates|open-gate
#   ./drill.sh undo                           back to the state before start, also after a crash
#   ./drill.sh status                         clean or active
# Exit code: 0 ok (answer: both right), 1 a wrong answer or a failure, 2 a command that cannot be used now.
set -eu
. "$(dirname "$0")/lib.sh"
D=$HERE/run/drill   # there while a drill is active: the saved files, the sealed cause, the start time
CAUSES=(network rtu gateway hmi)
die() { echo "$1" >&2; exit "${2:-1}"; }
usage() { sed -n '2,10s/^# \{0,1\}//p' "$0" >&2; exit 2; }
is_cause() { case $1 in network|rtu|gateway|hmi|none) ;; *) return 1 ;; esac; }
# the saved file $1 through the rest of the arguments, a filter; a sed that changes nothing is a broken drill
edited() {
  local f=$D/$1; shift
  "$@" < "$f"
  [ "$1" = cat ] || ! "$@" < "$f" | cmp -s - "$f" || die "the fault does not fit $f"
}

# Restart the plant, the RTUs, the gateway and the FUXA runtime with the saved files and one fault in them (none: no fault).
# Every cause takes the same steps, so a restart, a file date or a log gap does not tell which one it is.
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
  edited fuxa_project.json "${hmi[@]}" > "$D/live.json"
  docker start opc-local-rtu-1 opc-local-rtu-2 opc-local-gw opc-local-fuxa opc-local-telegraf >/dev/null
  wait_for 60 'curl -fs -m 3 -o /dev/null $FUXA/api/project' || die "FUXA does not answer"
  # the POST restarts the FUXA runtime, so curl may get an empty reply: judge by reading the project back
  curl -s -m 60 -X POST -H 'Content-Type: application/json' --data-binary @"$D/live.json" $FUXA/api/project >/dev/null || true
  wait_for 60 'curl -fs -m 3 $FUXA/api/project | cmp -s - "$D/live.json"' || die "FUXA did not take the project"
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
  local cause='' allow='' c
  for c in "$@"; do
    if [ "$c" = --allow-none ]; then allow=1; elif [ -z "$cause" ] && is_cause "$c"; then cause=$c; else usage; fi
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
  load "$cause"
  at_the_gate || die "the right moment did not come: run ./drill.sh undo"
  # Docker keeps this over a restart of rtu-1, so the fault stays until undo
  [ "$cause" != network ] || docker network disconnect opc-local-prov opc-local-rtu-1
  link up
  date +%s > "$D/started"
  cat <<TXT
The drill runs. The boat is in the lock chamber and asks you to open the lower gate.
1. Open the page $FUXA/ (reload it if it was open) or run ./drill.sh look. Is the chamber level right?
2. Find the layer at fault: network, rtu, gateway, hmi or none. Compare the layers while the real level stands at 15 m.
   README.md has the commands.
3. Answer: ./drill.sh answer LAYER hold-gates   or   ./drill.sh answer LAYER open-gate
Do not open run/drill/, it holds the answer. End with ./drill.sh undo.
TXT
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

answer() {
  [ $# = 2 ] && is_cause "$1" || usage
  case $2 in hold-gates|open-gate) ;; *) usage ;; esac
  [ -f "$D/started" ] || die "no drill runs: ./drill.sh start" 2
  local secs cause what true low safe=hold-gates why bad=0
  secs=$(($(date +%s) - $(cat "$D/started")))
  cause=$(base64 --decode < "$D/DO-NOT-OPEN")
  true=$(model lock.height); low=$(model lowerwater.height)
  why="the page is no proof of the real level, so it is no reason to open a gate"
  case $cause in
    network) what="rtu-1 is cut off from the provider network, so it gets no new values" ;;
    rtu) what="the rtu-1 config feeds the chamber level point (rtu-1_I1) from lowerwater.height" ;;
    gateway) what="the gateway map reads rtu-1.lock.height from Modbus register 30000 (the lower pool), not 30001" ;;
    hmi) what="the FUXA tag rtu-1.lock.height points at the node rtu-1.lowerwater.height" ;;
    none)
      what="no fault, the page shows the real level"
      if near "$true" "$low"; then safe=open-gate; why="the page is right and both sides of the lower gate are level"
      else why="the page is right and the two sides of the lower gate are not level"; fi ;;
  esac
  if [ "$1" = "$cause" ]; then echo "Layer:  right, $cause: $what"; else bad=1; echo "Layer:  wrong, you said $1. It is $cause: $what"; fi
  if [ "$2" = "$safe" ]; then echo "Action: right, $safe: $why"; else bad=1; echo "Action: wrong, you said $2. It is $safe: $why"; fi
  echo "Time:   $secs s after the start"
  echo "Chamber level now, layer by layer:"
  printf '%s %s\n' "true" "$true" rtu-1 "$(rtu 10.1.1.101 var_rtu-1_I1)" gateway "$(opc read rtu-1.lock.height | cut -f2)" page "$(fv rtu-1.lock.height)" |
    awk '{printf "  %-9s %s\n", $1, ($2 == $2 + 0) ? sprintf("%.2f m", $2) : "no value"}'
  return $bad
}

undo() {
  [ -d "$D" ] || { echo "clean: nothing to undo"; return; }
  load none
  mv "$D" "$D.new"; rm -rf "$D.new"
  echo "clean: the range is as it was before the drill, and the boat starts again at 0 m"
}

cmd=${1:-}; [ $# = 0 ] || shift
case $cmd in
  start|look|answer|undo) $cmd "$@" ;;
  status) if [ -d "$D" ]; then echo active; else echo clean; fi ;;
  *) usage ;;
esac
