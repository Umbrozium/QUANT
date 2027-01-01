import Foundation
import PDFKit

/// PDFKit checks shared by the app and its short-lived rewrite process.
/// Send typed failures across the boundary so the app chooses the language.
enum PaperPDF {
    enum Problem: LocalizedError, Codable {
        case unreadable(String), noCopy, encrypted, page(Int, String), signature(String), write
        case multipleForms, flatten(String), copyPage(Int), navigation

        var errorDescription: String? {
            switch self {
            case .unreadable(let name): String(localized: "Cannot open \(name). It may be locked, empty or damaged.")
            case .noCopy: String(localized: "This PDF does not allow content to be copied.")
            case .encrypted: String(localized: "Choose an unencrypted PDF for this action.")
            case .page(let number, let name): String(localized: "Cannot read page \(number) of \(name).")
            case .signature(let name): String(localized: "Rewriting \(name) could invalidate a signature.")
            case .multipleForms: String(localized: "To merge multiple forms, select “Make PDF forms read-only”.")
            case .flatten(let name): String(localized: "Could not create a read-only copy of \(name).")
            case .copyPage(let number): String(localized: "Could not copy page \(number).")
            case .navigation: String(localized: "A link or bookmark could not be preserved. Check the original PDFs.")
            case .write: String(localized: "Could not save all PDF pages. Check free disk space.")
            }
        }
    }

    enum Request: Codable {
        case compress(URL, dpi: Int = 150)
        case merge([URL], readOnlyForms: Bool)
    }

    enum Reply: Codable {
        case saved(UUID)
        case failed(Problem)
    }

    // Avoid asking Quartz to repair interrupted downloads. In particular,
    // a header-only document crashed the translated reader during a merge.
    // Read a bounded prefix and suffix even for a multi-gigabyte scan.
    private static func hasHeaderAndTrailer(_ url: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let header = try file.read(upToCount: 1024),
              header.range(of: Data("%PDF-".utf8)) != nil else { return false }
        let length = try file.seekToEnd()
        try file.seek(toOffset: length - min(length, 4096))
        guard let tail = try file.read(upToCount: 4096),
              let index = tail.range(of: Data("startxref".utf8), options: .backwards) else { return false }
        return tail[index.upperBound...].range(of: Data("%%EOF".utf8)) != nil
    }

    static func open(_ url: URL) throws -> PDFDocument {
        // The PDFKit URL initializer retains its provider on malformed
        // inputs. Have Core Graphics check the stream first.
        guard (try? hasHeaderAndTrailer(url)) == true,
              let provider = CGDataProvider(url: url as CFURL),
              CGPDFDocument(provider) != nil,
              let pdf = PDFDocument(url: url), !pdf.isLocked, pdf.pageCount > 0 else {
            throw Problem.unreadable(url.lastPathComponent)
        }
        guard pdf.allowsCopying else { throw Problem.noCopy }
        return pdf
    }

    static func inspectForRewrite(_ pdf: PDFDocument, name: String) throws -> Bool {
        guard !pdf.isEncrypted else { throw Problem.encrypted }
        var hasFields = false
        for i in 0..<pdf.pageCount {
            try Task.checkCancellation()
            guard let page = pdf.page(at: i) else { throw Problem.page(i + 1, name) }
            for annotation in page.annotations {
                if annotation.widgetFieldType == .signature { throw Problem.signature(name) }
                if annotation.type == "Widget" || annotation.type == PDFAnnotationSubtype.widget.rawValue {
                    hasFields = true
                }
            }
        }
        return hasFields
    }

    // PDFKit can emit live objects pointing at offset zero when copying
    // structure trees or embedded fonts. Look only in a freshly written
    // Quartz table. The same bytes may legally occur inside a content stream.
    private static func needsReindexing(_ url: URL) throws -> Bool {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let start = data.range(of: Data("\nxref\n".utf8), options: .backwards),
              let end = data.range(of: Data("\ntrailer".utf8), options: .backwards),
              start.upperBound < end.lowerBound else { return false }
        let marker = Data("0000000000 00000 n ".utf8)
        return data.range(of: marker, in: start.upperBound..<end.lowerBound) != nil
    }

    // Quartz on macOS 15 can reserve numbers for font objects it never
    // writes. Only repair an unused slot in a single, classic Quartz table.
    // Do not touch streams, referenced objects or incremental revisions.
    static func releaseUnusedSlots(_ input: Data) throws -> Data {
        guard let start = input.range(of: Data("\nxref\n".utf8), options: .backwards),
              let end = input.range(of: Data("\ntrailer".utf8), options: .backwards),
              start.upperBound < end.lowerBound,
              let table = String(data: input[start.upperBound..<end.lowerBound], encoding: .ascii),
              let trailer = String(data: input[end.lowerBound...], encoding: .isoLatin1),
              !trailer.contains("/Prev"), !trailer.contains("/XRefStm"),
              trailer.contains("startxref\n\(start.lowerBound + 1)\n") else { throw Problem.write }
        var rows = table.components(separatedBy: "\n")
        guard rows.count >= 3, rows[0].trimmingCharacters(in: .whitespaces) == "0 \(rows.count - 1)",
              rows[1].hasPrefix("0000000000 65535 f") else { throw Problem.write }
        var head = 0
        var unused = 0
        let empty = "0000000000 00000 n"
        let body = input[..<start.lowerBound]
        for index in 2..<rows.count where rows[index].hasPrefix(empty) {
            try Task.checkCancellation()
            unused += 1
            guard unused <= 64 else { throw Problem.write }
            let number = index - 1
            // Check both the body and trailer. A live reference must never
            // be silently discarded, even when PDFKit can open the result.
            // The exception is accessibility lookup tables, which Quartz on
            // macOS 15 and 26 announces but omits. A freed slot reads as null.
            let token = Data("\(number) 0 ".utf8)
            var offset = 0
            while let hit = body.range(of: token, in: offset..<body.endIndex) {
                if hit.lowerBound == 0 || !(48...57).contains(body[hit.lowerBound - 1]) {
                    let tail = body[hit.upperBound...]
                    let before = body[..<hit.lowerBound].suffix(16)
                    let lookup = ["/ParentTree ", "/IDTree "].contains { before.suffix($0.utf8.count).elementsEqual($0.utf8) }
                    if tail.first == 82 && !lookup || tail.starts(with: "obj".utf8) { throw Problem.write }
                }
                offset = hit.upperBound
            }
            guard trailer.range(of: "(?<![0-9])\(number)\\s+0\\s+R", options: .regularExpression) == nil else {
                throw Problem.write
            }
            rows[index] = String(format: "%010d 00001 f", head) + String(rows[index].dropFirst(empty.count))
            head = number
        }
        guard head > 0 else { throw Problem.write }
        rows[1] = String(format: "%010d", head) + String(rows[1].dropFirst(10))
        let replacement = Data(rows.joined(separator: "\n").utf8)
        guard replacement.count == end.lowerBound - start.upperBound else { throw Problem.write }
        var output = input
        output.replaceSubrange(start.upperBound..<end.lowerBound, with: replacement)
        return output
    }

    /// All writes stay in the private job directory. Reopen a defective
    /// draft once so Quartz can rebuild its references. Reapplying filters
    /// would compress images a second time or render widgets again.
    static func write(_ pdf: PDFDocument, to url: URL, options: [PDFDocumentWriteOption: Any] = [:]) throws {
        try Task.checkCancellation()
        guard pdf.pageCount > 0, pdf.write(to: url, withOptions: options) else { throw Problem.write }
        if try needsReindexing(url) {
            try Task.checkCancellation()
            let draft = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".pdf")
            try FileManager.default.moveItem(at: url, to: draft)
            let reopened = try open(draft)
            guard reopened.pageCount == pdf.pageCount, reopened.write(to: url) else { throw Problem.write }
            if try needsReindexing(url) {
                let bytes = try releaseUnusedSlots(Data(contentsOf: url))
                try bytes.write(to: url, options: .atomic)
                guard try !needsReindexing(url) else { throw Problem.write }
            }
        }
        guard PDFDocument(url: url)?.pageCount == pdf.pageCount else { throw Problem.write }
    }

    enum Forms { case deferToWorker, editable, readOnly }

    /// The caller can finish ordinary merges here. If a form needs rewriting,
    /// return before PDFKit creates any output or renders a widget appearance.
    static func merge(_ files: [URL], forms: Forms, to result: URL) throws -> URL? {
        let folder = result.deletingLastPathComponent()
        var merged = PDFDocument()
        // Copied pages can lazily load fonts and annotations during serialization.
        var providers: [PDFDocument] = []
        defer { withExtendedLifetime(providers) {} }
        var hasInteractiveForm = false
        var navigation = Navigation()
        for (index, input) in files.enumerated() {
            try Task.checkCancellation()
            var document = try open(input)
            let interactive = try inspectForRewrite(document, name: input.lastPathComponent)
            if interactive && forms == .deferToWorker { return nil }
            if interactive && forms == .readOnly {
                let copy = folder.appendingPathComponent("form-\(index).pdf")
                try write(document, to: copy, options: [.burnInAnnotationsOption: true])
                document = try open(copy)
                guard try !inspectForRewrite(document, name: input.lastPathComponent) else {
                    throw Problem.flatten(input.lastPathComponent)
                }
            }
            providers.append(document)
            try navigation.record(document, offset: merged.pageCount)
            if interactive && forms == .editable {
                // PDFKit copies widget appearances between documents, but the
                // AcroForm field tree belongs to the original document catalog.
                guard !hasInteractiveForm else { throw Problem.multipleForms }
                providers.append(merged)
                try insertPages(merged, into: document, at: 0)
                merged = document
                hasInteractiveForm = true
            } else {
                try insertPages(document, into: merged, at: merged.pageCount)
            }
        }
        try navigation.restore(in: merged)
        try write(merged, to: result)
        return result
    }

    private static func insertPages(_ source: PDFDocument, into target: PDFDocument, at position: Int) throws {
        for i in 0..<source.pageCount {
            try Task.checkCancellation()
            guard let page = source.page(at: i)?.copy() as? PDFPage else {
                throw Problem.copyPage(i + 1)
            }
            target.insert(page, at: position + i)
        }
    }
}

/// A copied page can keep a link to the old document. Save page numbers
/// before inserting anything (including into an editable form), then bind
/// each destination to the final document. Repeated inputs get new offsets.
private extension PaperPDF {
    struct Navigation {
        struct Target {
            let index: Int
            let point: CGPoint
            let zoom: CGFloat

            init(_ go: PDFActionGoTo, in source: PDFDocument, offset: Int) throws {
                let destination = go.destination
                guard let page = destination.page, page.document === source else { throw Problem.navigation }
                let local = source.index(for: page)
                guard (0..<source.pageCount).contains(local) else { throw Problem.navigation }
                index = offset + local
                point = destination.point
                zoom = destination.zoom
            }

            func action(in pdf: PDFDocument) throws -> PDFActionGoTo {
                guard let page = pdf.page(at: index) else { throw Problem.navigation }
                let destination = PDFDestination(page: page, at: point)
                destination.zoom = zoom
                return PDFActionGoTo(destination: destination)
            }
        }

        private let root = PDFOutline()
        private var bookmarks: [(PDFOutline, Target)] = []
        private var links: [Int: [CGRect: Target]] = [:]

        mutating func record(_ source: PDFDocument, offset: Int) throws {
            for i in 0..<source.pageCount {
                try Task.checkCancellation()
                guard let page = source.page(at: i) else { throw Problem.copyPage(i + 1) }
                for annotation in page.annotations where Self.isLink(annotation) {
                    if let go = annotation.action as? PDFActionGoTo {
                        let target = try Target(go, in: source, offset: offset)
                        guard links[offset + i, default: [:]].updateValue(target, forKey: annotation.bounds) == nil
                        else { throw Problem.navigation }
                    } else if annotation.action == nil && annotation.value(forAnnotationKey: .destination) != nil {
                        throw Problem.navigation
                    }
                }
            }
            if let outline = source.outlineRoot {
                try copyChildren(of: outline, into: root, source: source, offset: offset, depth: 0)
            }
        }

        private mutating func copyChildren(of parent: PDFOutline, into newParent: PDFOutline,
                                           source: PDFDocument, offset: Int, depth: Int) throws {
            guard depth < 128 else { throw Problem.navigation }
            for i in 0..<parent.numberOfChildren {
                try Task.checkCancellation()
                guard let old = parent.child(at: i) else { throw Problem.navigation }
                let entry = PDFOutline()
                entry.label = old.label
                if let action = old.action {
                    if let go = action as? PDFActionGoTo {
                        bookmarks.append((entry, try Target(go, in: source, offset: offset)))
                    } else if let url = action.copy() as? PDFActionURL {
                        entry.action = url
                    } else {
                        throw Problem.navigation
                    }
                }
                try copyChildren(of: old, into: entry, source: source, offset: offset, depth: depth + 1)
                entry.isOpen = old.isOpen
                newParent.insertChild(entry, at: newParent.numberOfChildren)
            }
        }

        private static func isLink(_ annotation: PDFAnnotation) -> Bool {
            annotation.type == "Link" || annotation.type == PDFAnnotationSubtype.link.rawValue
        }

        func restore(in pdf: PDFDocument) throws {
            for (index, targets) in links {
                try Task.checkCancellation()
                guard let page = pdf.page(at: index) else { throw Problem.navigation }
                var matched = Set<CGRect>()
                for link in page.annotations where Self.isLink(link) {
                    guard let target = targets[link.bounds] else { continue }
                    guard matched.insert(link.bounds).inserted else { throw Problem.navigation }
                    // Leaving /Dest together with /A lets readers follow the stale link.
                    link.removeValue(forAnnotationKey: .destination)
                    link.action = try target.action(in: pdf)
                }
                guard matched.count == targets.count else { throw Problem.navigation }
            }
            for (entry, target) in bookmarks { entry.action = try target.action(in: pdf) }
            if root.numberOfChildren > 0 { pdf.outlineRoot = root }
        }
    }
}
