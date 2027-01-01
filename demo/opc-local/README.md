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
./rewind.sh 30   # put the lock, the boat and both RTUs back 30 seconds, or as far as they can go; the FUXA page follows
./down.sh    # remove containers and networks (the npm volume stays)
```

Only these host ports are open, on 127.0.0.1: FUXA on 1881 and OPC UA on 4840.

## The model and the RTUs

`model/waterway.yaml` is a copy of `models/waterway.yaml` in the ferrofire repo.

`fd/rtu-1.xml` and `fd/rtu-2.xml` are the files that the phenix sceptre app generates for the waterway experiment. `up.sh` copies them to `run/fd/`, and the RTUs read the copies. They are in `/phenix/experiments/waterway/sceptre/<rtu>/config.xml` on "the rig". Only a header comment is new. In the copies, `up.sh` also adds `<control rewind="true"/>`, so that the RTUs can go back in time with the model.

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

## The drill: same frozen screen, four causes

`drill.sh` breaks one layer of the running demo. The FUXA page then shows the lock chamber at 5.00 m while the real level rises to 15 m. You name the layer at fault and choose a safe action.

What a player learns:

- A screen shows what the last layer says. It does not show what the water does. A good comms badge does not prove a value.
- To find a wrong value, read it at each step from the water to the page. The first step that differs is the broken one.
- Until you know the real level, hold the gates. A boat that waits is safe. A gate that opens between 15 m and 5 m is not.

```sh
./drill.sh start                    # picks a cause; add --allow-none to make "no fault" possible too
./drill.sh coach                    # again: where to look on the page, and for how long
./drill.sh look                     # the values that the FUXA page shows now
./drill.sh read                     # the chamber level at each step: water, rtu-1, gateway, page
./drill.sh link                     # does rtu-1 hear the plant?
./drill.sh answer LAYER ACTION      # for example: ./drill.sh answer hmi hold-gates
./drill.sh undo                     # back to the state before start, also after a crash
./drill.sh status                   # clean or active
```

`start` takes about 25 seconds. It restarts the plant and waits until the boat is in the chamber and the lower gate is shut, just before the chamber fills. An instructor can name the cause, for example `./drill.sh start network`. Then the coach runs for about 45 seconds.

The coach shows you where to look, on the FUXA page itself. A flashing green box with an arrow stands around the values of this step. A text under the Telemetry list says what to look for, and counts down how long to watch:

| Step | Time | Look at |
| --- | --- | --- |
| 1 | about 20 s | `rtu-1.boat.location`: the boat sails to the chamber |
| 2 | about 23 s | `rtu-2.uppervalve.open` and `rtu-1.lock.height`: water runs in, so the level must rise |
| 3 | 12 s | `rtu-1.lock.height` and `rtu-2.lock.height`: two sensors in the same water |
| 4 | 8 s | the two comms badges: they do not prove a value |
| 5 | until your answer | `rtu-1.lock.height`: run `./drill.sh read` |

The words and the times are the same for every cause. The box does not flash when your computer asks for reduced motion. For a drill without help, use `./drill.sh start --no-coach`. The steps are in `coach.jq`. `start` puts them in the FUXA project of the drill only, and `undo` takes them out.

The drill needs the small image `alpine`; Docker gets it at the first start.

| LAYER | The fault |
| --- | --- |
| `network` | `rtu-1` is cut off from the provider network. The RTU gets no multicast and keeps its last values. `rtu-2` is not affected. |
| `rtu` | The `rtu-1` config feeds the chamber level point (`rtu-1_I1`) from the lower pool. The gate logic uses another point (`rtu-1_I30001`) and still works. |
| `gateway` | The gateway map reads the chamber level from the Modbus register of the lower pool. |
| `hmi` | The chamber level tag in FUXA points at the lower pool node. |
| `none` | No fault. The page is right. |

ACTION is `hold-gates` or `open-gate`, for the lower gate. With a fault, `hold-gates` is right, because the page is no proof of the level. With no fault, `open-gate` is right only while the chamber is level with the lower pool.

`answer` says if the layer and the action are right, and prints the real level and the level at the RTU, the gateway and the page. It also says what this fault teaches. It gives the cause away, so only the first answer counts. The exit code is 0 when both are right.

To find the layer, run `./drill.sh read`, and `./drill.sh link` if `rtu-1` differs. `read` waits until the water stands at 15 m, 90 seconds at most. To do the same by hand:

1. Read the model until it says 15 m. It stays there for about 50 seconds.
2. Read `rtu-1`, the gateway and the page (`./drill.sh look`).
3. Read the model again. If it is not at 15 m any more, start again at step 1.
4. The first step that differs from the model is the layer at fault. If `rtu-1` differs, the last command below tells `network` from `rtu`. If no step differs, the answer is `none`.

Do not compare at another time. At 5 m, also for about 50 seconds, all steps show 5 with any fault, and that looks like `none`. While the level moves, each step is up to 2 seconds behind the one before, and that looks like a fault.

Do not restart `opc-local-provider`: it is the plant. The lock then starts again at 5 m, and with `network` it stays there, so no step ever differs. If you did it, run `./drill.sh undo` and start again.

```sh
docker exec opc-local-provider ferrofire probe --server tcp://172.16.1.2:5555 read lock.height   # the model, the real level
docker exec opc-local-gw ferrofire probe --server tcp://10.1.1.101:1340 read var_rtu-1_I1         # rtu-1
docker exec opc-local-gw ferrofire opc read rtu-1.lock.height                                     # the gateway
docker exec opc-local-rtu-1 ferrofire doctor --server tcp://172.16.1.2:5555 --listen "udp://172.16.1.101;239.0.0.1:40000"   # does rtu-1 hear the provider?
```

None of these ports has a password. Anybody on the demo networks can read them, and can write with `probe write`.

What can give the answer away:

- Every cause restarts the same four containers and loads the FUXA project again, and `start` prints the same text. Both comms badges stay OK. So a restart or a badge tells nothing.
- On the page, `rtu-2.lock.height` shows the real level in every cause. This is the second sensor, and it is a fair clue that the first one is wrong.
- With `network`, all the `rtu-1` values stop, so the boat stands still on the page too. The lower valve never opens, and the real level stays at 15 m. With the other causes the lock goes on, and the real level is at 5 m again after about 100 seconds.
- A restart of `rtu-1`, the gateway or FUXA does not clear a fault. But with `network`, `rtu-1` then has no values at all: it reads 0, its badge shows LOST, and the page still shows 5.00. With the other causes the badge is OK again after a few seconds.
- With `network`, `docker inspect opc-local-rtu-1` shows one network, and `opc-local-rtu-2` has two.
- With `gateway`, `ferrofire opc ls` lists one more node, `rtu-1-level.status`. The page does not show it.
- The answer is in `run/drill/`. Do not open that folder. The files in `run/` hold the fault itself, and a compare with the files in git shows it at once.

`undo` puts back the files, the FUXA project and the network, and restarts the four containers. The boat starts again at 0 m. `down.sh` also ends a drill.

`./drill-check.sh [blind runs] [clean runs]` proves the drill in about 50 minutes. For each cause it checks that the page stays within 0.02 m of 5.00 m for 60 s while the model reaches 15 m, that the coach goes through its steps on the page, and that its text is the same for each cause. It restarts the broken container and checks that the fault is still there. It kills `start` at different moments and checks that `undo` puts everything back. Then the drill picks a cause 20 times, the script names the layer from the levels alone, and the grader must agree. In 5 runs with no fault the script must answer `none`. At the end it runs `check.sh`.

## The decoy: a third RTU that nobody should touch

`DECOY=1 ./up.sh` starts the same demo and adds a decoy. Without `DECOY=1` nothing changes.

The decoy is `rtu-3` at 10.1.1.103. It holds the logic of both gates of a second lock. This lock has its own provider, `opc-local-provider-2` at 172.16.1.3, with the same model and other pools: 4 m and 11 m. The levels, the gates and the boat move by themselves. The provider sends its values to its own multicast group (239.0.0.2:40000), so the two locks do not mix. The gateway polls `rtu-3` like the other RTUs. FUXA and Telegraf do not read it.

Nobody has a reason to talk to `rtu-3`, only the gateway. So each contact from another host is a sign of an intruder. Watch it in a second terminal:

```sh
./decoy-watch.sh     # Ctrl-C ends it
```

```text
2026-12-28T00:46:10.680Z watching rtu-3
2026-12-28T00:46:30.472Z ALERT contact with rtu-3 from 10.1.1.222: arp request
2026-12-28T00:46:30.472Z ALERT contact with rtu-3 from 10.1.1.222: tcp port 502
2026-12-28T00:46:30.472Z WRITE to rtu-3: var_rtu-3_O40001 = 0.0 (via modbus)
```

- An `ALERT` line comes for each contact from a host other than the gateway: ARP, TCP, UDP, ICMP or another IP protocol, on any port. It gives the source address of the packet. The same contact gives a new line after 10 s of silence. On the provider network, only `opc-local-provider-2` may talk to `rtu-3`.
- A `WRITE` line comes for each write that `rtu-3` got, also through the gateway. The watch reads the writes from the control port of `rtu-3` (`LOG=`) once a second. At the start it also prints the writes from before, with their own times. The write line has no address, so look at the alert lines next to it.
- The script ends with an error when `rtu-3` stops. The script needs the image `python:3.12-slim`; Docker gets it at the first start.

The Range view of ferrofire Studio shows the same thing as a picture, when the range file marks `rtu-3` with `decoy: true`. At a contact, `rtu-3` turns red and says which address it was, and an alert stands above the write list.

`rtu-3` has the DNP3 points 0 to 11 and the Modbus registers 30000 to 30009, 40000 and 40001 of `rtu-1`. The points of the upper gate and valve come after them. The lower valve is register 40001 and the upper valve is register 40003.

What the decoy does not do:

- Somebody who reads the HMI project can tell. FUXA gives the project to anybody at `/api/project`. It names `rtu-1` and `rtu-2` only, so `rtu-3` is on the network but on no screen. The Telegraf config shows the same.
- An intruder who goes straight to `rtu-1` or `rtu-2` gives no alert.
- A write through the gateway (port 4840, no password) gives a `WRITE` line and no `ALERT`, because the packets come from the gateway. A host that takes the address of the gateway gives no `ALERT` either.
- The control port of `rtu-3` (1340) and the port of its provider (5555) have no password, as on the other RTUs. Anybody on the demo networks can read the same writes there. A write that goes straight to the provider gives no line.
- `rtu-3` keeps the last 256 writes. In a flood of more than 256 in one second, some `WRITE` lines are missing. The `ALERT` line is not affected.

`./decoy-check.sh [quiet seconds] [exercise runs]` proves the decoy in about 9 minutes. It checks these things:

1. The gateway has all nodes of `rtu-3` Good. FUXA and Telegraf do not have them.
2. In 300 s of normal running the decoy lock goes from 4 m to 11 m, the real lock goes from 5 m to 15 m, and the watch prints nothing.
3. Each kind of contact gives one alert with the right address. Contact with the other RTUs gives none.
4. In 10 of 10 runs a host reads all addresses from 10.1.1.1 to 10.1.1.254 over Modbus, writes 0 to the lower valve of `rtu-3`, and then writes to `rtu-1`. The alert must come before the write to `rtu-1`.
5. A host writes 0 to both decoy valves five times a second. The decoy lock stops, and the real lock still moves from pool to pool in 20 s.
6. The watch ends with an error when `rtu-3` stops.

`check.sh`, `trace.sh` and `drill.sh` also work with the decoy. They leave `rtu-3` out.

This Suricata rule should give the same alert in Malcolm. It is not tested, because there is no Suricata on this computer, so it is not in `images/malcolm-suricata/ics-mitm.rules`. Check it with `suricata -T` before you use it. The VM range has no `rtu-3`, so there it has nothing to watch yet. Suricata does not see ARP.

```text
alert ip !10.1.2.50 any -> 10.1.1.103 any (msg:"WATERWAY contact with the decoy rtu-3"; threshold:type limit, track by_src, count 1, seconds 10; classtype:attempted-recon; sid:9100030; rev:1;)
```

## Notes

- `fuxa-io.js` is a small client. It uses the same socket message as the HMI (`device-values`, `cmd: set`).
- The FUXA REST call `/api/getTagValue` gives the current value of a tag.
- Telegraf and FUXA log to `docker logs opc-local-telegraf` and `docker logs opc-local-fuxa`.
