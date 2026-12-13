#!/bin/bash
# Remove the opc-local containers and network. The npm volume opc-local-fuxa-npm stays (speeds up the next up.sh).
for c in provider rtu-1 rtu-2 gw fuxa telegraf; do docker rm -f opc-local-$c >/dev/null 2>&1 || true; done
docker network rm opc-local opc-local-prov >/dev/null 2>&1 || true
