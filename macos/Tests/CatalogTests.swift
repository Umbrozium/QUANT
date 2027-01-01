// Cross-panel checks run without presenting windows or triggering a capture.
import SwiftUI
import AppKit

@main @MainActor enum CatalogTests {
    // Exercise the real panel without ordering it, covering a display or posting any input.
    static func hiddenCover(_ size: NSSize) {
        let frame = NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size)
        let screen = QDisplayCover.Display(id: .max, name: "Fixture", frame: frame)
        let cover = QDisplayCover.makeWindow(screen, .init(duration: .thirtySeconds, start: .now))
        defer { cover.close() }
        let window = cover as! NSWindow
        let view = window.contentView!
        precondition(!window.isVisible && window.canBecomeKey && !window.isMovable)
        precondition(window.isOpaque && window.backgroundColor == .black && window.alphaValue == 1)
        precondition(window.styleMask == .borderless && !window.isRestorable && window.level == .statusBar)
        view.layoutSubtreeIfNeeded()
        precondition(window.frame.size == size && view.bounds.size == size)
        var stops = 0
        cover.stop = { stops += 1 }
        window.cancelOperation(nil)
        precondition(stops == 1)
        window.performClose(nil)
        precondition(stops == 2 && !window.isVisible)
    }

    static func labelContrast() {
        var env = EnvironmentValues()
        for scheme in [ColorScheme.light, .dark] {
            env.colorScheme = scheme
            for role in [MacInk.accent, .warning, .problem, .success] {
                let c = role.resolve(in: env).resolve(in: env)
                let luma = 0.2126 * c.linearRed + 0.7152 * c.linearGreen + 0.0722 * c.linearBlue
                // Conservative light and dark surfaces, in linear sRGB.
                let ratio = scheme == .light ? 0.84 / (luma + 0.05) : (luma + 0.05) / 0.1
                precondition(ratio >= 4.5 && c.opacity == 1, "Low contrast \(role) in \(scheme)")
            }
        }
    }

    static func commandTree() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        // The child acknowledges the trap before we cancel. It is bounded
        // even if the test fails. Signal 0 below only checks for existence.
        let fixture = #"""
            cd "$1" || exit 1
            trap 'exit 0' TERM
            (trap '' TERM; touch ready; exec /bin/sleep 6) &
            printf '%s' "$!" > pid
            wait
            """#
        let task = Task { try await Q.run("/bin/sh", ["-c", fixture, "test", folder.path]) }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        let ready = folder.appendingPathComponent("ready")
        while !fm.fileExists(atPath: ready.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard fm.fileExists(atPath: ready.path),
              let pid = Int32(try String(contentsOf: folder.appendingPathComponent("pid"), encoding: .utf8)),
              pid > 1, kill(pid, 0) == 0 else { throw QError("Missing test child.") }
        task.cancel()
        do { _ = try await task.value; throw QError("Subprocess cancellation failed.") }
        catch is CancellationError {}
        let end = ContinuousClock.now + .seconds(1)
        while kill(pid, 0) == 0, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(kill(pid, 0) == -1 && errno == ESRCH)
    }

    // Exercise the same control and target/action as the two panels, entirely
    // in memory. No real key events, permissions or device input are required.
    static func copyResults() {
        // Use an isolated board. This never accesses the user's clipboard.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for value in ["#FBB881", "Grüße 👋\n3,5 %", String(repeating: "a", count: 250_000)] {
            precondition(Q.copy(value, to: board) && board.string(forType: .string) == value)
        }
    }

    static func steppedSliders() {
        let short = QStepControl()
        var received = 0.0
        short.configure("Time", range: 0.002...0.017, step: 0.01, unit: "s", value: 0.002) { received = $0 }
        short.setAccessibilityValue(0.003)
        precondition(received == 0.002 && received == short.doubleValue)
        short.setAccessibilityValue(0.016)
        precondition(received == 0.017 && received == short.doubleValue)
        short.configure("Time", range: 0.007...0.014, step: 0.01, unit: "s", value: 0.01) { received = $0 }
        precondition(short.accessibilityPerformIncrement() && received == 0.014)
        precondition(short.accessibilityPerformDecrement() && received == 0.010)
        precondition(short.accessibilityPerformDecrement() && received == 0.007)
        precondition(short.accessibilityPerformIncrement() && received == 0.010)

        let scales: [(ClosedRange<Double>, Double)] = [
            (-20...24, 1), (-12...12, 1), (0...45, 1), (0...100, 1), (-100...100, 1), (0.6...1.8, 0.01)
        ]
        for (range, step) in scales {
            let slider = QStepControl()
            let low = range.lowerBound, high = range.upperBound
            var value = low
            slider.configure("Amount", range: range, step: step, unit: "dB", value: low) { value = $0 }
            precondition(slider.numberOfTickMarks == 0 && slider.accessibilityRole() == .slider)
            precondition(slider.accessibilityLabel() == "Amount")
            precondition(slider.accessibilityMinValue() as? Double == low && slider.accessibilityMaxValue() as? Double == high)
            let steps = Int(((high - low) / step).rounded())
            for index in 1...steps {
                precondition(slider.adjust(.upArrow))
                precondition(abs(value - (low + Double(index) * step)) < 1e-8)
            }
            precondition(slider.accessibilityPerformIncrement() && value == high)
            for _ in 1...steps { precondition(slider.accessibilityPerformDecrement()) }
            precondition(value == low && slider.adjust(.downArrow) && value == low)
            slider.setAccessibilityValue(low + 1.6 * step)
            precondition(abs(value - (low + 2 * step)) < 1e-8)
            precondition(slider.accessibilityValue() as? Double == value)
            precondition(slider.accessibilityValueDescription()?.hasSuffix("dB") == true)
            slider.doubleValue = low + 4.4 * step
            precondition(slider.sendAction(slider.action, to: slider.target))
            precondition(abs(value - (low + 4 * step)) < 1e-8)
            let previous = value
            precondition(slider.adjust(.leftArrow) && slider.adjust(.rightArrow) && value == previous)
            slider.isEnabled = false
            slider.setAccessibilityValue(high)
            precondition(!slider.accessibilityPerformIncrement() && value == previous)
        }
    }

    static func editors() async throws {
        func find(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            return view.subviews.compactMap(find).first
        }
        // Both editors send exact bytes. Keep smart punctuation off in the
        // actual panels as well as in the isolated editor below.
        for (panel, title) in [(AnyView(PhonePanel(id: "clipboard")), String(localized: "Text to share")),
                               (AnyView(UtilityPanel(id: "qr")), String(localized: "Link or text"))] {
            let host = NSHostingView(rootView: panel)
            host.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
            host.layoutSubtreeIfNeeded()
            guard let editor = find(host), editor.accessibilityLabel() == title,
                  !editor.isAutomaticQuoteSubstitutionEnabled, !editor.isAutomaticDashSubstitutionEnabled,
                  !editor.isAutomaticTextReplacementEnabled else { throw QError("Expected plain text for \(title)") }
        }
        for mono in [false, true] {
            var value = QEditorBuffer()
            value.text = "Café"
            func panel(readOnly: Bool = false, disabled: Bool = false) -> some View {
                QPlainEditor(title: "Fixture", text: Binding(get: { value }, set: { value = $0 }).text,
                             editable: !readOnly, monospaced: mono)
                    .disabled(disabled)
            }
            let host = NSHostingView(rootView: panel())
            host.frame = CGRect(x: 0, y: 0, width: 360, height: 110)
            host.layoutSubtreeIfNeeded()
            guard let editor = find(host), editor.string == value.text, editor.isEditable, editor.allowsUndo,
                  !editor.isRichText, !editor.importsGraphics, !editor.isAutomaticQuoteSubstitutionEnabled,
                  !editor.isAutomaticTextReplacementEnabled, !editor.isAutomaticLinkDetectionEnabled
            else { throw QError("Missing or incorrectly configured plain text editor") }
            editor.string = "Cafe\u{301}"
            editor.didChangeText()
            editor.setSelectedRange(NSRange(location: 0, length: 3))
            host.rootView = panel()
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            guard value.text.utf8.count == 6, editor.selectedRange().length == 3 else {
                throw QError("Binding echo changed text or selection")
            }
            value.text = "Café"
            host.rootView = panel(readOnly: true)
            host.layoutSubtreeIfNeeded()
            guard editor.string.utf8.count == 5, !editor.isEditable, !editor.allowsUndo, editor.isSelectable,
                  editor.selectedRange().length == 0 else { throw QError("Read-only editor did not refresh") }
            host.rootView = panel(disabled: true)
            host.layoutSubtreeIfNeeded()
            guard !editor.isEditable, !editor.isSelectable else { throw QError("Disabled editor stayed active") }
        }
    }

    // Send synthetic keys only to a detached canvas. No display or picker is opened.
    static func readingArea() {
        let view = QScreenRegionCanvas(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        var choices = [CGRect]()
        view.selected = { choices.append($0) }
        func key(_ key: NSEvent.SpecialKey, _ flags: NSEvent.ModifierFlags = []) {
            let text = String(key.unicodeScalar)
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                         windowNumber: 0, context: nil, characters: text,
                                         charactersIgnoringModifiers: text, isARepeat: false, keyCode: 0)!
            view.keyDown(with: event)
        }
        key(.rightArrow, .control)
        key(.rightArrow, .command)
        key(.carriageReturn)
        precondition(choices.isEmpty)
        key(.rightArrow)
        key(.downArrow, [.shift, .option])
        key(.leftArrow, .option)
        key(.enter)
        precondition(choices == [CGRect(x: 49, y: 30, width: 320, height: 141)])
        precondition(view.acceptsFirstResponder && view.window == nil)
    }

    // A borderless window misses the titlebar strip where scrolling cards
    // used to reappear above the header. Exercise the real clip view locally.
    static func fixedHeader(_ model: MacWorkspace) async throws {
        let size = model.mini ? CGSize(width: 365, height: 530) : CGSize(width: 865, height: 720)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.ignoresMouseEvents = true
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: MacRootView(model: model))
        host.sizingOptions = []
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        precondition(!window.isVisible && host.isFlipped && host.safeAreaInsets.top > 0)

        func views(_ view: NSView) -> [NSView] {
            if view.isHidden { return [] }
            if view is NSScrollView { return [view] }
            return [view] + view.subviews.flatMap(views)
        }
        let chrome = views(host)
        guard let scroll = chrome.compactMap({ $0 as? NSScrollView }).first else { throw QError("Missing scroll view") }
        func frame(_ view: NSView) -> CGRect { view.convert(view.bounds, to: host) }
        let viewport = frame(scroll.contentView)
        // SwiftUI buttons expose their focus rings instead of NSButton.
        let controls = chrome.filter {
            !($0 is NSScrollView) && ($0 is NSControl || !$0.focusRingMaskBounds.isEmpty)
                && frame($0).minX >= viewport.minX && !frame($0).isEmpty
        }
        let header = controls.map(frame)
        precondition(!header.isEmpty && header.allSatisfy { $0.maxY <= viewport.minY }, "Scroll view overlaps header")
        let start = scroll.contentView.bounds.origin
        // Lazy content can be shorter in a hidden window. Never scroll past it.
        let room = (scroll.documentView?.frame.maxY ?? 0) - scroll.contentView.bounds.maxY
        print("Header check: \(model.selected?.id ?? model.location.rawValue), room to scroll \(room)"); fflush(nil)
        guard room > 1 else { return }
        scroll.contentView.scroll(to: CGPoint(x: start.x, y: start.y + min(room, viewport.height / 2)))
        scroll.reflectScrolledClipView(scroll.contentView)
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        precondition(scroll.contentView.bounds.minY > start.y && frame(scroll.contentView) == viewport,
                     "Scrolling failed: \(start) \(scroll.contentView.bounds) \(frame(scroll.contentView)) \(viewport)")
        precondition(controls.map(frame) == header && !window.isVisible, "Header moved while scrolling")
        if model.selected == nil && model.location == .tools && model.query.isEmpty {
            model.query = "o"
            defer { model.query = "" }
            // A keystroke must restore the top inset as well as the first card.
            for _ in 0..<18 {
                await Task.yield()
                host.layoutSubtreeIfNeeded()
                if let current = views(host).compactMap({ $0 as? NSScrollView }).first,
                   abs(current.contentView.bounds.minY - start.y) < 1 { return }
                try await Task.sleep(for: .milliseconds(16))
            }
            throw QError("Search did not return to the top of the results.")
        }
    }

    static func protectedNavigation(_ tool: MacTool) {
        let model = MacWorkspace()
        model.go(.favorites)
        model.filter = "media"
        model.query = "mp4"
        model.firstVisible = "gif"
        model.selected = tool
        model.workChanged(.exporting, for: tool.id)
        let history = model.recent
        model.select(tool)
        precondition(model.recent == history)
        model.search()
        let stay = model.departure!
        precondition(stay.work == .exporting && model.focusSearch == 0 && model.selected == tool)
        model.go(.settings)
        precondition(model.departure?.id == stay.id && model.location == .favorites)
        model.departure = nil  // Stay
        precondition(model.query == "mp4" && model.filter == "media" && model.firstVisible == "gif")

        model.back()
        let back = model.departure!
        model.workChanged(nil, for: "other")
        precondition(model.departure != nil)
        model.confirm(back)
        precondition(model.selected == nil && model.location == .favorites && model.departure == nil)
        precondition(model.query == "mp4" && model.filter == "media" && model.firstVisible == "gif")
        model.selected = tool
        model.workChanged(.downloading, for: tool.id)
        model.go(.settings)
        let old = model.departure!
        model.workChanged(nil, for: tool.id)  // Finished while asking
        precondition(model.departure == nil)
        model.workChanged(.downloading, for: tool.id)
        model.confirm(old)
        precondition(model.selected == tool && model.location == .favorites)
        model.search()
        model.confirm(model.departure!)
        precondition(model.location == .tools && model.focusSearch > 0 && model.selected == nil)
        for page in MacLocation.allCases {
            model.selected = tool
            model.workChanged(.restoring, for: tool.id)
            model.go(page)
            precondition(model.selected == tool && model.departure?.work == .restoring)
            model.confirm(model.departure!)
            precondition(model.location == page && model.selected == nil)
        }
        model.selected = tool
        model.workChanged(.trashing, for: tool.id)
        model.back()
        model.confirm(model.departure!)
        precondition(model.selected == tool)
        model.workChanged(nil, for: tool.id)
        model.back()
        precondition(model.selected == nil && model.departure == nil)
    }

    static func progressPreference(_ tool: MacTool) async {
        let model = MacWorkspace()
        model.selected = tool
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 140),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        func panel(_ busy: Bool) -> some View {
            ScrollView {
                VStack {
                    Text("Test job").activeWork(.moving, when: busy)
                    Text("Idle preview").activeWork(.exporting, when: false)
                }
            }
            .onPreferenceChange(QActiveWorkKey.self) { model.workChanged($0, for: tool.id) }
        }
        let host = NSHostingView(rootView: panel(true))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        model.search()
        precondition(model.departure?.work == .moving && model.selected == tool)
        host.rootView = panel(false)
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        precondition(model.departure == nil && model.selected == tool && !window.isVisible)
        model.back()
        precondition(model.selected == nil)
    }

    /// Localize the real catalog, keeping every engine option key and default.
    /// A renamed upstream label should point to the exact translation to review.
    static func translations() throws {
        let path = URL(fileURLWithPath: "macos/Resources/de.lproj/Catalog.strings")
        let labels = try PropertyListSerialization.propertyList(from: Data(contentsOf: path), format: nil) as! [String: String]
        func translate(_ text: String) -> String {
            guard let result = labels[text], !result.isEmpty else { preconditionFailure("Missing German catalog text: \(text)") }
            return result
        }
        let source = try ToolCatalog.bundled.get().tools
        let english = MacCatalog.prepare(source, icons: [:], lookup: { $0 })
        let german = MacCatalog.prepare(source, icons: [:], lookup: translate)
        for (en, de) in zip(english.tools, german.tools) {
            precondition(en.id == de.id && en.panel == de.panel && en.opt == de.opt && en.keys == de.keys)
            for name in [en.title, de.title] {
                precondition(german.search(name, in: german.tools).first?.id == en.id, "Ambiguous tool name: " + name)
            }
            if let text = en.guidance { _ = translate(text) }
        }
        precondition(german.tool("capture")?.title == "Bildschirmaufnahme")
    }

    static func layouts(_ catalog: MacCatalog, workspace: MacWorkspace) async throws {
        let args = CommandLine.arguments
        let directory = args.firstIndex(of: "--snapshots").map { URL(fileURLWithPath: args[$0 + 1], isDirectory: true) }
        workspace.appearance = "System"
        workspace.glass = false
        var bounds = CGRect(x: 0, y: 0, width: 865, height: 610)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func render(_ id: String, _ dark: Bool, save: Bool) async throws {
            print("Rendering \(id)")
            fflush(nil)
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.appearance = appearance
            let root = MacRootView(model: workspace)
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: bounds.width, height: bounds.height)
            let hosting = NSHostingView(rootView: root)
            window.contentView = hosting
            hosting.appearance = appearance
            hosting.frame = bounds
            // The test draws offscreen into a bitmap below. Avoid submitting
            // a second on-screen Metal pass for the hidden window.
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(save ? 42 : 5))
            hosting.layoutSubtreeIfNeeded()
            guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { throw QError(verbatim: "Could not render " + id) }
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            precondition(!window.isVisible && hosting.bounds.size == bounds.size, "Window changed for " + id)
            precondition(bitmap.pixelsWide >= Int(bounds.width) && bitmap.pixelsHigh >= Int(bounds.height))
            if let directory, save {
                let name = id + (dark ? "-dark" : "-light") + ".png"
                try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
            }
            window.contentView = nil
        }

        if args.contains("--layouts") {
            var count = 0
            for size in [CGSize(width: 865, height: 575), CGSize(width: 1280, height: 800)] {
                bounds.size = size
                window.setContentSize(size)
                for glass in [false, true] {
                    workspace.glass = glass
                    for dark in [false, true] {
                        for tool in catalog.tools {
                            workspace.selected = tool
                            try await render(tool.id, dark, save: false)
                            count += 1
                        }
                    }
                }
            }
            print("Rendered \(count) panel layouts in \(Bundle.main.preferredLocalizations.first ?? "unknown").")
            return
        }

        for location in MacLocation.allCases {
            workspace.go(location)
            try await render("page-" + location.rawValue, true, save: directory != nil)
        }
        workspace.go(.tools)
        for (i, tool) in catalog.tools.enumerated() {
            guard tool.panel != nil, let icon = ToolArtwork.icon(tool.id), icon.isValid else { throw QError(verbatim: "Missing panel or icon " + tool.id) }
            workspace.selected = tool
            try await render(tool.id, i % 2 == 0, save: directory != nil)
        }
        bounds.size = CGSize(width: 365, height: 530)
        window.setContentSize(bounds.size)
        workspace.compact = true
        for location in [MacLocation.tools, .favorites, .recent] {
            workspace.go(location)
            precondition(workspace.mini)
            try await render("mini-" + location.rawValue, true, save: directory != nil)
        }
        workspace.selected = catalog.tools.first
        precondition(!workspace.mini)
        workspace.go(.library)
        precondition(!workspace.mini)
        workspace.compact = false
        bounds.size = CGSize(width: 960, height: 670)
        window.setContentSize(bounds.size)
        workspace.go(.tools)
        workspace.glass = true
        precondition(UserDefaults.standard.bool(forKey: "liquidGlass"))
        precondition(workspace.showsGlass(reduceTransparency: false))
        precondition(!workspace.showsGlass(reduceTransparency: true))
        for dark in [true, false] {
            try await render("glass-Tools", dark, save: directory != nil)
        }
        workspace.glassTint = 0.5
        precondition(MacWorkspace().glassTint == 0.5)
        workspace.go(.settings)
        try await render("glass-Settings", true, save: directory != nil)
        workspace.glassTint = 0
        workspace.go(.tools)
        workspace.selected = catalog.tools.first
        try await render("glass-Recording", true, save: directory != nil)
        workspace.glass = false
        precondition(!UserDefaults.standard.bool(forKey: "liquidGlass"))
        precondition(!workspace.showsGlass(reduceTransparency: false))
        for glass in [true, false] {
            workspace.glass = glass
            workspace.go(.tools)
            try await fixedHeader(workspace)
            workspace.compact = true
            try await fixedHeader(workspace)
            workspace.compact = false
            workspace.selected = catalog.tools.first { $0.id == "symbols" }!
            try await fixedHeader(workspace)
        }
    }

    static func guide(_ model: MacWorkspace) async throws {
        await QuickGuideTests.check()
        precondition(model.showingGuide)
        // A returning user can have recent tools before seeing the new guide.
        let previous = model.recent
        model.go(.favorites)
        model.search()
        model.select(try MacCatalog.bundled.get().tools[0])
        precondition(model.focusSearch == 0 && model.location == .tools)
        precondition(model.selected == nil && model.recent == previous)
        model.showingGuide = false
        model.finishGuide()
        precondition(!MacWorkspace().showingGuide)
        let favorites = model.favorites
        for mini in [false, true] {
            model.compact = mini
            for state in [GuidePermission.Status.needsAccess, .available, .needsSettings, .restricted] {
                let access = GuideAccess(read: { _, _ in state }, ask: { _ in preconditionFailure() })
                if state == .needsSettings { access.resume(.pointer) }
                access.refreshAll()
                let host = NSHostingView(rootView: QuickGuide(model: model, access: access))
                let size = host.fittingSize
                precondition(size.width <= (mini ? 365 : 865) && size.height <= (mini ? 390 : 575))
                precondition(size.width > 300 && size.height > 300)
            }
        }
        model.compact = false
        precondition(model.favorites == favorites && model.recent == previous && model.selected == nil)
        let catalog = try MacCatalog.bundled.get()
        let samples = GuidePermission.allCases.compactMap { catalog.tool($0.toolID) }
        precondition(samples.count == 3 && samples.allSatisfy { $0.example != nil })
        UserDefaults.standard.set(GuidePermission.pointer.rawValue, forKey: "setupLastRequest")
        precondition(MacWorkspace().showingGuide)
        UserDefaults.standard.removeObject(forKey: "setupLastRequest")
        var cursor = MacSearchCursor()
        precondition(cursor.move(1, in: samples) && cursor.move(1, in: samples))
        precondition(cursor.choice(in: samples) == samples[1])

        // Guide actions become ordinary, guarded navigation only after the
        // sheet has gone away. A replay must never discard active work.
        let replay = MacWorkspace()
        replay.showingGuide = true
        replay.leaveGuide(for: .tool(samples[1]))
        precondition(!replay.showingGuide && replay.selected == nil)
        replay.finishGuide()
        precondition(replay.selected == samples[1])
        replay.workChanged(.exporting, for: samples[1].id)
        replay.showingGuide = true
        replay.leaveGuide(for: .tool(samples[1]))
        replay.finishGuide()
        precondition(replay.departure == nil && replay.selected == samples[1])
        replay.showingGuide = true
        replay.leaveGuide(for: .tool(samples[0]))
        precondition(replay.departure == nil)
        replay.finishGuide()
        precondition(replay.departure?.work == .exporting && replay.selected == samples[1])
        replay.departure = nil  // Stay
        replay.showingGuide = true
        replay.leaveGuide(for: .page(.settings))
        replay.finishGuide()
        precondition(replay.selected == samples[1] && replay.departure?.work == .exporting)
        replay.confirm(replay.departure!)
        precondition(replay.selected == nil && replay.location == .settings)
        replay.showingGuide = true
        replay.leaveGuide(for: .tool(samples[0]))
        replay.finishGuide()
        precondition(replay.selected == samples[0] && replay.location == .tools)
        precondition(replay.favorites == favorites)
    }

    static func favoriteFolders(_ catalog: MacCatalog) throws {
        guard let qr = catalog.tool("qr"), let count = catalog.tool("count") else {
            throw QError("Missing favorites fixtures.")
        }
        // Start with the IDs stored by older versions and a stale folder reference.
        var saved = MacFavoriteSnapshot(ids: [qr.id, "retired-tool"], locations: [qr.id: "Missing"])
        let storage = MacFavoriteStorage(load: { saved }, save: { saved = $0 })
        let model = MacWorkspace(favoriteStorage: storage)
        model.showingGuide = false
        model.go(.favorites)
        precondition(model.visible.map(\.id) == [qr.id] && model.favoriteLocations.isEmpty)
        precondition(!model.createFavoriteFolder("  ") && !model.createFavoriteFolder("a\nb"))
        precondition(!model.createFavoriteFolder(String(repeating: "a", count: 33)))
        precondition(model.createFavoriteFolder("  Work  ") && !model.createFavoriteFolder("Work"))
        precondition(model.createFavoriteFolder("Home"))
        model.moveFavorite(count.id, to: "Work")
        precondition(model.favoriteLocations.isEmpty && !model.favorites.contains(count.id))
        model.toggle(count)
        model.moveFavorite(qr.id, to: "Work")
        model.moveFavorite(count.id, to: "Home")
        model.moveFavorite(qr.id, to: "Missing")
        model.firstVisible = count.id
        model.selectFavoriteFolder("Work")
        precondition(model.visible.map(\.id) == [qr.id] && model.firstVisible == nil)
        model.query = count.title
        precondition(model.visible.isEmpty)
        model.query = ""
        let reloaded = MacWorkspace(favoriteStorage: storage)
        precondition(reloaded.favorites == [qr.id, count.id, "retired-tool"])
        precondition(reloaded.favoriteFolders == ["Work", "Home"])
        precondition(reloaded.favoriteLocations == [qr.id: "Work", count.id: "Home"])
        model.removeFavoriteFolder("Work")
        precondition(model.favoriteFolder == nil && model.favorites.contains(qr.id))
        precondition(saved.locations == [count.id: "Home"] && saved.folders == ["Home"])
        model.moveFavorite(count.id, to: nil)
        precondition(saved.locations.isEmpty && saved.ids.contains(count.id))
        model.moveFavorite(count.id, to: "Home")
        model.toggle(count)
        precondition(!saved.ids.contains(count.id) && saved.locations.isEmpty)
        model.toggle(count)
        precondition(saved.ids.contains(count.id) && saved.locations.isEmpty)
        model.selectFavoriteFolder("Missing")
        precondition(model.favoriteFolder == nil && model.visible.count == 2)
    }

    static func main() async throws {
        print("Catalog startup"); fflush(nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        hiddenCover(NSSize(width: 640, height: 480))
        hiddenCover(NSSize(width: 720, height: 1280))
        hiddenCover(NSSize(width: 1512, height: 982))
        labelContrast()
        print("Catalog editors"); fflush(nil)
        try await editors()
        steppedSliders()
        copyResults()
        readingArea()
        let path = "/رقم/دليل/Harbor #1.pdf"
        let display = QFDisplayPath.format(path)
        precondition(display == "/\u{2068}رقم\u{2069}/\u{2068}دليل\u{2069}/\u{2068}Harbor #1.pdf\u{2069}")
        precondition(QFDisplayPath.format("/a\u{202e}b\n.pdf") == "/\u{2068}a\\u{202e}b\\u{a}.pdf\u{2069}")
        try translations()
        let helpers = AppHelper.all
        precondition(Q.executable("/usr/bin") == nil)
        precondition(Q.executable("/usr/bin/env") != nil)
        precondition(Set(helpers.map(\.id)).count == helpers.count)
        precondition(Set(helpers.filter(\.required).map(\.id)) == ["quant-mac-engine", "quant-mac-pdf"])
        for item in helpers where item.required {
            precondition(Q.executable(item.id)?.deletingLastPathComponent().path == Q.toolDirectory?.path)
        }
        let catalog = try MacCatalog.bundled.get()
        try favoriteFolders(catalog)
        if let flag = CommandLine.arguments.firstIndex(of: "--language") {
            let language = CommandLine.arguments[flag + 1]
            precondition(helpers.first { $0.id == "quant-mac-pdf" }?.title ==
                (language == "de" ? "QUANT-PDF-Export" : "QUANT PDF export"))
            let labels = BridgeProtocol.phoneLabels()
            if language == "de" {
                precondition(labels?["Disconnect"] == "Trennen")
                precondition(labels?["Remote Touchpad"] == catalog.tool("touchpad")?.title)
                precondition(labels?["Virtual Microphone"] == catalog.tool("wifimic")?.title)
                precondition(labels?["Virtual Camera"] == catalog.tool("wificam")?.title)
                precondition(catalog.tool("wificam")?.title == "Handykamera")
            } else {
                precondition(labels == nil)
            }
            precondition(Bundle.main.preferredLocalizations.first == language)
            precondition(catalog.tool("capture")?.title == (language == "de" ? "Bildschirmaufnahme" : "Recording"))
            precondition(MacLocation.tools.title == (language == "de" ? "Werkzeuge" : "Tools"))
            precondition(MacLocation.favorites.backLabel == (language == "de"
                ? "Zurück zu „Favoriten“" : "Back to Favorites"))
            precondition(MacLocation.recent.backLabel == (language == "de"
                ? "Zurück zu „Zuletzt“" : "Back to Recent"))
            let results = Array(catalog.tools.prefix(3))
            var search = MacSearchCursor()
            let initial = search.feedback(in: results)
            precondition(initial.hint.contains(results[0].title) && initial.announcement == nil)
            precondition(search.move(-1, in: results))
            precondition(search.feedback(in: results).announcement == results[2].title +
                (language == "de" ? ", 3 von 3" : ", 3 of 3"))
            precondition(search.feedback(in: Array(results.dropLast())).announcement == nil)
            precondition(search.feedback(in: []).announcement == nil)
            let counts = try QTextRequest("count", "a b").convert().string
            precondition(counts == (language == "de"
                ? "3 Zeichen · 2 Wörter · 1 Zeile" : "3 characters · 2 words · 1 line"))
            var sample = BridgeMotionSample(start: 0)
            for i in 1...3 { sample.record(at: Double(i), shortEdge: i == 1 ? 1080 : 720, codec: .h264) }
            precondition(sample.format == (language == "de"
                ? "H.264 · am häufigsten 720p · 720p–1080p" : "H.264 · most common 720p · 720p–1080p"))
            UserDefaults.standard.removeObject(forKey: "completedPermissionSetup")
            let model = MacWorkspace()
            try await guide(model)
            model.go(.tools)
            if CommandLine.arguments.contains("--layouts") { try await layouts(catalog, workspace: model) }
            try await fixedHeader(model)
            print("Checked \(language) package, camera report and header.")
            return
        }
        UserDefaults.standard.set(true, forKey: "completedPermissionSetup")
        // A launch argument has a string value. Both spellings must
        // override the OS-based first-launch choice just like a saved Bool.
        for value in ["NO", "YES"] {
            UserDefaults.standard.set(value, forKey: "liquidGlass")
            precondition(MacWorkspace().glass == (value == "YES"), "Ignored launch appearance")
        }
        UserDefaults.standard.removeObject(forKey: "liquidGlass")
        protectedNavigation(catalog.tools[0])
        await progressPreference(catalog.tools[0])
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "ui/en.json"))) as! [[String: Any]]
        let active = raw.filter { ($0["disabled"] as? Bool) != true }.compactMap { $0["id"] as? String }.filter { !ToolCatalog.windowsOnly.contains($0) }
        precondition(Set(catalog.tools.map(\.id)) == Set(active))
        precondition(catalog.tools.count == active.count)
        // File/image operations must have a renderer registration and route.
        let pictures = catalog.tools.filter { $0.type == "file" && $0.category == "images" }
        let renderers = Set(PictureOperation.allCases.map(\.rawValue)).intersection(active)
        precondition(!pictures.isEmpty && Set(pictures.map(\.id)) == renderers)
        for picture in pictures {
            precondition(picture.panel == .images && picture.acceptsPictureOption(picture.opt ?? ""), picture.id)
        }
        let textIDs = catalog.tools.filter { $0.panel == .text }.map(\.id)
        let available = Set(QTextOperation.allCases.map(\.rawValue)).intersection(active)
        precondition(Set(textIDs) == available)
        precondition(Set(catalog.tools.compactMap(\.panel)) == Set(MacPanel.allCases))
        for tool in catalog.tools where tool.type == "url" || tool.panel.map({ [.bridge, .recording, .files, .phone].contains($0) }) == true {
            precondition(tool.example != nil, "Missing setup example for " + tool.id)
        }
        let history = MacWorkspace()
        history.recent = []
        for tool in catalog.tools.prefix(32) { history.select(tool) }
        history.select(catalog.tools[31])
        history.select(catalog.tools[25])
        precondition(history.recent.count == 24 && history.recent.first == catalog.tools[25].id)
        precondition(Set(history.recent).count == 24 && history.recent.last == catalog.tools[8].id)
        history.clearRecent()
        var cursor = MacSearchCursor()
        let hits = Array(catalog.tools.prefix(3))
        precondition(cursor.choice(in: hits)?.id == hits[0].id)
        for expected in [0, 1, 2, 2] {
            precondition(cursor.move(1, in: hits) && cursor.id == hits[expected].id)
        }
        let smaller = Array(hits.dropFirst())
        precondition(cursor.choice(in: smaller)?.id == hits[2].id)
        precondition(cursor.choice(in: Array(hits.dropLast())) == nil)
        precondition(cursor.move(-1, in: smaller) && cursor.id == hits[1].id)
        precondition(!cursor.move(1, in: []) && cursor.choice(in: []) == nil)
        precondition(cursor.move(-1, in: hits) && cursor.id == hits[2].id)
        let workspace = MacWorkspace()
        precondition(workspace.visible.count == active.count)
        // A single search command has to reach the new browser when the
        // previous page didn't have a tool search field.
        for location in [MacLocation.settings, .library, .favorites, .recent] {
            workspace.go(location)
            if location == .favorites || location == .recent {
                workspace.select(hits[0])
                precondition(workspace.selected == hits[0])
                workspace.back()
                precondition(workspace.location == location && workspace.selected == nil)
            }
            workspace.search()
            precondition(workspace.location == .tools && workspace.selected == nil && workspace.focusSearch > 0)
            let firstRequest = workspace.focusSearch
            workspace.search()
            precondition(workspace.focusSearch != firstRequest)
        }
        workspace.selected = catalog.tools.first
        workspace.search()
        precondition(workspace.selected == nil && workspace.focusSearch > 0)
        workspace.go(.tools)
        precondition(workspace.focusSearch == 0)
        for tool in catalog.tools {
            workspace.query = "  " + tool.title.lowercased().replacingOccurrences(of: " ", with: "  ") + "  "
            precondition(workspace.visible.first?.id == tool.id, "Return must open " + tool.title)
            workspace.query = tool.id
            precondition(workspace.visible.first?.id == tool.id, "Search by ID: " + tool.id)
        }
        for (search, id) in [("voice", "voice"), ("mic", "microphone"), ("camera", "wificam"), ("count", "count"),
                             ("Video to GIF", "gif"), ("video gif", "gif"), ("GIF, video", "gif"),
                             ("Video → GIF", "gif"), ("YouTube to MP3", "ytaudio"), ("count-down", "countdown"),
                             ("QR-Code", "qr"), ("iPhone–Kamera", "wificam"), ("Voice-Changer", "voice"),
                             ("Mikrofon", "microphone"), ("Handy-Mikrofon", "wifimic"), ("WLAN-Lautsprecher", "speaker"),
                             ("Bildschirm aufnehmen", "capture"), ("Stimme aufnehmen", "narration"),
                             ("Privacy Cover", "antiscreenshare"), ("Bildschirmschutz", "antiscreenshare"),
                             ("Stimme ändern", "voice"), ("Woerter zaehlen", "count"), ("Uebersetzen", "translate")] {
            workspace.query = search
            precondition(workspace.visible.first?.id == id, "Unexpected first result for " + search)
        }
        workspace.query = "   \n"
        precondition(workspace.visible == catalog.tools)
        for query in ["- → !", "video noSuchTool"] {
            workspace.query = query
            precondition(workspace.visible.isEmpty)
        }
        workspace.query = "video gif"
        workspace.filter = "images"
        precondition(workspace.visible.isEmpty)
        workspace.query = "crop"
        precondition(workspace.visible.map(\.id) == ["crop"])

        // Use an isolated selection without writing Recent or Favorites to disk.
        let scoped = MacWorkspace()
        scoped.go(.recent)
        scoped.recent = ["voicesplit", "voice", "narration"]
        precondition(scoped.visible.map(\.id) == scoped.recent)
        scoped.query = "voi"
        precondition(scoped.visible.map(\.id) == scoped.recent)
        scoped.query = "voice"
        precondition(scoped.visible.map(\.id) == ["voice", "voicesplit", "narration"])
        scoped.go(.favorites)
        scoped.favorites = ["voicesplit", "count"]
        scoped.query = "voice"
        precondition(scoped.visible.map(\.id) == ["voicesplit"])
        workspace.go(.tools)
        for (search, id) in [("QR Code", "qr"), ("Translate", "translate"), ("OCR", "ocr"),
                             ("papierkorb", "restore"), ("JSON", "json"), ("BildschirmaufNAHME", "capture")] {
            workspace.query = search
            precondition(workspace.visible.contains(where: { $0.id == id }), search)
        }
        // Return should open the tool even when the visible title is English.
        for (search, id) in [("Handykamera", "wificam"), ("Handy Kamera", "wificam"),
                             ("Kamera", "wificam"), ("iPhone Kamera", "wificam"),
                             ("Handy als Webcam", "wificam"), ("Handymikrofon", "wifimic"),
                             ("Bildschirm spiegeln", "second"), ("Bilder pro Sekunde", "fps"),
                             ("WLAN Lautsprecher", "speaker"), ("Handy Maus", "touchpad"),
                             ("Auto Klicker", "clicker"), ("Bildschirmfarben", "display"),
                             ("Gelöschte Dateien", "restore"), ("Übersetzung", "translate"), ("Bild kleiner", "resize")] {
            workspace.query = search
            precondition(workspace.visible.first?.id == id, "Unexpected first result for " + search)
        }
        workspace.query = ""
        var grouped = 0
        for category in ["online", "images", "media", "other"] {
            workspace.filter = category
            grouped += workspace.visible.count
            precondition(!workspace.visible.isEmpty && workspace.visible.allSatisfy { $0.category == category })
        }
        precondition(grouped == catalog.tools.count)
        workspace.go(.tools)
        let output = Q.outputDirectory
        let first = try Q.uniqueOutput("../Test/unsafe:name", ext: "txt")
        let second = try Q.uniqueOutput("../Test/unsafe:name", ext: "txt")
        precondition(first != second && first.deletingLastPathComponent().standardizedFileURL == output.standardizedFileURL)
        try Data("QUANT sample".utf8).write(to: first, options: .withoutOverwriting)
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: first)
        defer { try? FileManager.default.removeItem(at: second); try? FileManager.default.removeItem(at: first) }
        precondition(ResultFile.canOpen(first))
        precondition(!ResultFile.canOpen(second))
        precondition(!ResultFile.canOpen(URL(fileURLWithPath: "/bin/echo")))
        precondition(!ResultFile.canOpen(URL(string: "https://example.org/file.pdf")!))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: first.path)
        precondition(!ResultFile.canOpen(first))
        let marker = "QUANT_TEST_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        guard setenv(marker, "parent-only", 1) == 0 else { fatalError("cannot set test marker") }
        defer { unsetenv(marker) }
        let envCheck = try await Q.run("/bin/sh", ["-c", """
            test -z "$\(marker)" && test "$ORT_DISABLE_TELEMETRY" = 1 && \
            test -d "$TMPDIR" && test -w "$TMPDIR" && printf '%s' "$TMPDIR"
            """])
        precondition(!envCheck.isEmpty && !FileManager.default.fileExists(atPath: envCheck))
        let echoed = try await Q.run("/bin/echo", ["test with spaces & ' symbols"])
        precondition(echoed == "test with spaces & ' symbols")
        let task = Task { try await Q.run("/bin/sleep", ["20"]) }
        try await Task.sleep(for: .milliseconds(50))
        let cancelStart = ContinuousClock.now
        task.cancel()
        do { _ = try await task.value; throw QError("Subprocess cancellation failed.") }
        catch is CancellationError {}
        precondition(ContinuousClock.now - cancelStart < .seconds(5))

        try await commandTree()
        try await layouts(catalog, workspace: workspace)
        let pending = [Task { try await Q.run("/bin/sleep", ["15"]) }, Task { try await Q.run("/bin/sleep", ["20"]) }]
        // Discard the view's handles. Shutdown must wait for cleanup even
        // when there is no subprocess or onscreen progress indicator left.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let ready = AsyncStream<Void>.makeStream()
        for index in 0..<2 {
            _ = QFileJobs.start {
                let stage = scratch.appendingPathComponent(".stage-\(index)")
                try! Data("partial".utf8).write(to: stage)
                ready.continuation.yield(())
                try? await Task.sleep(for: .seconds(15))
                precondition(Task.isCancelled)
                await Task.yield()
                try! FileManager.default.removeItem(at: stage)
            }
        }
        for await _ in ready.stream.prefix(2) {}
        ready.continuation.finish()
        try await Task.sleep(for: .milliseconds(100))
        let beforeQuit = ContinuousClock.now
        await Q.prepareForQuit()
        let remains = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        precondition(remains.isEmpty)
        precondition(QFileJobs.start { preconditionFailure("Late file job started") } == nil)
        for job in pending {
            do { _ = try await job.value; throw QError("Process continued past quit.") }
            catch is CancellationError {}
        }
        precondition(ContinuousClock.now - beforeQuit < .seconds(5))
        do { _ = try await Q.run("/bin/echo", ["late"]); throw QError("Late process started.") }
        catch is CancellationError {}
        print("Rendered \(catalog.tools.count) active tools and \(MacLocation.allCases.count) sections. Icons, search, categories, paths, opening exports, subprocess cancellation and shutdown passed.")
    }
}
