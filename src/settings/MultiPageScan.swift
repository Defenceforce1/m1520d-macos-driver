import AppKit
import Darwin
import ImageIO

struct ScanPage: Identifiable {
    let id: UUID
    let imageURL: URL
    let thumbnail: CGImage
    let dpi: Int
    let mode: ScanMode

    init(region: ScanRegion, binary: URL, directory: URL) throws {
        let data = try capture(region: region, binary: binary)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 1024
              ] as CFDictionary) else { throw ScanDocumentError.image }
        let id = UUID()
        let suffix = region.format == .jpeg ? "jpg" : "png"
        let url = directory.appendingPathComponent(id.uuidString).appendingPathExtension(suffix)
        try data.write(to: url, options: .atomic)
        self.id = id
        imageURL = url
        self.thumbnail = thumbnail
        dpi = region.dpi
        mode = region.mode
    }
}

private enum ScanDocumentError: LocalizedError {
    case image
    case pdf

    var errorDescription: String? {
        switch self {
        case .image: return "无法读取扫描图像。"
        case .pdf: return "无法生成完整的 PDF。"
        }
    }
}

enum ScanPDF {
    static func write(_ pages: [ScanPage], to destination: URL) throws {
        guard !pages.isEmpty else { throw ScanDocumentError.pdf }
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".m1520d-\(UUID().uuidString).pdf")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(fd)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try render(pages, to: temporary)
        guard CGPDFDocument(temporary as CFURL)?.numberOfPages == pages.count else {
            throw ScanDocumentError.pdf
        }
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func render(_ pages: [ScanPage], to url: URL) throws {
        // Each page covers the A4 platen, regardless of the resolution selected.
        var paper = CGRect(x: 0, y: 0, width: 210 * 72 / 25.4, height: 297 * 72 / 25.4)
        guard let pdf = CGContext(url as CFURL, mediaBox: &paper, nil) else { throw ScanDocumentError.pdf }
        defer { pdf.closePDF() }
        for page in pages {
            try autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(page.imageURL as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    throw ScanDocumentError.image
                }
                pdf.beginPDFPage(nil)
                pdf.draw(image, in: paper)
                pdf.endPDFPage()
            }
        }
    }
}

private final class ScanWorkspace {
    let directory: URL
    private let terminationObserver: NSObjectProtocol

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("M1520D-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        self.directory = directory
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { _ in
            try? FileManager.default.removeItem(at: directory)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(terminationObserver)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
final class MultiPageScanModel: ObservableObject {
    @Published var dpi = 300
    @Published var mode = ScanMode.grayscale
    @Published var selection: UUID?
    @Published private(set) var pages: [ScanPage] = []
    @Published private(set) var busy = false
    @Published private(set) var feedback = ""
    @Published private(set) var hasError = false

    private let binary: URL
    private var workspace: ScanWorkspace?

    init(binary: URL) {
        self.binary = binary
    }

    var selectedIndex: Int? { pages.firstIndex { $0.id == selection } }

    func scan() async {
        let format: ScanImageFormat = mode == .blackAndWhite ? .png : .jpeg
        guard !busy, let region = ScanRegion(dpi: dpi, mode: mode, format: format) else { return }
        busy = true
        hasError = false
        feedback = "正在扫描第 \(pages.count + 1) 页…"
        defer { busy = false }
        do {
            let workspace = try self.workspace ?? ScanWorkspace()
            self.workspace = workspace
            let binary = binary
            let directory = workspace.directory
            let page = try await Task.detached(priority: .userInitiated) {
                try ScanPage(region: region, binary: binary, directory: directory)
            }.value
            pages.append(page)
            selection = page.id
            feedback = "可换一页继续扫描，或导出 PDF。"
        } catch {
            if (error as NSError).domain == "M1520D USB capture" {
                fail("扫描失败。请检查 USB 连接、设备面板，以及是否有其他扫描任务正在使用设备。")
            } else {
                fail("扫描失败。\(error.localizedDescription)")
            }
        }
    }

    func canMove(by offset: Int) -> Bool {
        guard let index = selectedIndex else { return false }
        return !busy && pages.indices.contains(index + offset)
    }

    func moveSelection(by offset: Int) {
        guard let index = selectedIndex, canMove(by: offset) else { return }
        pages.swapAt(index, index + offset)
        clearFeedback()
    }

    func deleteSelection() {
        guard !busy, let index = selectedIndex else { return }
        do {
            try FileManager.default.removeItem(at: pages[index].imageURL)
            pages.remove(at: index)
            selection = pages.isEmpty ? nil : pages[min(index, pages.count - 1)].id
            clearFeedback()
        } catch {
            fail("无法删除此页。\(error.localizedDescription)")
        }
    }

    func export(to destination: URL) async {
        guard !busy, !pages.isEmpty else { return }
        busy = true
        hasError = false
        feedback = "正在导出 PDF…"
        defer { busy = false }
        do {
            let orderedPages = pages
            try await Task.detached(priority: .userInitiated) {
                try ScanPDF.write(orderedPages, to: destination)
            }.value
            feedback = "已导出 \(orderedPages.count) 页 PDF。"
        } catch {
            fail("导出失败。\(error.localizedDescription)")
        }
    }

    private func clearFeedback() {
        feedback = ""
        hasError = false
    }

    private func fail(_ message: String) {
        feedback = message
        hasError = true
    }
}
