# Local FUXA loop for `ferrofire opc`

This folder runs the waterway SCADA chain on your laptop in Docker. It needs no VM and no "the rig".

The chain is the same as on "the rig":

- The provider. It runs `ferrofire run` with the waterway model `model/waterway.yaml`. The model holds the pools at 5 m and 15 m. It moves the lock level and the boat.
- Two RTUs, `rtu-1` and `rtu-2`. They are `ferrofire field-device` processes with the real configs from the phenix sceptre app. They hold the real gate and valve logic.
- `ferrofire opc`, the OPC UA gateway. It polls the two RTUs over DNP3.
- FUXA 1.3.1 with the waterway project. It reads the OPC UA nodes.
- Telegraf. It reads the same nodes and writes line protocol to `out/metrics.influx`.

The SCADA containers use the real addresses of the waterway-arm64 topology. The RTUs sit at 10.1.1.101 and 10.1.1.102. The gateway sits at 10.1.2.50. The provider sits at 172.16.1.2 on a second Docker network. The RTUs join that network at 172.16.1.101 and 172.16.1.102. They read the model by UDP multicast (239.0.0.1:40000) and write their outputs to tcp://172.16.1.2:5555. Multicast works on the Docker bridge with no change. The project and the Telegraf config come from `topologies/waterway-arm64/injects/`, except that Telegraf writes to a file and not to InfluxDB.

## Run it

You need Docker and `jq`. You also need a Linux arm64 `ferrofire` binary. The default is `ferrofire/dist/ferrofire` in the folder next to this repo. Set `FERROFIRE` to use another one.
The demo makes a Docker network with subnet `10.1.0.0/16`. The provider network uses `172.16.1.0/24`. If a VPN or "the rig" routes use one of these ranges, `up.sh` fails at `docker network create`.

```sh
./up.sh      # first run installs FUXA from npm into the volume opc-local-fuxa-npm
./check.sh   # the scripted proof, exit code 0 when all pass
./down.sh    # remove containers and networks (the npm volume stays)
```

Only these host ports are open, on 127.0.0.1: FUXA on 1881 and OPC UA on 4840.

## The model and the RTUs

`model/waterway.yaml` is a copy of `models/waterway.yaml` in the ferrofire repo.

`fd/rtu-1.xml` and `fd/rtu-2.xml` are the files that the phenix sceptre app generates for the waterway experiment. They are in `/phenix/experiments/waterway/sceptre/<rtu>/config.xml` on "the rig". Only a header comment is new.

- The pools never change. The lower pool is 5 m. The upper pool is 15 m.
- The lock level moves at 0.5 m/s toward the lower pool when the lower valve is open. It moves toward the upper pool when the upper valve is open.
- The boat moves at 5 m/s along a 300 m course. A closed gate stops it.
- The RTU logic opens the gates and the valves. It runs every 1000 ms. It also sets the gate and valve outputs again each cycle, so a write from FUXA lasts about 1 s.

A full lock cycle takes about 100 s. Each RTU also serves the control port 1340 inside the Docker network. Read a tag like this:

```sh
docker exec opc-local-gw ferrofire probe --server tcp://10.1.1.101:1340 read var_rtu-1_O3
```

## What check.sh proves

1. FUXA holds the 18 point tags and 2 comms tags, `rtu-1.status` and `rtu-2.status`. Every tag has the type `Double`. The view has a comms badge for each RTU.
2. A write sent through the FUXA socket (the path of the HMI button) reaches the RTU. The check sees `var_rtu-1_O3` change. The RTU logic overwrites it after about 1 s, so the check tests that the write arrived. `ferrofire opc ls` (20 Good nodes) and `write` work too.
3. The check samples OPC and FUXA about every second until one boat transit ends (300 s limit). In every sample the lower pool is 5 and the upper pool is 15. The lock level moves only while a valve is open, and toward the pool of that valve. The boat crosses all three zones. Both gates open. The lock level covers at least 9 m.
4. When `rtu-1` stops, its nodes get `BadCommunicationError` and keep the last value. FUXA shows the frozen values. `rtu-2` stays Good and moves. Telegraf writes no `rtu-1` points and logs an error for each node. When `rtu-1` starts again, all three recover. FUXA and the gateway do not restart. The comms tag `rtu-1.status` is 0 while `rtu-1` is down, so its badge shows LOST. `rtu-2.status` stays 1. After the start, `rtu-1.status` is 1 again and the badge shows OK.
5. The check stops the provider and starts `rtu-1` again. The RTU has no model data yet. The gateway must reconnect and keep the last value (the lower pool stays 5). It must not show the power-up 0 of the RTU as a reading. The status must stay Bad until real values come, so that the old values do not show as Good. The check then starts the provider again.
6. A FUXA write before the first Good read reaches the RTU (bead ferrofire-z9mh.29). The check stops the provider, starts `rtu-1` again and restarts the gateway while FUXA runs. Every `rtu-1` node is then `BadWaitingForInitialData`, and FUXA has no value for it. A FUXA write of 1 to `rtu-1.lowergate.open` must put a DNP3 command line for address 3 in the RTU event log `/tmp/rtu-1-dnp3-outstation.log`. The check cannot use `var_rtu-1_O3` here, because that value comes back through the provider, and the provider is stopped. With the tag type `number`, FUXA sends this write with no value and the gateway answers `BadTypeMismatch`.
7. Every Telegraf field is a float, and all 18 fields appear.
8. FUXA shows the gateway value when the lock level or the boat stands still. The check loads the FUXA project with a sampling time of 3000 ms and runs `stale.py` for about one lock cycle. When a gateway value stays the same for 3 s, FUXA must show it within 3 s more. The normal sampling time is 1000 ms, and there the fault of bead ferrofire-z9mh.28 shows only by chance. The check loads the normal project again when it ends.

Step 5 needs a ferrofire binary with the fixes for beads ferrofire-z9mh.20 and ferrofire-z9mh.24. An older binary fails that step. Step 8 needs the fix for bead ferrofire-z9mh.28. Steps 1, 2 and 4 need a binary that serves the status node `<rtu>.status` (bead ferrofire-z9mh.17).

## Check from the logs

`./trace.sh [seconds]` checks the running demo from logs, with no video. It records the model values from the provider and all 18 OPC nodes side by side for 180 s by default. Then `trace.py` reads the two logs and prints:

1. Bad windows: the times when the OPC nodes of an RTU are not Good.
2. Model events: gate and valve changes, and where the boat waits.
3. Lag: for each moving value, how long ago the model had the value that OPC shows.
4. Frozen nodes: a Good value that stays the same for 4 s or more while the model value moves.
5. Basin changes: when the boat that FUXA draws moves into the next basin, the water under it must not change by more than 0.75 m.

The exit code is 1 when it finds a Bad window, a frozen node, a lag over 3 s (`MAX_LAG`), or a jump in the water under the boat. The logs and `report.txt` stay in `out/trace-<time>/`. To read old logs again, run `python3 trace.py out/trace-<time>`.

On 2026-12-12, with no outage, the lag of the lock level and the boat position was about 1 s median and 2 s at most. Gates and valves showed within 1.6 s. FUXA polls once each second, so it adds up to 1 s more.

FUXA draws the keel of the boat on the water surface, never under it. `scada/lock_view.py` moves the boat in steps of 0.05 m with no animation, so the boat and the water change together. The transit recording (`make_video.py`) reads the keel and the water from the page every 200 ms. It fails if the keel is under the water in two samples in a row.

The boat waits at x=150 in the lock chamber while a valve is open. The original bennu physics did not do this: there the boat moved on through a filling chamber.

FUXA does not read the OPC status code. It shows the last value of a Bad node with no flag. The check tests this by watching for frozen values. The gateway also serves a status node `ns=2;s=<rtu>.status` for each RTU: 1 while the RTU answers, 0 when it is lost. The status code of this node is always Good, so FUXA shows the 0. The comms badge in the top right of the view reads it.

## Notes

- `fuxa-io.js` is a small client. It uses the same socket message as the HMI (`device-values`, `cmd: set`).
- The FUXA REST call `/api/getTagValue` gives the current value of a tag.
- Telegraf and FUXA log to `docker logs opc-local-telegraf` and `docker logs opc-local-fuxa`.
