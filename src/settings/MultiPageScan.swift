import AppKit
import Darwin
import ImageIO

struct ScanPage: Identifiable {
    let id: UUID
    let imageURL: URL
    let thumbnail: CGImage
    let dpi: Int
    let mode: ScanMode
    var crop: CGRect?

    init(region: ScanRegion, binary: URL, directory: URL) throws {
        try Task.checkCancellation()
        let data = try capture(region: region, binary: binary, shouldCancel: { Task.isCancelled })
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 1024
              ] as CFDictionary) else { throw ScanDocumentError.image }
        let id = UUID()
        let suffix = region.format == .jpeg ? "jpg" : "png"
        let url = directory.appendingPathComponent(id.uuidString).appendingPathExtension(suffix)
        try Task.checkCancellation()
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
    case unsupportedDestination
    case replacePermissions
    case destinationChanged

    var errorDescription: String? {
        switch self {
        case .image: return "无法读取扫描图像。"
        case .unsupportedDestination: return "此位置无法安全新建 PDF。请先保存到 Mac，再用访达复制到目标位置。"
        case .pdf: return "无法生成完整的 PDF。"
        case .replacePermissions: return "无法保留原文件的权限。请另存为新文件。"
        case .destinationChanged: return "保存期间目标文件已更改。请重新选择保存位置。"
        }
    }
}

enum ScanPDF {
    static func write(_ pages: [ScanPage], to destination: URL) throws {
        guard !pages.isEmpty, destination.isFileURL else { throw ScanDocumentError.pdf }
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        let original = try revision(of: destination)
        // A private directory on the destination volume keeps the replacement
        // atomic without exposing the new document while its ACL is prepared.
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".m1520d-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(staging.path, 0o700) == 0 else { throw fileError() }
        defer { try? FileManager.default.removeItem(at: staging) }
        try removeInheritedAccess(to: staging)

        let temporary = staging.appendingPathComponent("document.pdf")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw fileError() }
        close(fd)
        try render(pages, to: temporary)
        guard CGPDFDocument(temporary as CFURL)?.numberOfPages == pages.count else {
            throw ScanDocumentError.pdf
        }
        try commit(temporary, to: destination, replacing: original)
    }

    private static func removeInheritedAccess(to directory: URL) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw fileError() }
        defer { close(fd) }
        guard let empty = acl_init(0) else { throw fileError() }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        if acl_set_fd_np(fd, empty, ACL_TYPE_EXTENDED) != 0 && errno != ENOTSUP {
            throw fileError()
        }
        guard fchmod(fd, 0o700) == 0 else { throw fileError() }
    }

    private static func revision(of destination: URL) throws -> stat? {
        var info = stat()
        if lstat(destination.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7000 == 0 else {
                throw ScanDocumentError.replacePermissions
            }
            return info
        }
        guard errno == ENOENT else { throw fileError() }
        return nil
    }

    private static func commit(_ temporary: URL, to destination: URL, replacing original: stat?) throws {
        guard let original else {
            guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                // link creates the destination atomically and fails if it exists.
                // The staging directory and document are on the same volume.
                if errno == ENOTSUP || errno == ENOSYS {
                    if link(temporary.path, destination.path) == 0 { return }
                    if errno == ENOTSUP || errno == EPERM || errno == ENOSYS { throw ScanDocumentError.unsupportedDestination }
                }
                if errno == EEXIST { throw ScanDocumentError.destinationChanged }
                throw fileError()
            }
            return
        }

        let existing = open(destination.path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard existing >= 0 else { throw fileError() }
        defer { close(existing) }
        var opened = stat()
        guard fstat(existing, &opened) == 0, sameRevision(original, opened) else {
            throw ScanDocumentError.destinationChanged
        }

        let replacement = open(temporary.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard replacement >= 0 else { throw fileError() }
        defer { close(replacement) }
        var saved = stat()
        guard fstat(replacement, &saved) == 0 else { throw fileError() }
        if saved.st_uid != original.st_uid || saved.st_gid != original.st_gid {
            guard fchown(replacement, original.st_uid, original.st_gid) == 0 else {
                throw ScanDocumentError.replacePermissions
            }
        }
        guard fchmod(replacement, original.st_mode & 0o777) == 0 else {
            throw ScanDocumentError.replacePermissions
        }
        if let acl = acl_get_fd_np(existing, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            guard acl_set_fd_np(replacement, acl, ACL_TYPE_EXTENDED) == 0 else {
                throw ScanDocumentError.replacePermissions
            }
        } else if errno != ENOENT && errno != ENOTSUP {
            throw ScanDocumentError.replacePermissions
        }
        guard fstat(replacement, &saved) == 0, saved.st_uid == original.st_uid,
              saved.st_gid == original.st_gid, saved.st_mode & 0o777 == original.st_mode & 0o777 else {
            throw ScanDocumentError.replacePermissions
        }

        var current = stat()
        guard lstat(destination.path, &current) == 0, sameRevision(original, current) else {
            throw ScanDocumentError.destinationChanged
        }
        guard rename(temporary.path, destination.path) == 0 else { throw fileError() }
    }

    private static func sameRevision(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino &&
            a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func render(_ pages: [ScanPage], to url: URL) throws {
        var paper = CGRect(x: 0, y: 0, width: 210 * 72 / 25.4, height: 297 * 72 / 25.4)
        guard let pdf = CGContext(url as CFURL, mediaBox: &paper, nil) else { throw ScanDocumentError.pdf }
        defer { pdf.closePDF() }
        for page in pages {
            try autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(page.imageURL as CFURL, nil),
                      let original = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    throw ScanDocumentError.image
                }
                var image = original
                var box = paper
                if let crop = page.crop {
                    let width = CGFloat(original.width), height = CGFloat(original.height)
                    let pixels = CGRect(x: crop.minX * width, y: crop.minY * height,
                                        width: crop.width * width, height: crop.height * height).integral
                    guard let cropped = original.cropping(to: pixels) else { throw ScanDocumentError.image }
                    image = cropped
                    box.size = CGSize(width: paper.width * CGFloat(image.width) / width,
                                      height: paper.height * CGFloat(image.height) / height)
                }
                let mediaBox = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                pdf.beginPDFPage([kCGPDFContextMediaBox as String: mediaBox] as CFDictionary)
                pdf.draw(image, in: box)
                pdf.endPDFPage()
            }
        }
    }
}

final class TemporaryWorkspace {
    let directory: URL
    private let terminationObserver: NSObjectProtocol

    init(prefix: String = "M1520D") throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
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
    @Published var threshold = 128
    @Published var selection: UUID?
    @Published var cropping = false
    @Published var cropDraft: CGRect?
    @Published private(set) var pages: [ScanPage] = []
    @Published private(set) var busy = false
    @Published private(set) var isScanning = false
    @Published private(set) var isCanceling = false
    @Published private(set) var feedback = ""
    @Published private(set) var hasError = false

    // A successful export covers the exact page order and committed crops.
    private struct Revision: Equatable {
        let id: UUID
        let crop: CGRect?
    }
    private var exported: [Revision] = []
    private var revision: [Revision] { pages.map { Revision(id: $0.id, crop: $0.crop) } }
    var hasUnexportedPages: Bool { !pages.isEmpty && revision != exported }

    private let binary: URL
    private var workspace: TemporaryWorkspace?
    private var currentScan: Task<ScanPage, Error>?

    init(binary: URL) {
        self.binary = binary
    }

    var selectedIndex: Int? { pages.firstIndex { $0.id == selection } }

    func scan() async {
        let format: ScanImageFormat = mode == .blackAndWhite ? .png : .jpeg
        guard !busy, let region = ScanRegion(dpi: dpi, mode: mode, format: format,
                                            threshold: UInt8(clamping: threshold),
                                            whitePaperCorrection: ScanPreferences.whitePaperCorrection()) else { return }
        busy = true
        hasError = false
        feedback = "正在扫描第 \(pages.count + 1) 页…"
        defer {
            currentScan = nil
            isScanning = false
            isCanceling = false
            busy = false
        }
        do {
            let workspace = try self.workspace ?? TemporaryWorkspace()
            self.workspace = workspace
            let binary = binary
            let directory = workspace.directory
            let worker = Task.detached(priority: .userInitiated) {
                try ScanPage(region: region, binary: binary, directory: directory)
            }
            currentScan = worker
            isScanning = true
            let page = try await worker.value
            if worker.isCancelled {
                try FileManager.default.removeItem(at: page.imageURL)
                throw CancellationError()
            }
            pages.append(page)
            selection = page.id
            feedback = ""
        } catch is CancellationError {
            feedback = "已取消，本次未保存。扫描器可能仍在收尾，重扫会先检查设备状态。"
        } catch {
            if (error as NSError).domain == "M1520D USB capture" {
                fail("扫描失败。请检查 USB 连接、设备面板，以及是否有其他扫描任务正在使用设备。")
            } else {
                fail("扫描失败。\(error.localizedDescription)")
            }
        }
    }

    func cancelScan() {
        guard let currentScan, !isCanceling else { return }
        isCanceling = true
        feedback = "正在取消扫描…"
        currentScan.cancel()
    }

    func finishCrop() {
        guard !busy, let index = selectedIndex, let draft = cropDraft else { return }
        if draft.width >= 0.01 && draft.height >= 0.01 {
            pages[index].crop = draft
            cropping = false
        }
        cropDraft = nil
    }

    func clearCrop() {
        guard !busy, let index = selectedIndex else { return }
        pages[index].crop = nil
        cropDraft = nil
        cropping = false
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
            exported = revision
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
