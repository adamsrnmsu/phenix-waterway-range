// FUXA client over its socket (the same path the HMI uses). Run in the fuxa container:
//   get            -> JSON {tagId: value} of device d_opc (the HMI's `device-values get`)
//   set <id> <val> -> `device-values` cmd set, as the HMI button does
const { io } = require('socket.io-client');
const [cmd, id, val] = process.argv.slice(2);
const s = io('http://127.0.0.1:1881');
const done = (code, out) => { if (out !== undefined) console.log(out); s.close(); process.exit(code); };
setTimeout(() => done(2, 'timeout'), 8000);
s.on('connect', () => {
  if (cmd === 'set') {
    s.emit('device-values', { cmd: 'set', var: { source: 'd_opc', id, value: Number(val) } });
    setTimeout(() => done(0, 'sent'), 500);
  } else s.emit('device-values', 'get');
});
s.on('device-values', (m) => {
  if (cmd !== 'get' || m.id !== 'd_opc') return;
  const o = {}; for (const v of m.values || []) o[v.id] = v.value;
  done(0, JSON.stringify(o));
});
