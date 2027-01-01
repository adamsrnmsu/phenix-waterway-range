#!/bin/bash
# Watch the decoy of DECOY=1 ./up.sh. Prints an ALERT line for every contact with rtu-3 from a host other than the gateway, with
# the source address of the packet, and a WRITE line for every write that rtu-3 got (its control port, LOG=). Runs until Ctrl-C.
# Exit code: not 0 when rtu-3 does not run or stops, because then nobody watches.
# It runs in the network of rtu-3 itself, so it sees each packet as rtu-3 gets it and has no address of its own on the network.
set -eu
# --init: as process 1, python would not end on a TERM, and the container would stay
exec docker run --rm -i --init --name opc-local-decoy-watch --network container:opc-local-rtu-3 python:3.12-slim python3 -I - <<'PY'
import json, select, socket, struct, sys, time
from datetime import datetime, timezone

PEER = {"10.1.1.103": "10.1.2.50", "172.16.1.103": "172.16.1.3"}  # address of rtu-3 -> the one host that talks to it there
QUIET = 10  # s without a packet of the same kind from the same host before it is a new contact

def say(t, text):
    print(datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z " + text, flush=True)

def contact(proto, p):
    """(source, what) of a packet to rtu-3 that is not from its peer, else None. p starts at the network layer."""
    p += bytes(64)  # a packet that is too short must not stop the watch
    if proto == 0x0806 and p[7] == 1:  # somebody looks for the address
        src, dst, what = p[14:18], p[24:28], "arp request"
    elif proto == 0x0800:
        ports = p[(p[0] & 15) * 4:]
        name = {1: "icmp", 6: "tcp port", 17: "udp port"}.get(p[9], f"ip protocol {p[9]}")
        src, dst, what = p[12:16], p[16:20], name + (f" {ports[2] << 8 | ports[3]}" if p[9] in (6, 17) else "")
    else:
        return None
    src, dst = socket.inet_ntoa(src), socket.inet_ntoa(dst)
    return (src, what) if dst in PEER and src != PEER[dst] else None

class Control:
    """The control port of rtu-3: a ZeroMQ REQ client (ZMTP 3.0, no security) in a few lines."""
    def __init__(self):
        self.s = socket.create_connection(("127.0.0.1", 1340), 5)
        self.s.sendall(b"\xff" + bytes(8) + b"\x7f\x03\x00" + b"NULL".ljust(20, b"\0") + bytes(32))
        ready = b"\x05READY\x0bSocket-Type" + struct.pack(">I", 3) + b"REQ"
        self.s.sendall(bytes([4, len(ready)]) + ready)
        self.take(64)
        self.frame()
    def take(self, n):
        b = b""
        while len(b) < n:
            got = self.s.recv(n - len(b))
            if not got:
                raise OSError("connection closed")
            b += got
        return b
    def frame(self):
        flags = self.take(1)[0]
        return self.take(struct.unpack(">Q", self.take(8))[0] if flags & 2 else self.take(1)[0])
    def log(self, seq):
        """The writes after number seq. rtu-3 keeps the last 256, so a flood of more in one second loses some here."""
        ask = b"LOG=%d\0" % seq
        self.s.sendall(b"\x01\x00\x00" + bytes([len(ask)]) + ask)
        self.frame()
        return json.loads(self.frame().rstrip(b"\0").removeprefix(b"ACK="))

try:
    packets = socket.socket(socket.AF_PACKET, socket.SOCK_DGRAM, socket.htons(3))
    control = Control()
    say(time.time(), "watching rtu-3")
    seen, seq, asked = {}, 0, 0
    while True:
        if select.select([packets], [], [], 0.2)[0]:
            p, addr = packets.recvfrom(65535)
            now, c = time.time(), addr[2] != socket.PACKET_OUTGOING and contact(addr[1], p)
            if c:
                if now - seen.get(c, 0) > QUIET:
                    say(now, f"ALERT contact with rtu-3 from {c[0]}: {c[1]}")
                seen[c] = now
        if time.time() - asked > 1:
            asked = time.time()
            for w in control.log(seq):
                seq = w["seq"]
                say(w["t_ms"] / 1000, f"WRITE to rtu-3: {w['tag']} = {w['value']} (via {w['via']})")
except KeyboardInterrupt:
    pass
except (OSError, ValueError) as e:
    sys.exit(f"rtu-3 does not answer, the watch ends: {e}")
PY
