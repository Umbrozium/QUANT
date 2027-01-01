import Foundation

/// Render app copy in the Mac language. File names and shared text stay verbatim.
enum PhonePage {
    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func html(_ value: String.LocalizationValue) -> String {
        escape(String(localized: value))
    }

    /// JSON quoting for inline JS. A translation must never terminate a tag.
    static func quote(_ text: String) -> String {
        guard let data = try? JSONEncoder().encode(text) else { return "null" }
        return String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "<", with: #"\u003c"#)
            .replacingOccurrences(of: "\u{2028}", with: #"\u2028"#)
            .replacingOccurrences(of: "\u{2029}", with: #"\u2029"#)
    }

    private static func script(_ value: String.LocalizationValue) -> String {
        quote(String(localized: value))
    }

    static func render(mode: PhoneTransfer, sources: [(name: String, size: Int)], nonce: String) -> Data {
        let language = Bundle.main.preferredLocalizations.first == "de" ? "de" : "en"
        let content: String
        switch mode {
        case .files(_, let once):
            let rows = sources.enumerated().map { index, source in
                let size = ByteCountFormatter.string(fromByteCount: Int64(source.size), countStyle: .file)
                return """
                <form action="download/\(index)" method="post">
                <div><strong>\(escape(source.name))</strong><small>\(escape(size))</small></div>
                <button>\(html("Download"))</button></form>
                """
            }.joined()
            let detail = once ? html("The first download uses this link, even if interrupted.") : html("Download one file at a time.")
            let title = sources.count == 1 ? html("File from Mac") : html("Files from Mac")
            // A second navigation can cancel the first POST before the browser
            // hands it to its download manager. A one-use link cannot retry it.
            let guardSubmit = once ? """
            <script nonce="\(nonce)">
            const form = document.querySelector('form'), button = form.querySelector('button');
            form.onsubmit = event => {
                if (button.disabled) { event.preventDefault(); return; }
                button.disabled = true;
                button.textContent = \(script("Requested"));
                document.getElementById('status').textContent =
                    \(script("Check your browser downloads. If the transfer stops, ask for a new link."));
            };
            </script>
            """ : ""
            content = "<h1>\(title)</h1><p id=\"status\" role=\"status\">\(detail)</p>\(rows)\(guardSubmit)"
        case .text(let text):
            // Textarea parsing replaces NUL and normalizes CR/CRLF to LF. Keep
            // an exact payload for full-selection copy only when that matters.
            let original = text.utf8.contains(0) || text.utf8.contains(13)
                ? Data(text.utf8).base64EncodedString() : ""
            content = """
            <h1>\(html("Text from Mac"))</h1><textarea id="note" readonly aria-label="\(html("Shared text"))">
            \(escape(text))</textarea>
            <button id="copy">\(html("Copy text"))</button>
            <p id="status" role="status"></p>
            <script nonce="\(nonce)">
            const note = document.getElementById('note'), encoded = '\(original)';
            if (encoded) {
                const bytes = Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
                const exact = new TextDecoder('utf-8', {ignoreBOM:true}).decode(bytes);
                note.value = exact;
                note.oncopy = event => {
                    if (event.clipboardData && note.selectionStart === 0 && note.selectionEnd === note.value.length) {
                        event.clipboardData.setData('text/plain', exact);
                        event.preventDefault();
                    }
                };
            }
            document.getElementById('copy').onclick = () => {
                note.focus(); note.select(); note.setSelectionRange(0, note.value.length);
                let ok = false;
                try { ok = document.execCommand('copy'); } catch {}
                document.getElementById('status').textContent = ok ? \(script("Copied.")) : \(script("Press and hold the text to copy."));
            };
            </script>
            """
        case .receiveFile, .receiveText:
            let isText = mode.receivesText
            let field = isText
                ? #"<textarea id="input" placeholder="\#(html("Type or paste text"))" aria-label="\#(html("Text to send"))"></textarea>"#
                : #"<input id="input" type="file" aria-label="\#(html("Choose a file"))">"#
            let limit = isText ? html("Up to 64 KiB of text.") : html("One file up to 64 MiB.")
            content = """
            <h1>\(html("Send to Mac"))</h1><p>\(limit) \(html("Confirm the matching code on the Mac before the transfer starts."))</p>
            \(field)
            <button id="send">\(html("Request transfer"))</button>
            <button id="cancel" hidden>\(html("Cancel request"))</button>
            <div id="meter" hidden>
            <progress id="progress" max="100" aria-label="\(html("Upload progress"))"></progress>
            <span id="percentage" aria-hidden="true"></span></div>
            <p id="status" role="status"></p>
            <script nonce="\(nonce)">
            const input = document.getElementById('input'), send = document.getElementById('send');
            const statusLine = document.getElementById('status');
            const cancel = document.getElementById('cancel'), progress = document.getElementById('progress');
            const meter = document.getElementById('meter'), label = document.getElementById('percentage');
            const text = input.tagName === 'TEXTAREA';
            let pasted = null;
            if (text) {
                // Keep CRLF only for an unedited full-field paste. Partial
                // replacements and edits always send the text under review.
                input.onpaste = event => {
                    pasted = null;
                    if (input.selectionStart !== 0 || input.selectionEnd !== input.value.length) return;
                    const raw = event.clipboardData?.getData('text/plain');
                    if (raw?.includes('\\r')) pasted = {raw, shown:raw.replace(/\\r\\n?/g, '\\n')};
                };
                input.oninput = () => { if (pasted && pasted.shown !== input.value) pasted = null; };
            }
            function upload(item, token, signal) {
                return new Promise((resolve, reject) => {
                    const request = new XMLHttpRequest();
                    request.upload.onprogress = event => {
                        if (!event.lengthComputable || !event.total) return;
                        const percent = Math.floor(100 * event.loaded / event.total);
                        if (!meter.hidden && percent === progress.value) return;
                        const reveal = meter.hidden;
                        meter.hidden = false;
                        progress.value = percent;
                        label.textContent = percent + '%';
                        if (percent === 100) statusLine.textContent = \(script("Waiting for confirmation…"));
                        if (reveal) statusLine.scrollIntoView({block:'nearest'});
                    };
                    const failed = () => reject(Error(\(script("Transfer interrupted. Check your Mac before trying a new link."))));
                    request.onload = () => request.status === 200 ? resolve() : failed();
                    request.onerror = request.ontimeout = request.onabort = failed;
                    request.open('POST', 'upload');
                    request.setRequestHeader('X-Quant-Approval', token);
                    request.timeout = 600000;
                    signal.addEventListener('abort', () => request.abort(), {once:true});
                    request.send(item);
                });
            }
            send.onclick = async () => {
                const item = text ? new Blob([pasted?.shown === input.value ? pasted.raw : input.value]) : input.files[0];
                if (!item || (text && !item.size) || item.size > \(mode.incomingLimit ?? 0)) {
                    statusLine.textContent = text ? \(script("Enter text up to 64 KiB.")) : \(script("Choose a file up to 64 MiB."));
                    return;
                }
                send.disabled = input.disabled = true;
                const controller = new AbortController();
                const signal = controller.signal;
                cancel.onclick = () => controller.abort();
                cancel.textContent = \(script("Cancel request"));
                cancel.hidden = false;
                let approved = false;
                try {
                    const value = crypto.getRandomValues(new Uint32Array(1))[0];
                    const code = String(100000 + (value % 900000));
                    statusLine.textContent = \(script("Check code {code} on your Mac and allow once.")).replace('{code}',code);
                    statusLine.scrollIntoView({block:'nearest'});
                    const approval = await fetch('offer', {method:'POST', signal, headers:{
                        'X-Quant-Code':code, 'X-Quant-Size':String(item.size),
                        'X-Quant-Name':encodeURIComponent(text ? 'Text' : item.name)
                    }});
                    if (approval.status === 409) throw Error(\(script("A request is already open. Check your Mac and try again.")));
                    if (!approval.ok) throw Error(\(script("Request declined or expired. Try again on your Mac.")));
                    const token = await approval.text();
                    if (signal.aborted) throw Error(\(script("Cancelled")));
                    approved = true;
                    cancel.textContent = \(script("Cancel transfer"));
                    statusLine.textContent = \(script("Sending…"));
                    await upload(item, token, signal);
                    statusLine.textContent = \(script("Received on the Mac. You can close this page."));
                    pasted = null;
                    input.value = '';
                } catch (error) {
                    if (signal.aborted) {
                        statusLine.textContent = approved ? \(script("Transfer stopped. Check your Mac before trying a new link."))
                                                          : \(script("Request cancelled. You can try again."));
                    } else {
                        statusLine.textContent = error.message || \(script("Check the link and try again."));
                    }
                    input.disabled = false;
                    send.disabled = approved;
                } finally {
                    meter.hidden = cancel.hidden = true;
                    cancel.onclick = null;
                }
            };
            </script>
            """
        }
        return Data("""
        <!doctype html><html lang="\(language)"><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>QUANT · \(html("Local transfer"))</title><style>
        *{box-sizing:border-box}body{color-scheme:dark;max-width:36rem;margin:auto;padding:2rem 1rem;background:#111719;color:#f8faf9;
        font:16px/1.5 system-ui,sans-serif;overflow-wrap:anywhere}header{font-weight:750;color:#7fe0bf;letter-spacing:.08em}
        main{background:#1b2326;border:1px solid #334044;border-radius:20px;margin-top:1.2rem;padding:1.2rem}
        h1{font-size:1.45rem;margin:0}p,small,footer{display:block;color:#bbc8c9}footer{margin-top:1rem;font-size:.85rem}
        form{display:flex;align-items:center;flex-wrap:wrap;justify-content:space-between;gap:12px;padding:1rem 0;border-top:1px solid #394245}
        form div{min-width:0;flex:1 1 11rem}button,input,textarea{font:inherit}button{background:#7fe0bf;color:#112620;font-weight:650;
        padding:.75rem 1rem;border:none;border-radius:.75rem;cursor:pointer}button:disabled{opacity:.55}
        #cancel{margin-top:.6rem;background:#304542;color:#ddfff2}
        #meter:not([hidden]){display:flex;gap:.75rem;align-items:center;margin-top:1rem;font-variant-numeric:tabular-nums}
        progress{min-width:0;flex:1;accent-color:#7fe0bf}
        textarea,input{display:block;width:100%;margin:1rem 0;background:#111719;color:inherit;padding:.75rem;
        border:1px solid #465659;border-radius:.75rem}textarea{min-height:10rem}#status{color:#7fe0bf}
        input::file-selector-button{margin-right:.5rem;border:0;border-radius:.45rem;background:#304542;color:#ddfff2;padding:.4rem}
        :focus-visible{outline:2px solid #7fe0bf;outline-offset:3px}
        @media(prefers-color-scheme:light){
          body{color-scheme:light;background:#eef3f6;color:#122020}main{background:white;border-color:#cdd8da}
          header,#status{color:#00634c}p,small,footer{color:#44565a}textarea,input{background:#f7fafb;border-color:#aab8bf}
          button{background:#006b52;color:white}#cancel,input::file-selector-button{background:#e2eeed;color:#173b35}
          :focus-visible{outline-color:#00634c}
        }
        </style><header>QUANT</header><main>\(content)</main>
        <footer>\(html("Local HTTP · Keep QUANT open on the Mac. Use a trusted network."))</footer></html>
        """.utf8)
    }
}
