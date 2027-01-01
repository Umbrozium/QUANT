// Optional local integration test. Exercise the bundled phone page through
// WebKit, HTTPS, the relay and VideoToolbox. Never open a real capture device.
import AppKit
import Combine
import WebKit

@MainActor
private final class CameraBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
    let pin: CameraTLS
    let web: WKWebView

    init(fingerprint: String) {
        pin = CameraTLS(fingerprint)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.inactiveSchedulingPolicy = .none
        config.userContentController.addUserScript(WKUserScript(source: Self.fixture,
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 375, height: 812), configuration: config)
        super.init()
        web.uiDelegate = self
        web.navigationDelegate = self
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let credential = pin.credential(for: challenge)
        completionHandler(credential == nil ? .cancelAuthenticationChallenge : .useCredential, credential)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    // Generate a moving, portrait test pattern. Delay just the first ACK and
    // discard one later upload so that recovery must start at a fresh IDR.
    private static let fixture = """
    (() => {
      const request = fetch.bind(window);
      window.sent = window.restarts = 0;
      window.fetch = async (url, options) => {
        if (!url.endsWith('/video')) return request(url, options);
        const seq = ++window.sent;
        if (seq === 100) return new Response('', {status:504});
        if (options.headers['X-Reset'] === '1') window.restarts++;
        const response = await request(url, options);
        if (seq === 1) await new Promise(resolve => setTimeout(resolve, 265));
        return response;
      };
      Object.defineProperty(navigator, 'mediaDevices', {value:{async getUserMedia(opts) {
        if (opts.audio || !opts.video) throw Error('Synthetic camera only');
        const canvas = document.createElement('canvas');
        canvas.width = 1080; canvas.height = 1920;
        const ctx = canvas.getContext('2d', {alpha:false});
        const stream = canvas.captureStream(30);
        // Keep frame numbers increasing across resolution and camera changes.
        let i = window.marker || 0;
        window.render = () => {
          if (!stream.active) return;
          ctx.fillStyle = '#224566'; ctx.fillRect(0,0,1080,1920);
          ctx.fillStyle = '#59efb9';
          for (let j=0; j<48; j++) ctx.fillRect((j*111+i*9)%1080, 40*j, 120, 35);
          ctx.fillStyle = 'white'; ctx.font = 'bold 128px monospace';
          ctx.fillText(String(++i),100,870); window.marker = i;
          // Same marker as Scene.tag, read after native H.264 decoding and scaling.
          for (let cell=0; cell<16; cell++) {
            ctx.fillStyle = (0xA000 | i) & (1 << cell) ? 'white' : 'black';
            ctx.fillRect(Math.floor(cell*1080/16), 940, 68, 40);
          }
        };
        window.render();
        return stream;
      }}});
    })()
    """
}

@main
private enum CameraWebTests {
    // Load the actual browser source. Its MJPEG response can end successfully
    // while the img still displays the last frame of the previous stream.
    @MainActor static func checkOBS(_ address: String, browser: CameraBrowser, host: NSPanel) async throws {
        guard let url = URL(string: address), url.scheme == "http", url.host == BridgeLAN.loopback else {
            throw QError("Missing local OBS URL.")
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.inactiveSchedulingPolicy = .none
        let viewer = WKWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 640), configuration: config)
        viewer.uiDelegate = browser
        host.contentView?.addSubview(viewer)
        defer { viewer.stopLoading(); viewer.removeFromSuperview() }
        viewer.load(URLRequest(url: url))
        try await CameraStreamTests.wait("OBS page") { viewer.url == url && !viewer.isLoading }
        for (selector, width) in [("", 1080), ("[data-size='640']", 360), ("#flip", 360), ("#run", 0)] {
            let marker = try await browser.web.callAsyncJavaScript("""
              if (selector) document.querySelector(selector).click();
              return window.marker;
              """, arguments: ["selector": selector], contentWorld: .page) as? Int ?? 0
            // Use the host clock. WebKit throttles JS timers in offscreen views.
            // Expect three advancing IDs, or a single cleared image after Stop.
            let needed = width == 0 ? 1 : 3
            var last = width == 0 ? -1 : marker, observed = 0
            let deadline = now() + 5
            while observed < needed && now() < deadline {
                try await Task.sleep(for: .milliseconds(90))
                let id = try await viewer.callAsyncJavaScript("""
                  const img = document.querySelector('img');
                  if (!width) return img.hasAttribute('src') ? -1 : 0;
                  if (img.naturalWidth!==width) return -1;
                  const canvas=document.createElement('canvas');
                  canvas.width=16; canvas.height=1;
                  const ctx=canvas.getContext('2d');
                  ctx.imageSmoothingEnabled=false;
                  ctx.drawImage(img,0,img.naturalHeight/2-1,width,2,0,0,16,1);
                  const data=ctx.getImageData(0,0,16,1).data;
                  let id=0;
                  for (let k=0;k<16;k++) if (data[k*4]>127) id|=1<<k;
                  return (id&0xf000)===0xa000 ? id&4095 : -1;
                  """, arguments: ["width":width], contentWorld: .page) as? Int ?? -1
                if id > last { observed += 1; last = id }
            }
            try check(observed == needed, "Stale OBS browser image at \(selector.isEmpty ? "start" : selector).")
        }
        print("OBS page advanced after resolution and camera switches, then cleared on Stop.")
    }

    @MainActor static func run() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let controller = BridgeSession()
        defer { controller.stop() }
        controller.start(BridgeSelection(mode: .camera, ip: BridgeLAN.loopback, route: 0, typing: false))
        try await CameraStreamTests.wait("camera ticket") { controller.phase != .preparing }
        guard controller.phase == .scanning, let url = URL(string: controller.address),
              url.host == BridgeLAN.loopback, url.scheme == "https" else { throw QError("Missing loopback URL.") }
        let browser = CameraBrowser(fingerprint: controller.fingerprint)
        let web = browser.web
        // WebKit suspends the video clock without a backing window. Keep this
        // test host behind other windows and out of keyboard and mouse input.
        let host = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        host.hidesOnDeactivate = false
        host.ignoresMouseEvents = true
        host.isOpaque = false
        host.backgroundColor = .clear
        host.hasShadow = false
        host.alphaValue = 0.01
        host.contentView?.addSubview(web)
        host.orderBack(nil)
        defer { web.stopLoading(); web.loadHTMLString("", baseURL: nil); host.orderOut(nil) }
        web.load(URLRequest(url: url))
        try await CameraStreamTests.wait("browser pairing") { controller.phase == .confirming }
        let code = try await web.callAsyncJavaScript("""
          for (let i=0; i<50; i++) {
            const value = document.getElementById('code').textContent;
            if (/^[0-9]{6}$/.test(value)) return value;
            await new Promise(resolve => setTimeout(resolve, 50));
          }
          """, contentWorld: .page) as? String
        try check(code == controller.code && !controller.code.isEmpty, "Wrong pairing code.")
        controller.approve()
        try await CameraStreamTests.wait("paired browser") { controller.phase == .connected }
        let ready = try await web.callAsyncJavaScript("""
          for (let i=0; i<60; i++) {
            if (!document.getElementById('main').hidden)
              return !document.getElementById('fullHD').hidden && document.body.scrollWidth <= innerWidth;
            await new Promise(resolve => setTimeout(resolve, 50));
          }
          """, contentWorld: .page)
        try check(ready as? Bool == true, "Full HD is unavailable or the page exceeds the phone width.")
        var pictures: [Arrival] = [], sizes: [String] = []
        let began = now()
        let subscription = controller.camera.$preview.sink { image in
            guard let image, let frame = controller.camera.stream else { return }
            pictures.append(Arrival(id: Scene.tag(image), seconds: now() - began))
            let size = frame.codec.rawValue + " " + frame.dimensions
            if sizes.last != size { sizes.append(size) }
        }
        defer { subscription.cancel() }
        let clock = Timer(timeInterval: 1.0 / 30, repeats: true) { _ in
            DispatchQueue.main.async { web.evaluateJavaScript("window.render?.();void 0", completionHandler: nil) }
        }
        RunLoop.main.add(clock, forMode: .common)
        defer { clock.invalidate() }
        try await web.evaluateJavaScript("document.getElementById('run').click()")
        for _ in 0..<7 {
            try await Task.sleep(for: .seconds(1))
            let status = try await web.evaluateJavaScript("""
              [document.getElementById('status').textContent, document.visibilityState,
               document.getElementById('camera').videoWidth, window.sent].join(' · ')
              """)
            print("WebKit \(pictures.count) frames. \(status as? String ?? "")")
        }
        let elapsed = now() - began
        let distinct = Set(pictures.map(\.id)).count
        let ordered = zip(pictures, pictures.dropFirst()).allSatisfy { $0.id <= $1.id }
        try check(ordered && pictures.allSatisfy { $0.id > 0 }, "Unreadable or reordered WebKit frames.")
        print(String(format: "%d distinct preview frames over %.2f s (%.1f fps)", distinct, elapsed, Double(distinct) / elapsed))
        if let path = ProcessInfo.processInfo.environment["QUANT_CAMERA_WEB_TRACE"] {
            try JSONEncoder().encode(pictures).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        let restarts = try await web.evaluateJavaScript("window.restarts") as? Int
        print("Sizes \(sizes), restarts \(restarts ?? 0)")
        try check(sizes.first == "H.264 720 × 1280" && sizes.last == "H.264 1080 × 1920" &&
                  sizes.allSatisfy { $0.hasPrefix("H.264 ") }, "Unexpected format or incomplete Auto recovery.")
        try check(restarts == 1 && Double(distinct) / elapsed > 18, "Expected sustained delivery and one clean restart.")
        // Check a live portrait stream at phone-sized viewports after the timed
        // sample. Rotating the page must leave Stop and all sizes reachable.
        for size in [CGSize(width: 320, height: 480), CGSize(width: 568, height: 320)] {
            web.setFrameSize(size)
            let controls = try await web.callAsyncJavaScript("""
              for (let i=0; i<30; i++) {
                if (innerWidth===w && innerHeight===h) {
                  const buttons=[...document.querySelectorAll('#media button, #end')];
                  const fits=buttons.every(button=>{
                    const r=button.getBoundingClientRect();
                    const hit=document.elementFromPoint(r.left+r.width/2,r.top+r.height/2);
                    return r.left>=0 && r.top>=0 && r.right<=w && r.bottom<=h &&
                      r.height>=44 && button.contains(hit);
                  });
                  if (fits && buttons.length===8 && document.querySelector('#quality [aria-pressed=true]')?.dataset.size==='0') return true;
                }
                await new Promise(resolve=>setTimeout(resolve,20));
              }
              return false;
              """, arguments: ["w": Int(size.width), "h": Int(size.height)], contentWorld: .page)
            try check(controls as? Bool == true, "Camera buttons were covered or offscreen at \(size).")
        }
        try await checkOBS(controller.obs, browser: browser, host: host)
        try await CameraStreamTests.wait("cleared camera") { controller.preview == nil }
        try await web.evaluateJavaScript("document.getElementById('end').click()")
        try await CameraStreamTests.wait("browser disconnect") { controller.phase == .idle }
    }

    @MainActor static func main() async {
        guard Q.executable("node") != nil else {
            print("SKIP suite · WebKit loopback requires Node.js.")
            return
        }
        do { try await run() }
        catch { print("Camera browser check failed. \(error.localizedDescription)"); exit(1) }
    }
}
