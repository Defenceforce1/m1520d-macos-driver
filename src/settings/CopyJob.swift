import AppKit
import CoreGraphics
import ImageIO
import PDFKit

enum CopyKind: String, CaseIterable {
    case standard = "普通", duplex = "双面", idCard = "身份证", nUp = "N 合 1"

    var title: String {
        self == .standard ? "普通复印" : rawValue + "复印"
    }
}

enum CopyImageMode: String, CaseIterable {
    case text = "文本", photo = "照片"
}

enum CopyStock: String, CaseIterable {
    case plain = "Stationery", recycled = "StationeryRecycled", heavy = "StationeryHeavyweight"

    var label: String {
        switch self {
        case .plain: "普通纸"
        case .recycled: "再生纸"
        case .heavy: "厚纸"
        }
    }
}

enum CopyBindingEdge: String, CaseIterable {
    case long = "two-sided-long-edge", short = "two-sided-short-edge"

    var label: String { self == .long ? "长边翻转" : "短边翻转" }
}

struct CopyOptions {
    var kind = CopyKind.standard
    var imageMode = CopyImageMode.text
    var copies = 1
    var binding = CopyBindingEdge.long
    var perSheet = 2
    var scale = 100
    var density = 0
    var stock = CopyStock.plain
    var original = JobPaper.sizes[0]
    var paper = JobPaper.sizes[0]
    var dpi = 300

    // A little space beyond an ID-1 card accommodates positioning against the platen guides.
    private static let cardWindow = CGSize(width: 92, height: 60)

    static let originals = JobPaper.sizes.filter {
        guard let size = $0.dimensionsMM else { return false }
        return size.width <= 210 && size.height <= 297
    }

    var capacity: Int {
        switch kind {
        case .standard: 1
        case .duplex, .idCard: 2
        case .nUp: perSheet
        }
    }

    var originalMM: CGSize? {
        kind == .idCard ? Self.cardWindow : original.dimensionsMM
    }

    func scanRegion() -> ScanRegion? {
        guard let size = originalMM else { return nil }
        let width = min(platenWidth, Int((size.width * 300 / 25.4).rounded()))
        let height = min(platenHeight, Int((size.height * 300 / 25.4).rounded()))
        let text = imageMode == .text
        return ScanRegion(dpi: dpi, mode: text ? .blackAndWhite : .grayscale,
                          format: text ? .png : .jpeg, width: width, height: height,
                          threshold: UInt8(clamping: 128 + density * 15))
    }

    var canUsePaper: Bool {
        kind != .duplex || (paper.automaticDuplex && stock != .heavy)
    }
}

enum CopyError: LocalizedError {
    case queue, paper, scan, image, layout, print(String)

    var errorDescription: String? {
        switch self {
        case .queue: "找不到 Lenovo M1520D 打印队列。请检查驱动安装。"
        case .paper: "自动双面只支持 A4 或 Letter 的普通纸和再生纸。"
        case .scan: "无法扫描原稿。请检查 USB 连接、打印机状态，并关闭正在使用扫描仪的其他窗口。"
        case .image: "无法读取已扫描的图像。"
        case .layout: "无法生成复印版面。"
        case .print(let message): message
        }
    }
}

enum CopyPDF {
    static func fit(original: CGSize, cell: CGSize, perSheet: Int) -> (scale: CGFloat, rotate: Bool) {
        let straight = min(cell.width / original.width, cell.height / original.height)
        let rotated = min(cell.width / original.height, cell.height / original.width)
        return perSheet == 2 && rotated > straight ? (rotated, true) : (straight, false)
    }

    static func write(pages: [ScanPage], options: CopyOptions, to url: URL) throws {
        guard !pages.isEmpty, pages.count <= options.capacity,
              let original = options.originalMM, let dimensions = options.paper.dimensionsMM,
              options.canUsePaper,
              options.kind != .duplex || pages.count == 2,
              options.kind != .idCard || pages.count == 2 else { throw CopyError.layout }

        let pointsPerMillimeter = 72.0 / 25.4
        var sheet = CGRect(x: 0, y: 0, width: dimensions.width * pointsPerMillimeter,
                           height: dimensions.height * pointsPerMillimeter)
        let margin = 6 * pointsPerMillimeter
        let imageableArea = sheet.insetBy(dx: margin, dy: margin)
        guard let context = CGContext(url as CFURL, mediaBox: &sheet, nil) else { throw CopyError.layout }

        let grid: (columns: Int, rows: Int)
        switch options.kind {
        case .standard, .duplex: grid = (1, 1)
        case .idCard: grid = (1, 2)
        case .nUp:
            switch options.perSheet {
            case 2: grid = (1, 2)
            case 4: grid = (2, 2)
            case 9: grid = (3, 3)
            default: throw CopyError.layout
            }
        }

        let count = grid.columns * grid.rows
        let gap = 3 * pointsPerMillimeter
        let cellWidth = (imageableArea.width - CGFloat(grid.columns - 1) * gap) / CGFloat(grid.columns)
        let cellHeight = (imageableArea.height - CGFloat(grid.rows - 1) * gap) / CGFloat(grid.rows)
        let originalWidth = original.width * pointsPerMillimeter
        let originalHeight = original.height * pointsPerMillimeter
        let layout = fit(original: CGSize(width: originalWidth, height: originalHeight),
                         cell: CGSize(width: cellWidth, height: cellHeight), perSheet: count)
        let factor = options.kind == .nUp ? layout.scale :
            options.kind == .idCard ? 1 : CGFloat(options.scale) / 100

        for first in stride(from: 0, to: pages.count, by: count) {
            context.beginPDFPage(nil)
            defer { context.endPDFPage() }
            for (index, page) in pages[first..<min(first + count, pages.count)].enumerated() {
                try autoreleasepool {
                    guard let source = CGImageSourceCreateWithURL(page.imageURL as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CopyError.image }
                    let row = index / grid.columns, column = index % grid.columns
                    let cell = CGRect(x: imageableArea.minX + CGFloat(column) * (cellWidth + gap),
                                      y: imageableArea.maxY - cellHeight - CGFloat(row) * (cellHeight + gap),
                                      width: cellWidth, height: cellHeight)
                    let width = originalWidth * factor, height = originalHeight * factor
                    let target = CGRect(x: cell.midX - width / 2, y: cell.midY - height / 2,
                                        width: width, height: height)
                    context.saveGState()
                    context.clip(to: cell)
                    context.interpolationQuality = options.imageMode == .text ? .none : .high
                    if options.kind == .nUp && layout.rotate {
                        // Turning the printed sheet counterclockwise puts page one on the left.
                        context.translateBy(x: cell.midX, y: cell.midY)
                        context.rotate(by: -.pi / 2)
                        context.draw(image, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
                    } else {
                        context.draw(image, in: target)
                    }
                    context.restoreGState()
                }
            }
        }
        context.closePDF()
        guard CGPDFDocument(url as CFURL)?.numberOfPages == (pages.count + count - 1) / count else {
            throw CopyError.layout
        }
    }
}

@MainActor
final class CopyJobModel: ObservableObject {
    @Published var options = CopyOptions()
    @Published private(set) var pages: [ScanPage] = []
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var hasError = false
    @Published private(set) var sheetPreview: CGImage?

    private let binary: URL
    private var workspace: TemporaryWorkspace?
    @Published private(set) var isScanning = false
    private var activeScan: Task<ScanPage, Error>?
    private var discardWhenFinished = false

    init(binary: URL) { self.binary = binary }

    var canScan: Bool { !busy && pages.count < options.capacity && options.canUsePaper }
    var canPrint: Bool {
        guard !busy, !pages.isEmpty else { return false }
        return options.kind != .duplex && options.kind != .idCard || pages.count == 2
    }

    func scanNext() async {
        guard canScan else { return }
        busy = true
        hasError = false
        let settings = options
        defer { finishAction() }
        do {
            if pages.isEmpty, (try? await NativePrintQueue.isConfigured()) != true {
                throw CopyError.queue
            }
            guard !discardWhenFinished else { return }
            guard let region = settings.scanRegion() else { throw CopyError.scan }
            let workspace = try self.workspace ?? TemporaryWorkspace(prefix: "M1520D-copy")
            self.workspace = workspace
            let binary = binary
            status = "正在扫描第 \(pages.count + 1) 面…"
            let scan = Task.detached(priority: .userInitiated) {
                try ScanPage(region: region, binary: binary, directory: workspace.directory)
            }
            activeScan = scan
            isScanning = true
            defer { activeScan = nil; isScanning = false }
            let page = try await scan.value
            guard !scan.isCancelled else {
                try? FileManager.default.removeItem(at: page.imageURL)
                throw CancellationError()
            }
            activeScan = nil
            isScanning = false
            guard !discardWhenFinished else { return }
            pages.append(page)
            if settings.kind == .standard {
                try await submit(settings)
            } else if settings.kind == .idCard && pages.count == 2 {
                let url = try await compose(settings)
                guard !discardWhenFinished else { return }
                let thumbnail = await Task.detached(priority: .userInitiated) {
                    PDFPreviewImage.render(url: url, index: 0, size: CGSize(width: 254, height: 340), box: .mediaBox)
                }.value
                if !discardWhenFinished { sheetPreview = thumbnail }
                status = ""
            } else {
                status = ""
            }
        } catch is CancellationError {
            status = "已取消扫描"
        } catch {
            if (error as NSError).domain == "M1520D USB capture" {
                fail(CopyError.scan.localizedDescription)
            } else {
                fail(error.localizedDescription)
            }
        }
    }

    func printCaptured() async {
        guard canPrint else { return }
        busy = true
        hasError = false
        defer { finishAction() }
        do { try await submit(options) }
        catch { fail(error.localizedDescription) }
    }

    func clear() {
        pages = []
        workspace = nil
        sheetPreview = nil
        status = ""
        hasError = false
    }

    func cancelScan() {
        guard isScanning else { return }
        isScanning = false
        status = "正在结束扫描…"
        activeScan?.cancel()
    }

    func windowClosed() {
        if busy {
            discardWhenFinished = true
            activeScan?.cancel()
        } else {
            clear()
        }
    }

    private func compose(_ settings: CopyOptions) async throws -> URL {
        guard let workspace else { throw CopyError.layout }
        status = "正在准备复印件…"
        let url = workspace.directory.appendingPathComponent("M1520D 复印.pdf")
        let captured = pages
        try await Task.detached(priority: .userInitiated) {
            try CopyPDF.write(pages: captured, options: settings, to: url)
        }.value
        return url
    }

    private func submit(_ settings: CopyOptions) async throws {
        let url = try await compose(settings)
        guard !discardWhenFinished else { return }

        status = "正在提交复印件…"
        let job = PrintJobModel()
        job.select(url)
        guard job.file != nil else { throw CopyError.print(job.message) }
        job.paper = settings.paper
        job.stock = settings.stock.rawValue
        job.copies = settings.copies
        job.sides = settings.kind == .duplex ? settings.binding.rawValue : "one-sided"
        job.rotate = .off
        job.skipBlank = .off
        job.overrideTone = true
        if settings.imageMode == .photo {
            job.tone.darkness = settings.density * 18
        }
        await job.submit(shouldCancel: { self.discardWhenFinished })
        guard !discardWhenFinished else { return }
        guard job.file == nil else { throw CopyError.print(job.message) }
        clear()
        status = "复印件已提交到打印队列。"
    }

    private func finishAction() {
        busy = false
        if discardWhenFinished {
            clear()
            discardWhenFinished = false
        }
    }

    private func fail(_ message: String) {
        hasError = true
        status = message
    }
}
