'use strict';
// Loopback-only RTSP/H.264 relay. The capability is the complete URL path.
const net = require('node:net');
const crypto = require('node:crypto');

const MAX_UNIT = 640000, MAX_NALS = 1024, MAX_HEADERS = 8192;
const MAX_BODY = 4096, MAX_INPUT = 65539 + MAX_HEADERS + MAX_BODY;
const MAX_PENDING = 2 * 1024 * 1024, PAYLOAD = 1200;
const PUBLIC = 'OPTIONS, DESCRIBE, SETUP, PLAY, PAUSE, GET_PARAMETER, TEARDOWN';
const STATUS = {
  200:'OK', 400:'Bad Request', 404:'Not Found', 405:'Method Not Allowed',
  454:'Session Not Found', 455:'Method Not Valid in This State', 461:'Unsupported Transport'
};
const random32 = () => crypto.randomBytes(4).readUInt32BE();

function splitAnnexB(data) {
  if (!Buffer.isBuffer(data) || data.length > MAX_UNIT || data.length < 5) return null;
  const start = i => data[i] === 0 && data[i+1] === 0
    ? data[i+2] === 1 ? 3 : data[i+2] === 0 && data[i+3] === 1 ? 4 : 0 : 0;
  let prefix = start(0);
  if (!prefix) return null;
  const nals = [];
  for (let at = prefix, i = at; ; i++) {
    const next = i < data.length ? start(i) : 0;
    if (i !== data.length && !next) continue;
    if (i === at || nals.length >= MAX_NALS) return null;
    const nal = data.subarray(at, i), type = nal[0] & 31;
    if ((nal[0] & 0x80) || type === 0 || type > 23 ||
        ((type === 7 || type === 8) && nal.length > 4096)) return null;
    nals.push(nal);
    if (!next) return nals;
    at = i + next;
    i = at - 1;
  }
}

// RFC 6184 non-interleaved mode: a single NAL or FU-A fragments.
function payloads(nals) {
  const result = [];
  for (const nal of nals) {
    if (nal.length <= PAYLOAD) { result.push(nal); continue; }
    const header = (nal[0] & 0xe0) | 28, type = nal[0] & 31;
    for (let pos = 1; pos < nal.length;) {
      const end = Math.min(pos + PAYLOAD - 2, nal.length);
      const part = Buffer.allocUnsafe(2 + end - pos);
      part[0] = header;
      part[1] = type | (pos === 1 ? 0x80 : 0) | (end === nal.length ? 0x40 : 0);
      nal.copy(part, 2, pos, end);
      result.push(part);
      pos = end;
    }
  }
  return result;
}

function interleaved(channel, data) {
  const header = Buffer.allocUnsafe(4);
  header[0] = 0x24; header[1] = channel; header.writeUInt16BE(data.length, 2);
  return Buffer.concat([header, data]);
}

// Compound RTCP sender report and SDES CNAME, for receivers that use RTCP timing.
function senderReport(client, timestamp) {
  const cname = Buffer.from('quant@localhost');
  const sr = Buffer.alloc(28), sdes = Buffer.alloc(12 + Math.ceil(cname.length / 4) * 4);
  sr[0] = 0x80; sr[1] = 200; sr.writeUInt16BE(6, 2); sr.writeUInt32BE(client.ssrc, 4);
  const ms = Date.now(), seconds = Math.floor(ms / 1000) + 2208988800;
  sr.writeUInt32BE(seconds >>> 0, 8);
  sr.writeUInt32BE(Math.floor((ms % 1000) * 0x100000000 / 1000), 12);
  sr.writeUInt32BE(timestamp, 16);
  sr.writeUInt32BE(client.packets >>> 0, 20); sr.writeUInt32BE(client.octets >>> 0, 24);
  sdes[0] = 0x81; sdes[1] = 202; sdes.writeUInt16BE(sdes.length / 4 - 1, 2);
  sdes.writeUInt32BE(client.ssrc, 4); sdes[8] = 1; sdes[9] = cname.length; cname.copy(sdes, 10);
  return interleaved(client.channel + 1, Buffer.concat([sr, sdes]));
}

function createRelay({port, token, onState = () => {}}) {
  if (!Number.isInteger(port) || port < 1024 || port > 65535 ||
      typeof token !== 'string' || !/^[0-9a-f]{48}$/.test(token) || typeof onState !== 'function')
    throw new TypeError('Invalid RTSP relay configuration');
  const base = `rtsp://127.0.0.1:${port}/${token}`;
  const path = '/' + token, track = path + '/trackID=0';
  const sdp = [
    'v=0', 'o=- 0 0 IN IP4 127.0.0.1', 's=QUANT Camera', 'c=IN IP4 127.0.0.1',
    't=0 0', 'a=control:*', 'm=video 0 RTP/AVP 96', 'a=rtpmap:96 H264/90000',
    'a=fmtp:96 packetization-mode=1', 'a=control:trackID=0', ''
  ].join('\r\n');
  const clients = new Set(), started = process.hrtime.bigint(), timestampBase = random32();
  let state, closed = false, sps = null, pps = null, lastTick = -1;
  const server = net.createServer(socket => {
    if (closed) { socket.destroy(); return; }
    const client = {
      socket, input:Buffer.alloc(0), session:null, channel:0, playing:false, closing:false,
      needKey:true, seq:random32() & 65535, ssrc:random32(), packets:0, octets:0, reportAt:0
    };
    clients.add(client);
    socket.setNoDelay(true);
    socket.setTimeout(15000, () => socket.destroy());
    socket.on('error', () => socket.destroy());
    socket.on('close', () => { clients.delete(client); updatePlaying(); });
    socket.on('data', data => receive(client, data));
  });
  server.maxConnections = 8;
  function emit(next) {
    if (closed || state === next) return;
    state = next;
    onState(next);
  }
  function updatePlaying() {
    if (closed || (state !== 'ready' && state !== 'playing')) return;
    emit([...clients].some(c => c.playing && !c.closing && !c.socket.destroyed) ? 'playing' : 'ready');
  }
  function drop(c) {
    c.closing = true; c.playing = false;
    c.socket.destroy();
    updatePlaying();
  }
  function write(c, data) {
    if (c.closing || c.socket.destroyed || c.socket.writableEnded) return false;
    if (c.socket.writableLength + data.length > MAX_PENDING) { drop(c); return false; }
    c.socket.write(data);
    return true;
  }
  function response(c, seq, code, headers = {}, body = '') {
    const bytes = Buffer.from(body);
    const lines = [`RTSP/1.0 ${code} ${STATUS[code]}`, `CSeq: ${seq}`,
      ...Object.entries(headers).map(([k,v]) => `${k}: ${v}`), `Content-Length: ${bytes.length}`, '', ''];
    return write(c, Buffer.concat([Buffer.from(lines.join('\r\n')), bytes]));
  }
  function targetPath(target) {
    const authority = `rtsp://127.0.0.1:${port}`;
    return target.startsWith(authority + '/') ? target.slice(authority.length)
      : target.startsWith('/') ? target : '';
  }
  function request(c, head) {
    const lines = head.split('\r\n'), first = /^([A-Z_]{1,24}) ([^\x00-\x20\x7f]{1,2048}) RTSP\/1\.0$/.exec(lines.shift());
    if (!first) return null;
    const headers = Object.create(null);
    for (const line of lines) {
      const match = /^([A-Za-z0-9-]+):[ \t]*([^\x00-\x08\x0a-\x1f\x7f]*)$/.exec(line);
      if (!match) return null;
      const key = match[1].toLowerCase();
      if (Object.hasOwn(headers, key)) return null;
      headers[key] = match[2].trim();
    }
    const seq = headers.cseq, length = headers['content-length'] || '0';
    if (!/^\d{1,10}$/.test(seq || '') || Number(seq) > 2147483647 ||
        !/^\d{1,5}$/.test(length) || Number(length) > MAX_BODY) return null;
    return {method:first[1], target:first[2], headers, seq, length:Number(length)};
  }
  function handle(c, req) {
    const {method, target, headers, seq} = req, pathname = targetPath(target);
    const aggregate = pathname === path || pathname === path + '/';
    if (!aggregate && pathname !== track) { response(c, seq, 404); return; }
    if (method === 'OPTIONS') { response(c, seq, 200, {Public:PUBLIC}); return; }
    if (method === 'DESCRIBE') {
      if (!aggregate) { response(c, seq, 404); return; }
      response(c, seq, 200, {'Content-Type':'application/sdp', 'Content-Base':base + '/'}, sdp);
      return;
    }
    if (method === 'SETUP') {
      if (pathname !== track) { response(c, seq, 404); return; }
      if (c.playing) { response(c, seq, 455); return; }
      if (c.session && (headers.session || '').split(';')[0] !== c.session) { response(c, seq, 454); return; }
      const transport = headers.transport || '', parts = transport.split(';').map(x => x.trim());
      const channel = parts.find(x => /^interleaved=/i.test(x))?.match(/^interleaved=(\d{1,3})-(\d{1,3})$/i);
      if (parts[0]?.toUpperCase() !== 'RTP/AVP/TCP' || parts.some(x => /^multicast$/i.test(x)) ||
          !channel || Number(channel[1]) > 254 || Number(channel[1]) % 2 !== 0 ||
          Number(channel[2]) !== Number(channel[1]) + 1) { response(c, seq, 461); return; }
      c.channel = Number(channel[1]);
      c.session ||= crypto.randomBytes(8).toString('hex');
      response(c, seq, 200, {Session:c.session,
        Transport:`RTP/AVP/TCP;unicast;interleaved=${c.channel}-${c.channel+1};ssrc=${c.ssrc.toString(16).padStart(8,'0')}`});
      return;
    }
    if (!['PLAY','PAUSE','GET_PARAMETER','TEARDOWN'].includes(method)) {
      response(c, seq, 405, {Allow:PUBLIC}); return;
    }
    if (!c.session || (headers.session || '').split(';')[0] !== c.session) { response(c, seq, 454); return; }
    if (method === 'PLAY') {
      if (!c.playing) { c.playing = true; c.needKey = true; c.reportAt = 0; }
      c.socket.setTimeout(0);
      response(c, seq, 200, {Session:c.session, Range:'npt=0.000-'});
      updatePlaying();
    } else if (method === 'PAUSE') {
      c.playing = false; c.needKey = true; c.socket.setTimeout(15000);
      response(c, seq, 200, {Session:c.session}); updatePlaying();
    } else if (method === 'TEARDOWN') {
      response(c, seq, 200, {Session:c.session});
      c.playing = false; c.closing = true; updatePlaying(); c.socket.end();
    } else response(c, seq, 200, {Session:c.session});
  }
  function receive(c, data) {
    if (c.closing) return;
    if (c.input.length + data.length > MAX_INPUT) { drop(c); return; }
    c.input = c.input.length ? Buffer.concat([c.input, data]) : data;
    while (c.input.length && !c.closing) {
      // Clients may send RTCP receiver reports over the negotiated TCP channel.
      if (c.input[0] === 0x24) {
        if (c.input.length < 4) return;
        const size = 4 + c.input.readUInt16BE(2);
        if (c.input.length < size) return;
        c.input = c.input.subarray(size); continue;
      }
      const end = c.input.indexOf('\r\n\r\n');
      if (end < 0) { if (c.input.length > MAX_HEADERS) drop(c); return; }
      if (end > MAX_HEADERS) { drop(c); return; }
      const req = request(c, c.input.toString('latin1', 0, end));
      if (!req) { drop(c); return; }
      const size = end + 4 + req.length;
      if (c.input.length < size) return;
      c.input = c.input.subarray(size);
      handle(c, req);
    }
  }
  function reset() {
    sps = pps = null;
    for (const c of clients) c.needKey = true;
  }
  function push(data) {
    if (closed) return;
    const nals = splitAnnexB(data);
    if (!nals) { reset(); return; }
    let idr = false, delta = false, changed = false;
    for (const nal of nals) {
      const type = nal[0] & 31;
      if (type === 5) idr = true;
      if (type === 1) delta = true;
      if (type === 7 && (!sps || !sps.equals(nal))) { sps = Buffer.from(nal); changed = true; }
      if (type === 8 && (!pps || !pps.equals(nal))) { pps = Buffer.from(nal); changed = true; }
    }
    if (changed) for (const c of clients) c.needKey = true;
    if (idr === delta || !sps || !pps) { if (idr === delta) reset(); return; }
    const playing = [...clients].filter(c => c.playing && !c.closing && (!c.needKey || idr));
    if (!playing.length) return;
    // Keep an AUD first and put the current parameter sets before the IDR.
    let units = nals;
    if (idr) {
      const rest = nals.filter(n => ![7,8].includes(n[0] & 31));
      const aud = rest[0] && (rest[0][0] & 31) === 9 ? rest.shift() : null;
      units = [...(aud ? [aud] : []), sps, pps, ...rest];
    }
    const parts = payloads(units);
    const tick = Number((process.hrtime.bigint() - started) * 90000n / 1000000000n);
    lastTick = Math.max(lastTick + 1, tick);
    const timestamp = (timestampBase + lastTick) >>> 0, now = Date.now();
    for (const c of playing) {
      const packets = [];
      for (let i = 0; i < parts.length; i++) {
        const part = parts[i], packet = Buffer.allocUnsafe(16 + part.length);
        packet[0] = 0x24; packet[1] = c.channel; packet.writeUInt16BE(12 + part.length, 2);
        packet[4] = 0x80; packet[5] = 96 | (i === parts.length - 1 ? 0x80 : 0);
        packet.writeUInt16BE(c.seq, 6); c.seq = (c.seq + 1) & 65535;
        packet.writeUInt32BE(timestamp, 8); packet.writeUInt32BE(c.ssrc, 12); part.copy(packet, 16);
        c.packets++; c.octets += part.length; packets.push(packet);
      }
      if (now >= c.reportAt) { packets.push(senderReport(c, timestamp)); c.reportAt = now + 5000; }
      if (write(c, Buffer.concat(packets))) c.needKey = false;
    }
  }
  function close() {
    if (closed) return;
    closed = true;
    for (const c of clients) { c.closing = true; c.socket.destroy(); }
    server.close();
    reset();
  }
  server.on('listening', () => { if (closed) server.close(); else emit('ready'); });
  server.on('error', err => {
    if (closed) return;
    for (const c of clients) { c.closing = true; c.socket.destroy(); }
    emit(err.code === 'EADDRINUSE' ? 'busy' : 'error');
  });
  server.listen({host:'127.0.0.1', port, exclusive:true});
  return {push, reset, close};
}

module.exports = {createRelay};
