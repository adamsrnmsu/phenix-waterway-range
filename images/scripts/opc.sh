#!/bin/bash
# Chroot build step: OPC UA gateway = `ferrofire opc`, run as opcua-gateway.service.
# The binary arrives via overlay images/overlays/opc-arm64/usr/local/bin/ferrofire (gitignored; copy it from
# the ferrofire repo, `make linux` -> dist/ferrofire, see images/recipes/README.md).
# Config is injected at runtime: /etc/sceptre/opc_gateway.json (scada/gen_configs.py).
# Verify with: ferrofire opc ls -u opc.tcp://10.1.2.50:4840   (also: ferrofire opc read|write)
set -eu
export DEBIAN_FRONTEND=noninteractive

test -x /usr/local/bin/ferrofire || { echo "missing /usr/local/bin/ferrofire: stage it in images/overlays/opc-arm64" >&2; exit 1; }
install -d /etc/sceptre

cat > /etc/systemd/system/opcua-gateway.service <<'UNIT'
[Unit]
Description=Waterway OPC UA gateway (ferrofire opc: Modbus/TCP or DNP3 -> OPC UA)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/ferrofire opc --config /etc/sceptre/opc_gateway.json
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
install -d /etc/systemd/system/multi-user.target.wants
ln -sf /etc/systemd/system/opcua-gateway.service /etc/systemd/system/multi-user.target.wants/opcua-gateway.service
