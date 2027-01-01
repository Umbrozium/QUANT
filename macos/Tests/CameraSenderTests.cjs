'use strict';
const test = require('node:test'), assert = require('node:assert/strict');
const fs = require('node:fs'), path = require('node:path'), vm = require('node:vm');
const script = process.argv[2] || path.join(__dirname, '../../ui/mac-camera.js');
const source = fs.readFileSync(script, 'utf8');
const html = fs.readFileSync(path.join(path.dirname(script), 'mobile.html'), 'utf8');
const page = html.split('<script>')[1].split('</script>')[0]
  .replace('__MODE__','wificam').replace('__API__','/');
const start = [0,0,0,1], sps = [0x67,66,192,40,9], pps = [0x68,51,18,25];
const idr = [0x65,128,42], delta = [0x41,128,41];
const keyBytes = new Uint8Array([...start,...sps,...start,...pps,...start,...idr]);
const deltaBytes = new Uint8Array([...start,...delta]);
const avcc = n => new Uint8Array([1,66,192,40,251+n,225,0,sps.length,...sps,1,0,pps.length,...pps]);
const length = (n,b) => [...new Array(n-1).fill(0),b.length,...b];

test('Safari AVCC length fields, cached SPS/PPS, malformed input and size bound', () => {
  const factory = vm.runInNewContext(source + '\nmakeAVCNormalizer', {Uint8Array});
  for (const n of [1,2,4]) {
    const normalize = factory();
    const meta = {decoderConfig:{description:avcc(n)}};
    assert.deepEqual(normalize(new Uint8Array(length(n,idr)),true,meta),keyBytes);
    assert.deepEqual(normalize(new Uint8Array(length(n,delta)),false),deltaBytes);
    assert.deepEqual(normalize(new Uint8Array([...length(n,sps),...length(n,pps),...length(n,idr)]),true),keyBytes);
    assert.throws(() => normalize(new Uint8Array(n),false));
    assert.throws(() => normalize(new Uint8Array(length(n,idr).slice(0,-1)),true));
  }
  for (const description of [avcc(3),avcc(4).slice(0,-1),new Uint8Array(0)])
    assert.throws(() => factory()(keyBytes,true,{decoderConfig:{description}}));
  const tooBig = new Uint8Array(640000);
  new DataView(tooBig.buffer).setUint32(0,tooBig.length-4);
  assert.throws(() => factory()(tooBig,true,{decoderConfig:{description:avcc(4)}}));
});

// Run the actual inline page with a deterministic clock, synthetic frames and
// an in-memory HTTPS endpoint. No camera, browser or network access required.
const settle = () => new Promise(resolve => setImmediate(resolve));
async function phone(opt = {}) {
  let now = 0, raf, nextID = 0, settings = opt.settings;
  const timers = new Map(), posts = [], configs = [], captures = [], elements = {};
  const el = id => elements[id] ??= {style:{},removeAttribute(){},classList:{toggle(){}},setAttribute(k,v){this[k]=v;}};
  el('fullHD').hidden = true;
  const buttons = Array.from(html.matchAll(/data-size="(\d+)"/g), ([,size]) => ({...el(size),dataset:{size}}));
  const camera = Object.assign(el('camera'), {
    videoWidth:opt.width || 1920, videoHeight:opt.height || 1080, readyState:4,
    async play(){this.paused=false;if(opt.holdPlay)await new Promise(resolve=>{opt.resume=resolve;});},
    requestVideoFrameCallback:opt.callbacks ? fn=>{opt.fresh=fn;return 1;} : opt.silent ? () => 1 : undefined
  });
  const canvas = () => ({
    getContext:()=>({drawImage(){opt.painted=true;},
      getImageData:opt.staticScene ? ()=>({data:new Uint8Array(4)}) : undefined}),
    toBlob(done){if(opt.holdJpeg)opt.finish=done;else done({size:50000});}
  });
  class Encoder {
    static async isConfigSupported(config) {
      if(opt.holdProbe)await new Promise(resolve=>{opt.finish=resolve;});
      return {supported:(!opt.avc || config.avc.format==='avc') && (!opt.maxEdge || Math.max(config.width,config.height)<=opt.maxEdge)
        && !opt.unsupported && !(opt.realtimeOnly && config.latencyMode==='quality')};
    }
    constructor(callbacks) {this.callbacks=callbacks;this.encodeQueueSize=0;opt.encoders=(opt.encoders||0)+1;}
    configure(c) {
      if(this.config&&opt.rejectRateChange)throw Error('Requires a new encoder');
      configs.push(c);this.config=c;
    }
    close() {this.state='closed';}
    encode(frame,{keyFrame}) {
      if(opt.rejectDirect && frame.direct)throw Error();
      const data = opt.bytes || (opt.avc ? new Uint8Array(length(4,keyFrame ? idr : delta)) : keyFrame ? keyBytes : deltaBytes);
      const meta = opt.avc && keyFrame ? {decoderConfig:{description:avcc(4)}} : undefined;
      if(opt.skip || (this.config.latencyMode==='quality' && opt.bufferQuality))return;
      const output = () => this.callbacks.output({timestamp:frame.timestamp,type:keyFrame?'key':'delta',byteLength:data.length,copyTo:b=>b.set(data)},meta);
      if(opt.buffer)opt.buffer.push(output);else if(opt.holdFrame)opt.finish=output;else output();
    }
  }
  const doc = {documentElement:{lang:opt.language || 'en',classList:{add(){}}},getElementById:el,createElement:canvas,
    querySelectorAll:sel=>sel.includes('data-size')?buttons:[]};
  const env = {
    crypto:require('node:crypto').webcrypto, Uint8Array, Blob, clearInterval(){}, AbortController, document:doc, addEventListener(){}, location:{pathname:'/open/test/'},
    localStorage:{getItem:k=>k==='quant-camera'?JSON.stringify(settings):null,setItem(k,v){if(k==='quant-camera')settings=JSON.parse(v);}},
    performance:{now:()=>now}, setInterval(){},
    setTimeout(fn,delay){timers.set(++nextID,{at:now+delay,fn});return nextID;},
    clearTimeout:id=>timers.delete(id),
    requestAnimationFrame(fn){raf=fn;return ++nextID;},cancelAnimationFrame(){raf=null;},
    navigator:{mediaDevices:{async getUserMedia({video}){
      if(opt.denyCapture)throw Error('Permission denied');
      const track={readyState:'live',muted:false,stop(){this.readyState='ended';}};
      captures.push(video);return {getTracks:()=>[track],getVideoTracks:()=>[track]};
    }}},
    VideoEncoder:opt.noAPI?undefined:Encoder,
    VideoFrame:class {
      constructor(input,{timestamp}){this.timestamp=timestamp;this.direct=input===camera;this.codedWidth=camera.videoWidth;this.codedHeight=camera.videoHeight;}
      close(){}
    },
    async fetch(url,options){
      if(url==='/pair')return {ok:true,text:async()=>'ok'};
      const post={url,...options};posts.push(post);
      if(url==='/clear' && opt.holdClear)await new Promise((resolve,reject)=>{post.reject=reject;});
      if((url==='/video' && opt.holdUpload) || (url==='/put' && opt.holdJPEGUpload))await new Promise(resolve=>{post.ack=resolve;});
      const status = url==='/video' ? (opt.status || 200) : 200;
      return {ok:status===200,status};
    }
  };
  vm.runInNewContext(page+(opt.noExtension?'':'\n'+source),env);
  await settle();
  const click = async id => { (buttons.find(b=>b.dataset.size===id) || el(id)).onclick();await settle(); };
  await click('run');
  async function tick(ms=34) {
    now+=ms;
    for(const [id,{at,fn}] of timers)if(at<=now){timers.delete(id);fn();}
    if(opt.callbacks)opt.fresh?.(now,{mediaTime:now/1000});
    if(!opt.suspendRAF)raf?.(now);
    await settle();
  }
  async function run(n){for(let i=0;i<n;i++)await tick();}
  const selection=()=>buttons.filter(b=>b['aria-pressed']==='true').map(b=>b.dataset.size);
  return {posts,configs,camera,captures,click,tick,run,selection,hd:!el("fullHD").hidden,status:()=>el('status').textContent,settings:()=>settings};
}

function unit(post, key = true) {
  assert.equal(post.url, '/video');
  const bytes = post.body;
  assert.equal(bytes[0], key ? 1 : 2);
  assert.equal(new DataView(bytes.buffer, bytes.byteOffset).getUint32(1), bytes.length - 5);
  assert.deepEqual(bytes.slice(5), key ? keyBytes : deltaBytes);
}

test('Auto starts at HD, reaches Full HD, frames Annex B and shares one session sequence',async()=>{
  for (const avc of [false,true]) {
    const p = await phone({avc});
    await p.run(31);
    assert.equal(p.hd,true);
    assert.equal(p.captures[0].width.ideal,1920);
    unit(p.posts[0]);unit(p.posts[1],false);
    assert.equal(p.posts[0].headers['X-Previous'],'0');
    assert.equal(p.posts[1].headers['X-Previous'],'1');
    assert.deepEqual(p.selection(),['0']);
    assert.match(p.status(),/Auto · H\.264 · 720p\n1280 × 720 · 29 fps · .* Mbit\/s/);
    assert(Math.abs(p.configs[0].bitrate - 2400000)<10000);
    await p.run(44);
    assert.equal(p.configs.at(-1).width,1920);
    await p.run(18);
    assert.match(p.status(),/^Auto · H\.264 · 1080p\n1920 × 1080 · /);
    await p.click('run');await p.click('run');await p.tick();
    assert.equal(p.posts.at(-2).url,'/clear');
    unit(p.posts.at(-1));
    assert.equal(p.posts.at(-1).headers['X-Previous'],'0');
    p.posts.forEach(({method,headers},i)=>{
      assert.equal(method,'POST');
      assert.match(headers['X-QUANT'],/^[0-9a-f]{32}$/);
      assert.equal(headers['X-QUANT'],p.posts[0].headers['X-QUANT']);
      assert.equal(headers['X-Sequence'],String(i+1));
    });
  }
});

test('JPEG-only browsers and shared non-Mac page ignore a remembered 1080p selection',async()=>{
  for(const opt of [{noExtension:true},{noAPI:true}]) {
    const p=await phone({...opt,settings:{resolution:1920}});
    await p.run(12);await p.click('1920');
    assert.equal(p.hd,false);
    assert.equal(p.captures[0].width.ideal,960);
    assert.equal(p.captures.length,1);
    assert.equal(p.posts.length,13);
    assert(p.posts.every(x=>x.url==='/put' && x.headers['X-Camera-Fallback']===(opt.noAPI?'api':undefined)));
    await p.run(24);
    assert.deepEqual(p.selection(),['0']);
    assert.match(p.status(),/^Auto · JPEG · 540p\n960 × 540 · /);
  }
});

test('A slow manual JPEG feed keeps the Auto hint beside the shorter codec label',async()=>{
  const p=await phone({noAPI:true,settings:{resolution:1280},width:1080,height:1920});
  for(let i=0;i<13;i++)await p.tick(100);
  assert.match(p.status(),/^JPEG · 720p · Try Auto\n720 × 1280 · \d+ fps · \d+ ms$/);
});

test('Portrait rotation, canvas retry, bounds and remembered controls',async()=>{
  const opt={settings:{resolution:1920,front:true},width:1080,height:1920,rejectDirect:true};
  const p=await phone(opt);
  await p.run(3);
  assert.deepEqual(p.selection(),['1920']);
  assert.equal(p.captures[0].facingMode,'user');
  assert.deepEqual([p.configs.at(-1).width,p.configs.at(-1).height],[1080,1920]);
  assert(opt.painted);
  unit(p.posts[0]);
  p.camera.videoWidth=2048;p.camera.videoHeight=1536;await p.run(2);
  const c=p.configs.at(-1);
  assert.equal(c.width,1440);assert.equal(c.height,1080);
  unit(p.posts.at(-1));
  await p.click('960');await p.click('flip');
  assert.deepEqual(p.settings(),{resolution:960,front:false});
  assert.deepEqual(p.selection(),['960']);
  assert.equal(p.configs.at(-1).width,960);
  p.camera.videoWidth=320;p.camera.videoHeight=240;await p.run(2);
  assert.equal(p.configs.at(-1).width,320);
});

test('A slow large transfer delays the next resize until the link improves or the sample expires',()=>{
  const Quality=vm.runInNewContext(source+'\nCameraQuality',{performance:{now:()=>0}});
  const observe=(q,start)=>{
    for(let i=0;i<15;i++)q.observe(start+i*34,false,1920,1080);
    return q.target(1920,1080).width;
  };
  for(const improved of [false,true]){
    const q=new Quality(0);
    q.transfer(500,70000,180); // too little headroom for 1080p
    q.transfer(600,1800,1); // a fast tiny response cannot inflate the estimate
    assert.equal(observe(q,2000),1280);
    if(improved){
      q.transfer(2600,70000,80);
      q.transfer(2700,70000,320);
      assert.equal(observe(q,2800),1920);
    }else{
      assert.equal(observe(q,3600),1280);
      assert.equal(observe(q,5100),1920);
    }
  }
});

test('Periodic 720p refreshes renew a narrow link estimate without locking out a recovery',()=>{
  const Quality=vm.runInNewContext(source+'\nCameraQuality',{performance:{now:()=>0}});
  const q=new Quality(0);
  q.transfer(290,70000,158);
  for(let second=1;second<=10;second++){
    const now=second*1000;
    if(second%4===0)q.transfer(now,38000,97);
    // A real 720p refresh fits below 48 KiB. Expiring the original
    // estimate despite that refresh used to force a costly 1080p probe.
    for(let i=0;i<15;i++)q.observe(now+34*i,false,1920,1080);
    assert.equal(q.target(1920,1080).width,1280);
  }
  q.transfer(11000,38000,45);
  for(let i=0;i<15;i++)q.observe(11000+34*i,false,1920,1080);
  assert.equal(q.target(1920,1080).width,1920);
});

test('Sustained slow replies can skip costly resizes, isolated pauses and fixed sizes cannot',()=>{
  const Quality=vm.runInNewContext(source+'\nCameraQuality',{performance:{now:()=>0}});
  const q=new Quality(0);
  q.level=0;
  const report=(time, delay=220, busy=true)=>q.pressure(time,20000,delay,busy,1080,1920);
  // A single Wi-Fi pause followed by closely spaced acknowledgements.
  for(const now of [500,520,540])assert.equal(report(now),false);
  assert.equal(report(680,50),false);
  assert.equal(report(950,220,false),false);
  assert.equal(q.target(1080,1920).height,1920);
  // A continuously full queue draining at 2 Mbit/s.
  assert.equal(report(1000),false);
  assert.equal(report(1080),false);
  assert.equal(report(1160),true);
  assert.equal(q.target(1080,1920).height,960);
  // Recover through the regular steps once the queue clears.
  for(let i=0;i<380;i++)q.observe(1200+34*i,false,1080,1920);
  assert.equal(q.target(1080,1920).height,1920);
  const fixed=new Quality(1280);
  for(let i=0;i<12;i++)assert.equal(fixed.pressure(200*i,24000,300,true,1920,1080),false);
  assert.equal(fixed.target(1920,1080).width,1280);
});

test('Congestion never raises the bitrate on a smaller, cropped or capped camera',()=>{
  const Quality=vm.runInNewContext(source+'\nCameraQuality',{performance:{now:()=>0}});
  for(const [w,h] of [[1920,1080],[1080,1920],[1280,720],[720,1280],[960,540],[1440,1080],[1080,1080],[2340,1080]]){
    for(const fixed of [0,1920]){
      for(const ceiling of [1920,1280,960]){
        const q=new Quality(fixed);
        q.ceiling=ceiling;
        const steps=q.steps.map((_,i)=>q.target(w,h,i));
        for(let i=1;i<steps.length;i++){
          const a=steps[i-1],b=steps[i];
          assert(b.bitrate<=a.bitrate,w+'×'+h+' at level '+i+' raised '+a.bitrate+' to '+b.bitrate);
          assert(b.width<=a.width&&b.height<=a.height);
          assert(b.bitrate>=220000);
          if(fixed)assert.equal(b.width,a.width);
        }
      }
    }
  }
});

test('A 720p encoder ceiling still works in H.264',async()=>{
  const p=await phone({settings:{resolution:1920},maxEdge:1280});
  await p.run(12);
  assert.equal(p.configs[0].width,1280);
  unit(p.posts[0]);
});

test('Three overlapping requests, bounded batching and a fixed size under pressure',async()=>{
  const opt={holdUpload:true,settings:{resolution:1920}},p=await phone(opt);
  await p.run(16);
  assert.equal(p.posts.length,3);
  p.posts[0].ack();await settle();
  assert.equal(p.posts.length,4);
  const fourth=p.posts[3];
  assert.equal(fourth.headers['X-Previous'],'3');
  const batch = new Uint8Array(await fourth.body.arrayBuffer());
  assert.deepEqual(batch, new Uint8Array([...p.posts[1].body,...p.posts[2].body]));
  for(let i=0;i<4;i++){
    p.posts.slice(-3).forEach(post=>post.ack());
    await settle();await p.run(16);
  }
  opt.holdUpload=false;
  p.posts.slice(-3).forEach(post=>post.ack());await settle();await p.run(2);
  assert(p.configs.length>1);
  assert(p.configs.at(-1).bitrate<p.configs[0].bitrate);
  assert(p.configs.every(c=>c.width===1920));
  await p.run(600);
  assert.equal(p.configs.at(-1).bitrate,p.configs[0].bitrate);
});

test('A rate change reuses the encoder when allowed, and safely reopens it otherwise',async()=>{
  for(const rejectRateChange of [false,true]){
    const opt={holdUpload:true,settings:{resolution:1280},rejectRateChange},p=await phone(opt);
    for(let i=0;i<4;i++){
      await p.run(16);
      p.posts.slice(-3).forEach(post=>post.ack());
      await settle();
    }
    assert(p.configs.length>1);
    assert.equal(opt.encoders,rejectRateChange?p.configs.length:1);
    assert(p.posts.every(x=>x.url==='/video'));
  }
});

test('Unsupported profile, invalid output, decoder refusal and timeout have a bounded fallback',async()=>{
  for(const [opt,reason] of [[{unsupported:true},'profile'],[{bytes:deltaBytes},'bitstream'],
    [{bytes:new Uint8Array(640001)},'output'],[{status:502},'transport'],[{status:415},'decoder'],
    [{status:429},'order'],[{holdFrame:true},'timeout'],[{holdUpload:true},'network'],[{holdProbe:true},'setup']]){
    const p=await phone(opt);await p.run(106);
    assert.equal(p.posts.at(-1).url,'/put',reason);
    assert.equal(p.posts.at(-1).headers['X-Camera-Fallback'],reason);
    const count=p.posts.length;
    opt.finish?.();p.posts[0].ack?.();await settle();
    assert.equal(p.posts.length,count);
    p.posts.forEach(({headers},i)=>assert.equal(headers['X-Sequence'],String(i+1)));
    if(opt.holdUpload)assert(p.posts[0].signal.aborted);
  }
});

test('Safari refresh path, stale frame callbacks, stopped uploads and late JPEG',async()=>{
  const opt={silent:true,holdFrame:true},p=await phone(opt);
  await p.run(7);const late=opt.finish;
  opt.holdFrame=false;opt.holdUpload=true;await p.click('flip');
  late();await p.run(9);
  assert.equal(p.posts.length,4);
  await p.click('run');
  for(const post of p.posts.slice(1,4)){assert(post.signal.aborted);post.ack();}
  await p.tick(2000);
  assert.deepEqual(p.posts.map(post=>post.url),['/clear','/video','/video','/video','/clear']);
  const jpg={noAPI:true,holdJpeg:true,language:'cs'},j=await phone(jpg);

  await j.click('run');jpg.finish({size:1000});await j.tick();
  assert.deepEqual(j.posts.map(post=>post.url),['/clear']);
});

test('A failed flip clears the last frame and leaves the camera ready to retry',async()=>{
  const opt={holdUpload:true},p=await phone(opt);
  await p.tick();
  opt.denyCapture=true;await p.click('flip');
  assert.match(p.status(),/Permission denied/);
  assert(p.posts[0].signal.aborted);
  assert.equal(p.posts.at(-1).url,'/clear');
  p.posts[0].ack();await p.tick(3000);
  assert.equal(p.posts.length,2);
  opt.holdUpload=opt.denyCapture=false;
  await p.click('run');await p.tick();
  assert.equal(p.posts.at(-1).headers['X-Sequence'],'3');
  unit(p.posts.at(-1));
});

test('A delayed clear belongs to the old camera, even if a flip has already succeeded',async()=>{
  const opt={holdClear:true},p=await phone(opt);
  await p.tick();await p.click('flip');await p.tick();
  assert.deepEqual(p.posts.map(post=>post.url),['/video','/clear','/video']);
  const old=p.posts[1],fresh=p.posts[2];
  old.reject(Error('Offline'));await settle();await p.tick();
  assert.equal(p.posts.at(-1).url,'/video');
  assert.equal(fresh.headers['X-Reset'],'1');
  assert.equal(fresh.headers['X-Previous'],'0');
  unit(fresh);
  await p.click('run');
  p.posts.at(-1).reject(Error('Offline'));await settle();
  assert.match(p.status(),/Disconnected/);
});

test('A muted track during play stops startup and cannot publish after it resumes',async()=>{
  for(const notify of [true,false]){
    const opt={holdPlay:true},p=await phone(opt);
    const track=p.camera.srcObject.getVideoTracks()[0];
    track.muted=true;
    if(notify){track.onmute?.();assert.equal(track.readyState,'ended');}
    opt.resume();await settle();await p.tick();
    assert.equal(p.camera.srcObject,null);
    assert.deepEqual(p.posts.map(post=>post.url),['/clear']);
    assert.match(p.status(),/Tap Start/);
  }
});

test('Camera interruption cancels uploads, clears once and permits a manual restart',async()=>{
  for(const event of ['ended','mute','pause']){
    const opt={holdUpload:true},p=await phone(opt);
    await p.tick();
    const track=p.camera.srcObject.getVideoTracks()[0];
    if(event==='ended'){track.readyState='ended';track.onended?.();}
    if(event==='mute'){track.muted=true;track.onmute?.();}
    if(event==='pause'){p.camera.paused=true;p.camera.onpause();}
    assert.equal(p.camera.srcObject,null);
    assert.equal(track.readyState,'ended');
    assert(p.posts[0].signal.aborted);
    assert.match(p.status(),/Tap Start/);
    track.onended?.();p.posts[0].ack();await p.tick(3000);
    assert.deepEqual(p.posts.map(post=>post.url),['/video','/clear']);
    opt.holdUpload=false;await p.click('run');
    track.onended?.();track.onmute?.();await p.tick();
    assert.equal(p.posts.at(-1).headers['X-Sequence'],'3');
    unit(p.posts.at(-1));
  }
});

test('Interrupted startup and paused video cannot upload a delayed frame',async()=>{
  const opt={holdPlay:true},p=await phone(opt);
  p.camera.srcObject.getVideoTracks()[0].onended();
  opt.holdPlay=false;await p.click('run');
  opt.resume();await p.tick();
  assert.deepEqual(p.posts.map(post=>post.url),['/clear','/video']);
  for(const delayed of [{holdFrame:true},{noAPI:true,holdJpeg:true}]){
    const q=await phone(delayed);
    await q.tick();q.camera.paused=true;q.camera.onpause();
    delayed.finish({size:50000});await q.tick();
    assert.deepEqual(q.posts.map(post=>post.url),['/clear']);
  }
});

test('A suspended animation clock never silences slow video callbacks or doubles them on resume',async()=>{
  for(const noAPI of [false,true]){
    // Keep the encoder size fixed so a resolution change cannot consume a frame.
    const opt={callbacks:true,suspendRAF:true,noAPI,settings:{resolution:1280}},p=await phone(opt);
    await p.run(12);
    const before=p.posts.length;
    for(let i=0;i<20;i++)await p.tick(200);
    assert.equal(p.posts.length-before,20);
    assert(p.posts.every(post=>post.url===(noAPI?'/put':'/video')));
    opt.suspendRAF=false;
    const resuming=p.posts.length;
    await p.run(10);
    assert.equal(p.posts.length-resuming,10);
    await p.click('run');
    await p.tick(200);
    assert.equal(p.posts.at(-1).url,'/clear');
  }
});

test('A 30 Hz source recovers immediately after delayed callbacks with no active animation clock',async()=>{
  for(const noAPI of [false,true]){
    const opt={callbacks:true,suspendRAF:true,noAPI,settings:{resolution:1280}},p=await phone(opt);
    await p.run(12);
    const start=p.posts.length;
    for(let i=0;i<5;i++){
      await p.tick(200);
      await p.tick(34);
      await p.tick(34);
      await p.tick(34);
    }
    assert.equal(p.posts.length-start,20);
  }
});

test('A running animation clock preserves real, pixel-identical sensor frames without padding',async()=>{
  const opt={callbacks:true,staticScene:true,settings:{resolution:1280}},p=await phone(opt);
  await p.run(12);
  const slow=async count=>{
    for(let i=1;i<=count*6;i++){
      opt.callbacks=i%6===0;
      await p.tick();
    }
  };
  await slow(2);
  const before=p.posts.length;
  await slow(12);
  assert.equal(p.posts.length-before,12);
  opt.callbacks=false;
  await p.run(30);
  assert.equal(p.posts.length-before,12);
});

test('Real video timestamps survive jitter and missing WebKit encoder outputs',async()=>{
  const opt={callbacks:true},p=await phone(opt);
  await p.run(5);
  assert.equal(p.configs[0].latencyMode,'quality');
  for(let i=0;i<20;i++){
    opt.skip=i===4||i===5;
    await p.tick(i%2?16:50);
  }
  assert.equal(p.posts.length,23);
  assert.equal(p.configs.length,1);
  p.posts.forEach((post,i)=>{
    assert.equal(post.url,'/video');
    assert.equal(post.headers['X-Sequence'],String(i+1));
  });
});

test('Buffered or unsupported quality profile switches to real-time H.264',async()=>{
  for(const opt of [{realtimeOnly:true},{bufferQuality:true}]){
    const p=await phone(opt);
    await p.run(46);
    assert.equal(p.configs.at(-1).latencyMode,'realtime');
    assert(p.posts.length>=15);
    unit(p.posts[0]);
    assert(p.posts.every(x=>x.url==='/video'));
  }
});

test('A lost upload cancels dependents and resumes with a new independent key',async()=>{
  for(const code of [409,415,429,504]){
    const opt={holdUpload:true},p=await phone(opt);
    await p.run(6);
    opt.status=code;
    const batch=p.posts.slice();
    batch[0].ack();await settle();
    assert(batch.every(post=>post.signal.aborted));
    opt.holdUpload=false;opt.status=200;
    await p.run(3);
    const key=p.posts[batch.length];
    assert.equal(key.headers['X-Reset'],'1');
    unit(key);assert.equal(key.headers['X-Previous'],'0');
    assert.equal(p.posts.at(-1).headers['X-Reset'],undefined);
    batch.slice(1).forEach(post=>post.ack());
    await p.run(60);
    assert(p.posts.every(post=>post.url==='/video'));
    assert.match(p.status(),/^Auto · H\.264/);
  }
});

test('A sustained outage allows JPEG and a single H.264 reprobe after recovery',async()=>{
  const opt={status:504},p=await phone(opt);
  await p.run(65);
  assert.equal(p.posts.at(-1).headers['X-Camera-Fallback'],'transport');
  opt.status=200;await p.run(115);
  const resumed=p.posts.findIndex((post,i)=>i>0&&post.url==='/video'&&p.posts[i-1].url==='/put');
  assert(resumed>0);
  assert.equal(p.posts[resumed].headers['X-Reset'],'1');
  unit(p.posts[resumed]);
  assert.match(p.status(),/^Auto · H\.264/);
});

test('Busy JPEG uploads drain before the one H.264 retry on a slow link',async()=>{
  const opt={status:504,holdJPEGUpload:true},p=await phone(opt);
  for(let i=0;i<20 && p.posts.at(-1)?.url!=='/put';i++)await p.tick();
  assert.equal(p.posts.at(-1)?.url,'/put');
  opt.status=200;
  for(let i=0;i<165;i++){
    await p.tick();
    // At least one JPEG would always be pending if the sender kept producing.
    const previous=p.posts.at(-2);
    if(previous?.url==='/put' && previous.ack){
      previous.ack();previous.ack=null;
    }else if(p.posts.at(-1)?.url==='/put'){
      p.posts.at(-1).ack();
    }
    await settle();
  }
  const resumed=p.posts.findIndex((post,i)=>i>0&&post.url==='/video'&&p.posts[i-1].url==='/put');
  assert(resumed>0,'An always-busy JPEG sender blocked the H.264 retry.');
  unit(p.posts[resumed]);
  assert(p.posts.slice(resumed).every(post=>post.url==='/video'));
});

test('JPEG recovers from a stalled conversion or network without publishing late data',async()=>{
  const opt={noAPI:true,holdJpeg:true},p=await phone(opt);
  const finish=opt.finish;
  opt.holdJpeg=false;
  await p.run(20);
  assert(p.posts.length);
  const n=p.posts.length;
  finish({size:1000});await settle();
  assert.equal(p.posts.length,n);
  opt.holdJPEGUpload=true;await p.run(10);
  const first=p.posts[n];
  opt.holdJPEGUpload=false;await p.run(42);
  assert(first.signal.aborted);
  assert(p.posts.length>n+4);
  assert(p.posts.every(post=>post.headers['X-Camera-Fallback']==='api'));
});

test('Large pictures cannot build a chain of oversized pending uploads',async()=>{
  const opt={settings:{resolution:1280}},p=await phone(opt);
  await p.run(4);
  const next=p.posts.length;
  const large=new Uint8Array(60000);
  large.set(deltaBytes);
  opt.bytes=large;opt.holdUpload=true;
  await p.run(9);
  assert.equal(p.posts.length,next+1);
  for(let i=0;i<4;i++){
    const post=p.posts[next+i];
    assert.equal(post.body.byteLength,large.length+5,'Every large delta has its own budget');
    assert.equal(post.headers['X-Previous'],String(next+i));
    assert(!post.signal.aborted);
    post.ack();await settle();
  }
  assert.equal(p.posts.length,next+4);
  // One picture bigger than the window must still make progress on its own.
  opt.bytes=new Uint8Array(160000);opt.bytes.set(deltaBytes);
  opt.holdUpload=false;
  await p.tick();
  assert.equal(p.posts.at(-1).body.byteLength,160005);
  opt.bytes=null;
  await p.tick();
  unit(p.posts.at(-1),false);
  assert(p.posts.every(post=>!post.headers['X-Reset']));
});

test('A slow large first key bounds startup traffic and cuts the next frame size',async()=>{
  const large=new Uint8Array(71000);
  large.set(keyBytes);
  const opt={holdUpload:true,bytes:large},p=await phone(opt);
  await p.run(10);
  assert.equal(p.posts.length,1);
  opt.holdUpload=false;opt.bytes=null;
  p.posts[0].ack();await settle();await p.run(6);
  assert(p.configs.at(-1).width<1280);
  unit(p.posts[1]);
  assert.equal(p.posts[1].headers['X-Sequence'],'2');
  assert(p.posts.every(post=>post.url==='/video'));
});

test('WebKit can deliver a burst just behind a large first keyframe',async()=>{
  const buffer=[],large=new Uint8Array(72000);
  large.set(keyBytes);
  const opt={buffer,holdUpload:true,bytes:large},p=await phone(opt);
  await p.tick();opt.bytes=null;
  await p.run(2);
  assert.equal(buffer.length,3);
  buffer.splice(0).forEach(emit=>emit());
  await p.run(6);
  assert.equal(p.posts.length,1,'Do not fill the link with startup deltas');
  opt.buffer=null;opt.holdUpload=false;
  p.posts[0].ack();await settle();await p.run(4);
  unit(p.posts[1]);
  assert.equal(p.posts[1].headers['X-Previous'],'1');
  assert(p.configs.at(-1).width<1280);
});

test('Safari polling sends the first static frame even if configuration consumes a draw',async()=>{
  const p=await phone({staticScene:true,silent:true});
  await p.run(90);
  assert.equal(p.posts.length,1);
  unit(p.posts[0]);
});

test('The shared JPEG sender keeps an unchanged scene current without video callbacks',async()=>{
  // The unextended desktop receiver drops its picture after 1.5 s of silence.
  // Some browsers expose neither a video frame callback nor decoder counters.
  const p=await phone({noExtension:true,staticScene:true,silent:true});
  for(let second=0;second<4;second++){
    const count=p.posts.length;
    await p.run(30);
    assert(p.posts.length>count,'the OBS JPEG feed can expire during a still shot');
  }
  assert(p.posts.every(x=>x.url==='/put' && !x.headers['X-Camera-Fallback']));
  await p.click('run');
  assert.equal(p.posts.at(-1).url,'/clear');
});

test('Polling keeps a still live sensor visible without mistaking a stalled video clock for frames',async()=>{
  for (const noAPI of [true,false]) {
    const p=await phone({staticScene:true,silent:true,noAPI,settings:{resolution:1280}});
    let shown=1,dropped=0;
    p.camera.getVideoPlaybackQuality=()=>({totalVideoFrames:shown+dropped,droppedVideoFrames:dropped});
    await p.run(12);
    const baseline=p.posts.length;
    const gaps=[];
    let before=baseline, gap=0;
    for(let i=0;i<140;i++){
      if(i%3===0)shown++;
      await p.tick();
      gap+=34;
      if(p.posts.length!==before){gaps.push(gap);gap=0;before=p.posts.length;}
    }
    assert(gaps.length>5 && Math.max(...gaps,gap)<1200,'an advancing camera should keep the OBS frame current');
    assert(p.posts.length-baseline<24,'a still scene must not fill the upload slots at 30 Hz');
    await p.run(15);
    const last=p.posts.length;
    for(let i=0;i<80;i++){dropped++;await p.tick();}
    assert.equal(p.posts.length,last,'dropped frames cannot renew the image');
    p.camera.srcObject.getVideoTracks()[0].muted=true;
    for(let i=0;i<40;i++){shown++;await p.tick();}
    assert.equal(p.posts.length,last,'a muted track cannot renew the image');
    await p.click('run');
    assert.equal(p.posts.at(-1).url,'/clear');
  }
});

test('An encoder buffering one input still requests a fresh keyframe every four seconds',async()=>{
  const buffer=[],p=await phone({buffer,settings:{resolution:960}});
  for(let i=0;i<145;i++){
    await p.tick();
    if(buffer.length>1){buffer.shift()();await settle();}
  }
  assert(p.posts.length>140);
  const keys=p.posts.flatMap((post,i)=>post.body[0]===1?[i]:[]);
  assert.equal(keys.length,2);
  assert(keys[1]>=116&&keys[1]<=120);
});

test('Late real-time output does not consume slots for newer frames',async()=>{
  const buffer=[],p=await phone({buffer,realtimeOnly:true,holdUpload:true});
  await p.run(5);
  assert.equal(buffer.length,4);
  for(const emit of buffer)emit();
  assert.equal(p.posts.length,3);
  assert(p.posts.every(x=>!x.signal.aborted));
  p.posts.forEach(x=>x.ack());
  await settle();
  await p.click('run');
});

test('A delayed start on a fast link keeps Auto in HD and reaches Full HD', async()=>{
  const first=new Uint8Array(30545);
  first.set(keyBytes);
  const opt={callbacks:true,width:1080,height:1920,holdUpload:true,bytes:first};
  const p=await phone(opt);
  await p.tick();
  assert.equal(p.posts[0].body.byteLength,first.length+5);
  opt.bytes=null;
  await p.run(8);
  assert.equal(p.posts.length,3);
  opt.holdUpload=false;
  for(const post of p.posts.slice()){post.ack();await settle();}
  await p.run(85);
  assert(p.configs.every(c=>c.width>=720));
  assert.equal(p.configs.at(-1).width,1080);
  assert(p.posts.every(post=>post.url==='/video'));
  assert(p.posts.every(post=>!post.headers['X-Reset']));
});

test('After sustained congestion Auto recovers from low resolution as the queue drains',async()=>{
  const opt={callbacks:true,holdUpload:true},p=await phone(opt);
  for(let n=0;n<5;n++){
    await p.run(17);
    for(const post of p.posts.slice(-3))post.ack();
    await settle();
  }
  opt.holdUpload=false;
  await p.run(2);
  assert(p.configs.at(-1).width<=720);
  // Include two seconds at the floor before testing higher rates again.
  await p.run(60);
  assert(p.configs.at(-1).width<1280);
  await p.run(85);
  assert(p.configs.at(-1).width>=1280);
  await p.run(120);
  assert.equal(p.configs.at(-1).width,1920);
  assert(p.posts.every(post=>post.url==='/video'));
});

test('A large old upload drains before the rotated keyframe is encoded',async()=>{
  const opt={staticScene:true, callbacks:true}, p=await phone(opt);
  await p.run(6);
  opt.holdUpload=true;
  opt.bytes=new Uint8Array(28000);
  opt.bytes.set(deltaBytes);
  await p.tick();
  const old=p.posts.at(-1), count=p.posts.length;
  opt.callbacks=false;
  opt.bytes=null;
  p.camera.videoWidth=1080;
  p.camera.videoHeight=1920;
  await p.tick(140);
  await p.tick();
  assert.equal(p.configs.length,1,'rotation opened an encoder while 28 kB was still unacknowledged');
  assert.equal(p.posts.length,count);
  opt.holdUpload=false;
  old.ack();await settle();
  await p.run(8);
  assert.deepEqual([p.configs.at(-1).width,p.configs.at(-1).height],[720,1280]);
  assert.equal(p.posts.length,count+1);
  unit(p.posts.at(-1));
  assert.equal(p.posts.at(-1).headers['X-Previous'],old.headers['X-Sequence']);
});

test('A saturated upload window cannot swallow a static portrait rotation during Safari polling',async()=>{
  const opt={staticScene:true, callbacks:true}, p=await phone(opt);
  await p.run(6);
  opt.holdUpload=true;
  await p.run(5); // Three POSTs, two queued pictures.
  const held=p.posts.filter(post=>post.ack);
  assert.equal(held.length,3);
  opt.callbacks=false;
  p.camera.videoWidth=1080;
  p.camera.videoHeight=1920;
  await p.tick(145); // Watchdog samples the static portrait while the sender is full.
  opt.holdUpload=false;
  for(const old of held){old.ack();await settle();}
  const drained=p.posts.length;
  await p.run(10);
  assert.deepEqual([p.configs.at(-1).width,p.configs.at(-1).height],[720,1280]);
  assert.equal(p.posts.length,drained+1,'exactly one portrait key should follow the backlog');
  unit(p.posts.at(-1));
  assert.equal(p.posts.at(-1).headers['X-Previous'],String(drained));
  assert.equal(p.posts.at(-1).headers['X-Reset'],undefined);
});

test('A single null JPEG conversion on Mac should not stop the camera',async()=>{
  const opt={noAPI:true,holdJpeg:true}, p=await phone(opt);
  opt.holdJpeg=false;
  opt.finish(null);
  await p.run(3);
  assert.equal(p.posts[0].url,'/put','the first failed conversion stopped the live track');
  assert.equal(p.posts[0].headers['X-Sequence'],'1');
  assert.equal(p.posts[0].headers['X-Camera-Fallback'],'api');
  assert.equal(p.captures.length,1);
});

test('Persistent null JPEGs stop after bounded Mac retries and shared clients retain their original policy',async()=>{
  for (const noExtension of [false,true]) {
    const opt={noAPI:true,noExtension,holdJpeg:true}, p=await phone(opt);
    for(let i=0;i<(noExtension?1:5);i++){
      assert.equal(p.posts.length,0);
      opt.finish(null);
      await p.tick();
    }
    assert.deepEqual(p.posts.map(post=>post.url),['/clear']);
    assert.equal(p.camera.srcObject,null);
  }
});
