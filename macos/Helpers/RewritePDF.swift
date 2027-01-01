import Darwin
import Foundation
import PDFKit
import Quartz

/// Quartz retains filter state and form streams across writes. Isolate
/// those lifetimes here. Only the app can publish the finished file.
@main
struct RewritePDF {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { exit(EX_USAGE) }
        let stage = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let reply: PaperPDF.Reply
        do {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            let request = try JSONDecoder().decode(PaperPDF.Request.self, from: input)
            reply = .saved(try rewrite(request, in: stage))
        } catch let problem as PaperPDF.Problem {
            reply = .failed(problem)
        } catch {
            reply = .failed(.write)
        }
        FileHandle.standardOutput.write(try JSONEncoder().encode(reply))
    }

    static func rewrite(_ request: PaperPDF.Request, in stage: URL) throws -> UUID {
        var info = stat()
        guard lstat(stage.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw PaperPDF.Problem.write }
        let id = UUID()
        let folder = stage.appendingPathComponent(id.uuidString, isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { throw PaperPDF.Problem.write }
        let result = folder.appendingPathComponent("result.pdf")
        switch request {
        case .compress(let file, let dpi):
            guard file.isFileURL else { throw PaperPDF.Problem.write }
            try compress(file, dpi: dpi, to: result)
        case .merge(let files, let readOnlyForms):
            guard files.count > 1, files.allSatisfy(\.isFileURL) else { throw PaperPDF.Problem.write }
            let forms: PaperPDF.Forms = readOnlyForms ? .readOnly : .editable
            guard try PaperPDF.merge(files, forms: forms, to: result) != nil else {
                throw PaperPDF.Problem.write
            }
        }
        return id
    }

    static func compress(_ file: URL, dpi: Int, to result: URL) throws {
        guard (72...300).contains(dpi) else { throw PaperPDF.Problem.write }
        let pdf = try PaperPDF.open(file)
        _ = try PaperPDF.inspectForRewrite(pdf, name: file.lastPathComponent)
        // Match the system Reduce File Size filter with a selectable image
        // resolution. A high pixel limit leaves the DPI setting in control.
        let properties: [String: Any] = [
            "Domains": ["Applications": true, "Printing": true],
            "FilterType": 1,
            "Name": "QUANT PDF",
            "FilterData": ["ColorSettings": ["ImageSettings": [
                "Compression Quality": 0.7,
                "ImageCompression": "ImageJPEGCompress",
                "ImageScaleSettings": [
                    "ImageResolution": dpi,
                    "ImageScaleInterpolate": true,
                    "ImageSizeMax": 14400,
                    "ImageSizeMin": 0
                ] as [String: Any]
            ] as [String: Any]]]
        ]
        guard let filter = QuartzFilter(properties: properties) else { throw PaperPDF.Problem.write }
        try PaperPDF.write(pdf, to: result, options: [PDFDocumentWriteOption(rawValue: "QuartzFilter"): filter])
    }
}
