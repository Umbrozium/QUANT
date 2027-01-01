// Run via macos/test.py to use the PDF helper. Pass a scratch directory
// and optionally --ocr to exercise the slower Vision recognition path.
import AppKit
import PDFKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

@main
struct PaperTests {
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw QError(verbatim: "Paper test failed — " + message) }
    }

    /// The second page has a large image so compression must reduce real image data.
    static func fixture(at url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 400, height: 520)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil),
              let pixels = CGContext(data: nil, width: 900, height: 900, bitsPerComponent: 8, bytesPerRow: 900,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
              let bytes = pixels.data else { throw QError("Could not create fixture") }
        arc4random_buf(bytes, 900 * 900)
        guard let image = pixels.makeImage() else { throw QError("Could not create fixture image") }
        for index in 1...2 {
            pdf.beginPDFPage(nil)
            let label = NSAttributedString(string: "Invoice \(1763 + index)",
                                           attributes: [.font: NSFont.systemFont(ofSize: 40)])
            pdf.textPosition = CGPoint(x: 42, y: 314)
            CTLineDraw(CTLineCreateWithAttributedString(label), pdf)
            if index == 2 { pdf.draw(image, in: CGRect(x: 40, y: 40, width: 180, height: 180)) }
            pdf.endPDFPage()
        }
        pdf.closePDF()
    }

    static func rejects(_ engine: PaperEngine, _ files: [URL], _ action: PaperAction,
                        message: String, readOnlyForms: Bool = false) async throws {
        let fm = FileManager.default
        let before = try fm.contentsOfDirectory(atPath: Q.outputDirectory.path).sorted()
        do {
            _ = try await engine.export(files, action: action, options: .init(readOnlyForms: readOnlyForms))
        } catch {
            try check(error.localizedDescription.contains(message), "Unexpected error — \(error.localizedDescription)")
            let after = try fm.contentsOfDirectory(atPath: Q.outputDirectory.path).sorted()
            try check(before == after, "Failed operation published a partial result")
            return
        }
        throw QError("Expected failure for \(action.rawValue) — \(message)")
    }

    static func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw QError("Bitmap context") }
        return context
    }

    static func checkPageColor(_ doc: PDFDocument, _ index: Int, expected: [Int], row: Int = 20) throws {
        guard let page = doc.page(at: index) else { throw QError("Missing color page") }
        let context = try bitmap(40, 40)
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        let box = page.bounds(for: .mediaBox)
        context.scaleBy(x: 40 / box.width, y: 40 / box.height)
        page.draw(with: .mediaBox, to: context)
        guard let data = context.data else { throw QError("Missing image bytes") }
        let pixel = data.advanced(by: row * context.bytesPerRow + 80).assumingMemoryBound(to: UInt8.self)
        let actual = (0...2).map { Int(pixel[$0]) }
        try check(zip(expected, actual).allSatisfy { abs($0 - $1) < 30 },
                  "Rendered color of page \(index + 1) was \(actual), expected \(expected)")
    }

    static func images(_ root: URL, _ engine: PaperEngine) async throws {
        let input = root.appendingPathComponent("two pages.tiff")
        guard let encoder = CGImageDestinationCreateWithURL(input as CFURL, UTType.tiff.identifier as CFString, 2, nil)
        else { throw QError("TIFF encoder") }
        for red in [true, false] {
            let ctx = try bitmap(red ? 200 : 100, red ? 100 : 200)
            ctx.setFillColor(red: red ? 1 : 0, green: 0, blue: red ? 0 : 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
            guard let image = ctx.makeImage() else { throw QError("TIFF image") }
            CGImageDestinationAddImage(encoder, image, nil)
        }
        try check(CGImageDestinationFinalize(encoder), "TIFF fixture")
        let converted = try await engine.export([input], action: .convert, options: .init(pageSize: .image))
        guard let pdf = PDFDocument(url: converted), pdf.pageCount == 2 else { throw QError("TIFF page count") }
        try checkPageColor(pdf, 0, expected: [255, 0, 0])
        try checkPageColor(pdf, 1, expected: [0, 0, 255])
        let a4 = try await engine.export([input], action: .convert, options: .init(pageSize: .a4))
        let sheets = try PaperPDF.open(a4)
        try check(sheets.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 842, height: 595)
                  && sheets.page(at: 1)?.bounds(for: .mediaBox).size == CGSize(width: 595, height: 842),
                  "A4 follows each frame’s orientation")
        for row in [2, 37] { try checkPageColor(sheets, 0, expected: [255, 255, 255], row: row) }
        for row in [8, 31] { try checkPageColor(sheets, 0, expected: [255, 0, 0], row: row) }
        try checkPageColor(sheets, 1, expected: [0, 0, 255])
        let combined = try await engine.export([converted, input], action: .merge, options: .init(pageSize: .a4))
        let mixed = try PaperPDF.open(combined)
        try check(mixed.pageCount == 4 && mixed.page(at: 0)?.bounds(for: .mediaBox) == pdf.page(at: 0)?.bounds(for: .mediaBox)
                  && mixed.page(at: 2)?.bounds(for: .mediaBox) == sheets.page(at: 0)?.bounds(for: .mediaBox),
                  "Only images change size in a mixed merge")
        let jpeg = try await engine.export([converted], action: .pages, options: .init(jpeg: true))
        for i in 1...2 {
            let url = jpeg.appendingPathComponent("page-\(i).jpg")
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  CGImageSourceGetType(src) as String? == UTType.jpeg.identifier,
                  let raster = CGImageSourceCreateImageAtIndex(src, 0, nil)
            else { throw QError("Cannot reopen exported JPEG") }
            try check(raster.width == (i == 1 ? 2400 : 1200) && raster.height == (i == 1 ? 1200 : 2400),
                      "Landscape and portrait aspect ratios")
        }
        let yellow = root.appendingPathComponent("yellow.png")
        let canvas = try bitmap(80, 40)
        canvas.setFillColor(red: 1, green: 1, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 80, height: 40))
        guard let image = canvas.makeImage(),
              let png = CGImageDestinationCreateWithURL(yellow as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw QError("PNG fixture") }
        CGImageDestinationAddImage(png, image, nil)
        try check(CGImageDestinationFinalize(png), "PNG fixture")
        let together = try await engine.export([input, yellow], action: .convert,
                                                options: .init(pageSize: .image, combineImages: true))
        let imageSheets = try PaperPDF.open(together)
        try check(imageSheets.pageCount == 3, "Combined images include each TIFF frame")
        for (index, size) in [CGSize(width: 200, height: 100), CGSize(width: 100, height: 200),
                              CGSize(width: 80, height: 40)].enumerated() {
            try check(imageSheets.page(at: index)?.bounds(for: .mediaBox).size == size, "Image page size and order")
        }
        try checkPageColor(imageSheets, 0, expected: [255, 0, 0])
        try checkPageColor(imageSheets, 1, expected: [0, 0, 255])
        try checkPageColor(imageSheets, 2, expected: [255, 255, 0])
        let letter = try await engine.export([yellow], action: .convert,
                                              options: .init(pageSize: .letter, orientation: .portrait))
        let letterPDF = try PaperPDF.open(letter)
        try check(letterPDF.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 612, height: 792),
                  "Letter stays portrait for a landscape image")
        try checkPageColor(letterPDF, 0, expected: [255, 255, 255], row: 2)
        try checkPageColor(letterPDF, 0, expected: [255, 255, 0])
        try check(PaperOptions(pageSize: .image).sheet(for: CGSize(width: 28800, height: 14400))
                  == CGSize(width: 14400, height: 7200), "PDF page size limit")
        try await rejects(engine, [input, yellow], .convert, message: "Choose files")
        print("Multi-page TIFF → PDF → JPEG passed page order, rendered color and dimensions")
    }

    static func imageWidths(_ file: URL) throws -> [Int] {
        guard let pdf = CGPDFDocument(file as CFURL), let page = pdf.page(at: 1), let dictionary = page.dictionary else {
            throw QError("Cannot inspect PDF images")
        }
        var resources: CGPDFDictionaryRef?
        var objects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources,
              CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else {
            throw QError("Missing PDF images")
        }
        var widths = [Int]()
        withUnsafeMutablePointer(to: &widths) { pointer in
            CGPDFDictionaryApplyFunction(objects, { _, object, context in
                var stream: CGPDFStreamRef?
                guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                      let dictionary = CGPDFStreamGetDictionary(stream) else { return }
                var width: CGPDFInteger = 0
                if CGPDFDictionaryGetInteger(dictionary, "Width", &width), let context {
                    context.assumingMemoryBound(to: [Int].self).pointee.append(width)
                }
            }, UnsafeMutableRawPointer(pointer))
        }
        return widths
    }

    static func resolution(_ root: URL, _ engine: PaperEngine) async throws {
        let source = root.appendingPathComponent("resolution.pdf")
        var box = CGRect(x: 0, y: 0, width: 240, height: 240)
        let bitmap = try bitmap(1000, 1000)
        guard let bytes = bitmap.data,
              let pdf = CGContext(source as CFURL, mediaBox: &box, nil) else { throw QError("Resolution fixture") }
        arc4random_buf(bytes, bitmap.bytesPerRow * bitmap.height)
        // Create the image after filling the context.
        guard let filled = bitmap.makeImage() else { throw QError("Resolution pixels") }
        pdf.beginPDFPage(nil)
        pdf.draw(filled, in: box)
        pdf.endPDFPage()
        pdf.closePDF()
        let low = try await engine.export([source], action: .compress, options: .init(dpi: 72))
        let high = try await engine.export([source], action: .compress, options: .init(dpi: 300))
        let lowWidths = try imageWidths(low), highWidths = try imageWidths(high)
        try check(lowWidths.contains(240) && highWidths.contains(1000), "PDF compression honors selected DPI")
        let before = try FileManager.default.contentsOfDirectory(atPath: Q.outputDirectory.path).sorted()
        do {
            _ = try await engine.export([source], action: .compress, options: .init(dpi: 71))
            throw QError("Accepted invalid DPI")
        } catch {
            try check(error.localizedDescription.contains("Invalid PDF image resolution"), "Reject invalid DPI")
        }
        try check(before == FileManager.default.contentsOfDirectory(atPath: Q.outputDirectory.path).sorted(),
                  "Invalid DPI must not publish")
        print("PDF compression honored 72 and 300 DPI and rejected an invalid setting")
    }

    static func cameraJPEG(_ root: URL, _ engine: PaperEngine) async throws {
        let input = root.appendingPathComponent("rotated camera.jpg")
        let canvas = try bitmap(1200, 800)
        guard let data = canvas.data else { throw QError("Missing camera pixels") }
        arc4random_buf(data, canvas.bytesPerRow * canvas.height)
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 300, height: 800))
        canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 900, y: 0, width: 300, height: 800))
        guard let encoder = CGImageDestinationCreateWithURL(input as CFURL, UTType.jpeg.identifier as CFString, 1, nil),
              let image = canvas.makeImage() else { throw QError("Camera JPEG encoder") }
        let marker = "QUANT-CAMERA-METADATA-TEST"
        let options: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImageDestinationLossyCompressionQuality: 0.78,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFImageDescription: marker]
        ]
        CGImageDestinationAddImage(encoder, image, options as CFDictionary)
        try check(CGImageDestinationFinalize(encoder), "Camera fixture")
        let original = try Data(contentsOf: input)
        try check(original.range(of: Data(marker.utf8)) != nil, "Camera metadata fixture")
        let result = try await engine.export([input], action: .convert, options: .init(pageSize: .image))
        let bytes = try Data(contentsOf: result)
        try check(bytes.range(of: Data(marker.utf8)) == nil, "Camera metadata leaked into PDF")
        try check(bytes.count < original.count + 128 * 1024, "JPEG expanded into a large bitmap stream")
        guard let document = PDFDocument(url: result), let page = document.page(at: 0) else {
            throw QError("Could not reopen camera PDF")
        }
        let bounds = page.bounds(for: .mediaBox)
        try check(abs(bounds.width / bounds.height - 2.0 / 3.0) < 0.001, "Portrait camera page")
        try checkPageColor(document, 0, expected: [255, 0, 0], row: 5)
        try checkPageColor(document, 0, expected: [0, 0, 255], row: 34)
        let a4 = try await engine.export([input], action: .convert, options: .init(pageSize: .a4))
        let rotated = try PaperPDF.open(a4)
        try check(rotated.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 595, height: 842),
                  "A4 orientation uses displayed JPEG dimensions")
        try checkPageColor(rotated, 0, expected: [255, 0, 0], row: 5)
        try checkPageColor(rotated, 0, expected: [0, 0, 255], row: 34)
        // Image I/O can preserve an entire second JPEG, including its EXIF.
        let pair = root.appendingPathComponent("two photos.jpg")
        try (original + original).write(to: pair)
        let first = try await engine.export([pair], action: .convert)
        try check(try Data(contentsOf: first).range(of: Data(marker.utf8)) == nil, "Extra JPEG data leaked")
        try check(PDFDocument(url: first)?.pageCount == 1, "Only the first photo belongs in the PDF")
        let truncated = root.appendingPathComponent("truncated.jpg")
        try original.dropLast(500).write(to: truncated)
        try await rejects(engine, [truncated], .convert, message: "incomplete")
        print("Camera JPEG retained orientation and compact size, removed metadata and rejected incomplete input")
    }

    static func tableLayout() throws {
        // Simulate column-first results from a tilted scan. The horizontal offset
        // between the first and last cells is greater than a line of text.
        func cell(_ text: String, _ x: CGFloat, _ y: CGFloat) -> PaperTableCell {
            PaperTableCell(text, box: CGRect(x: x, y: y + 0.06 * x, width: 0.15, height: 0.02), slope: 0.06)
        }
        let cells = [cell("Shelf", 0.1, 0.7), cell("A", 0.1, 0.66), cell("B", 0.1, 0.62),
                     cell("Qty", 0.8, 0.701), cell("7", 0.8, 0.621), cell("14", 0.8, 0.66)]
        try check(PaperTableCell.rows(cells) == "Shelf\tQty\nA\t14\nB\t7", "Tilted table row order")
        try check(PaperTableCell.rows([]).isEmpty, "Empty OCR page")

        // The same photographed invoice can yield axis-aligned word
        // quadrilaterals, with no tilt information on individual cells.
        for tilt: CGFloat in [-0.08, 0, 0.08] {
            var boxes = [PaperTableCell]()
            let sample = [["ID", "Art", "Preis"], ["12", "Öl", "7,50"], ["15", "Mix", "8,00"]]
            for column in 0..<3 {
                for (i, row) in sample.enumerated() {
                    let x = 0.06 + 0.36 * CGFloat(column) + 0.005 * CGFloat(i)
                    let y = 0.7 - 0.1 * CGFloat(i) + x * tilt
                    boxes.append(PaperTableCell(row[column], box: CGRect(x: x, y: y, width: 0.15, height: 0.022)))
                }
            }
            let expected = sample.map { $0.joined(separator: "\t") }.joined(separator: "\n")
            try check(PaperTableCell.rows(boxes.reversed()) == expected, "Table columns at slope \(tilt)")
        }

        // Two staggered lists support several equally plausible diagonals.
        // Keep the observed horizontal boxes rather than guessing a match.
        let sparse = (0..<16).map { i in
            PaperTableCell(String(i), box: CGRect(x: i.isMultiple(of: 2) ? 0.1 : 0.7,
                y: 0.9 - CGFloat(i) * 0.03, width: 0.1, height: 0.02))
        }
        try check(PaperTableCell.rows(sparse) == (0..<16).map(String.init).joined(separator: "\n"),
                  "Staggered lists acquired false rows")
    }

    static func tableScan(_ root: URL, _ engine: PaperEngine) async throws {
        let url = root.appendingPathComponent("table.png")
        let canvas = try bitmap(1500, 900)
        canvas.setFillColor(CGColor.white)
        canvas.fill(CGRect(x: 0, y: 0, width: 1500, height: 900))
        canvas.setFillColor(CGColor.black)
        let samples = [["Rack", "Batch", "Count"], ["West", "4721", "328"], ["East", "6852", "459"],
                       ["North", "7359", "645"], ["South", "5463", "273"]]
        for (row, entries) in samples.enumerated() {
            for (col, entry) in entries.enumerated() {
                let label = NSAttributedString(string: entry, attributes: [.font: NSFont.systemFont(ofSize: 64)])
                canvas.textPosition = CGPoint(x: 100 + 490 * col, y: 760 - row * 150)
                CTLineDraw(CTLineCreateWithAttributedString(label), canvas)
            }
        }
        guard let image = canvas.makeImage(),
              let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw QError("Could not create the OCR table") }
        CGImageDestinationAddImage(writer, image, nil)
        try check(CGImageDestinationFinalize(writer), "Table scan fixture")
        let output = try await engine.export([url], action: .text, options: .init(reading: .table))
        let text = try String(contentsOf: output, encoding: .utf8)
        let matches = samples.dropFirst().filter { text.contains($0.joined(separator: "\t")) }.count
        try check(matches >= 3, "Missing OCR table entries — \(text)")
        print("Vision grouped \(matches) of 4 complete table rows")
    }

    // Both forms use the same field name, with visibly different checked and unchecked
    // appearances. The field tree must survive even when the form isn't the first input.
    static func form(_ url: URL, checked: Bool, signatureField: Bool = false) throws {
        func appearance(_ color: String) -> String {
            let stream = color + " rg 0 0 80 80 re f"
            return "<< /Type /XObject /Subtype /Form /BBox [0 0 80 80] /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream"
        }
        let value = checked ? "/Yes" : "/Off"
        let field = signatureField
            ? "/FT /Sig /T (Approval)"
            : "/FT /Btn /T (Flag) /V \(value) /AS \(value) /AP << /N << /Yes 5 0 R /Off 6 0 R >> >>"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
            "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << >> /Annots [4 0 R] >>",
            "<< /Type /Annot /Subtype /Widget /F 4 /Rect [60 60 140 140] \(field) /P 3 0 R >>",
            appearance("0 0 0"), appearance("1 1 1")
        ]
        try writeFixture(objects, to: url)
    }

    static func writeFixture(_ objects: [String], to url: URL) throws {
        var pdf = "%PDF-1.6\n"
        var offsets = ""
        for (i, object) in objects.enumerated() {
            offsets += String(format: "%010d 00000 n \n", pdf.utf8.count)
            pdf += "\(i + 1) 0 obj\n\(object)\nendobj\n"
        }
        let start = pdf.utf8.count
        pdf += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n\(offsets)trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n"
        try Data(pdf.utf8).write(to: url)
    }

    static func checkReferences(_ url: URL) throws {
        let bytes = try Data(contentsOf: url)
        try check(bytes.range(of: Data("0000000000 00000 n ".utf8)) == nil,
                  "In-use PDF cross-reference points to the file header")
    }

    // Synthetic one-page document with a single custom L-shaped TrueType
    // glyph. Copying embedded font resources can create a bad xref even
    // without tags, Office inputs or forms.
    static func embeddedFont(_ engine: PaperEngine, plain: URL, root: URL) async throws {
        let letter = URL(fileURLWithPath: "tests/fixtures/letter.pdf")
        let bytes = try Data(contentsOf: letter)
        try checkReferences(letter)
        let merged = try await engine.export([plain, letter, letter], action: .merge)
        let pages = PDFDocument(url: merged)
        try check(pages?.pageCount == 4 && pages?.page(at: 3)?.string == "L", "Embedded font text changed")
        try checkReferences(merged)

        // Exercise the same worker as compression without depending on the
        // operating system making a tiny PDF smaller.
        let stage = root.appendingPathComponent("font-worker", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let request = try JSONEncoder().encode(PaperPDF.Request.compress(letter))
        let response = try await Q.bytes("quant-mac-pdf", [stage.path], input: request)
        guard case let .saved(id) = try JSONDecoder().decode(PaperPDF.Reply.self, from: response)
        else { throw QError(verbatim: "Could not compress embedded font fixture") }
        let output = stage.appendingPathComponent(id.uuidString).appendingPathComponent("result.pdf")
        try checkReferences(output)
        // A page does not keep its document alive.
        let compressed = PDFDocument(url: output)
        let text = compressed?.page(at: 0)?.string
        try check(text == "L", "Compressed font text changed: \(text ?? "none")")
        try check(try Data(contentsOf: letter) == bytes, "Embedded font input changed")
    }

    // A real structure tree and parent number tree, independent of any installed office suite.
    static func taggedMerge(_ engine: PaperEngine, root: URL, plain: URL) async throws {
        let tagged = root.appendingPathComponent("tagged.pdf")
        let stream = "/P <</MCID 0>> BDC BT /F1 15 Tf 30 200 Td (TAGGED FIXTURE 501) Tj ET EMC"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R /MarkInfo << /Marked true >> /StructTreeRoot 5 0 R /Lang (en) >>",
            "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Font << /F1 4 0 R >> >> /Contents 6 0 R /StructParents 0 >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Type /StructTreeRoot /K [9 0 R] /ParentTree 8 0 R /ParentTreeNextKey 1 >>",
            "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream",
            "<< /Type /StructElem /S /P /P 9 0 R /Pg 3 0 R /K 0 >>",
            "<< /Nums [0 [7 0 R]] >>",
            "<< /Type /StructElem /S /Document /P 5 0 R /K [7 0 R] >>"
        ]
        try writeFixture(objects, to: tagged)
        let original = try Data(contentsOf: tagged)
        for files in [[tagged, plain], [plain, tagged], [tagged, tagged]] {
            let url = try await engine.export(files, action: .merge)
            try checkReferences(url)
            let pdf = PDFDocument(url: url)
            var page = 0
            for input in files {
                let marker = input == tagged ? "TAGGED FIXTURE 501" : "Invoice 1764"
                try check(pdf?.page(at: page)?.string?.contains(marker) == true, "Tagged merge order")
                page += input == tagged ? 1 : 2
            }
            try check(pdf?.pageCount == page, "Tagged merge page count")
        }
        try check(try Data(contentsOf: tagged) == original, "Tagged input modified")
    }

    static func navigation(_ root: URL, _ engine: PaperEngine) async throws {
        let links = root.appendingPathComponent("two pages.pdf")
        let page = "/Type /Page /Parent 2 0 R /MediaBox [0 0 300 220] /Resources << >>"
        let link = "/Type /Annot /Subtype /Link /Rect [20 120 150 145] /Border [0 0 0]"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R /Outlines 8 0 R /Names << /Dests << /Names [(start) [3 0 R /XYZ 30 180 1]] >> >> >>",
            "<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] >>",
            "<< \(page) /Annots [5 0 R 7 0 R] >>", "<< \(page) /Annots [6 0 R] >>",
            "<< \(link) /Dest [4 0 R /Fit] >>",
            "<< \(link) /A << /S /GoTo /D (start) >> >>",
            "<< /Type /Annot /Subtype /Link /Rect [20 80 150 105] /A << /S /URI /URI (https://example.invalid/) >> >>",
            "<< /Type /Outlines /First 9 0 R /Last 9 0 R /Count 2 >>",
            "<< /Title (Second page) /Parent 8 0 R /Dest [4 0 R /Fit] /First 10 0 R /Last 10 0 R /Count 1 >>",
            "<< /Title (Back) /Parent 9 0 R /A << /S /GoTo /D (start) >> >>"
        ]
        try writeFixture(objects, to: links)
        let original = try Data(contentsOf: links)
        let checkbox = root.appendingPathComponent("checked.pdf")
        try form(checkbox, checked: true)
        for middle in [links, checkbox] {
            let url = try await engine.export([links, middle, links], action: .merge)
            try checkReferences(url)
            let doc = try PaperPDF.open(url)
            let starts = middle == links ? [0, 2, 4] : [0, 3]
            func target(_ action: PDFAction?) -> Int? {
                guard let go = action as? PDFActionGoTo, let page = go.destination.page else { return nil }
                return doc.index(for: page)
            }
            for (index, start) in starts.enumerated() {
                let first = doc.page(at: start)?.annotations ?? []
                let last = doc.page(at: start + 1)?.annotations ?? []
                try check(first.compactMap { target($0.action) } == [start + 1], "Local link after page insertion")
                try check(last.compactMap { target($0.action) } == [start], "Named return destination")
                try check(first.contains { ($0.action as? PDFActionURL)?.url?.host == "example.invalid" },
                          "External link preserved")
                let bookmark = doc.outlineRoot?.child(at: index)
                try check(bookmark?.label == "Second page" && target(bookmark?.action) == start + 1, "Bookmark order")
                try check(target(bookmark?.child(at: 0)?.action) == start, "Nested bookmark")
            }
            if middle == checkbox { try checkEditableForm(url) }
        }
        try check(try Data(contentsOf: links) == original, "Link source unchanged")
        var ambiguous = objects
        ambiguous[2] = ambiguous[2].replacingOccurrences(of: "[5 0 R 7 0 R]", with: "[5 0 R 7 0 R 11 0 R]")
        ambiguous.append("<< \(link) /Dest [3 0 R /Fit] >>")
        let overlap = root.appendingPathComponent("ambiguous.pdf")
        try writeFixture(ambiguous, to: overlap)
        try await rejects(engine, [links, overlap], .merge, message: "link or bookmark")
    }

    static func checkEditableForm(_ url: URL) throws {
        var form: CGPDFDictionaryRef?
        var fields: CGPDFArrayRef?
        var entry: CGPDFDictionaryRef?
        var value: UnsafePointer<CChar>?
        guard let pdf = PDFDocument(url: url), pdf.pageCount == 5,
              let catalog = pdf.documentRef?.catalog,
              CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form,
              CGPDFDictionaryGetArray(form, "Fields", &fields), let fields, CGPDFArrayGetCount(fields) == 1,
              CGPDFArrayGetDictionary(fields, 0, &entry), let entry,
              CGPDFDictionaryGetName(entry, "V", &value), let value, String(cString: value) == "Yes",
              let field = pdf.page(at: 2)?.annotations.first else { throw QError("Lost form catalog or widget") }
        try check(field.fieldName == "Flag" && field.widgetStringValue == "Yes", "Checked widget preserved")
        try checkPageColor(pdf, 2, expected: [0, 0, 0])
    }

    static func forms(_ root: URL, _ source: URL, _ engine: PaperEngine) async throws {
        let yes = root.appendingPathComponent("yes.pdf")
        let no = root.appendingPathComponent("no.pdf")
        let signature = root.appendingPathComponent("signature-field.pdf")
        try form(yes, checked: true)
        try form(no, checked: false)
        try form(signature, checked: false, signatureField: true)
        let original = try Data(contentsOf: yes)
        let draft = root.appendingPathComponent("preview.pdf")
        let deferred = try PaperPDF.merge([source, yes], forms: .deferToWorker, to: draft)
        try check(deferred == nil && !FileManager.default.fileExists(atPath: draft.path),
                  "No form output before deferring to the worker")
        let ordinary = try PaperPDF.merge([source, source], forms: .deferToWorker, to: draft)
        try check(ordinary == draft && PDFDocument(url: draft)?.pageCount == 4, "Ordinary merges stay local")
        let combined = try await engine.export([source, yes, source], action: .merge)
        try checkEditableForm(combined)
        let compressed = try await engine.export([combined], action: .compress)
        try checkEditableForm(compressed)
        try await rejects(engine, [signature], .compress, message: "signature")
        try await rejects(engine, [no, signature], .merge, message: "signature", readOnlyForms: true)
        try await rejects(engine, [no, yes], .merge, message: "read-only")
        let frozen = try await engine.export([no, yes], action: .merge, options: .init(readOnlyForms: true))
        var leftover: CGPDFDictionaryRef?
        guard let copy = PDFDocument(url: frozen), copy.pageCount == 2,
              let root = copy.documentRef?.catalog, !CGPDFDictionaryGetDictionary(root, "AcroForm", &leftover),
              copy.page(at: 0)?.annotations.isEmpty == true, copy.page(at: 1)?.annotations.isEmpty == true
        else { throw QError("Read-only copy still has editable form fields") }
        try checkPageColor(copy, 0, expected: [255, 255, 255])
        try checkPageColor(copy, 1, expected: [0, 0, 0])
        try check(try Data(contentsOf: yes) == original, "Form source unchanged")
        print("Form catalog and values after merge and compression, signature-field rejection and read-only copies passed")
    }

    // A changed output folder must never receive the in-flight job's files.
    @MainActor static func changedFolder(_ root: URL, source: URL, engine: PaperEngine) async throws {
        let fm = FileManager.default
        let output = root.appendingPathComponent("selected folder", isDirectory: true)
        let moved = root.appendingPathComponent("moved folder", isDirectory: true)
        let marker = Data("keep this file".utf8)
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        try marker.write(to: output.appendingPathComponent("keep.txt"))
        let old = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(["outputDirectory": output.path], forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(old, forName: UserDefaults.argumentDomain) }
        try check(Q.outputDirectory.standardizedFileURL.path == output.standardizedFileURL.path, "Selected fixture folder")
        var rejected = false
        do {
            _ = try await engine.export([source], action: .text) { progress in
                if progress.contains("Page 1 ") {
                    try? fm.moveItem(at: output, to: moved)
                    try? fm.createDirectory(at: output, withIntermediateDirectories: false)
                    try? marker.write(to: output.appendingPathComponent("keep.txt"))
                }
            }
        } catch { rejected = error.localizedDescription.contains("output folder changed") }
        try check(rejected, "Changed output folder rejected")
        for folder in [output, moved] {
            try check(try fm.contentsOfDirectory(atPath: folder.path) == ["keep.txt"], "No misplaced or partial files")
            try check(try Data(contentsOf: folder.appendingPathComponent("keep.txt")) == marker, "Unrelated file preserved")
        }
    }

    // Publication cannot follow a link, remove someone else’s work folder or
    // write to a replacement of the user's chosen destination.
    static func workspaceSafety(_ root: URL) throws {
        let fm = FileManager.default
        let target = root.appendingPathComponent("paper result.txt")
        let marker = root.appendingPathComponent("keep this.txt")
        let bytes = Data("preserve".utf8)
        try bytes.write(to: marker)
        var stage: QExportStage? = try QExportStage(in: root)
        let path = stage!.workspace
        let link = path.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: marker)
        do {
            _ = try stage!.publish(link, to: target)
            throw POSIXError(.EINVAL)
        } catch is QError {}
        let moved = path.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.moveItem(at: path, to: moved)
        defer { try? fm.removeItem(at: moved) }
        try fm.createDirectory(at: path, withIntermediateDirectories: false)
        let replacement = path.appendingPathComponent("result.txt")
        try bytes.write(to: replacement)
        do {
            _ = try stage!.publish(replacement, to: target)
            throw POSIXError(.EINVAL)
        } catch is QError {}
        stage = nil
        try check(try Data(contentsOf: marker) == bytes && Data(contentsOf: replacement) == bytes
                  && !fm.fileExists(atPath: target.path), "Replaced workspace preserved")
        try fm.removeItem(at: replacement)
        try fm.removeItem(at: path)
        try fm.removeItem(at: marker)
    }

    static func workerSafety(_ source: URL, root: URL) async throws {
        let fm = FileManager.default
        let stage = root.appendingPathComponent("private-stage")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("linked-stage")
        try fm.createSymbolicLink(at: link, withDestinationURL: stage)
        defer { try? fm.removeItem(at: link) }
        for directory in [stage, link] {
            try fm.setAttributes([.posixPermissions: directory == link ? 0o700 : 0o755], ofItemAtPath: stage.path)
            let request = try JSONEncoder().encode(PaperPDF.Request.compress(source))
            let json = try await Q.bytes("quant-mac-pdf", [directory.path], input: request)
            guard case .failed(.write) = try JSONDecoder().decode(PaperPDF.Reply.self, from: json) else {
                throw QError("PDF helper should reject a shared or linked workspace")
            }
            try check(try fm.contentsOfDirectory(atPath: stage.path).isEmpty, "Unexpected PDF helper output")
        }
        // A manifest larger than a pipe buffer still returns the first file error.
        let missing = root.appendingPathComponent("missing.pdf")
        let files = [missing] + Array(repeating: source, count: 1000)
        let request = try JSONEncoder().encode(PaperPDF.Request.merge(files, readOnlyForms: false))
        let data = try await Q.bytes("quant-mac-pdf", [stage.path], input: request)
        guard case .failed(.unreadable("missing.pdf")) = try JSONDecoder().decode(PaperPDF.Reply.self, from: data) else {
            throw QError("Failed to deliver a large PDF selection")
        }
    }

    static func unusedSlots() throws {
        func table(_ body: String) -> Data {
            let header = "%PDF-1.4\n1 0 obj\n<< \(body) >>\nendobj\n"
            let xref = "xref\n0 3\n0000000000 65535 f \n0000000009 00000 n \n0000000000 00000 n \n"
            let end = "trailer\n<< /Size 3 /Root 1 0 R >>\nstartxref\n\(header.utf8.count)\n%%EOF\n"
            return Data((header + xref + end).utf8)
        }
        let input = table("")
        let repaired = try PaperPDF.releaseUnusedSlots(input)
        try check(input.count == repaired.count, "Changed PDF offsets")
        try check(String(decoding: repaired, as: UTF8.self).contains("0000000002 65535 f \n0000000009 00000 n \n0000000000 00001 f "), "Invalid free list")
        for name in ["ParentTree", "IDTree"] {
            let tree = try PaperPDF.releaseUnusedSlots(table("/\(name) 2 0 R"))
            try check(String(decoding: tree, as: UTF8.self).contains("0000000000 00001 f "), "Kept a missing \(name)")
        }
        do {
            _ = try PaperPDF.releaseUnusedSlots(table("/Pages 2 0 R"))
            throw QError("A referenced page tree was discarded")
        } catch PaperPDF.Problem.write {}
    }

    static func main() async throws {
        try unusedSlots()
        let fm = FileManager.default
        let args = CommandLine.arguments.dropFirst()
        let scratch = args.first(where: { $0 != "--ocr" }) ?? fm.currentDirectoryPath
        let root = URL(fileURLWithPath: scratch, isDirectory: true)
            .appendingPathComponent("paper-test-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let output = root.appendingPathComponent("exports", isDirectory: true)
        UserDefaults.standard.setVolatileDomain(["outputDirectory": output.path], forName: UserDefaults.argumentDomain)
        try check(Q.outputDirectory.path == output.path, "Output must stay inside the scratch directory")

        let source = root.appendingPathComponent("Ž 100%d.PDF")
        try fixture(at: source)
        let original = try Data(contentsOf: source)
        let engine = PaperEngine()
        print("PDF navigation"); fflush(nil)
        try await navigation(root, engine)
        print("PDF embedded fonts"); fflush(nil)
        try await embeddedFont(engine, plain: source, root: root)
        print("PDF structure trees"); fflush(nil)
        try await taggedMerge(engine, root: root, plain: source)
        print("PDF worker and export checks"); fflush(nil)
        try workspaceSafety(root)
        try await workerSafety(source, root: root)
        try await changedFolder(root, source: source, engine: engine)
        let text = try await engine.export([source], action: .text)
        let extracted = try String(contentsOf: text, encoding: .utf8)
        try check(extracted == "--- 1 ---\nInvoice 1764\n\n--- 2 ---\nInvoice 1765\n", "Text order")
        var savings = ""
        let small = try await engine.export([source], action: .compress) { savings = $0 }
        try check(try Data(contentsOf: small).count < original.count, "Size reduction")
        try check(savings.contains("→") && savings.contains("saved"), "Show compression savings")
        try check(PDFDocument(url: small)?.string?.contains("1765") == true, "Compression keeps text")

        let pages = try await engine.export([source], action: .pages)
        let first = pages.appendingPathComponent("page-1.png")
        try check(try fm.contentsOfDirectory(atPath: pages.path).count == 2, "Two page images")
        guard let stream = CGImageSourceCreateWithURL(first as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(stream, 0, nil) else { throw QError("Missing PNG") }
        try check(image.height == 2400 && image.width == 1846, "PNG dimensions")
        let scan = try await engine.export([first], action: .convert)
        try check(PDFDocument(url: scan)?.pageCount == 1, "Image to PDF")
        let merged = try await engine.export([source, first, small], action: .merge)
        let mergedPDF = PDFDocument(url: merged)
        try check(mergedPDF?.pageCount == 5 && mergedPDF?.page(at: 3)?.string?.contains("1764") == true,
                  "Mixed merge order")
        print("Embedded text order, smaller PDF with selectable text, PNG pages and mixed merge passed")
        fflush(nil)
        try await images(root, engine)
        fflush(nil)
        try await resolution(root, engine)
        fflush(nil)
        try await cameraJPEG(root, engine)
        fflush(nil)
        try tableLayout()
        try await forms(root, source, engine)
        if args.contains("--ocr") {
            let start = ContinuousClock.now
            let recognized = try await engine.export([scan], action: .text, options: .init(reading: .ocr))
            try check(try String(contentsOf: recognized, encoding: .utf8).contains("1764"), "Vision OCR")
            let fromImage = try await engine.export([first], action: .text)
            try check(try String(contentsOf: fromImage, encoding: .utf8).contains("1764"), "Image OCR")
            let mixed = try await engine.export([merged], action: .text)
            let contents = try String(contentsOf: mixed, encoding: .utf8)
            let third = contents.components(separatedBy: "--- 3 ---").last?.components(separatedBy: "--- 4 ---").first
            try check(contents.contains("--- 3 ---") && third?.contains("1764") == true, "Mixed PDF OCR fallback")
            try await tableScan(root, engine)
            print("Vision image, forced PDF OCR and mixed text/scan fallback passed in \(ContinuousClock.now - start)")
        }

        let word = root.appendingPathComponent("Office memo.docx")
        let sample = NSAttributedString(string: String(repeating: "Office memo\n", count: 100) + "Final line",
                                         attributes: [.font: NSFont.systemFont(ofSize: 15)])
        let data = try sample.data(from: NSRange(location: 0, length: sample.length),
                                   documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
        try data.write(to: word)
        let saved = try await engine.export([word], action: .convert)
        let memo = PDFDocument(url: saved)
        try check((memo?.pageCount ?? 0) > 1 && memo?.string?.contains("Final line") == true, "Word pagination")
        let breaks = NSAttributedString(string: "Page One\u{0c}Page Two\u{0c}Page Three")
        let manual = try breaks.data(from: NSRange(location: 0, length: breaks.length),
                                     documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
        let short = root.appendingPathComponent("Short.docx")
        try manual.write(to: short)
        let separated = try await engine.export([short], action: .convert)
        let booklet = PDFDocument(url: separated)
        try check(booklet?.pageCount == 3 && booklet?.page(at: 1)?.string?.contains("Page Two") == true,
                  "Explicit Word page breaks")
        let legacy = root.appendingPathComponent("Office memo.doc")
        try Data(#"{\rtf1\ansi Test memo\page Follow-up}"#.utf8).write(to: legacy)
        let oldMemo = try await engine.export([legacy], action: .convert)
        let oldPDF = PDFDocument(url: oldMemo)
        try check(oldPDF?.pageCount == 2 && oldPDF?.page(at: 0)?.string?.contains("Test memo") == true,
                  "Legacy RTF import and explicit page break")
        try check(PaperAction.available([word, source]) == [.merge], "Mixed Word and PDF selection")
        print("Automatic and explicit Word pagination and legacy RTF page break passed")

        let mislabeled = root.appendingPathComponent("document.png")
        try original.write(to: mislabeled)
        let corrupted = root.appendingPathComponent("truncated.pdf")
        try Data("%PDF-1.6\ninvalid\n%%EOF".utf8).write(to: corrupted)
        // A converter may detect the contents as plain text and report a
        // successful conversion of a completely unrelated document.
        for ext in ["docx", "xlsx", "pptx", "odt", "ods", "odp"] {
            if Q.executable("soffice") == nil && PaperAction.needsOffice.contains(ext) { continue }
            let fake = root.appendingPathComponent("Not an Office file.\(ext)")
            try Data("Just a text file".utf8).write(to: fake)
            try await rejects(engine, [fake], .convert, message: "unsupported format")
            try await rejects(engine, [source, fake], .merge, message: "unsupported format")
        }
        let locked = root.appendingPathComponent("locked.pdf")
        try check(PDFDocument(url: source)?.write(to: locked, withOptions: [
            .userPasswordOption: "fixture-password", .ownerPasswordOption: "fixture-owner"
        ]) == true, "Password fixture")
        try await rejects(engine, [source], .merge, message: "Choose files")
        try await rejects(engine, [mislabeled], .convert, message: "image")
        try await rejects(engine, [locked], .text, message: "locked")
        try await rejects(engine, [source, corrupted], .merge, message: "truncated.pdf")
        // A download can end after all pages but before the last cross-reference
        // pointer. Some readers silently reconstruct the file and accept it.
        let interrupted = root.appendingPathComponent("interrupted.pdf")
        guard let marker = original.range(of: Data("startxref".utf8), options: .backwards) else {
            throw QError("Missing fixture trailer")
        }
        try original[..<marker.lowerBound].write(to: interrupted)
        try await rejects(engine, [interrupted], .text, message: "interrupted.pdf")
        try await rejects(engine, [interrupted], .compress, message: "interrupted.pdf")
        try (original[..<marker.upperBound] + Data("\n42\n".utf8)).write(to: interrupted)
        try await rejects(engine, [interrupted], .pages, message: "interrupted.pdf")
        if Q.executable("soffice") == nil {
            let sheet = root.appendingPathComponent("sheet.xlsx")
            try await rejects(engine, [sheet], .convert, message: "LibreOffice")
        } else {
            let officeMerge = try await engine.export([short, legacy], action: .merge)
            let document = PDFDocument(url: officeMerge)
            try check(document?.pageCount == 5 && document?.page(at: 3)?.string?.contains("Test memo") == true,
                      "LibreOffice merge page order")
            try checkReferences(officeMerge)
            let imported = try await engine.export([source, saved], action: .merge)
            try checkReferences(imported)
            let reopened = PDFDocument(url: imported)
            try check(reopened?.pageCount == 2 + (memo?.pageCount ?? 0)
                      && reopened?.string?.contains("Final line") == true, "Merge converted document")
            print("LibreOffice document merge passed page and cross-reference checks")
        }
        let before = try fm.contentsOfDirectory(atPath: output.path).sorted()
        let operation = Task {
            try await engine.export([source], action: .pages, options: .init(jpeg: true)) { detail in
                if detail.contains("Page 2 ") { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await operation.value
            throw QError("Page export did not stop")
        } catch is CancellationError {}
        try check(try fm.contentsOfDirectory(atPath: output.path).sorted() == before, "No partial exports")
        try check(try Data(contentsOf: source) == original, "Original PDF unchanged")
        let retry = try await engine.export([source], action: .text)
        try check(retry != text && (try Data(contentsOf: retry)) == Data(contentsOf: text), "Retry after cancellation")
        print("Malformed, mislabeled and locked inputs, atomic cancellation and retry passed")
        print("Paper tests passed")
    }
}
