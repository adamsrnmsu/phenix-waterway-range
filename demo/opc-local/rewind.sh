#!/bin/bash
# Put the running demo back SECONDS (1 to 600): the water, the boat and both RTUs. The FUXA page follows by itself.
# A demo that has not run that long goes back as far as it can, and says so.
# Use: ./rewind.sh 30
set -eu
n=${1:?how many seconds, for example ./rewind.sh 30}
for _ in 1 2 3; do
  if out=$(docker exec opc-local-provider ferrofire rewind "$n" --fd tcp://172.16.1.101:1340 --fd tcp://172.16.1.102:1340 2>&1); then
    [ "$n" = "$1" ] || echo "The demo has only $n seconds to go back to now, so it went back $n seconds and not $1."
    echo "$out"
    exit
  fi
  # the time that was asked for, and the first time that the plant or an RTU still has
  [[ $out =~ (-?[0-9.]+)\ s:\ (they\ go\ from|it\ has)\ ([0-9.]+)\ s ]] || break
  n=$(awk -v n="$n" -v t="${BASH_REMATCH[1]}" -v first="${BASH_REMATCH[3]}" 'BEGIN { short = first - t; print int(n - short - (short > int(short))) }')
  [ "$n" -gt 0 ] || { echo "The demo is at its start: there is nothing to go back to yet." >&2; exit 1; }
done
case $out in
  *"no checkpoint was made yet"* | *"heard no plant time yet"*) echo "The demo is at its start: there is nothing to go back to yet." >&2 ;;
  *) echo "$out" >&2 ;;
esac
exit 1
