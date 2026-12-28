#!/usr/bin/env bash
# Log-based check of the running demo: records the model (the truth, read from the provider) and every OPC node
# (what FUXA and Telegraf see) side by side, then runs trace.py on the two logs.
# Usage: ./trace.sh [seconds, default 180] [out dir, default out/trace-<UTC time>]
# The nodes of the decoy rtu-3 are left out: they follow another model.
# Exit code: 0 = no Bad status, no frozen node, lag under the limit (MAX_LAG, default 3 s). See trace.py.
set -euo pipefail
cd "$(dirname "$0")"
secs="${1:-180}"
out="${2:-out/trace-$(date -u +%Y%m%dT%H%M%SZ)}"
mkdir -p "$out"

# model side: ferrofire probe record on the provider network (rtu-2 can reach the provider); t0 = its start time
docker exec opc-local-rtu-2 sh -c "date +%s.%N > /tmp/trace-t0; exec ferrofire probe --server tcp://172.16.1.2:5555 \
  record --out /tmp/trace-model.csv --duration $secs" >"$out/record.log" 2>&1 &
rec=$!

# OPC side: every node with its status, about twice a second, stamped with the gateway container's clock
docker exec opc-local-gw sh -c "end=\$((\$(date +%s) + $secs)); while [ \$(date +%s) -lt \$end ]; do
  t=\$(date +%s.%N); ferrofire opc ls | sed \"/=rtu-3[.]/d; s/^/\$t\t/\"; sleep 0.5; done" >"$out/opc.tsv"

wait "$rec"
docker cp -q opc-local-rtu-2:/tmp/trace-model.csv "$out/model.csv"
docker cp -q opc-local-rtu-2:/tmp/trace-t0 "$out/model.t0"
echo "logs: $out/model.csv $out/opc.tsv"
python3 trace.py "$out" | tee "$out/report.txt"
exit "${PIPESTATUS[0]}"
