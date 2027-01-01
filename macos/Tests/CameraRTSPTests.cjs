'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const net = require('node:net');
const {once} = require('node:events');
const {setTimeout:delay} = require('node:timers/promises');
const {createRelay} = require(process.argv[2] || '../../ui/mac-rtsp.cjs');

const token = 'ab'.repeat(24);
const sps = Buffer.from([0x67,66,192,31,0x44]), pps = Buffer.from([0x68,0x22,0x33]);
const idr = Buffer.concat([Buffer.from([0x65]), Buffer.alloc(4100, 0x55)]);
const delta = Buffer.from([0x41,0x32,0x22]);
const annex = (...nals) => Buffer.concat(nals.flatMap((nal,i) =>
  [Buffer.from(i % 2 ? [0,0,1] : [0,0,0,1]), nal]));

async function listen() {
  const server = net.createServer();
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return server;
}
async function fixture(t) {
  const reservation = await listen(), port = reservation.address().port;
  await new Promise(resolve => reservation.close(resolve));
  const states = [];
  let ready;
  const started = new Promise(resolve => { ready = resolve; });
  const relay = createRelay({port, token, onState:s => { states.push(s); ready(s); }});
  t.after(() => relay.close());
  assert.equal(await started, 'ready');
  return {relay, port, states, url:`rtsp://127.0.0.1:${port}/${token}`};
}

// Decode the RTSP responses and '$' interleaved frames even when TCP splits or
// coalesces them. Tests use the wire format independently of the relay code.
async function connect(t, port) {
  const socket = net.connect(port, '127.0.0.1');
  t.after(() => socket.destroy());
  let input = Buffer.alloc(0), seq = 0, ended = false;
  const queue = [], waiters = [];
  function deliver(message) {
    const waiter = waiters.shift();
    if (waiter) { clearTimeout(waiter.timer); waiter.resolve(message); }
    else queue.push(message);
  }
  socket.on('data', data => {
    input = Buffer.concat([input,data]);
    while (input.length) {
      if (input[0] === 0x24) {
        if (input.length < 4) return;
        const length = input.readUInt16BE(2);
        if (input.length < 4 + length) return;
        deliver({channel:input[1], data:Buffer.from(input.subarray(4,4+length))});
        input = input.subarray(4+length);
      } else {
        const end = input.indexOf('\r\n\r\n');
        if (end < 0) return;
        const lines = input.toString('latin1',0,end).split('\r\n');
        const status = Number(lines.shift().split(' ')[1]);
        const headers = Object.fromEntries(lines.map(line => {
          const colon = line.indexOf(':');
          return [line.slice(0,colon).toLowerCase(),line.slice(colon+1).trim()];
        }));
        const length = Number(headers['content-length'] || 0);
        if (input.length < end+4+length) return;
        deliver({status,headers,body:input.toString('utf8',end+4,end+4+length)});
        input = input.subarray(end+4+length);
      }
    }
  });
  socket.on('error', () => {});
  socket.on('close', () => {
    ended = true;
    for (const w of waiters.splice(0)) { clearTimeout(w.timer); w.reject(Error('Socket closed')); }
  });
  await once(socket, 'connect');
  function next() {
    if (queue.length) return Promise.resolve(queue.shift());
    if (ended) return Promise.reject(Error('Socket closed'));
    return new Promise((resolve,reject) => {
      const w = {resolve,reject};
      w.timer = setTimeout(() => {
        const i = waiters.indexOf(w);
        if (i >= 0) waiters.splice(i,1);
        reject(Error('Timed out waiting for RTSP data'));
      }, 2000);
      waiters.push(w);
    });
  }
  function wire(method, url, headers = {}, body = '') {
    return Buffer.from(`${method} ${url} RTSP/1.0\r\nCSeq: ${++seq}\r\n` +
      Object.entries(headers).map(([k,v]) => `${k}: ${v}\r\n`).join('') +
      `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n` + body);
  }
  async function send(method, url, headers, body) {
    socket.write(wire(method,url,headers,body));
    return next();
  }
  return {socket, queue, next, wire, send};
}
async function play(client, url, channel = 0) {
  const setup = await client.send('SETUP',url + '/trackID=0',
    {Transport:`RTP/AVP/TCP;unicast;interleaved=${channel}-${channel+1}`});
  assert.equal(setup.status, 200);
  assert.match(setup.headers.transport, new RegExp(`interleaved=${channel}-${channel+1}(?:;|$)`));
  const session = setup.headers.session;
  assert.ok(session);
  const started = await client.send('PLAY',url,{Session:session});
  assert.equal(started.status, 200);
  return session;
}
async function accessUnit(client, channel = 0) {
  const rtp = [], other = [];
  for (;;) {
    const frame = await client.next();
    assert.equal(typeof frame.status, 'undefined');
    if (frame.channel === channel+1) { other.push(frame.data); continue; }
    assert.equal(frame.channel, channel);
    const p = frame.data;
    assert.equal(p[0], 0x80);
    assert.equal(p[1] & 0x7f, 96);
    if (rtp.length) {
      assert.equal(p.readUInt16BE(2), (rtp.at(-1).readUInt16BE(2)+1)&65535);
      assert.equal(p.readUInt32BE(4), rtp[0].readUInt32BE(4));
      assert.equal(p.readUInt32BE(8), rtp[0].readUInt32BE(8));
    }
    rtp.push(p);
    if (p[1] & 0x80) break;
  }
  const nals = [];
  let fragments = null;
  for (const p of rtp) {
    const bytes = p.subarray(12), type = bytes[0] & 31;
    if (type !== 28) { assert.equal(fragments,null); nals.push(bytes); continue; }
    const start = bytes[1] & 0x80, end = bytes[1] & 0x40;
    if (start) {
      assert.equal(fragments,null);
      fragments = [Buffer.from([(bytes[0]&0xe0)|(bytes[1]&31)])];
    }
    assert.ok(fragments);
    fragments.push(bytes.subarray(2));
    if (end) { nals.push(Buffer.concat(fragments)); fragments = null; }
  }
  assert.equal(fragments,null);
  return {nals, rtp, other};
}

test('loopback capability, split/pipelined requests, FU-A, state, reset and parameter changes', async t => {
  const {relay,port,states,url} = await fixture(t);
  const client = await connect(t,port);
  assert.equal((await client.send('OPTIONS',`rtsp://127.0.0.1:${port}/`)).status,404);
  assert.equal((await client.send('DESCRIBE',url + 'wrong')).status,404);
  assert.equal((await client.send('OPTIONS','*')).status,404);
  const describe = client.wire('DESCRIBE',url,{Accept:'application/sdp'});
  const options = client.wire('OPTIONS',url);
  client.socket.write(describe.subarray(0,11));
  client.socket.write(Buffer.concat([describe.subarray(11),options]));
  const sdp = await client.next();
  assert.equal(sdp.status,200);
  assert.equal(sdp.headers['content-base'],url + '/');
  assert.match(sdp.body,/a=rtpmap:96 H264\/90000/);
  assert.match(sdp.body,/a=fmtp:96 packetization-mode=1/);
  assert.equal((await client.next()).status,200);
  assert.equal((await client.send('SETUP',url + '/trackID=0',{Transport:'RTP/AVP;unicast;client_port=4000-4001'})).status,461);
  assert.equal((await client.send('PLAY',url,{Session:'wrong'})).status,454);
  const session = await play(client,url,4);
  assert.deepEqual(states,['ready','playing']);
  // A split interleaved receiver report followed by a keepalive.
  const report = Buffer.from([0x24,5,0,4,0x80,201,0,0]);
  client.socket.write(report.subarray(0,3));
  client.socket.write(Buffer.concat([report.subarray(3),client.wire('GET_PARAMETER',url,{Session:session},'ping')]));
  assert.equal((await client.next()).status,200);
  relay.push(annex(delta)); // No decoder recovery point yet.
  await delay(30);
  assert.equal(client.queue.length,0);
  relay.push(annex(sps,pps,idr));
  const key = await accessUnit(client,4);
  assert.deepEqual(key.nals,[sps,pps,idr]);
  assert.ok(key.rtp.length > 3); // FU-A
  // The initial compound RTCP packet may follow the marker.
  const sr = await client.next();
  assert.equal(sr.channel,5);
  assert.equal(sr.data[1],200);
  relay.push(annex(delta));
  assert.deepEqual((await accessUnit(client,4)).nals,[delta]);
  relay.reset();
  relay.push(annex(delta));
  await delay(30);
  assert.equal(client.queue.length,0);
  const sps2 = Buffer.from([0x67,66,192,31,0x55]);
  relay.push(annex(sps2,pps,idr));
  assert.deepEqual((await accessUnit(client,4)).nals,[sps2,pps,idr]);
  // An in-band resolution change gates predictive frames until a new IDR.
  const sps3 = Buffer.from([0x67,66,192,31,0x66]);
  relay.push(annex(sps3,pps,delta));
  await delay(30);
  assert.equal(client.queue.length,0);
  relay.push(annex(idr));
  assert.deepEqual((await accessUnit(client,4)).nals,[sps3,pps,idr]);
  const teardown = await client.send('TEARDOWN',url,{Session:session});
  assert.equal(teardown.status,200);
  assert.deepEqual(states,['ready','playing','ready']);
});

test('each client starts at an IDR and closing the relay drops incomplete sockets', async t => {
  const {relay,port,states,url} = await fixture(t);
  const a = await connect(t,port), b = await connect(t,port);
  await play(a,url);
  relay.push(annex(sps,pps,idr));
  await accessUnit(a); await a.next(); // RTCP
  await play(b,url,2);
  relay.push(annex(delta));
  assert.deepEqual((await accessUnit(a)).nals,[delta]);
  await delay(30);
  assert.equal(b.queue.length,0);
  relay.push(annex(sps,pps,idr));
  assert.deepEqual((await accessUnit(a)).nals,[sps,pps,idr]);
  assert.deepEqual((await accessUnit(b,2)).nals,[sps,pps,idr]);
  const incomplete = await connect(t,port);
  incomplete.socket.write('DESCRIBE ');
  const closed = Promise.all([a,b,incomplete].map(c => new Promise(resolve => c.socket.once('close',resolve))));
  relay.close(); relay.close();
  await closed;
  assert.deepEqual(states,['ready','playing']);
});

test('malformed input is bounded and does not expose a stream', async t => {
  const {relay,port,url} = await fixture(t);
  const client = await connect(t,port);
  await play(client,url);
  relay.push(annex(sps,pps,idr));
  await accessUnit(client); await client.next();
  relay.push(Buffer.from([0,0,1,0])); // Discontinuity resets the keyframe gate.
  relay.push(annex(delta));
  await delay(30);
  assert.equal(client.queue.length,0);
  const bad = await connect(t,port);
  const closed = new Promise(resolve => bad.socket.once('close',resolve));
  bad.socket.write(`DESCRIBE ${url} RTSP/1.0\r\nCSeq: 1\r\nContent-Length: 99999\r\n\r\n`);
  await closed;
  relay.push(annex(sps,pps,idr));
  assert.deepEqual((await accessUnit(client)).nals,[sps,pps,idr]);
});

test('invalid configuration and occupied port are reported', async t => {
  assert.throws(() => createRelay({port:80,token}),TypeError);
  assert.throws(() => createRelay({port:12345,token:'../secret'}),TypeError);
  const server = await listen();
  t.after(() => server.close());
  let resolve;
  const state = new Promise(r => { resolve = r; });
  const relay = createRelay({port:server.address().port,token,onState:resolve});
  t.after(() => relay.close());
  assert.equal(await state,'busy');
});

test('pause gates media and a slow client cannot grow the send queue indefinitely', async t => {
  const {relay,port,states,url} = await fixture(t);
  const client = await connect(t,port), session = await play(client,url);
  assert.equal((await client.send('PAUSE',url,{Session:session})).status,200);
  assert.deepEqual(states,['ready','playing','ready']);
  relay.push(annex(sps,pps,idr));
  assert.equal((await client.send('PLAY',url,{Session:session})).status,200);
  client.socket.pause();
  const large = Buffer.concat([Buffer.from([0x65]), Buffer.alloc(630000,0x55)]);
  for (let i=0; i<12 && states.at(-1)==='playing'; i++) relay.push(annex(sps,pps,large));
  assert.equal(states.at(-1),'ready');
});
