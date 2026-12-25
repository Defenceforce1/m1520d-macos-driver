import Foundation
import PDFKit

// Select synthetic documents only. Never submit to CUPS.
@main
struct PrintDefaultsTest {
    @MainActor static func main() async throws {
        let temp = try TemporaryWorkspace(prefix: "M1520D-print-defaults")
        defer { withExtendedLifetime(temp) {} }
        let helper = temp.directory.appendingPathComponent("qa-\(UUID().uuidString)")
        try "#!/bin/sh\nprintf 'P5\\n620 876\\n255\\n'; /bin/dd if=/dev/zero bs=620 count=876 2>/dev/null\n"
            .write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let model = MultiPageScanModel(binary: helper)
        model.dpi = 75
        precondition(!model.hasUnexportedPages)
        await model.scan()
        await model.scan()
        precondition(model.pages.count == 2 && model.hasUnexportedPages)
        await model.export(to: temp.directory.appendingPathComponent("missing/result.pdf"))
        precondition(model.hasError && model.hasUnexportedPages)
        await model.export(to: temp.directory.appendingPathComponent("result.pdf"))
        precondition(!model.hasUnexportedPages)
        model.moveSelection(by: -1)
        precondition(model.hasUnexportedPages)
        model.moveSelection(by: 1)
        precondition(!model.hasUnexportedPages)
        model.cropDraft = CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
        model.finishCrop()
        precondition(model.hasUnexportedPages)
        model.clearCrop()
        precondition(!model.hasUnexportedPages)
        var options = CopyOptions()
        options.kind = .nUp
        let sheet = temp.directory.appendingPathComponent("two-up.pdf")
        try CopyPDF.write(pages: model.pages, options: options, to: sheet)
        precondition(CGPDFDocument(sheet as CFURL)?.numberOfPages == 1)
        model.deleteSelection()
        precondition(model.hasUnexportedPages)
        model.deleteSelection()
        precondition(!model.hasUnexportedPages)
        print("Scan changes, failed/successful export, reordering, cropping, removal and 2-up PDF OK")
        let a4 = CGSize(width: 210, height: 297)
        let two = CopyPDF.fit(original: a4, cell: CGSize(width: 198, height: 141), perSheet: 2)
        precondition(two.rotate && abs(two.scale - 2.0 / 3) < 0.00001)
        precondition(!CopyPDF.fit(original: a4, cell: a4, perSheet: 2).rotate)
        precondition(!CopyPDF.fit(original: a4, cell: CGSize(width: 198, height: 141), perSheet: 4).rotate)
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
        let statusCases: [(String, String)] = [
            (#"{"offline":true,"readinessKnown":false,"idle":false,"statusUnknown":false,"tonerPercent":-1,"drumPercent":-1,"totalPages":-1}"#,
             "未连接到 M1520D，请检查电源和 USB。"),
            (#"{"offline":false,"readinessKnown":true,"idle":false,"statusUnknown":false,"coverOpen":true,"tonerPercent":70,"drumPercent":100,"totalPages":12}"#,
             "上盖已打开，请合上上盖。"),
            (#"{"offline":false,"readinessKnown":true,"idle":false,"statusUnknown":false,"mediaJam":true,"tonerPercent":70,"drumPercent":100,"totalPages":12}"#,
             "检测到卡纸，请取出卡纸并合上上盖。"),
            (#"{"offline":false,"readinessKnown":true,"idle":false,"statusUnknown":false,"mediaEmpty":true,"tonerPercent":70,"drumPercent":100,"totalPages":12}"#,
             "缺纸或未进纸，请放入纸张。"),
            (#"{"offline":false,"readinessKnown":false,"idle":false,"statusUnknown":true,"tonerPercent":-1,"drumPercent":-1,"totalPages":-1}"#,
             "无法确认设备状态，请检查连接后刷新。"),
            (#"{"offline":false,"readinessKnown":true,"idle":true,"statusUnknown":false,"tonerPercent":70,"drumPercent":100,"totalPages":12}"#,
             "已就绪（闲置）"),
        ]
        for (json, expected) in statusCases {
            let decoded = try JSONDecoder().decode(DeviceInfo.self, from: Data(json.utf8))
            precondition(decoded.statusMessage == expected, "Got \(decoded.statusMessage) expected \(expected)")
        }
        print("DeviceInfo status decoding (offline, cover-open, jam, paper, unknown, idle) OK")
    }
}
