// Local fixtures only. No LAN listener, screen access, device playback, or posted events.
import Combine
import CryptoKit
import Carbon.HIToolbox
import IOKit.hidsystem
import ScreenCaptureKit
import AVFAudio
import CoreImage
import Foundation
import JavaScriptCore
import Security
import Vision

@main
struct BridgeFixtures {
    // Load the actual adapted script without a web view. The isolated JS
    // context has no real DOM, network, timers or access to media devices.
    fileprivate static func mobileContext(_ html: String, mode: BridgeMode, delayedPair: Bool = false) -> JSContext {
        let page = html.contains("__MODE__") ? try! BridgeProtocol.mobilePage(html, mode: mode, typing: true)
            .replacingOccurrences(of: "__MODE__", with: mode.rawValue)
            .replacingOccurrences(of: "__API__", with: "/") : html
        let start = page.range(of: #"<script(?: nonce="[A-Za-z0-9_-]+")?>"#, options: .regularExpression)!
        let source = String(page[start.upperBound...]).components(separatedBy: "</script>")[0]
        let context = JSContext()!
        context.exceptionHandler = { _, error in fatalError(error?.toString() ?? "JS fixture failed") }
        let keys = html.components(separatedBy: "data-k=\"").dropFirst().compactMap { $0.split(separator: "\"").first }
        let buttons = String(decoding: try! JSONEncoder().encode(keys.map(String.init)), as: UTF8.self)
        let cameraSizes = html.components(separatedBy: "data-size=\"").dropFirst()
            .compactMap { Int($0.prefix(while: { $0.isNumber })) }
        context.evaluateScript("""
            const nodes={}, timers=new Map(), revoked=[], sent=[], keys={}, sizes={}, calls=[], revisions=[];
            let token=0, issued=0, requested=0, completeFrame, completePair, nextAudio, audioBytes=[];
            const crypto={getRandomValues:a=>a}, location={pathname:'/'}, addEventListener=()=>{};
            const attributes={setAttribute(k,v){this[k]=String(v)},removeAttribute(k){delete this[k]}};
            const document={documentElement:{lang:'en',classList:new Set()},
              querySelectorAll:s=>s==='[data-k]'?Object.values(keys):s==='[data-size]'?Object.values(sizes):[],
              getElementById:id=>nodes[id]??={...attributes,src:'',style:{},setPointerCapture(){},
                hasPointerCapture(){return true}}};
            for(const k of \(buttons))keys[k]={...attributes,dataset:{k}};
            for(const size of \(cameraSizes))sizes[size]={...attributes,dataset:{size:String(size)},classList:{toggle(){}}};
            if(sizes[1920])nodes.fullHD=Object.assign(sizes[1920],{hidden:true});
            const URL={createObjectURL:()=>'blob:'+ ++issued,revokeObjectURL:s=>{if(s)revoked.push(s)}};
            const setInterval=(fn,ms)=>{timers.set(++token,{fn,ms});return token}, setTimeout=setInterval;
            const clearInterval=id=>timers.delete(id), clearTimeout=clearInterval;
            function fire(ms){
              const [id,job]=[...timers].find(([,job])=>job.ms===ms);
              timers.delete(id);job.fn()
            }
            const fetch=async (path,options)=>{
              calls.push([path.split('/').pop(),options.headers['X-Sequence']]);
              if(path.endsWith('/get'))revisions.push(options.headers['X-Revision']);
              if(path.endsWith('/put'))sent.push(options.body);
              if(path.endsWith('/get')&&mode==='speaker'){
                if(options.headers['X-Wait']!=='1')throw Error('Missing audio long poll');
                await new Promise(done=>nextAudio=done)
              }
              return {ok:true,status:200,headers:{get:k=>k==='X-Revision' && mode==='second'?String(Math.min(requested+1, 2)):'1'},
                text:async()=> \(delayedPair ? "new Promise(resolve=>completePair=resolve)" : "'ok'"),
                arrayBuffer:async()=>Uint8Array.from(audioBytes).buffer,
                blob:()=>new Promise(resolve=>{requested++;completeFrame=resolve})}
            };
            """)
        context.evaluateScript(source)
        return context
    }

    private static func checkMirrorProfiles() throws {
        let script = try String(contentsOfFile: "ui/bridge.cjs", encoding: .utf8)
        let start = script.range(of: "const mirrorPackets=")!
        let end = script.range(of: "function queueMirror(")!
        let js = JSContext()!
        js.exceptionHandler = { _, error in fatalError(error!.toString()) }
        js.evaluateScript("""
            const config={mirrorLevels:\(BridgeMirrorEncoder.Profile.allCases.count)}, seen=[];
            let frame, waiting, time=0;
            Date.now=()=>time;
            function send(m){seen.push(m.mirrorLevel)}
            \(script[start.lowerBound..<end.lowerBound])
            selectMirror('key');
            time=1400;selectMirror('1');
            time=1600;selectMirror('1');
            mirrorGap=true;selectMirror('key');
            for(let i=0;i<4;i++){mirrorGap=true;selectMirror('1')}
            time+=8000;selectMirror('1');
            time+=8000;mirrorPackets.length=8;selectMirror('1');
            mirrorPackets.length=0;selectMirror('1');
            selectMirror(false)
            """)
        precondition(js.evaluateScript("seen.join()==='1,0,0,1,2,3,3,2,0' && mirrorGeneration===0").toBool())
    }

    private static func checkMirrorDecode(_ html: String) {
        let mirror = mobileContext(html, mode: .mirror)
        let legacy = mobileContext(html.replacingOccurrences(of: "__MODE__", with: BridgeMode.mirror.rawValue)
                                    .replacingOccurrences(of: "__API__", with: "/"), mode: .mirror)
        let heartbeat = "[...timers.values()].some(t=>t.ms===3500)"
        precondition(!mirror.evaluateScript(heartbeat).toBool() && legacy.evaluateScript(heartbeat).toBool())
        mirror.evaluateScript("""
            let fail=false, finish=null, wait=false;
            class Image {
              async decode(){
                if(wait)await new Promise(resolve=>finish=resolve);
                if(fail)throw Error('fixture')
              }
            }
            completeFrame({})
            """)
        precondition(mirror.evaluateScript("nodes.display.src==='blob:1' && requested===2").toBool())
        mirror.evaluateScript("fail=true;completeFrame({})")
        precondition(mirror.evaluateScript("nodes.display.src==='blob:1' && revoked.join()==='blob:2' && requested===2").toBool())
        mirror.evaluateScript("fail=false;fire(100)")
        precondition(mirror.evaluateScript("requested===3 && revisions.join()===',1,1'").toBool())
        mirror.evaluateScript("completeFrame({})")
        precondition(mirror.evaluateScript("nodes.display.src==='blob:3' && revoked.join()==='blob:2,blob:1' && revisions[3]==='2'").toBool())
        mirror.evaluateScript("wait=true;completeFrame({})")
        mirror.evaluateScript("document.hidden=true;finish()")
        precondition(mirror.evaluateScript("nodes.display.src==='blob:3' && revoked.at(-1)==='blob:4' && requested===4").toBool())
        mirror.evaluateScript("document.hidden=false;fire(300)")
        mirror.evaluateScript("completeFrame({})")
        mirror.evaluateScript("nodes.end.onclick();finish()")
        precondition(mirror.evaluateScript("!nodes.display.src && revoked.join()==='blob:2,blob:1,blob:4,blob:3,blob:5'").toBool())

        let broken = mobileContext(html, mode: .mirror)
        broken.evaluateScript("class Image { async decode(){throw Error('fixture')} };completeFrame({})")
        for _ in 1...2 {
            broken.evaluateScript("fire(100)")
            broken.evaluateScript("completeFrame({})")
        }
        precondition(broken.evaluateScript("!alive && requested===3 && revisions.join()===',,' && revoked.length===3").toBool())
        precondition(broken.evaluateScript("nodes.status.textContent.includes('display') && timers.size===0").toBool())
    }

    private static func checkDisconnect(_ html: String) throws {
        let mirror = mobileContext(html, mode: .mirror)
        mirror.evaluateScript("completeFrame({})")
        precondition(mirror.evaluateScript("nodes.display.src==='blob:1'").toBool())
        precondition(mirror.evaluateScript("requested===2 && issued===1").toBool())
        mirror.evaluateScript("nodes.end.onclick();completeFrame({})")
        precondition(mirror.evaluateScript("issued===1 && !nodes.display.src && revoked.join()==='blob:1'").toBool())
        let pad = mobileContext(html, mode: .touchpad)
        pad.evaluateScript("nodes.erase.onpointerdown({pointerId:1});fire(430)")
        pad.evaluateScript("nodes.erase.onpointerdown({pointerId:2});fire(430)")
        precondition(pad.evaluateScript("[...timers.values()].some(t=>t.ms===20)").toBool())
        precondition(pad.evaluateScript("[...timers.values()].filter(t=>t.ms===100).length===1").toBool())
        pad.evaluateScript("nodes.end.onclick()")
        precondition(pad.evaluateScript("timers.size===0").toBool())

        let pairing = mobileContext(html, mode: .camera, delayedPair: true)
        pairing.evaluateScript("nodes.end.onclick();completePair('124578')")
        let codeCleared = pairing.evaluateScript("!nodes.code.textContent && !timers.size").toBool()
        let mic = mobileContext(html, mode: .microphone)
        mic.evaluateScript("""
            let mediaRequests=0, resume;
            class AudioContext { resume(){return new Promise(done=>resume=done)} async close(){} }
            const navigator={mediaDevices:{getUserMedia:async()=>{mediaRequests++;return {getTracks:()=>[]}}}};
            nodes.run.onclick();nodes.end.onclick();resume()
            """)
        let silent = mic.evaluateScript("mediaRequests===0").toBool()
        print("Late completion after disconnect, pairing cleared = \(codeCleared), mic request suppressed = \(silent)")
        if !codeCleared || !silent { throw QError("A disconnected page continued an in-flight operation.") }

        for completion in ["started()", "failed(new Error('Stopped'))"] {
            let speaker = mobileContext(html, mode: .speaker)
            speaker.evaluateScript("""
                let started,failed;
                class AudioContext {
                  resume(){return new Promise((ok,err)=>{started=ok;failed=err})}
                  async close(){}
                }
                nodes.listen.onclick();nodes.listen.onclick();\(completion)
                """)
            guard speaker.evaluateScript("alive && audio===null && nodes.listen.textContent==='Play'").toBool() else {
                throw QError("A delayed audio start overrode Stop on the phone speaker.")
            }
        }
        let denied = mobileContext(html, mode: .speaker)
        denied.evaluateScript("""
            class AudioContext {async resume(){throw new Error('Unavailable')} async close(){}}
            nodes.listen.onclick()
            """)
        precondition(denied.evaluateScript("alive && audio===null && nodes.status.textContent.includes('retry')").toBool())
    }

    @MainActor static func main() async {
        do {
            if CommandLine.arguments.contains("--offline-access") {
                try recordingPolicy()
                return
            }
            try await runTests()
        }
        catch {
            print("Bridge fixture failure. \(error.localizedDescription)")
            exit(1)
        }
    }

    @MainActor static func recordingPolicy() throws {
        let modes = BridgeMode.allCases
        precondition(Set(modes.map(\.rawValue)) == ["wificam", "wifimic", "speaker", "touchpad", "second"])
        precondition(Set(modes.filter(\.needsRecordingAccess)) == [.speaker])
        precondition(BridgeMode(rawValue: "clipboard") == nil)
        for mode in modes { _ = BridgeLoopback.selection(mode) }
        var granted = true
        let session = BridgeSession(pointerAccess: { fatalError("Unexpected pointer access") },
                                    recordingAccess: { granted })
        guard session.checkRecordingAccess(), session.recordingReady else { throw QError("Initial recording grant") }
        granted = false
        guard !session.checkRecordingAccess(), !session.recordingReady, session.phase == .idle else {
            throw QError("Idle recording denial")
        }
        for mode in modes where mode.needsRecordingAccess {
            guard !BridgeSession.recordingAccessRequiresStop(true, mode: mode, phase: .connected),
                  !BridgeSession.recordingAccessRequiresStop(false, mode: mode, phase: .confirming),
                  BridgeSession.recordingAccessRequiresStop(false, mode: mode, phase: .authorizing),
                  BridgeSession.recordingAccessRequiresStop(false, mode: mode, phase: .connected) else {
                throw QError("Recording permission transition")
            }
            var phase = BridgeSession.Phase.connected
            var forwarded = 0
            for allowed in [true, false, true] {
                if BridgeSession.recordingAccessRequiresStop(allowed, mode: mode, phase: phase) { phase = .idle }
                if phase == .connected { forwarded += 1 }
            }
            guard phase == .idle, forwarded == 1 else { throw QError("Revoked session resumed") }
        }
        guard !BridgeSession.recordingAccessRequiresStop(false, mode: .touchpad, phase: .connected),
              !BridgeSession.recordingAccessRequiresStop(false, mode: .mirror, phase: .connected) else {
            throw QError("Unrelated mode stopped")
        }

        // Exercise native event construction with a fixed cursor and a sink
        // that only inspects events. No system input is posted.
        let touch = BridgeTouch()
        let move = BridgeInput(k: "move", x: 900, y: -900, text: nil)
        guard touch.allowed(move, typing: false, now: 1, secure: true, flags: []) == nil,
              touch.allowed(move, typing: false, now: 1, secure: false, flags: .maskCommand) == nil,
              touch.allowed(move, typing: false, now: 1, secure: false, flags: []) == .move(300, -300) else {
            throw QError("Touch policy")
        }
        var events: [CGEventType] = []
        BridgeTouch.emit(.move(12, -9), now: 1, cursor: { CGPoint(x: 40, y: 50) }) { events.append($0.type) }
        BridgeTouch.emit(.click(false), now: 1, cursor: { CGPoint(x: 40, y: 50) }) { events.append($0.type) }
        guard events == [.mouseMoved, .leftMouseDown, .leftMouseUp] else { throw QError("Captured touch events") }
    }

    private static func interruptedStartup() throws {
        let cancelled = BridgeLink { _ in preconditionFailure("An inactive link delivered an event") }
        cancelled.stop()
        do {
            _ = try BridgeProtocol.identity(for: BridgeLAN.loopback, launch: cancelled.launchChild)
            throw QError("Helper started after Stop")
        } catch is CancellationError {}

        for stop in [false, true] {
            let link = BridgeLink { _ in preconditionFailure("Unexpected bridge event") }
            var helper: Process?
            let start = ContinuousClock.now
            do {
                _ = try BridgeProtocol.identity(for: BridgeLAN.loopback, timeout: stop ? .seconds(6) : .milliseconds(150)) {
                    $0.executableURL = URL(fileURLWithPath: "/bin/sleep")
                    $0.arguments = ["8"]
                    helper = $0
                    try link.launchChild($0)
                    if stop { link.stop() }
                }
            } catch is QError {}
            guard let helper, !helper.isRunning, helper.terminationReason == .uncaughtSignal,
                  helper.terminationStatus == (stop ? SIGTERM : SIGKILL), ContinuousClock.now - start < .seconds(4)
            else { throw QError("Stopping or timing out the temporary identity did not release its helper") }
            link.stop()
        }
        print("Bridge startup stopped before launch, during generation and on timeout.")
    }

    @MainActor private static func runTests() async throws {
        try recordingPolicy()
        for ip in ["192.168.1.2", "10.1.2.3", "172.16.0.1", "172.31.255.254"] {
            precondition(BridgeLAN.isPrivate(ip))
        }
        for ip in ["", "127.0.0.1", "169.254.1.2", "172.32.0.1", "172.15.0.1", "0.0.0.0", "10.1.2.3/24", "10.0.0.1\0bad"] {
            precondition(!BridgeLAN.isPrivate(ip))
        }
        try interruptedStartup()
        let ip = "192.168.1.2"
        let identity = try BridgeProtocol.identity(for: ip)
        precondition(identity.key.contains("PRIVATE KEY") && !identity.cert.contains("PRIVATE KEY"))
        let payload = identity.cert.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: payload),
              SecCertificateCreateWithData(nil, der as CFData) != nil else { fatalError("invalid identity") }

        let html = try String(contentsOfFile: "ui/mobile.html", encoding: .utf8)
        try checkDisconnect(html)
        try checkMirrorProfiles()
        checkMirrorDecode(html)
        let marker = "/*__QUANT_HOST__*/"
        for key in [marker, "__MODE__", "__LANG__", "__API__"] {
            for bad in [html + key, html.replacingOccurrences(of: key, with: "")] {
                precondition((try? BridgeProtocol.mobilePage(bad, mode: .touchpad, typing: true)) == nil)
            }
        }
        let labels = ["Disconnect": "Trennen", "Start": "</script>__API__",
                      "Previous track": "Vorheriger Titel", "Page Down": "Bild ab"]
        let page = try BridgeProtocol.mobilePage(html, mode: .touchpad, typing: false, german: labels)
        precondition(page.components(separatedBy: "</script>").count == 2)
        precondition(page.components(separatedBy: "__API__").count == 2)
        let de = mobileContext(page.replacingOccurrences(of: "__MODE__", with: "touchpad"), mode: .touchpad)
        precondition(de.evaluateScript("nodes.editing.hidden && nodes.end.textContent==='Trennen'").toBool())
        precondition(de.evaluateScript("nodes.run.textContent==='</script>__API__'").toBool())
        precondition(de.evaluateScript("keys.prev['aria-label']==='Vorheriger Titel' && keys.forward.textContent==='Bild ab'").toBool())
        precondition(de.evaluateScript("nodes.type['aria-label']===nodes.type.placeholder").toBool())
        de.evaluateScript("nodes.type.value='blocked';nodes.typeSend.onclick()")
        precondition(de.evaluateScript("sent.length===0 && nodes.type.value==='blocked'").toBool())
        let ordinary = mobileContext(html.replacingOccurrences(of: "__MODE__", with: "touchpad"), mode: .touchpad)
        precondition(ordinary.evaluateScript("!nodes.editing.hidden && nodes.type.placeholder.includes('PC')").toBool())
        let mobile = try BridgeProtocol.mobilePage(html, mode: .microphone, typing: false)
        precondition(mobile.contains("audioWorklet.addModule(api+'pcm.js')") && !mobile.contains(marker))

        func parse(_ json: String, _ mode: BridgeMode = .camera) -> BridgeEvent? {
            BridgeProtocol.event(Data(json.utf8), mode: mode, ip: ip)
        }
        guard case .relay(.playing)? = parse(#"{"relay":"playing"}"#),
              case .relayJPEG(2)? = parse(#"{"relayJPEG":2}"#),
              parse(#"{"relay":"other"}"#) == nil,
              parse(#"{"relay":"playing"}"#, .speaker) == nil else { fatalError("RTSP relay events") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let saved = try BridgeCameraRelay.load(in: directory)
        let same = try BridgeCameraRelay.load(in: directory)
        let replacement = try BridgeCameraRelay.load(renew: true, in: directory)
        precondition(saved == same && saved.token != replacement.token)
        precondition(URL(string: saved.url)?.host == "127.0.0.1" && saved.token.count == 48)
        precondition(BridgeSelection(mode: .speaker, ip: ip, route: 0, typing: false, relay: saved).relay == nil)
        let file = directory.appendingPathComponent("LemurCam.json")
        try Data("invalid".utf8).write(to: file)
        precondition((try? BridgeCameraRelay.load(in: directory)) == nil)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: directory)
        precondition((try? BridgeCameraRelay.load(in: directory)) == nil)
        guard case .mirror(8, .full)? = parse(#"{"mirror":8}"#, .mirror),
              case .mirrorPaused? = parse(#"{"mirrorPaused":true}"#, .mirror),
              parse(#"{"mirrorPaused":true}"#, .speaker) == nil,
              case .mirror(9, .minimum)? = parse(#"{"mirror":9,"mirrorLevel":3}"#, .mirror),
              parse(#"{"mirror":10,"mirrorLevel":4}"#, .mirror) == nil else { fatalError("Mirror profiles") }
        let ticket = #"{"url":"https://192.168.1.2:4255/sample/","obs":"http://127.0.0.1:3910/example","fingerprint":"AB:CD"}"#
        guard case let .ticket(_, _, _, qr)? = parse(ticket), qr != nil else { fatalError("missing QR") }
        precondition(parse(ticket.replacingOccurrences(of: "127.0.0.1", with: ip)) == nil)
        precondition(parse(ticket.replacingOccurrences(of: "3910/example", with: "3910@192.168.1.2/example")) == nil)
        guard case .pair("328745", "192.168.1.3")? = parse(#"{"pair":"328745","ip":"192.168.1.3"}"#) else {
            fatalError("pairing")
        }
        precondition(parse(#"{"pair":"1A2745","ip":"192.168.1.3"}"#) == nil)
        guard case .failure? = parse(#"{"pair":"328745","ip":"203.0.113.1"}"#) else { fatalError("peer") }
        guard case .ready? = parse(#"{"ready":true}"#) else { fatalError("approval") }
        let fallback = #"{"jpegReason":"decoder"}"#
        guard case .jpegReason(.decoder)? = parse(fallback) else { fatalError("missing decoder diagnostic") }
        let playback = #"{"speaker":{"state":"playing","peak":37,"bufferMs":79,"seq":12}}"#
        guard case .speaker(let reading)? = parse(playback, .speaker) else { fatalError("missing browser report") }
        precondition(parse(playback, .touchpad) == nil && parse(playback, .camera) == nil)
        for pair in [("37", "-1"), ("37", "101"), ("79", "1001"), ("playing", "unexpected"), ("12", "0")] {
            precondition(parse(playback.replacingOccurrences(of: pair.0, with: pair.1), .speaker) == nil)
        }
        var health = BridgeSpeakerHealth()
        let time = ContinuousClock.now
        precondition(health.phone(now: time) == .idle)
        health.receive(reading, now: time)
        precondition(health.phone(now: time + .seconds(1)) == .playing)
        health.receive(reading, now: time + .seconds(3))
        precondition(health.phone(now: time + .seconds(4)) == .stale)
        health.receive(.init(state: .stopped, peak: 0, bufferMs: 0, seq: 14), now: time)
        health.receive(.init(state: .playing, peak: 99, bufferMs: 160, seq: 13), now: time)
        precondition(health.phone(now: time + .seconds(6)) == .stopped)
        precondition(BridgeSpeakerHealth.guidance(.signal, .playing).contains("Test phone sound"))
        precondition(BridgeSpeakerHealth.guidance(.silent, .silent).contains("volume"))
        precondition(BridgeSpeakerHealth.guidance(.waiting, .waiting).contains("Recording"))
        precondition(BridgeSpeakerHealth.guidance(.decodeError, .waiting).contains("format"))
        precondition(parse(fallback, .speaker) == nil && parse(#"{"jpegReason":"arbitrary"}"#) == nil)
        let pcm = #"{"pcm":"AAABAP9/AIA="}"#
        guard case let .pcm(bytes)? = parse(pcm, .microphone) else { fatalError("pcm") }
        precondition(parse(pcm, .camera) == nil && parse(#"{"pcm":"AA=="}"#, .microphone) == nil)
        let mono = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let recording = BridgePCM.microphone(bytes, format: mono)!
        precondition(recording.frameLength == 4 && recording.floatChannelData![0][3] == -1)
        precondition(recording.floatChannelData![0][2] > 0.99)
        for interleaved in [false, true] {
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                       channels: 2, interleaved: interleaved)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3)!
            buffer.frameLength = 3
            for (i, sample) in [Float(0.5), 1.1, .nan].enumerated() {
                buffer.floatChannelData![0][i * buffer.stride] = sample
                buffer.floatChannelData![1][i * buffer.stride] = -sample
            }
            let stereo = try BridgePCM.stereo(buffer)
            precondition([UInt8](stereo) == [0,64,0,192,255,127,0,128,0,0,0,0])
        }

        func image(_ width: Int) -> Data {
            let color = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5))
            return CIContext().jpegRepresentation(of: color.cropped(to: CGRect(x: 0, y: 0, width: width, height: 160)),
                                                   colorSpace: CGColorSpaceCreateDeviceRGB())!
        }
        let jpeg = image(720)
        let wide = BridgeProtocol.cameraJPEG(image(1280), fps: 24)
        precondition(wide?.image.width == 960 && wide?.width == 1280 && wide?.height == 160)
        precondition(BridgeProtocol.cameraJPEG(image(1281), fps: 24) == nil &&
                     BridgeProtocol.cameraJPEG(Data(), fps: 0) == nil)
        precondition(parse(#"{"jpeg":"AA==","fps":25}"#) == nil)
        guard case .camera(let frame)? = parse("{\"jpeg\":\"\(jpeg.base64EncodedString())\",\"fps\":25}"),
              frame.fps == 25, frame.width == 720, frame.codec == .jpeg else {
            fatalError("camera decode")
        }
        var traffic = BridgeCameraTraffic()
        precondition(traffic.record(100_000, at: 5) == nil)
        precondition(traffic.record(125_000, at: 5.5) == nil)
        precondition(traffic.record(125_000, at: 6) == 2)
        precondition(traffic.record(30_000, at: 6.1) == 2)
        precondition(traffic.record(30_000, at: 8) == nil)

        func action(_ key: String, _ text: String? = nil, typing: Bool = false) -> BridgeAction? {
            BridgeAction(BridgeInput(k: key, x: -900, y: 880, text: text), typing: typing)
        }
        precondition(action("move") == .move(-300, 300))
        precondition(action("left") == .click(false) && action("right") == .click(true))
        precondition(action("erase") == nil && action("text", "Hello") == nil)
        precondition(action("return", typing: true) == nil && action("text", "A\nB", typing: true) == nil)
        precondition(action("text", "Hello", typing: true) == .text("Hello"))
        precondition(action("text", String(repeating: "A", count: 401), typing: true) == nil)
        let pad = BridgeTouch()
        precondition(BridgeTouch.block(secure: true, flags: [.maskCommand]) == .secureInput)
        precondition(BridgeTouch.block(secure: false, flags: [.maskAlternate]) == .modifiers)
        precondition(BridgeTouch.block(secure: false, flags: []) == nil)
        func permitted(_ key: String, _ time: Double, secure: Bool = false, flags: CGEventFlags = []) -> Bool {
            pad.allowed(BridgeInput(k: key, x: 1, y: 1, text: "Hello"), typing: true, now: time,
                        secure: secure, flags: flags) != nil
        }
        precondition(!permitted("text", 1, secure: true) && !permitted("left", 1, flags: .maskCommand))
        precondition(permitted("text", 1) && !permitted("erase", 1.49))
        precondition(permitted("move", 1.49) && !permitted("move", 1.49, flags: .maskControl))
        precondition(permitted("erase", 1.5) && !permitted("erase", 1.55) && permitted("erase", 1.61))
        precondition(permitted("play", 2) && !permitted("more", 2.12) && permitted("more", 2.16))

        // The sender waits for an acknowledgement before writing the rest. A
        // read that delays the first line until EOF would fail this fixture.
        let pipe = Pipe(), ack = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let writer = pipe.fileHandleForWriting
            defer { try? writer.close() }
            try? writer.write(contentsOf: Data("pair\n".utf8))
            guard ack.wait(timeout: .now() + 2) == .success else { return }
            try? writer.write(contentsOf: Data(repeating: 88, count: 90_000))
            try? writer.write(contentsOf: Data("\nready\n".utf8))
        }
        var lengths = [Int]()
        BridgeProtocol.lines(from: pipe.fileHandleForReading) { line in
            lengths.append(line.count)
            ack.signal()
        }
        precondition(lengths == [4, 90_000, 5])
        // Interleave control lines with a binary payload containing newlines
        // and a partial header. The next control must still be readable.
        let mixed = Pipe()
        let packets = Data("ok\n".utf8) + Data([0, 0, 0, 5, 29, 0xff, 0xd8, 10, 0xff, 0xd9]) + Data("clear\n".utf8)
        try mixed.fileHandleForWriting.write(contentsOf: packets.prefix(5))
        try mixed.fileHandleForWriting.write(contentsOf: packets.dropFirst(5))
        try mixed.fileHandleForWriting.close()
        var received = [String]()
        BridgeProtocol.lines(from: mixed.fileHandleForReading, image: { data, fps in
            precondition(data == Data([0xff, 0xd8, 10, 0xff, 0xd9]) && fps == 29)
            received.append("frame")
        }) { line in received.append(String(decoding: line, as: UTF8.self)) }
        precondition(received == ["ok", "frame", "clear"])
        // A pipe can stay open for hours. Both clean packet boundaries
        // and a partial header must allow spent storage to be released.
        for tail in [Data(), Data([1, 0, 0, 17])] {
            var pending = tail
            let block = Data(repeating: 88, count: 15_432)
            for _ in 0..<500 {
                pending.append(block)
                pending.append(tail)
                BridgeProtocol.discard(tail.count + block.count, from: &pending)
                precondition(pending == tail && pending.startIndex < 65_536)
            }
        }
        var counter = BridgeFrameRate()
        for i in 0...45 { counter.record(at: 140 + Double(i) / 30) }
        precondition(counter.value(at: 141.5) == 30 && counter.value(at: 143) == nil)
        counter.record(at: 144)
        precondition(counter.value(at: 144) == nil)
        for i in 1...5 { counter.record(at: 144 + Double(i) / 4) }
        precondition(counter.value(at: 145.25) == 4)
        var sample = BridgeMotionSample(start: 10)
        for i in 1...300 {
            sample.record(at: 10 + Double(i) / 30, shortEdge: i <= 30 ? 1080 : 720, codec: .h264)
        }
        precondition(sample.rate == 30 && sample.longestPause == 33)
        precondition(sample.seconds == Array(repeating: 30, count: 10))
        precondition(sample.format == "H.264 · most common 720p · 720p–1080p")
        var stalled = BridgeMotionSample(start: 10)
        precondition(stalled.longestPause == 10_000 && stalled.format == "No frames displayed")
        for i in 1...38 {
            stalled.record(at: 10 + Double(i) / 4, shortEdge: 270, codec: i < 10 ? .h264 : .jpeg)
        }
        stalled.record(at: 22, shortEdge: 1080, codec: .h264)
        precondition(stalled.rate == 3.8 && stalled.longestPause == 500)
        precondition(stalled.seconds.last == 2 && stalled.format == "H.264 + JPEG · 270p")
        let feed = BridgeCameraFeed()
        feed.motion.begin()
        let began = feed.motion.started!
        let low = BridgeCameraFrame(image: frame.image, width: 720, height: 1280, codec: .h264, fps: 30)
        let high = BridgeCameraFrame(image: frame.image, width: 1920, height: 1080, codec: .h264, fps: 30)
        var wakeups = 0
        let observation = feed.activityChanged.sink { wakeups += 1 }
        defer { observation.cancel() }
        precondition(feed.nextRefresh(at: began) == nil && !feed.stalled(at: began))
        for index in 0...150 { feed.ingest(low, at: began + Double(index) / 30) }
        precondition(wakeups == 1 && feed.nextRefresh(at: began + 5) == 0.5)
        precondition(feed.nextRefresh(at: began + 6.25) == 0.25)
        precondition(feed.stalled(at: began + 6.5) && feed.nextRefresh(at: began + 100) == nil)
        feed.ingest(high, at: began + 101)
        precondition(wakeups == 2 && feed.nextRefresh(at: began + 101) == 0.5)
        for i in 1...8 {
            feed.motion.display(at: began + Double(i), frame: i % 2 == 0 ? high : low)
        }
        feed.motion.finish()
        guard let result = feed.motion.result else { fatalError("Missing motion result") }
        precondition(feed.motion.started == nil && result.longestPause == 2000)
        precondition(result.format == "H.264 · most common 720p · 720p–1080p")
        precondition(result.summary.hasSuffix("1, 1, 1, 1, 1, 1, 1, 1, 0, 0"))
        feed.clear()
        precondition(wakeups == 3 && feed.nextRefresh(at: began + 102) == nil)
        precondition(feed.motion.result == nil)
        try await BridgeLoopback.run()
        print("Bridge fixtures passed")
    }
}

// Keep both sides of the test on loopback. Only the ephemeral certificate
// fingerprint supplied through the child pipe is trusted for this session.
private final class LocalTLS: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let fingerprint: String
    init(_ fingerprint: String) { self.fingerprint = fingerprint }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.host == BridgeLAN.loopback, let trust = space.serverTrust,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let cert = chain.first,
              SHA256.hash(data: SecCertificateCopyData(cert) as Data).map({ String(format: "%02X", $0) })
                  .joined(separator: ":") == fingerprint,
              SecTrustSetAnchorCertificates(trust, [cert] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
private final class LocalPhone {
    private(set) var page = ""
    let base: URL
    let obs: URL?
    let origin: String
    let session: URLSession

    init(address: String, obs: String, fingerprint: String) throws {
        guard let base = URL(string: address), base.host == BridgeLAN.loopback, base.scheme == "https",
              let port = base.port, !fingerprint.isEmpty else { throw QError("Missing loopback ticket.") }
        self.base = base
        self.origin = "https://127.0.0.1:\(port)"
        self.obs = obs.isEmpty ? nil : URL(string: obs)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        session = URLSession(configuration: config, delegate: LocalTLS(fingerprint), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    @discardableResult
    func request(_ action: String, data: Data? = nil, status: Int = 200, headers: [String: String] = [:],
                 browser: Bool = false) async throws -> (Data, HTTPURLResponse) {
        guard let url = browser ? obs : base, url.host == BridgeLAN.loopback else {
            throw QError("Missing local browser address.")
        }
        var request = URLRequest(url: action.isEmpty ? url : url.appendingPathComponent(action))
        if !action.isEmpty && !browser && action != "pcm.js" {
            request.httpMethod = "POST"
            request.httpBody = data
            request.setValue(origin, forHTTPHeaderField: "Origin")
            request.setValue(String(repeating: "a", count: 32), forHTTPHeaderField: "X-QUANT")
        }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (body, response) = try await session.data(for: request)
        guard let reply = response as? HTTPURLResponse, status == 0 || reply.statusCode == status else {
            throw QError("Unexpected status for \(action), expected \(status), received \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        return (body, reply)
    }

    func pairing(_ mode: BridgeMode) async throws -> String {
        let (body, response) = try await request("")
        page = String(decoding: body, as: UTF8.self)
        let policy = response.value(forHTTPHeaderField: "Content-Security-Policy") ?? ""
        guard let nonce = page.components(separatedBy: "<script nonce=\"").dropFirst().first?.split(separator: "\"").first,
              nonce.count >= 22, policy.contains("script-src 'nonce-\(nonce)'"),
              !policy.contains("script-src 'unsafe-inline'"), !policy.contains("worker-src blob:") else {
            throw QError("The mobile page did not restrict script execution")
        }
        try await request("pcm.js", status: 403)
        guard page.contains("mode='\(mode.rawValue)'"), page.contains("api='\(base.path())'"), page.contains("lang=\"en\""),
              !page.contains("PRIVATE KEY") else { throw QError("Unexpected phone page.") }
        try await request("get", status: 403)
        try await request("pair", status: 403, headers: ["Origin": "https://127.0.0.1:1"])
        let code = String(decoding: try await request("pair").0, as: UTF8.self)
        precondition(code.utf8.count == 6 && code.allSatisfy(\.isNumber))
        try await request("put", data: Data([1, 2]), status: 403)
        try await request("speaker", data: Data("{}".utf8), status: 403)
        try await request("pair", status: 409, headers: ["X-QUANT": String(repeating: "b", count: 32)])
        return code
    }

    func nextData(revision: String? = nil) async throws -> (Data, String?) {
        for _ in 0..<100 {
            let (bytes, reply) = try await request("get", status: 0, headers: ["X-Revision": revision ?? ""])
            if reply.statusCode == 200 { return (bytes, reply.value(forHTTPHeaderField: "X-Revision")) }
            guard reply.statusCode == 204 else { throw QError("Unexpected data status.") }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw QError("Timed out waiting for phone data.")
    }

    func assertClosed() async throws {
        for _ in 0..<20 {
            do {
                try await request("", status: 0)
                try await Task.sleep(for: .milliseconds(20))
            } catch is URLError { return }
        }
        throw QError("The bridge was still listening after disconnection.")
    }
}

@MainActor
private enum BridgeLoopback {
    static func selection(_ mode: BridgeMode, typing: Bool = true) -> BridgeSelection {
        let result = BridgeSelection(mode: mode, ip: BridgeLAN.loopback, source: .display, route: 29, typing: typing)
        precondition(result.mode == mode && result.canStart)
        precondition(result.source == (mode == .mirror ? .display : nil))
        precondition(result.route == (mode == .microphone ? 29 : 0))
        precondition(result.typing == (mode == .touchpad && typing))
        precondition(!BridgeSelection(mode: mode, ip: "", source: .display, route: 29, typing: false).canStart)
        if mode == .mirror {
            precondition(!BridgeSelection(mode: mode, ip: BridgeLAN.loopback, source: nil, route: 0, typing: false).canStart)
        }
        return result
    }

    static func wait(_ title: String, until test: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while !test() {
            if ProcessInfo.processInfo.systemUptime > deadline { throw QError("Timed out waiting for \(title).") }
            try await Task.sleep(for: .milliseconds(12))
        }
    }

    static func bars(width: Int = 960, height: Int = 540) -> CIImage {
        let field = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        return CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: width / 2, height: height))
            .composited(over: field)
    }

    static func checkBars(_ image: CGImage) {
        var pixels = [UInt8](repeating: 0, count: 64)
        pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress!, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        precondition(pixels[33] > 230 && pixels[38] < 25)
    }

    static func camera() async throws {
        let controller = BridgeSession()
        defer { controller.stop() }
        controller.start(selection(.camera))
        try await wait("camera QR") { controller.phase != .preparing }
        guard controller.phase == .scanning, controller.qr != nil else { throw QError(verbatim: controller.message) }
        let phone = try LocalPhone(address: controller.address, obs: controller.obs, fingerprint: controller.fingerprint)
        controller.approve()
        precondition(controller.phase == .scanning)
        let code = try await phone.pairing(.camera)
        try await wait("camera pairing") { controller.phase == .confirming }
        precondition(controller.code == code && controller.qr == nil && controller.address.isEmpty)
        try await phone.request("frame", status: 204, browser: true)
        controller.approve()
        try await wait("camera approval") { controller.phase == .connected }
        precondition(controller.code.isEmpty && !controller.obs.isEmpty)
        // Simulate camera callbacks, including a JPEG completed after Stop.
        // The script chooses the facing mode, scales and throttles the frames.
        let js = BridgeFixtures.mobileContext(phone.page, mode: .camera)
        js.evaluateScript("""
            let stopped=0,options,nextFrame,encode,draws=0;
            const navigator={mediaDevices:{getUserMedia:async opts=>{
              options=opts;return {getTracks:()=>[{stop(){stopped++}}]}
            }}};
            const performance={now:()=>0};
            const canvas={getContext:()=>({drawImage(){draws++}}),toBlob:callback=>encode=callback};
            document.createElement=()=>canvas;
            Object.assign(nodes.camera,{videoWidth:1920,videoHeight:1080,play:async()=>{},
              requestVideoFrameCallback:callback=>nextFrame=callback});
            nodes.flip.onclick();sizes[640].onclick();nodes.run.onclick()
            """)
        precondition(js.evaluateScript("options.video.facingMode==='user' && canvas.width===640 && canvas.height===360").toBool())
        precondition(js.evaluateScript("""
            document.documentElement.classList.has('camera-page') && nodes.quality.role==='group' &&
            sizes[640]['aria-pressed']==='true' && sizes[0]['aria-pressed']==='false' &&
            nodes.fullHD.hidden // This context uses the JPEG fallback.
            """).toBool())
        js.evaluateScript("encode({size:4500});nextFrame(15);nextFrame(34);nodes.run.onclick();encode({size:4600});nextFrame(80)")
        precondition(js.evaluateScript("draws===2 && stopped===1 && sent.length===1 && calls.slice(-2).join()==='put,1,clear,2'").toBool())
        js.evaluateScript("nodes.end.onclick()")
        let browser = try await phone.request("", browser: true)
        precondition(String(decoding: browser.0, as: UTF8.self).contains("/stream"))
        let jpeg = CIContext().jpegRepresentation(of: bars(), colorSpace: CGColorSpaceCreateDeviceRGB())!
        try await phone.request("put", data: Data([1,2,3,4]), status: 400)
        try await phone.request("put", data: jpeg, headers: ["X-Sequence": "2", "X-Camera-Fallback": "profile"])
        try await wait("camera preview") { controller.preview != nil }
        precondition(controller.preview?.width == 960 && controller.camera.jpegReason == .profile)
        precondition(controller.camera.stream?.resolution == "540p" && controller.camera.stream?.dimensions == "960 × 540")
        checkBars(controller.preview!)
        let frame = try await phone.request("frame", browser: true)
        precondition(frame.0 == jpeg && frame.1.mimeType == "image/jpeg")
        try await phone.request("clear", headers: ["X-Sequence": "3"])
        try await wait("preview clearing") { controller.preview == nil }
        precondition(controller.camera.jpegReason == nil && controller.camera.stream == nil)
        try await phone.request("put", data: jpeg, headers: ["X-Sequence": "2"])
        try await phone.request("frame", status: 204, browser: true)
        try await phone.request("bye")
        try await wait("camera disconnection") { controller.phase == .idle }
        precondition(controller.peer.isEmpty && controller.obs.isEmpty && controller.preview == nil && controller.selection == nil)
        try await phone.assertClosed()
        print("wificam: HTTPS pairing and consent, thumbnail contrast, exact OBS JPEG, late-frame suppression and disconnect passed")
    }

    static func pairWithoutAccess(_ controller: BridgeSession, typing: Bool = false) async throws -> LocalPhone {
        controller.start(selection(.touchpad, typing: typing))
        try await wait("touchpad QR") { controller.phase != .preparing }
        guard controller.phase == .scanning, controller.qr != nil else { throw QError(verbatim: controller.message) }
        let phone = try LocalPhone(address: controller.address, obs: controller.obs, fingerprint: controller.fingerprint)
        precondition(!controller.checkPointerAccess() && !controller.pointerReady)
        precondition(controller.phase == .scanning && controller.qr != nil)
        let code = try await phone.pairing(.touchpad)
        try await wait("touchpad confirmation") { controller.phase == .confirming }
        precondition(controller.code == code && controller.peer == BridgeLAN.loopback)
        let js = BridgeFixtures.mobileContext(phone.page, mode: .touchpad)
        precondition(js.evaluateScript("!nodes.editing.hidden").toBool() == typing)
        precondition(js.evaluateScript("nodes.type.placeholder.includes('Mac')").toBool())
        return phone
    }

    static func touchpadPermissions() async throws {
        // AX information is diagnostic only. None of these states may
        // change the authoritative pointer gate exercised below.
        precondition(QPointerHint(anyAX: false, allAX: nil) == .unavailable)
        precondition(QPointerHint(anyAX: false, allAX: false) == .unavailable)
        precondition(QPointerHint(anyAX: true, allAX: false) == .someApps)
        precondition(QPointerHint(anyAX: true, allAX: true) == .trusted)
        precondition(QPointerHint(anyAX: true, allAX: nil) == .trusted)
        var permission = false
        let move = Data(#"{"k":"move","x":2,"y":-1}"#.utf8)
        var delivered = 0
        let controller = BridgeSession(pointerAccess: { permission }, pointerInput: { input, typing in
            precondition(permission && !typing && BridgeAction(input, typing: typing) == .move(2, -1))
            delivered += 1
        })
        defer { controller.stop() }

        func checkStopped(_ phone: LocalPhone) async throws {
            precondition(controller.phase == .idle && !controller.pointerReady && controller.selection == nil)
            precondition(controller.code.isEmpty && controller.peer.isEmpty && controller.lastGesture == nil)
            try await phone.assertClosed()
        }

        // Denied access must leave the same request pending on both sides.
        // Verify a real ticket is decodable, not merely a non-nil image.
        controller.start(selection(.touchpad, typing: false))
        try await wait("touchpad QR decoding") { controller.phase != .preparing }
        guard let qr = controller.qr, controller.phase == .scanning, !controller.pointerReady else {
            throw QError("No readable QR ticket before permission.")
        }
        let scan = VNDetectBarcodesRequest()
        scan.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: qr).perform([scan])
        precondition(scan.results?.count == 1 && scan.results?.first?.payloadStringValue == controller.address)
        controller.stop()
        let phone = try await pairWithoutAccess(controller)
        let code = controller.code
        precondition(!controller.checkPointerAccess() && controller.phase == .confirming)
        permission = true
        precondition(controller.checkPointerAccess() && controller.pointerReady)
        try await phone.request("put", data: move, status: 403)
        permission = false // A stale positive UI state must not authorize the phone.
        controller.approve()
        precondition(!controller.pointerReady && controller.phase == .confirming && controller.code == code)
        let pending = try await phone.request("pair").0
        precondition(pending == Data(code.utf8))
        try await phone.request("put", data: move, status: 403)
        precondition(delivered == 0)
        permission = true
        controller.approve()
        try await wait("touchpad approval after permission grant") { controller.phase == .connected }
        let approved = try await phone.request("pair").0
        precondition(approved == Data("ok".utf8) && controller.pointerReady && controller.code.isEmpty)
        permission = false
        precondition(!controller.checkPointerAccess())
        try await checkStopped(phone)

        // Revoke between approval and acknowledgement, once with an explicit
        // permission poll and once relying on the ready event itself.
        for poll in [true, false] {
            let pending = try await pairWithoutAccess(controller)
            permission = true
            controller.approve()
            precondition(controller.phase == .authorizing)
            permission = false
            if poll {
                precondition(!controller.checkPointerAccess())
            } else {
                try await wait("revocation on touchpad ready") { controller.phase == .idle }
            }
            try await checkStopped(pending)
        }

        let fresh = try await pairWithoutAccess(controller)
        precondition(fresh.base != phone.base)
        permission = true
        controller.approve()
        try await wait("touchpad reconnection") { controller.phase == .connected }
        try await phone.assertClosed()
        try await fresh.request("put", data: move)
        try await wait("synthetic pointer input") { delivered == 1 }
        permission = false
        // The listener may close before the HTTP acknowledgement arrives.
        do { try await fresh.request("put", data: move) }
        catch let error as URLError where error.code == .networkConnectionLost { }
        try await wait("revocation on touchpad input") { controller.phase == .idle }
        try await checkStopped(fresh)
        precondition(delivered == 1)
        print("Touchpad QR before permission, pending code, retry, revocation during approval, connection and input, and listener shutdown passed")
    }

    static func recordingPermissions() async throws {
        for mode in [BridgeMode.speaker, .mirror] {
            var allowed = false
            let controller = BridgeSession(recordingAccess: { allowed })
            defer { controller.stop() }
            controller.start(selection(mode))
            try await wait("recording QR") { controller.phase != .preparing }
            guard controller.phase == .scanning else { throw QError(verbatim: controller.message) }
            let phone = try LocalPhone(address: controller.address, obs: controller.obs, fingerprint: controller.fingerprint)
            let code = try await phone.pairing(mode)
            try await wait("pending capture") { controller.phase == .confirming }
            if mode == .mirror {
                // A blanket grant cannot choose the content for this phone.
                allowed = true
                var answer: QSourcePicker.Reply?
                let show: BridgeSession.Choose = { source, reply in
                    precondition(source == .display)
                    answer = reply
                    return nil
                }
                controller.approve(choose: show)
                precondition(controller.phase == .choosing && !controller.sharing)
                let waiting = try await phone.request("pair").0
                precondition(waiting == Data(code.utf8))
                answer?(.success(nil))
                precondition(controller.phase == .confirming && controller.code == code)
                controller.approve(choose: show)
                answer?(.failure(QError("Picker failed")))
                precondition(controller.phase == .confirming && !controller.sharing)
                let pending = try await phone.request("pair").0
                precondition(pending == Data(code.utf8))
                controller.approve(choose: show)
                controller.stop()
                answer?(.failure(QError("Stale reply")))
                precondition(controller.phase == .idle && controller.message.isEmpty)
                try await phone.assertClosed()
                continue
            }
            controller.approve()
            precondition(!controller.recordingReady && controller.phase == .confirming && controller.code == code)
            let pending = try await phone.request("pair").0
            precondition(pending == Data(code.utf8))
            allowed = true
            precondition(controller.checkRecordingAccess() && controller.phase == .confirming)
            // A fresh user decision is still required. Revoke before the
            // server replies so no system capture can start in a fixture.
            controller.approve()
            precondition(controller.phase == .authorizing)
            allowed = false
            try await wait("permission lost before recording") { controller.phase == .idle }
            precondition(!controller.sharing && !controller.recordingReady)
            try await phone.assertClosed()
        }
        print("Speaker revocation and cancelled, failed and delayed mirror choices keep the phone locked")
    }

    static func declineAndReconnect() async throws {
        var controller: BridgeSession? = BridgeSession(pointerAccess: { false }, pointerInput: { _, _ in
            fatalError("Input before touchpad approval.")
        })
        defer { controller?.stop() }
        let first = try await pairWithoutAccess(controller!, typing: true)
        controller?.stop()
        precondition(controller?.selection == nil && controller?.code == "" && controller?.phase == .idle)
        let second = try await pairWithoutAccess(controller!)
        try await first.assertClosed()
        precondition(first.base != second.base)
        let released = { [weak controller] in controller == nil }
        controller = nil
        precondition(released())
        try await second.assertClosed()
        print("Touchpad decline, reconnect without typing, fresh ticket and deinit shutdown passed")
    }

    /// Observe the transport directly for modes whose approved UI session would
    /// operate a real device, and for inspecting raw touchpad messages.
    final class Observer {
        var events = [BridgeEvent]()
        lazy var link = BridgeLink { [weak self] event in self?.events.append(event) }

        @MainActor func next() async throws -> BridgeEvent {
            try await BridgeLoopback.wait("bridge event") { !self.events.isEmpty }
            let event = events.removeFirst()
            if case .failure(let message) = event { throw QError(verbatim: message) }
            return event
        }

        @MainActor func open(_ mode: BridgeMode) async throws -> LocalPhone {
            let options = BridgeLoopback.selection(mode)
            link.start(mode: options.mode, ip: options.ip, typing: options.typing)
            guard case .ticket(let url, let obs, let fingerprint, let qr) = try await next(),
                  qr != nil, obs.isEmpty else { throw QError("Missing or unexpected \(mode.rawValue) ticket.") }
            let phone = try LocalPhone(address: url, obs: obs, fingerprint: fingerprint)
            let code = try await phone.pairing(mode)
            guard case .pair(let received, let ip) = try await next(), ip == BridgeLAN.loopback, received == code else {
                throw QError("Mismatched pairing request.")
            }
            link.send("allow", value: "000000")
            let denied = try await phone.request("pair").0
            precondition(denied == Data(code.utf8))
            link.send("allow", value: code)
            guard case .ready = try await next() else { throw QError("Missing approval.") }
            let approved = try await phone.request("pair").0
            precondition(approved == Data("ok".utf8))
            return phone
        }
    }

    static func mic(_ phone: LocalPhone, _ observer: Observer) async throws {
        let (source, response) = try await phone.request("pcm.js")
        let script = String(decoding: source, as: UTF8.self)
        precondition(response.mimeType == "text/javascript" && script.contains("registerProcessor('pcm'"))
        precondition(phone.page.contains("audioWorklet.addModule(api+'pcm.js')"))
        let context = JSContext()!
        context.evaluateScript("""
            const sampleRate=48000;
            let worklet, sent=[];
            class AudioWorkletProcessor {
                constructor(){this.port={postMessage:samples=>sent.push(Array.from(samples))}}
            }
            function registerProcessor(name, Processor){if(name==='pcm')worklet=new Processor()}
            """)
        context.evaluateScript(script)
        context.evaluateScript("""
            worklet.process([[]]);
            for(let i=0;i<15;i++)worklet.process([[new Float32Array(128).fill(i)]])
            """)
        precondition(context.exception == nil)
        precondition(context.evaluateScript("sent.length===2 && sent[0].length===960 && sent[0][959]===7 && sent[1][0]===7 && sent[1][959]===14").toBool())
        // Exercise the page's real fallback processor and resampling logic.
        let js = BridgeFixtures.mobileContext(phone.page, mode: .microphone)
        js.evaluateScript("""
            let closed=0,stopped=0,settings,rateRequests=0;
            class Blob {constructor(parts){this.parts=parts}}
            class AudioContext {
              constructor(opts){
                if(opts?.sampleRate===48000){
                  rateRequests++;
                  throw Object.assign(Error(),{name:'NotSupportedError'})
                }
                this.sampleRate=44100
              }
              async resume(){} async close(){closed++}
              createMediaStreamSource(){return {connect(){}}}
              createScriptProcessor(){return {connect(){},disconnect(){}}}
            }
            const navigator={mediaDevices:{getUserMedia:async opts=>{
              settings=opts;return {getTracks:()=>[{stop(){stopped++}}]}
            }}};
            nodes.run.onclick()
            """)
        guard js.evaluateScript("settings?.audio.channelCount===1 && !settings.video && live && rateRequests===1").toBool() else {
            throw QError("Phone microphone could not use the default device rate.")
        }
        // Splitting the same stream into render callbacks must not change its clock or samples.
        let boundaries = js.evaluateScript("""
            [8000,16000,22050,44100,48000,96000].every(rate=>{
              const signal=Float32Array.from({length:32768},(_,i)=>Math.sin(i*.07));
              const reference=microphonePCM(rate)(signal);
              const convert=microphonePCM(rate);
              let n=0;
              for(let i=0;i<signal.length;i+=1024){
                if(convert([]).length)return false;
                const block=convert(signal.subarray(i,i+1024));
                if(block.some(sample=>sample!==reference[n++]))return false
              }
              return n===reference.length && n===1+Math.floor((signal.length-1)*48000/rate)
                  && (rate!==48000 || reference.every((x,i)=>x===Math.trunc(signal[i]*32767)))
            })
            """).toBool()
        let batching = js.evaluateScript("""
            const backlog=[12288,12288,6144,6144,32770].map((n,i)=>new Uint8Array(n).fill(i+1).buffer);
            const original=backlog.slice();
            const lengths=[],received=[];
            while(backlog.length){
              const batch=microphoneBatch(backlog);
              if(!batch.length)break;
              lengths.push(batch.reduce((n,b)=>n+b.byteLength,0));
              for(const b of batch)received.push(...new Uint8Array(b))
            }
            !backlog.length && lengths.every(n=>n>0 && n<=16384 && n%2===0)
              && received.join()===original.map(b=>new Uint8Array(b).join()).join()
            """).toBool()
        guard boundaries && batching else { throw QError("Phone microphone timing or packet limit failed.") }
        js.evaluateScript("""
            const inputData=Float32Array.from({length:883},(_,i)=>i<220?1.5:i<441?-1.5:i<661?.25:-.5);
            processor.onaudioprocess({inputBuffer:{getChannelData:()=>inputData}})
            """)
        let bytes = js.evaluateScript("Array.from(new Uint8Array(sent[0].parts[0]))").toArray() as! [NSNumber]
        // The extra input is exactly on the next 20 ms boundary. Keep the
        // first packet for the fixed-duration host check.
        guard bytes.count == 1922 else { throw QError("Unexpected microphone sample count.") }
        let payload = Data(bytes.prefix(1920).map(\.uint8Value))
        js.evaluateScript("nodes.run.onclick();nodes.end.onclick()")
        precondition(js.evaluateScript("closed===1 && stopped===1 && !live && !timers.size").toBool())
        try await phone.request("put", data: Data([1, 2, 3]), status: 400)
        try await phone.request("put", data: payload)
        guard case .pcm(let pcm) = try await observer.next(), pcm == payload,
              let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let output = BridgePCM.microphone(pcm, format: format), let values = output.floatChannelData?[0] else {
            throw QError("Phone microphone packet did not round-trip.")
        }
        precondition(Double(output.frameLength) / output.format.sampleRate == 0.02)
        func input(_ i: Int) -> Double { i < 220 ? 1.5 : i < 441 ? -1.5 : i < 661 ? 0.25 : -0.5 }
        for i in 0..<960 {
            let (j, r) = (i * 44_100).quotientAndRemainder(dividingBy: 48_000)
            let sample = input(j) + (input(j + 1) - input(j)) * Double(r) / 48_000
            let wanted = Int(max(-1, min(1, sample)) * 32767)
            precondition(values[i] == Float(wanted) / 32768)
        }
        let played = DispatchSemaphore(value: 0)
        observer.link.routeMicrophone { bytes in
            precondition(!Thread.isMainThread && bytes == payload)
            played.signal()
        }
        for _ in 0..<12 {
            try await phone.request("put", data: payload)
            precondition(played.wait(timeout: .now() + 2) == .success)
        }
        precondition(observer.events.isEmpty && observer.link.receivedAt != .distantPast)
        print("wifimic: 12 PCM blocks delivered off-main. 20 ms at 44.1 kHz with lookahead to 960 mono samples at 48 kHz, clipping, HTTPS, bad packet and track cleanup passed")
    }

    static func touchpad(_ phone: LocalPhone, _ observer: Observer) async throws {
        try await phone.request("speaker", data: Data("{}".utf8), status: 404)
        // Run each tick in its own JS turn so the previous POST can finish.
        // Fractional deltas must survive rounding without sending zero moves.
        let fine = BridgeFixtures.mobileContext(phone.page, mode: .touchpad)
        fine.evaluateScript("""
            const point=(x,y,n=1)=>({pointerId:n,clientX:x,clientY:y});
            const tick=[...timers.values()].find(t=>t.ms===20).fn;
            pad.onpointerdown(point(30,40));pad.onpointermove(point(35,41));tick();
            pad.onpointermove(point(29,39));tick();pad.onpointerup(point(31,40));
            pad.onpointerdown(point(30,40));start-=600;pad.onpointerup(point(35,41));tick()
            """)
        precondition(fine.evaluateScript("sent.map(s=>JSON.parse(s).k).join()==='left,right'").toBool())
        fine.evaluateScript("""
            sent.length=0;
            pad.onpointerdown(point(3,500));
            pad.onpointerdown(point(260,30,2));pad.onpointermove(point(390,40,2));pad.onpointerup(point(390,40,2))
            """)
        for i in 1...250 {
            fine.evaluateScript("pad.onpointermove(point(3+\(i)*0.2,500-\(i)*0.15));tick()")
        }
        fine.evaluateScript("pad.onpointerup(point(53,462.5));tick()")
        precondition(fine.evaluateScript("""
            const moves=sent.map(s=>JSON.parse(s));
            moves[0].k==='move'&&moves[0].x===8&&moves[0].y===-6&&
            moves.slice(1).every(m=>m.k==='move'&&(m.x||m.y)&&Math.abs(m.x)<=1&&Math.abs(m.y)<=1)&&
            moves.reduce((n,m)=>n+m.x,0)===100&&moves.reduce((n,m)=>n+m.y,0)===-75
            """).toBool())
        // Hold one POST open. A click must stay behind the second move,
        // including a final position delivered only in the pointer-up event.
        fine.evaluateScript("""
            sent.length=0;
            let resume;
            const realRequest=request;
            request=(...args)=>{request=realRequest;return new Promise(done=>resume=()=>done(realRequest(...args)))};
            pad.onpointerdown(point(0,0));pad.onpointermove(point(60,40));tick()
            """)
        fine.evaluateScript("pad.onpointerup(point(90,80));keys.left.onclick();resume()")
        precondition(fine.evaluateScript("""
            const ordered=sent.map(s=>JSON.parse(s));
            ordered.length===3&&ordered[0].x===120&&ordered[1].x===60&&ordered[2].k==='left'
            """).toBool())
        fine.evaluateScript("""
            pad.onpointerdown(point(0,0));pad.onpointermove(point(9,8));
            pad.onpointercancel(point(9,8));pad.onpointerup(point(9,8));tick();nodes.end.onclick()
            """)
        precondition(fine.evaluateScript("sent.length===3").toBool())

        let fallback = BridgeFixtures.mobileContext(phone.page, mode: .touchpad)
        fallback.evaluateScript("""
            const finger=(x,y)=>({pointerId:1,clientX:x,clientY:y});
            pad.setPointerCapture=()=>{throw Error('capture not available')};
            pad.hasPointerCapture=()=>false;
            pad.onpointerdown(finger(3,3));pad.onpointerup(finger(33,8));
            pad.onpointerdown(finger(5,5));pad.onpointerleave(finger(-1,5));pad.onpointerup(finger(5,5));
            pad.onpointerdown(finger(1,1));start-=600;pad.onpointerup(finger(1,1));
            """)
        precondition(fallback.evaluateScript("""
            const gestures=sent.map(s=>JSON.parse(s));
            gestures.length===2 && gestures[0].x===60 && gestures[0].y===10 && gestures[1].k==='right'
            """).toBool())
        fallback.evaluateScript("nodes.end.onclick()")

        let js = BridgeFixtures.mobileContext(phone.page, mode: .touchpad)
        js.evaluateScript("""
            pad.onpointerdown({pointerId:1,clientX:3,clientY:500});
            pad.onpointermove({pointerId:1,clientX:500,clientY:10});
            fire(20);pad.onpointerup({pointerId:1,clientX:500,clientY:10});
            keys.left.onclick();keys.right.onclick();keys.up.onclick();keys.play.onclick();keys.erase.onclick();
            nodes.type.value='Grüße 👋';nodes.typeSend.onclick();
            """)
        let messages = js.evaluateScript("sent").toArray() as! [String]
        let expected: [BridgeAction] = [.move(249,-245), .move(248,-245), .move(249,-245), .move(248,-245),
                                        .click(false), .click(true), .wheel(2),
                                        .media(Int(NX_KEYTYPE_PLAY)), .key(CGKeyCode(kVK_Delete)), .text("Grüße 👋")]
        precondition(messages.count == expected.count && js.evaluateScript("nodes.type.value===''").toBool())
        try await phone.request("put", data: Data("invalid".utf8), status: 400)
        var cursor = CGPoint(x: 10, y: 1_000)
        var posted = [CGEvent]()
        for (index, target) in expected.enumerated() {
            try await phone.request("put", data: Data(messages[index].utf8))
            guard case .input(let input) = try await observer.next(),
                  let action = BridgeAction(input, typing: true) else { throw QError("Expected pointer or key event.") }
            precondition(action == target)
            precondition(BridgeAction(input, typing: false) == (index < expected.count - 2 ? target : nil))
            BridgeTouch.emit(action, now: Double(index), cursor: { cursor }) { event in
                if event.type == .mouseMoved { cursor = event.location }
                posted.append(event)
            }
        }
        precondition(cursor == CGPoint(x: 1004, y: 20) && posted.count == 15)
        precondition(posted.prefix(4).reduce(0) { $0 + $1.getIntegerValueField(.mouseEventDeltaX) } == 994)
        precondition(posted.prefix(4).reduce(0) { $0 + $1.getIntegerValueField(.mouseEventDeltaY) } == -980)
        precondition(posted[4...7].map(\.type) == [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp])
        precondition(posted[4...7].allSatisfy { $0.location == cursor && $0.getIntegerValueField(.mouseEventClickState) == 1 })
        precondition(posted[8].type == .scrollWheel && posted[8].getIntegerValueField(.scrollWheelEventDeltaAxis1) == 2)
        precondition(posted.suffix(4).map(\.type) == [.keyDown, .keyUp, .keyDown, .keyUp])
        print("Touchpad: HTTPS to 15 native events in a local test sink, no input posted")
        js.evaluateScript(#"nodes.type.value='one\ntwo';nodes.typeSend.onclick()"#)
        guard js.evaluateScript(#"nodes.type.value==='one\ntwo'"#).toBool(),
              js.evaluateScript("sent.length").toInt32() == messages.count else {
            throw QError("The phone discards text that the Mac cannot type.")
        }
        js.evaluateScript("nodes.end.onclick()")
        precondition(js.evaluateScript("timers.size===0").toBool())
        print("touchpad: tap and hold jitter, 250 fractional moves, delayed POST order, second pointer, cancel, full swipe over HTTPS, media and typing checks passed")
    }

    static func screenSample(_ status: SCFrameStatus) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA,
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel) == kCVReturnSuccess,
              let pixel else { throw QError("Could not allocate a synthetic frame.") }
        CIContext().render(bars(width: 640, height: 360), to: pixel)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 10), presentationTimeStamp: .zero,
                                        decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(imageBuffer: pixel, formatDescription: CMFormatDescription(imageBuffer: pixel),
                                        sampleTiming: timing)
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
                 as? [NSMutableDictionary], let info = attachments.first else { throw QError("Missing frame metadata.") }
        info[SCStreamFrameInfo.status.rawValue] = status.rawValue
        return sample
    }

    /// Route selector changes while waiting for a key, just as BridgeSession does.
    static func applyPendingMirror(_ observer: Observer, to capture: BridgeCapture,
                                   after generation: UInt32) async throws -> UInt32 {
        var current = generation
        while !observer.events.isEmpty {
            guard case .mirror(let replacement, let profile) = try await observer.next(),
                  replacement > current else { throw QError("Unexpected mirror event.") }
            current = replacement
            capture.setMirrorVideo(replacement, profile: profile)
        }
        return current
    }

    static func display(_ phone: LocalPhone, _ observer: Observer) async throws {
        let capture = BridgeCapture(sound: false, link: observer.link) { fatalError($0) }
        do {
            _ = try await capture.makeStream(source: nil)
            throw QError("Mirroring started without a chosen source.")
        } catch let error as QError {
            precondition(error.localizedDescription == QError("The chosen source changed. Choose it again.").localizedDescription)
        }
        let window = try capture.configuration(size: CGSize(width: 450, height: 320), density: 2)
        precondition(window.width == 900 && window.height == 640 && window.scalesToFit && window.preservesAspectRatio)
        precondition(!window.capturesAudio && !window.captureMicrophone && window.ignoreShadowsSingleWindow)
        for size in [CGSize.zero, CGSize(width: 500, height: 0.1)] {
            precondition((try? capture.configuration(size: size, density: 2)) == nil)
        }
        let config = capture.configuration(width: 3840, height: 2160)
        precondition(config.width == 1280 && config.height == 720 && config.minimumFrameInterval == CMTime(value: 1, timescale: 30))
        precondition(!config.capturesAudio && !config.captureMicrophone && config.showsCursor)
        let portrait = capture.configuration(width: 2160, height: 3840)
        precondition(portrait.width == 720 && portrait.height == 1280)
        for (width, height) in [(3840, 2400), (2160, 3840), (2880, 2880), (1400, 3200)] {
            let other = capture.configuration(width: width, height: height)
            precondition(max(other.width, other.height) <= 1280)
            precondition(((other.width + 15) / 16) * ((other.height + 15) / 16) <= 3600)
            precondition(abs(Double(other.width) / Double(other.height) - Double(width) / Double(height)) < 0.01)
        }
        try await phone.request("put", status: 404)
        try capture.consume(screenSample(.idle), of: .screen)
        try await phone.request("get", status: 204)
        try capture.consume(screenSample(.complete), of: .screen)
        let (bytes, revision) = try await phone.nextData()
        guard let revision, let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width == 640, image.height == 360 else {
            throw QError("Invalid mirrored JPEG.")
        }
        checkBars(image)
        try await phone.request("get", status: 204, headers: ["X-Revision":revision])
        try capture.consume(screenSample(.complete), of: .screen)
        let (_, updated) = try await phone.nextData(revision: revision)
        precondition(updated != nil && updated != revision)
        // A phone can opt into AVC, return from a hidden tab or fall back
        // to JPEG without waiting for a change on the shared desktop.
        try await phone.request("get", status: 415, headers: ["X-Video": "bad"])
        let decoder = BridgeVideoDecoder()
        var lastGeneration: UInt32 = 0
        var avcAvailable = true
        requests: for (attempt, request) in ["key", "key", "1"].enumerated() {
            if request == "1" {
                // A frozen tab can miss visibilitychange and resume with its
                // old decoder. Even a normal read must get an independent frame.
                guard case .mirrorPaused = try await observer.next() else { throw QError("Expected idle pause.") }
                capture.setMirrorVideo(nil)
            }
            try await phone.request("get", status: 204, headers: ["X-Video": request])
            guard case .mirror(let generation, let profile) = try await observer.next(), generation > lastGeneration,
                  lastGeneration != 0 || profile == .medium else {
                throw QError("Missing new mirror generation.")
            }
            lastGeneration = generation
            capture.setMirrorVideo(generation, profile: profile)
            var key = Data()
            for _ in 0..<20 {
                lastGeneration = try await applyPendingMirror(observer, to: capture, after: lastGeneration)
                let (packet, response) = try await phone.request("get", status: 0, headers: ["X-Video": "1", "X-Wait": "1"])
                if response.statusCode == 204 { continue }
                // Virtual Macs can lack the low-latency AVC encoder. Accept the
                // protocol's fallback only if a separate encoder also fails.
                if response.statusCode == 415, attempt == 0 {
                    let sample = try screenSample(.complete)
                    guard let buffer = sample.imageBuffer else { throw QError("Missing test frame.") }
                    do {
                        _ = try BridgeMirrorEncoder(profile: profile).encode(buffer, forceKey: true)
                    } catch BridgeMirrorEncoder.Failure.videoToolbox(let status) {
                        avcAvailable = false
                        print("Low-latency AVC unavailable (\(status)). Verifying JPEG recovery after HTTP 415.")
                        break requests
                    }
                }
                guard response.statusCode == 200, response.mimeType == "application/octet-stream",
                      packet.first == 1, packet.count > 5 else { throw QError("Missing mirror keyframe.") }
                let length = packet.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self)) }
                precondition(length == packet.count - 5)
                key = Data(packet.dropFirst(5))
                break
            }
            guard !key.isEmpty else { throw QError("Timed out waiting for a synthetic mirror keyframe.") }
            let pixelBuffer: CVPixelBuffer
            do { pixelBuffer = try decoder.decode(key, keyFrame: true) }
            catch { throw QError("Synthetic mirror keyframe could not be decoded: \(String(describing: error)).") }
            let source = CIImage(cvPixelBuffer: pixelBuffer)
            checkBars(CIContext().createCGImage(source, from: source.extent)!)
        }
        try await phone.request("get", status: 204)
        guard case .mirror(0, .full) = try await observer.next() else { throw QError("Missing JPEG fallback.") }
        capture.setMirrorVideo(0)
        let (fallback, _) = try await phone.nextData()
        guard fallback.starts(with: [0xff, 0xd8]),
              let fallbackSource = CGImageSourceCreateWithData(fallback as CFData, nil),
              let recovered = CGImageSourceCreateImageAtIndex(fallbackSource, 0, nil) else {
            throw QError("Invalid JPEG after switching back from AVC.")
        }
        checkBars(recovered)
        do {
            try capture.consume(screenSample(.suspended), of: .screen)
            throw QError("Expected the mirror to stop on suspension.")
        } catch let error as QError where error.message.contains("interrupted") { }
        if avcAvailable { print("AVC key refresh passed") }
        print("second: 4K landscape and portrait scaling, 30 fps cap, 640 × 360 JPEG contrast, static fallback, HTTPS revisions and suspension passed")
    }

    static func sampleValue(_ index: Int, _ channel: Int) -> Int16 {
        Int16(channel == 0 ? (index * 17) % 30500 - 12500 : 900 - (index * 3) % 12000)
    }

    static func soundSample(offset: Int, count: Int, rate: Int = 48_000) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<2 {
            for frame in 0..<count {
                buffer.floatChannelData![channel][frame] = Float(sampleValue(offset+frame, channel)) / 32768
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                        presentationTimeStamp: CMTime(value: Int64(offset), timescale: CMTimeScale(rate)),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                          makeDataReadyCallback: nil, refcon: nil,
                                          formatDescription: format.formatDescription, sampleCount: count,
                                          sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                          sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        guard status == noErr, let sample,
              CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                              flags: 0, bufferList: buffer.audioBufferList) == noErr,
              CMSampleBufferSetDataReady(sample) == noErr else { throw QError("Could not create synthetic system audio.") }
        return sample
    }

    static func speaker(_ phone: LocalPhone, _ observer: Observer) async throws {
        let capture = BridgeCapture(sound: true, link: observer.link) { fatalError($0) }
        let config = capture.configuration(width: 3840, height: 2160)
        precondition(config.channelCount == 2 && config.sampleRate == 48_000 && config.capturesAudio)
        precondition(!config.showsCursor && !config.captureMicrophone && config.excludesCurrentProcessAudio)
        try await phone.request("put", status: 404)
        try capture.consume(soundSample(offset: 0, count: 570), of: .audio)
        try await phone.request("get", status: 204)
        try capture.consume(soundSample(offset: 570, count: 1450), of: .audio)
        let (first, _) = try await phone.nextData()
        try capture.consume(soundSample(offset: 2020, count: 1820), of: .audio)
        let (second, _) = try await phone.nextData()
        precondition(first.count == 7680 && second.count == 7680)
        try await phone.request("get", status: 204)
        precondition(capture.speakerStatus == .signal)
        try capture.consume(soundSample(offset: 0, count: 2048, rate: 44_100), of: .audio)
        let (converted, _) = try await phone.nextData()
        precondition(converted.count == 7680 && capture.speakerStatus == .signal)
        precondition(phone.page.contains("const quantMac="))
        let status = #"{"state":"playing","peak":31,"bufferMs":120,"seq":12}"#
        for bad in ["invalid", "{}", status.replacingOccurrences(of: "playing", with: "x"),
                    status.replacingOccurrences(of: "31", with: "103"), status.replacingOccurrences(of: "120", with: "-1")] {
            try await phone.request("speaker", data: Data(bad.utf8), status: 400)
        }
        try await phone.request("speaker", data: Data(status.utf8), status: 204)
        guard case .speaker(let report) = try await observer.next(), report.state == .playing, report.peak == 31,
              report.seq == 12, report.bufferMs == 120 else { throw QError("Missing speaker report.") }
        try await phone.request("speaker", data: Data(status.utf8), status: 204)
        let stop = #"{"state":"stopped","peak":0,"bufferMs":0,"seq":13}"#
        try await phone.request("speaker", data: Data(stop.utf8), status: 204)
        guard case .speaker(let final) = try await observer.next(), final.state == .stopped else {
            throw QError("Stale speaker report repeated.")
        }
        let tone = BridgePCM.testTone
        precondition(tone.count == 18 && tone.allSatisfy { $0.count == 3840 })
        let values = tone[2].withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        precondition(stride(from: 0, to: values.count, by: 2).allSatisfy { i in
            values[i] == values[i+1] && values[i].magnitude <= 4096
        })
        precondition(values.max() == 4096 && tone.first?.prefix(4) == Data(count: 4) && tone.last?.suffix(4) == Data(count: 4))

        // Decode the transferred PCM using the page's actual Play handler.
        let js = BridgeFixtures.mobileContext(phone.page, mode: .speaker)
        js.evaluateScript("""
            const played=[];
            class AudioContext {
              constructor(){this.currentTime=1.5}
              async resume(){} async close(){}
              createBuffer(channels,frames,rate){
                const values=Array.from({length:channels},()=>new Float32Array(frames));
                return {duration:frames/rate,values,getChannelData:i=>values[i]}
              }
              createBufferSource(){return {connect(){},start(t){played.push({t,buffer:this.buffer})}}}
            }
            """)
        js.evaluateScript("nodes.listen.onclick()")
        for (index, block) in [first, second].enumerated() {
            js.setObject([UInt8](block), forKeyedSubscript: "packet" as NSString)
            js.evaluateScript("audioBytes=packet;nextAudio()")
            let start = js.evaluateScript("played[\(index)].t").toDouble()
            precondition(abs(start - (1.57 + Double(index) * 0.04)) < 0.000001)
            for channel in 0..<2 {
                let samples = js.evaluateScript("Array.from(played[\(index)].buffer.values[\(channel)])").toArray() as! [NSNumber]
                precondition(samples.count == 1920)
                for frame in samples.indices {
                    precondition(samples[frame].floatValue == Float(sampleValue(index*1920+frame, channel)) / 32768)
                }
            }
        }
        js.evaluateScript("nodes.listen.onclick();nextAudio();nodes.end.onclick()")
        precondition(js.evaluateScript("audio===null && !alive").toBool())
        print("speaker: 3 irregular CMSampleBuffers to 2 × 40 ms HTTPS packets, all 7680 values, playback times and delayed Stop verified")
    }

    static func run() async throws {
        guard Q.executable("node") != nil else {
            print("SKIP check · Phone loopback requires Node.js.")
            return
        }
        try await camera()
        try await touchpadPermissions()
        try await recordingPermissions()
        try await declineAndReconnect()
        for mode in [BridgeMode.microphone, .touchpad, .mirror, .speaker] {
            let observer = Observer()
            defer { observer.link.stop() }
            let phone = try await observer.open(mode)
            switch mode {
            case .microphone: try await mic(phone, observer)
            case .touchpad: try await touchpad(phone, observer)
            case .mirror: try await display(phone, observer)
            case .speaker: try await speaker(phone, observer)
            default: throw QError("No checks for this mode.")
            }
            try await phone.request("bye")
            guard case .closed = try await observer.next() else { throw QError("Expected a closed connection.") }
            try await phone.assertClosed()
        }
    }
}
