import Foundation
import PDFKit

// Select synthetic documents only. Never submit to CUPS.
@main
struct PrintDefaultsTest {
    @MainActor static func main() throws {
        let temp = try TemporaryWorkspace(prefix: "M1520D-print-defaults")
        defer { withExtendedLifetime(temp) {} }
        let job = PrintJobModel()
        for paper in JobPaper.sizes {
            let size = paper.dimensionsMM!
            var bounds = CGRect(x: 0, y: 0, width: size.width * 72 / 25.4, height: size.height * 72 / 25.4)
            let url = temp.directory.appendingPathComponent(paper.size + ".pdf")
            let pdf = CGContext(url as CFURL, mediaBox: &bounds, nil)!
            pdf.beginPDFPage(nil)
            pdf.fill(CGRect(x: 20, y: 20, width: 10, height: 10))
            pdf.endPDFPage()
            pdf.closePDF()
            job.select(url)
            precondition(job.paper == paper && job.copies == 1 && job.quality == 4)
            let automatic = ["A4", "Letter"].contains(paper.size)
            precondition(job.sides == (automatic ? "two-sided-long-edge" : "one-sided"))
            job.stock = "Labels"
            precondition(job.sides == "one-sided")
            job.stock = "StationeryHeavyweight"
            precondition(job.sides == "one-sided")
            job.stock = "StationeryRecycled"
            precondition(job.sides == (automatic ? "two-sided-long-edge" : "one-sided"))
            job.sides = "two-sided-short-edge"
            precondition(job.sides == (automatic ? "two-sided-short-edge" : "one-sided"))
            job.sides = "one-sided"
            job.copies = 7
            job.quality = 5
            job.select(url)
            precondition(job.sides == (automatic ? "two-sided-long-edge" : "one-sided"))
            precondition(job.stock == "Stationery" && job.quality == 4 && job.copies == 1)
        }
        print("Print model: 8 PDF sizes, eligible media, per-document reset and binding overrides OK")
    }
}
