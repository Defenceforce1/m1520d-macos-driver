import CoreGraphics
import Foundation
import PDFKit

enum BlankPDFPages {
    case unchanged
    case removed(Int)
    case allBlank

    static func removeConfirmedBlanks(from input: URL, to output: URL) throws -> BlankPDFPages {
        guard let document = PDFDocument(url: input), !document.isLocked, !document.isEncrypted,
              document.allowsPrinting, document.allowsDocumentAssembly, document.pageCount > 0 else {
            return .unchanged
        }
        guard let operators = CGPDFOperatorTableCreate() else { return .unchanged }
        defer { CGPDFOperatorTableRelease(operators) }

        // Treat every drawing operation as content, even transparent paint or
        // text using a custom font. The raster driver can evaluate those pages.
        for name in ["S", "s", "f", "F", "f*", "B", "B*", "b", "b*", "Tj", "TJ", "'", "\"",
                     "Do", "sh", "BI", "EI"] {
            CGPDFOperatorTableSetCallback(operators, name) { scanner, context in
                context?.assumingMemoryBound(to: Bool.self).pointee = true
                CGPDFScannerStop(scanner)
            }
        }

        let blank = (0..<document.pageCount).filter { index in
            guard let page = document.page(at: index), page.annotations.isEmpty,
                  let reference = page.pageRef else { return false }
            let stream = CGPDFContentStreamCreateWithPage(reference)
            defer { CGPDFContentStreamRelease(stream) }
            var draws = false
            return withUnsafeMutablePointer(to: &draws) { pointer in
                let scanner = CGPDFScannerCreate(stream, operators, pointer)
                defer { CGPDFScannerRelease(scanner) }
                return CGPDFScannerScan(scanner) && !pointer.pointee
            }
        }
        if blank.isEmpty { return .unchanged }
        if blank.count == document.pageCount { return .allBlank }

        for index in blank.reversed() { document.removePage(at: index) }
        guard document.write(to: output), PDFDocument(url: output)?.pageCount == document.pageCount else {
            throw SettingsError.commandFailed("无法写入移除空白页后的 PDF。")
        }
        return .removed(blank.count)
    }
}
