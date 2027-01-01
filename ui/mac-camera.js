// Browser encoders may return length-prefixed AVC and a separate avcC
// description. Convert that form only, keeping Annex B on the zero-copy path.
function makeAVCNormalizer() {
  let params = null, field = 0;
  return function normalize(bytes, key, metadata) {
    const config = metadata?.decoderConfig;
    if (config?.description) {
      // An AVCDecoderConfigurationRecord carries parameter sets separately
      // and specifies the number of bytes in each NAL length field.
      const desc = config.description;
      const data = ArrayBuffer.isView(desc)
        ? new Uint8Array(desc.buffer, desc.byteOffset, desc.byteLength)
        : new Uint8Array(desc);
      if (data.length < 11 || data[0] !== 1 || data[1] !== 66 || (data[5] & 31) !== 1) throw Error('avc-config');
      field = 1 + (data[4] & 3);
      if (field === 3) throw Error('avc-length');
      let offset = 6;
      params = [7, 8].map(kind => {
        if (kind === 8 && data[offset++] !== 1) throw Error('avc-pps');
        const size = 256 * data[offset] + data[offset + 1];
        offset += 2;
        if (!(size >= 4 && offset + size <= data.length) || (data[offset] & 31) !== kind) throw Error('avc-params');
        const nal = data.slice(offset, offset + size);
        offset += size;
        return nal;
      });
    } else if (config) {
      params = null;
    }
    if (!params) return bytes;
    const units = key ? [...params] : [];
    for (let i = 0; i < bytes.length;) {
      if (i + field > bytes.length || units.length > 8200) throw Error('avc-length');
      let n = 0;
      for (let j = 0; j < field; j++) n = n * 256 + bytes[i++];
      if (!n || i + n > bytes.length) throw Error('avc-length');
      const kind = bytes[i] & 31;
      if (kind !== 7 && kind !== 8) units.push(bytes.subarray(i, i + n));
      i += n;
    }
    const size = units.reduce((sum,nal) => sum + 4 + nal.length, 0);
    if (size > 640000) throw Error('avc-large');
    const result = new Uint8Array(size);
    let at = 0;
    for (const nal of units) {
      result[at + 3] = 1;
      result.set(nal, at + 4);
      at += 4 + nal.length;
    }
    return result;
  };
}

// An Annex B key must be independently decodable after a rotation or a lost
// upload. Check the first slice here. The native decoder validates every NAL.
function validCameraUnit(bytes, key) {
  if (bytes[0] || bytes[1] || !(bytes[2] === 1 || (!bytes[2] && bytes[3] === 1))) return false;
  let sps = false, pps = false;
  for (let i = 2; i + 1 < bytes.length; i++) {
    if (bytes[i] !== 1 || bytes[i-1] || bytes[i-2]) continue;
    const type = bytes[i+1] & 31;
    if (type === 7) sps = bytes[i+2] === 66;
    if (type === 8) pps = true;
    if (type === 5) return key && sps && pps;
    if (type === 1) return !key && !sps && !pps;
  }
  return false;
}

// Each automatic step budgets a 16:9 stream by its long edge. A camera
// with fewer pixels can spend less. A downshift must never raise the rate.
class CameraQuality {
  constructor(resolution) {
    this.auto = !resolution;
    this.steps = resolution
      ? [2.4,1.85,1.4,1,.75,.5,.36].map(rate => [resolution, rate])
      : [[1920,2.4],[1920,1.85],[1920,1.4],[1280,2.6],[1280,1.75],[1280,1.2],[960,1.55],[720,1.4],[480,1.55]];
    this.level = this.auto ? 3 : 0;
    this.ceiling = 1920;
    this.since = performance.now();
    this.raised = -Infinity;
    this.retry = [];
    this.goodput = this.validUntil = 0;
    this.drain = null;
    this.clear(0);
  }
  clear(after) {
    this.after = after;
    this.samples = this.blocked = 0;
  }
  wait(level) { return level > 3 && level < this.steps.length - 1 ? 950 : 1900; }
  lower(now, steps = 1) {
    // Delay only the failed step. One failed Full HD probe must not keep
    // a recovered connection stuck at a very small size.
    const from = this.level + 1;
    if (now - this.raised < 2000) this.retry[from] = Math.min(8000, 2 * (this.retry[from] || this.wait(from)));
    this.raised = -Infinity;
    this.level = Math.min(this.steps.length - 1, this.level + steps);
    this.since = now;
    this.clear(now + 600);
  }
  // Use only large transfers to estimate headroom for a resolution change.
  // Include periodic keyframes but ignore tiny deltas dominated by latency.
  // Track improvements immediately and smooth isolated slow replies.
  transfer(now, bytes, delay) {
    if (!this.auto || bytes < 32 * 1024 || delay < 1) return;
    const bps = bytes * 8000 / delay;
    this.goodput = now < this.validUntil
      ? Math.max(bps, this.goodput * .75 + bps * .25)
      : bps;
    this.validUntil = now + 4500;
  }
  // Once uploads queue, single round trips underestimate the link capacity.
  // Measure throughput across several slow replies. After a short pause
  // replies arrive together, so skip levels only under sustained pressure.
  pressure(now, bytes, delay, busy, vw, vh) {
    if (!this.auto || !busy || delay < 160) {
      this.drain = null;
      return false;
    }
    const sample = this.drain;
    if (!sample || now - sample.start > 900) {
      this.drain = {start: now, bytes: 0, count: 1};
      return false;
    }
    sample.bytes += bytes;
    const span = now - sample.start;
    if (++sample.count < 3 || span < 160) return false;
    this.drain = null;
    return sample.bytes >= 16 * 1024 && this.fit(now, sample.bytes * 8000 / span * .42, vw, vh, 2000);
  }
  // Keep capacity in reserve for the next keyframe and the following burst.
  fit(now, budget, vw, vh, retry) {
    let target = this.level;
    while (target < this.steps.length - 2 && this.target(vw, vh, target).bitrate > budget) target++;
    if (target === this.level) return false;
    this.lower(now, target - this.level);
    this.retry[target] = Math.max(retry, this.retry[target] || 0);
    return true;
  }
  observe(now, full, vw, vh) {
    if (now < this.after) return;
    if (full) this.blocked++;
    if (++this.samples < 15) return;
    // At low bitrates there is less room for a backlog to drain.
    const tolerance = this.level > 4 ? 2 : 4;
    if (this.blocked > tolerance) return this.lower(now, this.blocked > 8 ? 2 : 1);
    if (this.level && now - this.since >= (this.retry[this.level] || this.wait(this.level))) {
      const current = this.target(vw, vh), next = this.target(vw, vh, this.level - 1);
      const resize = next.width !== current.width || next.height !== current.height;
      if (resize && now < this.validUntil && this.goodput < next.bitrate * 1.35) return this.clear(now);
      this.retry[this.level + 1] = 0;
      this.level--;
      this.since = this.raised = now;
      // Allow the first keyframe at the new size to clear the queue.
      if (resize) return this.clear(now + 350);
    }
    this.clear(now);
  }
  target(vw, vh, level = this.level) {
    const [edge, rate] = this.steps[level];
    // Preserve 4:3 and square cameras. A 1920×1920 request would exceed
    // both the decoder's pixel budget and the level 4.0 block limit.
    const scale = Math.min(1, Math.min(edge, this.ceiling) / Math.max(vw, vh), 1080 / Math.min(vw, vh));
    const width = 2 * Math.floor(vw * scale / 2), height = 2 * Math.floor(vh * scale / 2);
    const budget = this.auto ? Math.min(width * height * 2.6, edge * edge * 9 / 16 * rate) : width * height * rate;
    return {width, height, bitrate: Math.max(220000, Math.round(budget))};
  }
}

// Bounded, ordered uploads. Only actual encoder outputs consume sequence
// numbers. At most three POSTs and five pictures (including inputs) are live.
function startVideoUpload({video, running, send, status, fallback, error, resolution, reset = false}) {
  const pace = new CameraQuality(resolution);
  const queue = [], submitted = [], deadlines = new Set();
  const startupBytes = 64 * 1024, windowBytes = 100 * 1024;
  let controller = new AbortController(), pending = 0, inFlight = 0, pendingBytes = 0;
  let previous = 0, failures = 0, healthy = 0;
  let frames = 0, bytes = 0, since = performance.now();
  let encoder, applied, generation = 0, timer, busy = false;
  let lastStamp = -1, lastKey = -Infinity, requestedKey = -Infinity;
  let forceCanvas = false, canvas, context;
  let preferAVC = false, latency = 'quality';
  const active = () => running() && !controller.signal.aborted;

  function release() {
    generation++;
    clearTimeout(timer);
    submitted.length = 0;
    busy = false;
    if (encoder && encoder.state !== 'closed') encoder.close();
    encoder = null;
  }
  function stop() {
    controller.abort();
    for (const id of deadlines) clearTimeout(id);
    deadlines.clear();
    queue.length = 0;
    release();
  }
  function fail(reason) {
    if (!active()) return;
    stop();
    fallback(reason);
  }
  function recover(reason) {
    if (!active()) return;
    if (++failures > 2) return fail(reason);
    if (reason === 'decoder' || reason === 'bitstream') preferAVC = true;
    if (['timeout','stalled','encoder','input'].includes(reason)) {
      latency = 'realtime';
      forceCanvas = true;
    }
    stop();
    controller = new AbortController();
    reset = true;
    previous = pending = inFlight = pendingBytes = healthy = frames = bytes = 0;
    since = performance.now();
    pace.drain = null;
    if (failures > 1 || reason === 'output') pace.lower(since, 2);
    else pace.clear(since);
  }
  function report(batch, size, start, level) {
    const now = performance.now(), elapsed = now - since, delay = now - start;
    pace.transfer(now, size, delay);
    const vw = video.videoWidth, vh = video.videoHeight;
    if (!healthy) pace.clear(Math.max(now, pace.after));
    const cut = !healthy
      ? size >= startupBytes && delay > 180 && level === pace.level &&
        pace.fit(now, size * 8000 / delay * .35, vw, vh, 3000)
      : pace.pressure(now, size, delay, healthy >= 5 && pending >= 3, vw, vh);
    if (cut) {
      // A bitrate-only change can keep its reference frames. During startup
      // or a resize, start afresh instead of sending stale buffered inputs.
      const next = pace.target(vw, vh);
      if (!healthy || applied?.width !== next.width || applied?.height !== next.height) {
        queue.length = 0;
        release();
      }
    } else if (healthy >= 5 && level === pace.level && delay > 290 && pace.blocked >= 2 &&
               now - pace.since > 600 && pending >= 3) {
      pace.lower(now, delay > 400 ? 2 : 1);
    }
    if (++healthy >= 15) failures = 0;
    frames += batch.length;
    bytes += size;
    if (elapsed >= 1000) {
      const {width, height} = batch.at(-1);
      status(width, height, Math.round(1000 * frames / elapsed), bytes * 8 / elapsed / 1000);
      frames = bytes = 0;
      since = now;
    }
  }
  async function flush() {
    if (!active() || pending >= 3 || !queue.length || (!healthy && pendingBytes >= startupBytes)) return;
    const batch = [], {signal} = controller;
    let size = 0;
    while (queue.length && batch.length < 4 && size + queue[0].packet.length <= 640005) {
      // Avoid stacking large frames behind a slow key. A single valid
      // picture may exceed this window and must still be able to leave.
      if ((pending || size) && pendingBytes + size + queue[0].packet.length > windowBytes) break;
      size += queue[0].packet.length;
      batch.push(queue.shift());
    }
    if (!batch.length) return;
    const start = performance.now(), level = pace.level;
    const headers = {'X-Sequence': String(++seqMedia), 'X-Previous': String(previous)};
    previous = seqMedia;
    if (reset) { headers['X-Reset'] = '1'; reset = false; }
    pending++;
    inFlight += batch.length;
    pendingBytes += size;
    const id = setTimeout(() => { if (!signal.aborted) recover('network'); }, 800);
    deadlines.add(id);
    try {
      const body = batch.length === 1 ? batch[0].packet : new Blob(batch.map(b => b.packet));
      await send('video', body, headers, signal);
      if (!signal.aborted && active()) report(batch, size, start, level);
    } catch (e) {
      if (signal.aborted || !active()) return;
      if (['401','403','404'].includes(e.message)) return error();
      recover(e.message === '415' ? 'decoder' : ['409','429'].includes(e.message) ? 'order' : 'transport');
    } finally {
      clearTimeout(id);
      deadlines.delete(id);
      if (!signal.aborted) { pending--; inFlight -= batch.length; pendingBytes -= size; flush(); }
    }
  }

  // Safari can expose a landscape buffer with a portrait display transform.
  function sample(width, height, timestamp) {
    if (!forceCanvas && video.videoWidth === width && video.videoHeight === height) {
      try {
        const frame = new VideoFrame(video, {timestamp});
        if (frame.codedWidth === width && frame.codedHeight === height && !frame.rotation && !frame.flip) return frame;
        frame.close();
      } catch { forceCanvas = true; }
    }
    if (!canvas) {
      canvas = document.createElement('canvas');
      context = canvas.getContext('2d', {alpha:false});
    }
    if (canvas.width !== width || canvas.height !== height) { canvas.width = width; canvas.height = height; }
    context.drawImage(video, 0, 0, width, height);
    return new VideoFrame(canvas, {timestamp});
  }
  function encoded(chunk, metadata, normalize) {
    const key = chunk.type === 'key';
    if (!submitted.length || (lastKey === -Infinity && !key)) return recover('bitstream');
    // WebKit can dequeue a realtime input without producing output. A later
    // baseline frame retires earlier skipped timestamps, without a gap on the wire.
    const match = submitted.findIndex(ts => Math.abs(ts - chunk.timestamp) < 100);
    if (!(match < 0 && chunk.timestamp < submitted[0] - 100)) submitted.splice(0, Math.max(1, match + 1));
    clearTimeout(timer);
    if (submitted.length) timer = setTimeout(() => recover('stalled'), 450);
    if (chunk.byteLength > 640000) return recover('output');
    try {
      const bytes = new Uint8Array(chunk.byteLength);
      chunk.copyTo(bytes);
      const data = normalize(bytes, key, metadata);
      if (!validCameraUnit(data, key)) return recover('bitstream');
      if (key) lastKey = performance.now();
      if (queue.length >= 3) return recover('network');
      const packet = new Uint8Array(data.length + 5);
      packet[0] = key ? 1 : 2;
      new DataView(packet.buffer).setUint32(1, data.length);
      packet.set(data, 5);
      queue.push({packet, width: applied.width, height: applied.height});
      flush();
    } catch { recover('bitstream'); }
  }
  async function configure(width, height, bitrate) {
    release();
    busy = true;
    const id = generation, normalize = makeAVCNormalizer();
    const blocks = Math.ceil(width / 16) * Math.ceil(height / 16);
    const level = blocks <= 3600 ? '1F' : blocks <= 5120 ? '20' : '28';
    timer = setTimeout(() => fail('setup'), 1000);
    try {
      const variants = [['annexb','prefer-hardware'], ['annexb','no-preference'], ['avc','no-preference']];
      if (preferAVC) variants.reverse();
      for (const [format, hardwareAcceleration] of variants) {
        const config = {
          codec: 'avc1.42E0' + level, width, height, bitrate, framerate: 30,
          avc: {format}, latencyMode: latency, hardwareAcceleration
        };
        let supported = false;
        try { supported = (await VideoEncoder.isConfigSupported(config)).supported; } catch {}
        if (generation !== id || !active()) return;
        if (!supported) continue;
        encoder = new VideoEncoder({
          output(chunk, metadata) {
            if (generation === id && active()) encoded(chunk, metadata, normalize);
          },
          error() { if (generation === id) recover('encoder'); }
        });
        lastKey = requestedKey = -Infinity;
        encoder.configure(config);
        applied = config;
        clearTimeout(timer);
        busy = false;
        return;
      }
      // A phone may support only realtime mode or a smaller profile.
      if (latency === 'quality') latency = 'realtime';
      else if (Math.max(width,height) > 960) pace.ceiling = Math.max(width,height) > 1280 ? 1280 : 960;
      else return fail('profile');
      release();
    } catch { if (generation === id) recover('encoder'); }
  }
  function draw() {
    if (!active() || video.readyState < 2) return;
    const now = performance.now();
    // In realtime mode, retire a missing input after three frame intervals.
    if (latency === 'realtime' && submitted.length === 3 && encoder?.encodeQueueSize === 0 &&
        now * 1000 - submitted[0] >= 95000) submitted.shift();
    const full = busy || (!healthy && pendingBytes >= startupBytes) ||
      inFlight + queue.length + submitted.length >= 5 || queue.length + submitted.length >= 3 || encoder?.encodeQueueSize >= 2;
    if (healthy) pace.observe(now, full, video.videoWidth, video.videoHeight);
    if (full) return;
    const {width, height, bitrate} = pace.target(video.videoWidth, video.videoHeight);
    if (!width || !height) return;
    if (encoder && applied.width === width && applied.height === height && applied.bitrate !== bitrate) {
      // Reconfiguring just the bitrate lets WebKit preserve reference frames.
      // Reopening the encoder at every rate change costs a large keyframe.
      try {
        const next = {...applied, bitrate};
        encoder.configure(next);
        applied = next;
      } catch { release(); }
    }
    if (!encoder || applied.width !== width || applied.height !== height) {
      // A new size forces an independent picture. Let large uploads drain first.
      if (pendingBytes > 24 * 1024) return;
      configure(width, height, bitrate);
      return;
    }
    let frame;
    try {
      lastStamp = Math.max(lastStamp + 1, Math.round(now * 1000));
      frame = sample(width, height, lastStamp);
      if (!submitted.length) {
        const startup = lastKey === -Infinity;
        timer = setTimeout(() => recover(startup ? 'timeout' : 'stalled'), startup ? 800 : 450);
      }
      // Some hardware always buffers one input. A refresh cannot depend on
      // the encoder becoming empty, or on its callback arriving immediately.
      const keyFrame = now - Math.max(lastKey, requestedKey) >= 4000;
      if (keyFrame) requestedKey = now;
      submitted.push(lastStamp);
      encoder.encode(frame, {keyFrame});
    } catch {
      if (!forceCanvas) { forceCanvas = true; release(); }
      else recover(frame ? 'encoder' : 'input');
    } finally { frame?.close(); }
  }
  return {draw, stop, get needsFrame() {
    if (!encoder || lastKey === -Infinity) return true;
    // Polling can sample a rotation while the upload window is full. Even
    // identical pixels need one new key once the new dimensions can be sent.
    const next = pace.target(video.videoWidth, video.videoHeight);
    return applied.width !== next.width || applied.height !== next.height;
  }};
}
