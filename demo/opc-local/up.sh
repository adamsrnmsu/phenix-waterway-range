#!/bin/bash
# Local proof loop, same stack as "the rig": provider (ferrofire run, model/waterway.yaml) -> 2 RTUs (ferrofire field-device,
# real sceptre configs) -> ferrofire opc -> FUXA 1.3.1 + Telegraf, in docker.
# Uses the waterway-arm64 inject files as they are (gateway at 10.1.2.50, RTUs at 10.1.1.101/102).
# Env: FERROFIRE (linux arm64 binary), default ../ferrofire/dist/ferrofire next to this repo.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
INJ=$HERE/../../topologies/waterway-arm64/injects
FERROFIRE=${FERROFIRE:-$HERE/../../../ferrofire/dist/ferrofire}
FUXA_VERSION=${FUXA_VERSION:-1.3.1}
NET=opc-local
PNET=opc-local-prov   # provider net 172.16.1.0/24: provider .2, RTUs .101 and .102
[ -x "$FERROFIRE" ] || { echo "no ferrofire binary at $FERROFIRE" >&2; exit 1; }
"$HERE/down.sh" >/dev/null 2>&1 || true
mkdir -p "$HERE/out" "$HERE/run"; : > "$HERE/out/metrics.influx"; chmod 1777 "$HERE/out"

# Telegraf: the injected conf, with the Influx output swapped for a file output (flush every 2 s).
awk '/^\[\[outputs\.influxdb_v2\]\]/{exit} {print}' "$INJ/telegraf.conf" | sed 's/flush_interval = "10s"/flush_interval = "2s"/' > "$HERE/run/telegraf.conf"
cat >> "$HERE/run/telegraf.conf" <<'CONF'
[[outputs.file]]
  files = ["/out/metrics.influx"]
  data_format = "influx"
CONF
cp "$INJ/opc_gateway.json" "$INJ/fuxa_project.json" "$HERE/run/"

docker network create --subnet 10.1.0.0/16 $NET >/dev/null
docker network create --subnet 172.16.1.0/24 $PNET >/dev/null
ff() { docker run -d --restart=no --network $NET "$@"; }
FFMNT=(-v "$FERROFIRE":/usr/local/bin/ferrofire:ro)
# provider: the real waterway model, state over tcp 5555, values by UDP multicast
docker run -d --restart=no --network $PNET --ip 172.16.1.2 --name opc-local-provider "${FFMNT[@]}" -v "$HERE/model":/model:ro ubuntu:22.04 \
  ferrofire run /model/waterway.yaml --server tcp://172.16.1.2:5555 --publish "udp://172.16.1.2;239.0.0.1:40000" >/dev/null
# RTUs: SCADA net (DNP3/Modbus) and provider net (the sceptre configs read udp://172.16.1.10x and write tcp://172.16.1.2:5555)
for n in 1 2; do
  docker create --restart=no --network $NET --ip 10.1.1.10$n --name opc-local-rtu-$n -w /tmp "${FFMNT[@]}" -v "$HERE/fd":/fd:ro ubuntu:22.04 \
    ferrofire field-device --file /fd/rtu-$n.xml --control tcp://0.0.0.0:1340 >/dev/null
  docker network connect --ip 172.16.1.10$n $PNET opc-local-rtu-$n
  docker start opc-local-rtu-$n >/dev/null
done
ff --name opc-local-gw --ip 10.1.2.50 -p 127.0.0.1:4840:4840 "${FFMNT[@]}" -v "$HERE/run":/cfg:ro ubuntu:22.04 \
  ferrofire opc --config /cfg/opc_gateway.json --control tcp://0.0.0.0:1340 >/dev/null
ff --name opc-local-fuxa --ip 10.1.2.71 -p 127.0.0.1:1881:1881 -v opc-local-fuxa-npm:/opt/fuxa -v "$HERE":/demo:ro node:20-slim sh -c \
  "cd /opt/fuxa && { [ -d node_modules/@frangoteam/fuxa-min ] || npm install --omit=dev --no-audit --no-fund @frangoteam/fuxa-min@$FUXA_VERSION socket.io-client@4.8.1; } && \
   mkdir -p /data && exec env NODE_ENV=production node node_modules/@frangoteam/fuxa-min/main.js --port 1881 --userDir /data" >/dev/null
ff --name opc-local-telegraf --ip 10.1.2.72 -v "$HERE/run/telegraf.conf":/etc/telegraf/telegraf.conf:ro -v "$HERE/out":/out telegraf:1.34 >/dev/null

echo "waiting for FUXA (first run installs it from npm)..."
for _ in $(seq 1 180); do curl -fs -m 3 http://127.0.0.1:1881/api/project >/dev/null 2>&1 && break; sleep 2; done
curl -fs -m 3 http://127.0.0.1:1881/api/project >/dev/null || { echo "FUXA did not start" >&2; exit 1; }
# the POST restarts the FUXA runtime, so curl may get an empty reply: judge by reading the project back
curl -s -m 60 -X POST -H 'Content-Type: application/json' --data-binary @"$HERE/run/fuxa_project.json" http://127.0.0.1:1881/api/project >/dev/null || true
for _ in $(seq 1 60); do
  curl -fs -m 3 http://127.0.0.1:1881/api/project | grep -q '"OPCUA"' && { echo "up: FUXA http://127.0.0.1:1881/  OPC UA opc.tcp://127.0.0.1:4840"; exit 0; }
  sleep 2
done
echo "project not loaded" >&2; exit 1
