# ferrofire opc on "the rig": evidence

Run date 2026-12-12. Experiment waterway, DNP3 variant. The opc VM runs `ferrofire opc` as opcua-gateway.service.
The RTUs run the ferrofire field device. FUXA is on the scada-server at http://10.1.2.71:1881/.

| File | What it shows |
| --- | --- |
| 01-fuxa-live.png | FUXA lock view with live values, 2x PNG |
| 02-fuxa-gate-write-rtu2.txt | A FUXA write to rtu-2.uppergate.open reaches the RTU field device |
| 03-outage-rtu1-down.png, 03-outage-fuxa.txt, 03-outage-opc.txt | rtu-1 field device stopped: OPC nodes go BadCommunicationError, FUXA freezes the last value |
| 04-outage-recovered.png | After the restart the values move again, with no FUXA or gateway restart |
| 05-influx.txt | Telegraf points in InfluxDB: 18 node ids, a gap for rtu-1 during the outage |
| 06-opc-vm.txt | Service state, `ferrofire opc ls` and `read`, journal check |
| 05-fuxa-after.png | FUXA after the test |

The scripts `shoot.py` and `fuxa_io.py` run in the Playwright container on the Lima VM.
The VM needs a host tap on the SCADA vlan to reach FUXA:
`mm namespace waterway tap create SCADA bridge phenix ip 10.1.2.200/24 wwtap`.
Delete the tap when done.
