"""FUXA socket client (the HMI path): get | set <tagId> <value>. Run in the Playwright container on the rig."""
import sys, time, socketio
cmd = sys.argv[1]; sio = socketio.Client(); out = {}
@sio.on('device-values')
def dv(m):
    if m.get('id') == 'd_opc': out.update({v['id']: v['value'] for v in m.get('values', [])})
sio.on('*', lambda e, *a: print('EV', e, str(a)[:150]))
sio.connect('http://10.1.2.71:1881')
if cmd == 'set':
    sio.emit('device-values', {'cmd': 'set', 'var': {'source': 'd_opc', 'id': sys.argv[2], 'value': float(sys.argv[3])}}); time.sleep(1); print('sent')
else:
    sio.emit('device-values', 'get'); time.sleep(3); print(out)
sio.disconnect()
