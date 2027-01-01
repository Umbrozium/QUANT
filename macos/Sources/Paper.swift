import AppKit
import UniformTypeIdentifiers
import ImageIO
import PDFKit
import Vision
import CoreText
import CoreImage

enum PaperAction: String, CaseIterable {
    case convert = "Convert to PDF"
    case pages = "Pages to images"
    case text = "Read text from a scan"
    case compress = "Make the PDF smaller"
    case merge = "Merge into one PDF"

    static let wordTypes: [String: NSAttributedString.DocumentType] = [
        "doc": .docFormat, "docx": .officeOpenXML, "odt": .openDocument, "rtf": .rtf
    ]
    static let needsOffice = ["xls", "xlsx", "ppt", "pptx", "ods", "odp"]
    static let office = wordTypes.keys.sorted() + needsOffice
    static let types: [UTType] = [.pdf, .image] + office.compactMap { UTType(filenameExtension: $0) }

    static func isImage(_ file: URL) -> Bool {
        UTType(filenameExtension: file.pathExtension.lowercased())?.conforms(to: .image) == true
    }

    static func accepts(_ file: URL) -> Bool {
        let ext = file.pathExtension.lowercased()
        return file.isFileURL && !file.hasDirectoryPath && (ext == "pdf" || office.contains(ext)
            || isImage(file))
    }

    static func available(_ files: [URL]) -> [Self] {
        if files.isEmpty { return allCases }
        let extensions = Set(files.map { $0.pathExtension.lowercased() })
        var choices = [Self]()
        if !extensions.contains("pdf") { choices.append(.convert) }
        if extensions == ["pdf"] { choices.append(.pages) }
        if extensions.isDisjoint(with: office) { choices.append(.text) }
        if extensions == ["pdf"] { choices.append(.compress) }
        // Keep Merge selectable while individual files are being added in order.
        if extensions.contains("pdf") && extensions.count > 1 { choices.insert(.merge, at: 0) }
        else { choices.append(.merge) }
        return choices
    }

    var hint: String {
        switch self {
        case .convert: String(localized: "Create PDFs from images or documents. Images are limited to 6,000 pixels on the long side. Animations use the first frame.")
        case .pages: String(localized: "Save each page as an image, 2,400 pixels on the long side. Each PDF gets its own folder.")
        case .text: String(localized: "Automatic uses selectable text on each page and reads scans with Apple Vision. If only a header or footer is selectable, choose OCR on every page.")
        case .compress: String(localized: "Reduce image resolution and quality for screen viewing. Only smaller copies are saved.")
        case .merge: String(localized: "Use the arrows to set the order. Check links after merging. Page zoom can change and accessibility tags can be lost.")
        }
    }

    func destination(for first: URL) throws -> URL {
        let stem = first.deletingPathExtension().lastPathComponent
        switch self {
        case .convert: return try Q.uniqueOutput(stem, ext: "pdf")
        case .pages: return try Q.uniqueOutput(stem + " - pages", ext: "")
        case .text: return try Q.uniqueOutput(stem + " - OCR", ext: "txt")
        case .compress: return try Q.uniqueOutput(stem + " - small", ext: "pdf")
        case .merge: return try Q.uniqueOutput(stem + " - merged", ext: "pdf")
        }
    }
}

struct PaperOptions: Equatable, Sendable {
    enum PageSize: String, CaseIterable, Sendable {
        case a4 = "A4", letter = "Letter", image = "Match image"
    }

    enum Orientation: String, CaseIterable, Sendable {
        case auto = "Auto", portrait = "Portrait", landscape = "Landscape"
    }

    enum ReadingMode: String, Sendable {
        case automatic = "Automatic"
        case ocr = "OCR on every page"
        case table = "Table rows (OCR)"

        var hint: String {
            switch self {
            case .automatic: PaperAction.text.hint
            case .ocr: String(localized: "Read the entire page with Apple Vision, including images alongside selectable text.")
            case .table: String(localized: "Read each scan from left to right with Apple Vision. Entries on a row are separated by tabs. Check for missing or merged cells.")
            }
        }
    }

    var jpeg = false
    var reading = ReadingMode.automatic
    var readOnlyForms = false
    var pageSize = PageSize.a4
    var orientation = Orientation.auto
    var combineImages = false
    var dpi = 150

    /// Dimensions are in PDF points. Match image uses one point per source
    /// pixel, up to the PDF 1.4 page-size limit.
    func sheet(for image: CGSize) -> CGSize {
        let portrait: CGSize
        switch pageSize {
        case .a4: portrait = CGSize(width: 595, height: 842)
        case .letter: portrait = CGSize(width: 612, height: 792)
        case .image:
            let scale = min(1, 14400 / max(image.width, image.height))
            portrait = CGSize(width: min(image.width, image.height) * scale,
                              height: max(image.width, image.height) * scale)
        }
        let landscape = orientation == .landscape || (orientation == .auto && image.width > image.height)
        return landscape ? CGSize(width: portrait.height, height: portrait.width) : portrait
    }
}

// One actor per batch keeps synchronous PDFKit, Image I/O and Vision work off the UI thread.
actor PaperEngine {
    typealias Progress = @MainActor @Sendable (String) -> Void
    private let fm = FileManager.default

    /// A failed or cancelled job never publishes an incomplete PDF or partial folder of pages.
    func export(_ files: [URL], action: PaperAction, options: PaperOptions = PaperOptions(),
                progress: Progress = { _ in }) async throws -> URL {
        try Task.checkCancellation()
        let combinedImages = action == .convert && options.combineImages && files.allSatisfy(PaperAction.isImage)
        guard let first = files.first, files.allSatisfy(PaperAction.accepts),
              PaperAction.available(files).contains(action),
              action == .merge ? files.count > 1 : (files.count == 1 || combinedImages) else {
            throw QError("Choose files that support this action.")
        }
        let destination = try action.destination(for: first)
        let transaction = try QExportStage(in: destination.deletingLastPathComponent())
        let stage = transaction.workspace
        let finished: URL
        var savings: String?
        switch action {
        case .convert:
            if combinedImages {
                finished = try imagePDF(files, in: stage, options: options)
            } else {
                finished = try await convert(first, in: stage, options: options)
            }
        case .merge:
            var documents: [URL] = []
            for (index, input) in files.enumerated() {
                try Task.checkCancellation()
                await progress(String(localized: "\(index + 1) of \(files.count) · \(input.lastPathComponent)"))
                try Task.checkCancellation()
                let url = input.pathExtension.lowercased() == "pdf" ? input : try await convert(input, in: stage, options: options, forMerge: true)
                documents.append(url)
            }
            let result = stage.appendingPathComponent("result.pdf")
            if let merged = try PaperPDF.merge(documents, forms: .deferToWorker, to: result) {
                finished = merged
            } else {
                finished = try await rewrite(.merge(documents, readOnlyForms: options.readOnlyForms), in: stage)
            }
        case .compress:
            guard (72...300).contains(options.dpi) else { throw QError("Invalid PDF image resolution.") }
            finished = try await rewrite(.compress(first, dpi: options.dpi), in: stage)
            let size = try first.resourceValues(forKeys: [.fileSizeKey]).fileSize
            let reduced = try finished.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard let size, let reduced, reduced > 0, reduced < size else {
                throw QError("Compression did not reduce the file size. No copy was saved.")
            }
            let originalSize = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            let newSize = ByteCountFormatter.string(fromByteCount: Int64(reduced), countStyle: .file)
            let saved = ByteCountFormatter.string(fromByteCount: Int64(size - reduced), countStyle: .file)
            savings = String(localized: "\(originalSize) → \(newSize) · \(saved) saved")
        case .text, .pages:
            finished = try await extract(first, in: stage, images: action == .pages, options: options, progress: progress)
        }
        try Task.checkCancellation()
        _ = try transaction.publish(finished, to: destination)
        if let savings { await progress(savings) }
        return destination
    }

    /// One short-lived process per form merge or compression keeps Quartz objects out
    /// of the app. A list of input paths travels through stdin, including for large batches.
    private func rewrite(_ request: PaperPDF.Request, in stage: URL) async throws -> URL {
        let data = try await Q.bytes("quant-mac-pdf", [stage.path], input: JSONEncoder().encode(request))
        try Task.checkCancellation()
        guard let reply = try? JSONDecoder().decode(PaperPDF.Reply.self, from: data) else {
            throw PaperPDF.Problem.write
        }
        switch reply {
        case .failed(let issue): throw issue
        case .saved(let id): return stage.appendingPathComponent(id.uuidString).appendingPathComponent("result.pdf")
        }
    }

    private func convert(_ file: URL, in stage: URL, options: PaperOptions, forMerge: Bool = false) async throws -> URL {
        let folder = stage.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let ext = file.pathExtension.lowercased()
        if PaperAction.office.contains(ext) {
            let installed = Q.executable("soffice") != nil
            if !installed && PaperAction.needsOffice.contains(ext) {
                throw QError("Install LibreOffice in Applications to convert spreadsheets and presentations.")
            }
            // Both Office Open XML and packaged OpenDocument files are ZIPs.
            // Avoid converting a mislabeled text file through format detection.
            if ["docx", "xlsx", "pptx", "odt", "ods", "odp"].contains(ext) {
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                guard try handle.read(upToCount: 4) == Data([0x50, 0x4b, 0x03, 0x04]) else {
                    throw QError("Could not read this file. It may be damaged or use an unsupported format.")
                }
            }
            if !installed, let type = PaperAction.wordTypes[ext] {
                return try simpleDocument(file, type: type, in: folder)
            }
            // An isolated profile prevents an open LibreOffice window from taking over the job.
            let profile = folder.appendingPathComponent("profile", isDirectory: true)
            var format = "pdf"
            if forMerge {
                // PDFKit cannot combine independent Office tag trees reliably. Avoid
                // dangling ParentTree links in the merge, leaving standalone exports tagged.
                let filter: String
                switch ext {
                case "xls", "xlsx", "ods": filter = "calc"
                case "ppt", "pptx", "odp": filter = "impress"
                default: filter = "writer"
                }
                format = #"pdf:\#(filter)_pdf_Export:{"UseTaggedPDF":{"type":"boolean","value":"false"}}"#
            }
            _ = try await Q.run("soffice", [
                "-env:UserInstallation=" + profile.absoluteString, "--headless", "--norestore",
                "--convert-to", format, "--outdir", folder.path, file.path
            ])
            let converted = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            guard let output = converted.first(where: { $0.pathExtension.lowercased() == "pdf" }),
                  let document = PDFDocument(url: output), document.pageCount > 0 else {
                throw QError("LibreOffice could not convert \(file.lastPathComponent).")
            }
            return output
        }
        return try imagePDF([file], in: folder, options: options)
    }

    /// Add each image and each TIFF frame in selection order to one PDF.
    /// The caller publishes this private staging file only after validation.
    private func imagePDF(_ files: [URL], in folder: URL, options: PaperOptions) throws -> URL {
        let output = folder.appendingPathComponent("image.pdf")
        guard let context = CGContext(output as CFURL, mediaBox: nil, nil) else {
            throw QError("Could not create an image PDF.")
        }
        var count = 0
        for file in files {
            try Task.checkCancellation()
            let source = try PaperImages(file)
            for index in 0..<source.count {
                try Task.checkCancellation()
                try autoreleasepool {
                    let (image, transform) = try source.pdfImage(index)
                    let original = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                    let oriented = original.applying(transform)
                    let sheet = options.sheet(for: source.dimensions(index) ?? oriented.size)
                    let scale = min(sheet.width / oriented.width, sheet.height / oriented.height)
                    let size = CGSize(width: oriented.width * scale, height: oriented.height * scale)
                    var box = CGRect(origin: .zero, size: sheet)
                    let bounds = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                    context.beginPDFPage([kCGPDFContextMediaBox: bounds] as CFDictionary)
                    context.translateBy(x: (box.width - size.width) / 2, y: (box.height - size.height) / 2)
                    context.scaleBy(x: scale, y: scale)
                    context.concatenate(transform)
                    context.draw(image, in: original)
                    context.endPDFPage()
                    count += 1
                }
            }
        }
        context.closePDF()
        guard count > 0, PDFDocument(url: output)?.pageCount == count else {
            throw QError("Could not save all image pages.")
        }
        return output
    }

    // TextEdit's importers preserve basic font runs. Use Core Text pagination without
    // starting a print job or relying on a configured printer.
    private func simpleDocument(_ file: URL, type: NSAttributedString.DocumentType, in folder: URL) throws -> URL {
        var attributes: NSDictionary?
        let data = try Data(contentsOf: file)
        // Older exporters sometimes give RTF documents a .doc extension.
        let format = type == .docFormat && data.starts(with: "{\\rtf".utf8) ? .rtf : type
        let text = try NSAttributedString(data: data, options: [.documentType: format],
                                          documentAttributes: &attributes)
        let ignored = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{fffc}"))
        guard !text.string.trimmingCharacters(in: ignored).isEmpty else {
            throw QError("No text could be imported. Try converting with LibreOffice installed.")
        }
        typealias Key = NSAttributedString.DocumentAttributeKey
        let size = (attributes?[Key.paperSize] as? NSValue)?.sizeValue ?? CGSize(width: 612, height: 792)
        guard (72...14400).contains(size.width), (72...14400).contains(size.height) else {
            throw QError("This document has an unsupported page size.")
        }
        func margin(_ key: Key, limit: CGFloat) -> CGFloat {
            let value = (attributes?[key] as? NSNumber)?.doubleValue ?? 54
            return (0...limit).contains(value) ? value : min(54, limit)
        }
        let left = margin(.leftMargin, limit: size.width / 3)
        let bottom = margin(.bottomMargin, limit: size.height / 3)
        let body = CGRect(x: left, y: bottom,
                          width: size.width - left - margin(.rightMargin, limit: size.width / 3),
                          height: size.height - bottom - margin(.topMargin, limit: size.height / 3))
        var box = CGRect(origin: .zero, size: size)
        let output = folder.appendingPathComponent("document.pdf")
        guard let context = CGContext(output as CFURL, mediaBox: &box, nil) else {
            throw QError("Could not create the document PDF.")
        }
        let framesetter = CTFramesetterCreateWithAttributedString(text)
        let path = CGPath(rect: body, transform: nil)
        // The Word and RTF importers emit form feeds for explicit page breaks.
        // A single unbounded Core Text frame would treat them as ordinary line breaks.
        let contents = text.string as NSString
        var index = 0
        var count = 0
        while true {
            let search = NSRange(location: index, length: text.length - index)
            let next = contents.range(of: "\u{0c}", options: .literal, range: search)
            let end = next.location == NSNotFound ? text.length : next.location
            repeat {
                try Task.checkCancellation()
                context.beginPDFPage(nil)
                if index < end {
                    let range = CFRange(location: index, length: end - index)
                    let frame = CTFramesetterCreateFrame(framesetter, range, path, nil)
                    let length = CTFrameGetVisibleStringRange(frame).length
                    guard length > 0 else { throw QError("This layout needs LibreOffice.") }
                    context.textMatrix = .identity
                    CTFrameDraw(frame, context)
                    index += length
                }
                context.endPDFPage()
                count += 1
            } while index < end
            guard end < text.length else { break }
            index = end + 1
        }
        context.closePDF()
        guard PDFDocument(url: output)?.pageCount == count else { throw QError("Could not save all text pages.") }
        return output
    }

    private func extract(_ file: URL, in folder: URL, images: Bool, options: PaperOptions,
                         progress: Progress) async throws -> URL {
        let output = folder.appendingPathComponent(images ? "pages" : "text.txt")
        if images { try fm.createDirectory(at: output, withIntermediateDirectories: false) }
        let document = file.pathExtension.lowercased() == "pdf" ? try PaperPDF.open(file) : nil
        let source = document == nil ? try PaperImages(file) : nil
        let count = document?.pageCount ?? source?.count ?? 0
        var pages = [String]()
        for index in 0..<count {
            try Task.checkCancellation()
            await progress(String(localized: "Page \(index + 1) of \(count) · \(file.lastPathComponent)"))
            try Task.checkCancellation()
            let scan: CGImage? = try autoreleasepool {
                let image: CGImage
                if let source {
                    image = try source.image(index, limit: 3000)
                } else if let page = document?.page(at: index) {
                    if !images, options.reading == .automatic, let text = page.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !text.isEmpty {
                        pages.append(text)
                        return nil
                    }
                    image = try Self.render(page)
                } else {
                    throw QError("Could not read page \(index + 1).")
                }
                if images {
                    let jpeg = options.jpeg
                    let number = String(format: "%0*d", String(count).count, index + 1)
                    let url = output.appendingPathComponent("page-" + number + (jpeg ? ".jpg" : ".png"))
                    let type = jpeg ? UTType.jpeg : .png
                    guard let writer = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
                        throw QError("Could not create a page image.")
                    }
                    let attributes: [CFString: Any] = jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.92] : [:]
                    CGImageDestinationAddImage(writer, image, attributes as CFDictionary)
                    guard CGImageDestinationFinalize(writer) else { throw QError("Could not save page \(index + 1).") }
                } else {
                    return image
                }
                return nil
            }
            if let scan { pages.append(try await recognize(scan, tableRows: options.reading == .table)) }
        }
        if !images {
            guard pages.contains(where: { !$0.isEmpty }) else { throw QError("No readable text was found.") }
            let text = pages.enumerated().map { "--- \($0.offset + 1) ---\n\($0.element)\n" }.joined(separator: "\n")
            try text.write(to: output, atomically: true, encoding: .utf8)
        }
        return output
    }

    private func recognize(_ image: CGImage, tableRows: Bool) async throws -> String {
        if !tableRows { return try await QVisionText.read(image) }
        return try await QVisionText.read(image) { observations in
            PaperTableCell.rows(observations.compactMap(PaperTableCell.init))
        }
    }

    private static func render(_ page: PDFPage) throws -> CGImage {
        // PDFPage.draw applies crop offsets, rotation and annotation appearances itself.
        let bounds = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox))
        let scale = 2400 / max(bounds.width, bounds.height)
        guard bounds.width > 0, bounds.height > 0, bounds.width.isFinite, bounds.height.isFinite,
              scale.isFinite else { throw QError("This page has invalid dimensions.") }
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw QError("Could not create a page image.") }
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        guard let rendered = context.makeImage() else { throw QError("Could not render a page.") }
        return rendered
    }
}

// Vision can return a table column by column. Only reorder observations when
// the user selects table mode, since column order is often correct for prose.
struct PaperTableCell {
    let text: String
    let box: CGRect
    let slope: CGFloat

    init(_ text: String, box: CGRect, slope: CGFloat = 0) {
        self.text = text
        self.box = box
        self.slope = slope
    }

    init?(_ observation: VNRecognizedTextObservation) {
        guard let value = observation.topCandidates(1).first?.string else { return nil }
        let a = observation.bottomLeft, b = observation.bottomRight
        self.init(value, box: observation.boundingBox, slope: (b.y - a.y) / max(0.001, b.x - a.x))
    }

    // On a rotated scan Vision can report level word boxes. In table mode,
    // look for a common line through cell centers across several columns.
    // Keep the word edges for sparse pages and ambiguous diagonals.
    private static func tableSlope(_ cells: [Self]) -> CGFloat {
        let slopes = cells.filter { $0.box.width > 2 * $0.box.height }.map(\.slope).sorted()
        let fallback = slopes.isEmpty ? 0 : slopes[slopes.count / 2]
        guard cells.count >= 6 else { return fallback }

        // Bound pair comparisons to 8,128, even on a dense spreadsheet.
        let ordered = cells.map(\.box).sorted { $0.midX < $1.midX }
        let sample = stride(from: 0, to: ordered.count, by: (ordered.count + 127) / 128).map { ordered[$0] }
        let height = sample.map(\.height).sorted()[sample.count / 2]
        var candidates: [CGFloat] = []
        var aligned = 0
        for (i, a) in sample.enumerated() {
            for b in sample.dropFirst(i + 1) {
                let dx = b.midX - a.midX, dy = b.midY - a.midY
                // Short spans amplify small differences in glyph height.
                guard dx >= 0.2 else { continue }
                if abs(dy - fallback * dx) <= height * 0.25 { aligned += 1 }
                if abs(dy) < dx * 0.2 { candidates.append(dy / dx) }
            }
        }

        // Require broad support before overriding the word edges. A pair
        // of sparse columns can align just as well one row out of step.
        // Scale the band with the type size in normalized page coordinates.
        candidates.sort()
        var start = 0, support = max(5, 2 * sample.count / 3, aligned + 1)
        var best = fallback
        for end in candidates.indices {
            while candidates[end] - candidates[start] > height * 0.8 { start += 1 }
            let count = end + 1 - start
            let slope = candidates[(start + end) / 2]
            if count > support || (count == support && abs(slope - fallback) < abs(best - fallback)) {
                support = count
                best = slope
            }
        }
        return best
    }

    static func rows(_ cells: [Self]) -> String {
        let tilt = tableSlope(cells)
        func baseline(_ cell: Self) -> CGFloat { cell.box.midY - tilt * cell.box.midX }
        var rows = [[Self]]()
        for cell in cells.sorted(by: { baseline($0) > baseline($1) }) {
            if let first = rows.last?.first,
               baseline(first) - baseline(cell) < 0.6 * min(first.box.height, cell.box.height) {
                rows[rows.count - 1].append(cell)
            } else {
                rows.append([cell])
            }
        }
        return rows.map { row in
            row.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: "\t")
        }.joined(separator: "\n")
    }
}

private struct PaperImages {
    let source: CGImageSource
    let count: Int
    let type: UTType

    init(_ url: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
            throw QError("Cannot read \(url.lastPathComponent) as an image.")
        }
        // Image I/O also opens PDF data, exposing only a rasterized first page.
        guard let identifier = CGImageSourceGetType(source) as String?, let type = UTType(identifier),
              type.conforms(to: .image) else {
            throw QError("\(url.lastPathComponent) is not an image. Check its file extension.")
        }
        self.source = source
        self.type = type
        count = type == .tiff ? CGImageSourceGetCount(source) : 1
    }

    func dimensions(_ index: Int) -> CGSize? {
        let frame = count == 1 ? CGImageSourceGetPrimaryImageIndex(source) : index
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, frame, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation)
            ? CGSize(width: height.doubleValue, height: width.doubleValue)
            : CGSize(width: width.doubleValue, height: height.doubleValue)
    }

    func pdfImage(_ index: Int) throws -> (CGImage, CGAffineTransform) {
        // A decoded photo becomes a much larger Flate stream in a PDF. Let Quartz
        // embed its original JPEG samples, with camera metadata removed first.
        if type == .jpeg,
           let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int,
           max(width, height) <= 6000, let image = try cleanJPEG() {
            let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
            let transform = (2...8).contains(orientation)
                ? CIImage(cgImage: image).orientationTransform(forExifOrientation: orientation) : .identity
            return (image, transform)
        }
        return (try image(index, limit: 6000), .identity)
    }

    private func cleanJPEG() throws -> CGImage? {
        let data = NSMutableData()
        let options: [CFString: Any] = [
            kCGImageDestinationMetadata: CGImageMetadataCreateMutable(),
            kCGImageMetadataShouldExcludeGPS: true,
            kCGImageMetadataShouldExcludeXMP: true,
            kCGImageDestinationEmbedThumbnail: false
        ]
        guard let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil),
              CGImageDestinationCopyImageSource(writer, source, options as CFDictionary, nil) else { return nil }
        // Image I/O can copy a truncated JPEG or retain a second, unsanitized
        // image after the first frame. Decode ambiguous files before embedding.
        let bytes = data as Data
        guard let end = bytes.range(of: Data([0xff, 0xd9])) else {
            throw QError("This JPEG is incomplete. Choose an intact copy.")
        }
        guard end.upperBound == bytes.endIndex else { return nil }
        guard let clean = CGImageSourceCreateWithData(data, nil),
              let image = CGImageSourceCreateImageAtIndex(clean, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              image.colorSpace?.model == .rgb || image.colorSpace?.model == .monochrome else { return nil }
        return image
    }

    func image(_ index: Int, limit: Int) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit
        ]
        let frame = count == 1 ? CGImageSourceGetPrimaryImageIndex(source) : index
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, frame, options as CFDictionary) else {
            throw QError("Could not decode the image.")
        }
        return image
    }
}
