# Helpers that check.sh, drill.sh and drill-check.sh source. They talk to a running ./up.sh.
HERE=$(cd "$(dirname "$0")" && pwd)
PROJ=$HERE/run/fuxa_project.json
FUXA=http://127.0.0.1:1881
opc() { docker exec opc-local-gw ferrofire opc "$@"; }
tid() { jq -r --arg n "$1" '.devices.d_opc.tags[] | select(.name==$n) | .id' "$PROJ"; }
# one FUXA value by tag name (REST, the runtime's current value)
fv() { curl -fs -m 5 -G --data-urlencode "ids=[\"$(tid "$1")\"]" $FUXA/api/getTagValue | jq -r '.[0].value'; }
rtu() { docker exec opc-local-gw ferrofire probe --server "tcp://$1:1340" read "$2" | sed 's/.*=//'; }
# one model value: the truth. Asked inside the provider container, so no network fault can hide it.
model() { docker exec opc-local-provider ferrofire probe --server tcp://172.16.1.2:5555 read "$1" | sed 's/.*=//'; }
near() { awk -v a="$1" -v b="$2" 'BEGIN{d=a-b; exit !(d<0.01 && d>-0.01)}'; }
wait_for() { local n=$1; for _ in $(seq 1 "$n"); do eval "$2" && return 0; sleep 1; done; return 1; }
