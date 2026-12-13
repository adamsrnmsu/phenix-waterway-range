# Demo: ferrofire opc with FUXA

This page is a short runbook. It shows how one binary, `ferrofire opc`, replaces the old Python OPC UA gateway.

## What the demo shows

- The chain is the waterway model (`ferrofire run`), then the RTUs (DNP3 or Modbus), then `ferrofire opc` (OPC UA), then the FUXA HMI and Telegraf with InfluxDB.
- FUXA shows 18 live tags from the two RTUs.
- The pools never change. The lower pool stays at 5 m and the upper pool stays at 15 m.
- The lock level moves only while a valve is open. It moves toward the pool of that valve.
- A boat crosses the lock. The RTU logic opens the valves and the gates in turn.
- A gate command from FUXA reaches the RTU through OPC UA and DNP3.
- When an RTU stops, its OPC nodes get the quality `BadCommunicationError`. FUXA keeps the last value.
- When the RTU starts again, the gateway keeps the nodes Bad until the RTU has real values. Then they become Good. FUXA and the gateway do not restart.

Two videos come from the local demo:

- [Demo, about 50 s, 300 KB](shots/opc-ferrofire/opc-fuxa-demo.mp4): one boat transit up through the lock. There is no fault. The OPC status stays Good.
- [Fault test, about 30 s, 170 KB](shots/opc-ferrofire/opc-fuxa-fault.mp4): rtu-1 is stopped on purpose while the boat is in the lower pool, then started again.

## Local demo (laptop, Docker only)

You need Docker, `jq` and a Linux arm64 `ferrofire` binary. Details are in `demo/opc-local/README.md`.

```sh
cd demo/opc-local
./up.sh      # provider, RTUs, ferrofire opc, FUXA on http://127.0.0.1:1881, Telegraf
./check.sh   # scripted proof, exit 0 when all checks pass
./down.sh    # remove containers and networks
```

To record the video again, start the demo with `./up.sh`. Then run `docs/shots/opc-ferrofire/make_video.py <out-dir> <chromium-headless-shell> <ffmpeg> [transit|fault]`. The default is `transit`. It needs Python with Playwright.

## Demo on "the rig"

The local demo uses the same model and the same RTU configs as the range. The range runs the chain on "the rig". The opc VM runs `ferrofire opc` as `opcua-gateway.service`.

1. Deploy the waterway experiment. Use the commands in README section 3, with the DNP3 variant.
2. Wait about 2 minutes. `mm namespace waterway cc clients` must list 9 clients.
3. Add a tap to reach FUXA: `mm namespace waterway tap create SCADA bridge phenix ip 10.1.2.200/24 wwtap`.
4. Open `http://10.1.2.71:1881/`. Delete the tap when you finish.
5. Run commands on the opc VM with `mm namespace waterway cc exec`. The evidence from a real run is in `docs/shots/opc-ferrofire/README.md`.

The RTU logic sets the gate and valve outputs again in every 1000 ms cycle. A gate command from FUXA is overwritten after about 1 s. This is normal, on "the rig" and in the local demo. The write is still visible at the RTU for that time.

## Talk track

Each beat has a command and what the audience sees. Local commands run in `demo/opc-local`.

| Beat | Say | Command | The audience sees |
| --- | --- | --- | --- |
| 1 | One binary now does the gateway job. | `docker exec opc-local-gw ferrofire opc ls` | 18 nodes, all Good. |
| 2 | FUXA shows the live process. | Open `http://127.0.0.1:1881/` | The lock level moves. The pools stay at 5 m and 15 m. The boat moves. |
| 3 | A command from FUXA reaches the RTU. | `docker exec -e NODE_PATH=/opt/fuxa/node_modules opc-local-fuxa node /demo/fuxa-io.js set <tag-id> 1` | The RTU shows `var_rtu-1_O3` change for about 1 s. Then the RTU logic sets it again. |
| 4 | An RTU fails. | `docker stop opc-local-rtu-1` | `ferrofire opc read` shows `BadCommunicationError` in the status column in about 1 s. rtu-2 stays Good. |
| 5 | FUXA keeps the last value. | Watch rtu-1.lock.height | The value is frozen. FUXA does not show a quality flag. Telegraf writes no rtu-1 points. |
| 6 | The RTU comes back. | `docker start opc-local-rtu-1` | Nodes are Good. Values move again. No restart. |
| 7 | One command proves all of it. | `./check.sh` | `ALL CHECKS PASSED`. |
| 8 | The logs prove it without the video. | `./trace.sh 180` | Lag of each value, Bad windows, frozen nodes, `PASS`. |

Get a tag id from `demo/opc-local/run/fuxa_project.json`. The tag `rtu-1.lowergate.open` is `t6`.

## Screenshots

All shots are 2x PNG files in `docs/shots/opc-ferrofire/`.

| File | Shows |
| --- | --- |
| `07-local-live.png` | Local demo: FUXA live, OPC status Good. |
| `08-local-gate-open.png` | Local demo: upper valve open, only the lock level rises. |
| `09-local-outage.png` | Local demo: rtu-1 Bad, last value kept. |
| `10-local-recovered.png` | Local demo: rtu-1 Good again. |
| `01-fuxa-live.png`, `03-outage-rtu1-down.png`, `04-outage-recovered.png` | The same steps on "the rig". |

## Known limits

- FUXA does not read the OPC quality. Add a status tag to the view if you need a flag.
- Telegraf drops Bad nodes. This leaves a gap in InfluxDB for the outage.
- One local run in five showed a FUXA value that moved once while the node was Bad. It did not repeat.
- A full lock cycle takes about 100 s. The check waits up to 300 s for one boat transit.
