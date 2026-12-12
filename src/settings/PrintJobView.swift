import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PrintWorkflowDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var presentation = 0
    private var presented = 0
    private var finishedLaunching = false
    private var closeInitialSettings = false
    let jobModel = PrintJobModel()
    private static let capture = Bundle.main.bundleURL.appendingPathComponent(
        "Contents/PlugIns/M1520D-Scanner.app/Contents/MacOS/m1520d-capture")
    let scanModel = MultiPageScanModel(binary: PrintWorkflowDelegate.capture)
    let copyModel = CopyJobModel(binary: PrintWorkflowDelegate.capture)
    var reopenScan: (() -> Void)?
    private var quitting = false

    private var awaitingCapture: Bool {
        scanModel.busy || copyModel.busy || CaptureShutdown.draining
    }

    private func confirmDiscard() -> Bool {
        guard scanModel.hasUnexportedPages else { return true }
        let alert = NSAlert()
        alert.messageText = "扫描文稿尚未导出"
        alert.informativeText = "退出将丢弃当前文稿的未保存更改，共 \(scanModel.pages.count) 页。"
        alert.addButton(withTitle: "返回扫描")
        alert.addButton(withTitle: "丢弃并退出")
        alert.buttons.last?.hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn { return true }
        reopenScan?()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting { return .terminateLater }
        guard awaitingCapture else { return confirmDiscard() ? .terminateNow : .terminateCancel }
        quitting = true
        scanModel.cancelScan()
        if copyModel.busy { copyModel.windowClosed() }
        // Keep the parent and its USB drain lock alive without blocking AppKit.
        // An export already in progress may still succeed or fail.
        Task { @MainActor in
            while self.awaitingCapture { try? await Task.sleep(nanoseconds: 100_000_000) }
            let allow = self.confirmDiscard()
            self.quitting = false
            sender.reply(toApplicationShouldTerminate: allow)
        }
        return .terminateLater
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        if !finishedLaunching { closeInitialSettings = true }
        jobModel.acceptIncoming(urls)
        presentation += 1
    }

    func takePresentation(_ request: Int) -> Bool {
        guard request == presentation, request > presented else { return false }
        presented = request
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) { finishedLaunching = true }

    func takeInitialSettingsDismissal() -> Bool {
        guard closeInitialSettings else { return false }
        closeInitialSettings = false
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
struct OpenPrintWorkflow: ViewModifier {
    @ObservedObject var workflow: PrintWorkflowDelegate
    var closesInitialSettings = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    func body(content: Content) -> some View {
        let request = workflow.presentation
        content
            .task(id: request) {
                if workflow.takePresentation(request) { openWindow(id: "print-job") }
            }
            .onAppear {
                let open = openWindow
                workflow.reopenScan = { open(id: "multipage-scan") }
                if closesInitialSettings && workflow.takeInitialSettingsDismissal() {
                    dismissWindow(id: "print-settings")
                }
            }
    }
}

enum JobOverride: Int, CaseIterable {
    case useSaved = -1, off, on

    var label: String {
        switch self {
        case .useSaved: "使用保存的设置"
        case .off: "关闭"
        case .on: "开启"
        }
    }
}

struct JobPaper: Hashable {
    let title: String
    let size: String
    let automaticDuplex: Bool

    static let sizes = [
        JobPaper(title: "A4", size: "A4", automaticDuplex: true),
        JobPaper(title: "Letter", size: "Letter", automaticDuplex: true),
        JobPaper(title: "A5", size: "A5", automaticDuplex: false),
        JobPaper(title: "A6", size: "A6", automaticDuplex: false),
        JobPaper(title: "JIS B5", size: "B5", automaticDuplex: false),
        JobPaper(title: "JIS B6", size: "B6", automaticDuplex: false),
        JobPaper(title: "Executive", size: "Executive", automaticDuplex: false),
        JobPaper(title: "16K", size: "185x260mm", automaticDuplex: false),
    ]
    private static let millimeters = [
        CGSize(width: 210, height: 297), CGSize(width: 215.9, height: 279.4),
        CGSize(width: 148, height: 210), CGSize(width: 105, height: 148),
        CGSize(width: 182, height: 257), CGSize(width: 128, height: 182),
        CGSize(width: 184.15, height: 266.7), CGSize(width: 185, height: 260),
    ]

    var dimensionsMM: CGSize? {
        Self.sizes.firstIndex(of: self).map { Self.millimeters[$0] }
    }

    func ippMediaOption(stock: String) -> String? {
        let paperType: String
        switch stock {
        case "Stationery": paperType = "stationery"
        case "StationeryRecycled": paperType = "stationery-recycled"
        case "StationeryHeavyweight": paperType = "stationery-heavyweight"
        case "Labels": paperType = "labels"
        default: return nil
        }
        let dimensions: CGSize
        if let standard = dimensionsMM {
            dimensions = standard
        } else {
            guard size.hasPrefix("Custom."), size.hasSuffix("mm") else { return nil }
            let parts = size.dropFirst("Custom.".count).dropLast(2).split(separator: "x")
            guard parts.count == 2, let width = Double(parts[0]), let height = Double(parts[1]),
                  (100...215.9).contains(width), (127...297).contains(height) else { return nil }
            dimensions = CGSize(width: width, height: height)
        }
        let width = Int((dimensions.width * 100).rounded())
        let height = Int((dimensions.height * 100).rounded())
        return "media-col={media-size={x-dimension=\(width) y-dimension=\(height)} media-type=\(paperType)}"
    }

    static func forDocument(_ document: PDFDocument) -> JobPaper {
        guard let bounds = document.page(at: 0)?.bounds(for: .mediaBox) else { return sizes[0] }
        let dimensions = [bounds.width, bounds.height].sorted().map { $0 * 25.4 / 72 }
        if let index = millimeters.firstIndex(where: {
            abs($0.width - dimensions[0]) < 0.6 && abs($0.height - dimensions[1]) < 0.6
        }) {
            return sizes[index]
        }
        let width = dimensions[0], height = dimensions[1]
        if (100...215.9).contains(width) && (127...297).contains(height) {
            let size = String(format: "%.2fx%.2f", locale: Locale(identifier: "en_US_POSIX"), width, height)
            return JobPaper(title: size.replacingOccurrences(of: "x", with: " × ") + " mm",
                            size: "Custom." + size + "mm", automaticDuplex: false)
        }
        return sizes[0]
    }
}

enum NativePrintQueue {
    #if AIRPRINT_QA
    static let name = "M1520D_AirPrint_Candidate"
    static let title = "M1520D AirPrint Candidate"
    #else
    static let name = "Lenovo_M1520D_Native"
    static let title = "Lenovo M1520D"
    #endif

    static func isConfigured() async throws -> Bool {
        let route = try await runSettingsCommand(URL(fileURLWithPath: "/usr/bin/lpstat"), arguments: ["-v", name])
        // lpstat may localize the prefix even when invoked from a system app.
        guard let scheme = route.range(of: "://") else { return false }
        let prefix = route[..<scheme.lowerBound].split { $0.isWhitespace || $0 == ":" || $0 == "：" }.last
        let address = route[scheme.upperBound...]
        guard let prefix, prefix == "dnssd" || prefix == "ipp",
              let helper = Bundle.main.url(forResource: "setup", withExtension: "sh"),
              try await runSettingsCommand(URL(fileURLWithPath: "/bin/sh"),
                  arguments: [helper.path, "bound-uri"]) == String(prefix) + "://" + address else { return false }
        return true
    }
}

@MainActor
final class PrintJobModel: ObservableObject {
    @Published private(set) var file: URL?
    @Published private(set) var previewDocument: PDFDocument?
    @Published var paper = JobPaper.sizes[0]
    @Published private(set) var documentPaper = JobPaper.sizes[0]
    @Published var stock = "Stationery"
    @Published var quality = 4
    @Published var copies = 1
    @Published private var selectedSides = "two-sided-long-edge"
    var sides: String {
        get { canDuplex ? selectedSides : "one-sided" }
        set { selectedSides = newValue }
    }
    @Published var toner = JobOverride.useSaved
    @Published var rotate = JobOverride.useSaved
    @Published var skipBlank = JobOverride.useSaved
    @Published var overrideTone = false
    @Published var tone = ToneSettings()
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var pendingCount = 0
    private var workspace: TemporaryWorkspace?
    private var incoming: [(URL, TemporaryWorkspace)] = []

    var papers: [JobPaper] {
        JobPaper.sizes.contains(documentPaper) ? JobPaper.sizes : [documentPaper] + JobPaper.sizes
    }

    var canDuplex: Bool {
        paper.automaticDuplex && (stock == "Stationery" || stock == "StationeryRecycled")
    }

    func choosePDF() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.pdf]
        if picker.runModal() == .OK, let url = picker.url { select(url) }
    }

    func acceptIncoming(_ urls: [URL]) {
        for url in urls where url.isFileURL {
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let document = PDFDocument(url: url), !document.isLocked, document.pageCount > 0 else {
                    message = "无法打开传入的 PDF。请检查文件是否完整、是否需要密码。"
                    continue
                }
                let temporary = try TemporaryWorkspace(prefix: "M1520D-print")
                let name = url.lastPathComponent
                let saved = temporary.directory.appendingPathComponent(name)
                try FileManager.default.copyItem(at: url.resolvingSymlinksInPath(), to: saved)
                incoming.append((saved, temporary))
            } catch {
                message = "无法保留打印窗口传来的 PDF。\(error.localizedDescription)"
            }
        }
        pendingCount = incoming.count
        if file == nil { openNext() }
    }

    func openNext() {
        guard !busy, !incoming.isEmpty else { return }
        let (url, temporary) = incoming.removeFirst()
        pendingCount = incoming.count
        select(url, temporary: temporary)
    }

    func select(_ url: URL) { select(url, temporary: nil) }

    private func select(_ url: URL, temporary: TemporaryWorkspace?) {
        guard !busy else { return }
        guard let document = PDFDocument(url: url), !document.isLocked, document.pageCount > 0 else {
            message = "无法打开此 PDF。请检查文件是否完整、是否需要密码。"
            return
        }
        clearDocument()
        file = url
        workspace = temporary
        previewDocument = document
        documentPaper = JobPaper.forDocument(document)
        paper = documentPaper
        stock = "Stationery"
        quality = 4
        copies = 1
        selectedSides = "two-sided-long-edge"
        toner = .useSaved
        rotate = .useSaved
        skipBlank = .useSaved
        overrideTone = false
        tone = ToneSettings()
        message = ""
    }

    func submit(shouldCancel: () -> Bool = { false }) async {
        guard let file, !busy else { return }
        guard canDuplex || sides == "one-sided" else {
            message = "当前纸张不支持自动双面。请改用 A4 或 Letter 普通纸、再生纸，或选择单面。"
            return
        }
        guard let document = PDFDocument(url: file), !document.isLocked else {
            message = "无法读取要打印的 PDF。"
            return
        }
        guard document.allowsPrinting else {
            message = "此 PDF 不允许打印。"
            return
        }
        // On macOS, PDFKit and Core Graphics may both report unrestricted DPI
        // for an encrypted PDF whose permission flags allow only basic printing.
        guard !document.isEncrypted || document.permissionsStatus == .owner else {
            message = "此 PDF 受权限保护。请从阅读器使用 macOS 系统打印窗口。"
            return
        }
        busy = true
        defer {
            busy = false
            if self.file == nil && pendingCount > 0 {
                let completion = message
                openNext()
                message = [completion, message].filter { !$0.isEmpty }.joined(separator: " ")
            }
        }
        let values = [toner.rawValue, rotate.rawValue, skipBlank.rawValue, overrideTone ? 1 : 0,
                      tone.darkness, tone.low, tone.middle, tone.high]
        let suffix = " [M1520D/1:" + values.map(String.init).joined(separator: ",") + "]"
        let safeName = file.deletingPathExtension().lastPathComponent
            .components(separatedBy: .controlCharacters).joined(separator: " ")
        var title = ""
        for character in safeName {
            if title.utf8.count + String(character).utf8.count > 180 { break }
            title.append(character)
        }
        do {
            guard try await NativePrintQueue.isConfigured() else {
                message = "找不到本机 M1520D 打印队列。请检查驱动安装。"
                return
            }
            guard let media = paper.ippMediaOption(stock: stock) else {
                message = "当前纸张设置无法通过隔空打印提交。"
                return
            }
            let paperArguments = ["-o", media]
            let effectiveSides = sides
            var submittedFile = file
            var removed = 0
            var rewriteWarning = ""
            var printWorkspace: TemporaryWorkspace?
            defer { withExtendedLifetime(printWorkspace) {} }
            if effectiveSides == "one-sided", await skipBlankBeforeSubmitting() {
                do {
                    let temporary = try TemporaryWorkspace(prefix: "M1520D-print")
                    let filtered = temporary.directory.appendingPathComponent("document.pdf")
                    let result = try await Task.detached(priority: .userInitiated) {
                        try BlankPDFPages.removeConfirmedBlanks(from: file, to: filtered)
                    }.value
                    switch result {
                    case .unchanged: break
                    case .removed(let pages):
                        submittedFile = filtered
                        removed = pages
                        printWorkspace = temporary
                    case .allBlank:
                        message = "已跳过全部空白页。"
                        clearDocument()
                        return
                    }
                } catch {
                    rewriteWarning = "无法重写空白页，已提交原 PDF。 "
                }
            }
            guard !shouldCancel() else { return }
            let reply = try await runSettingsCommand(URL(fileURLWithPath: "/usr/bin/lp"), arguments: [
                "-d", NativePrintQueue.name, "-t", title + suffix, "-n", String(copies),
                "-o", "print-quality=\(quality)", "-o", "sides=\(effectiveSides)",
            ] + paperArguments + [submittedFile.path])
            let skipped = removed > 0 ? "已跳过 \(removed) 页空白。 " : ""
            message = rewriteWarning + skipped + "已提交到打印队列。\(reply)"
            clearDocument()
        } catch {
            message = "无法提交打印。\(error.localizedDescription)"
        }
    }

    private func clearDocument() {
        previewDocument = nil
        file = nil
        workspace = nil
    }

    private func skipBlankBeforeSubmitting() async -> Bool {
        switch skipBlank {
        case .on: return true
        case .off: return false
        case .useSaved:
            guard let script = Bundle.main.url(forResource: "setup", withExtension: "sh") else { return false }
            return (try? await SettingsStore(script: script).pages().skipBlank) ?? false
        }
    }
}

@MainActor
struct PrintJobView: View {
    @ObservedObject var model: PrintJobModel
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                documentPreview
                    .frame(minWidth: 280, idealWidth: 390, maxWidth: .infinity)
                    .background(Color(nsColor: .underPageBackgroundColor))
                printOptions.frame(minWidth: 410, idealWidth: 466, maxWidth: .infinity)
            }
            Divider()
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Spacer()
                Button("关闭") { dismissWindow(id: "print-job") }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.busy)
                Button("打印") { Task { await model.submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.file == nil || model.busy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .frame(minWidth: 710, minHeight: 490)
    }

    @ViewBuilder private var documentPreview: some View {
        if let document = model.previewDocument, let file = model.file {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(file.lastPathComponent)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(file.lastPathComponent)
                        Text("\(document.pageCount) 页")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.pendingCount > 0 {
                        Button("下一份（\(model.pendingCount)）") { model.openNext() }
                            .disabled(model.busy)
                    }
                    Button("更换 PDF…") { model.choosePDF() }
                        .disabled(model.busy)
                }
                .padding(14)
                .background(.bar)

                Divider()
                PrintPDFPreview(url: file, pageCount: document.pageCount)
                    .id(ObjectIdentifier(document))
            }
        } else {
            ContentUnavailableView {
                Label("选择要打印的文稿", systemImage: "doc")
            } actions: {
                Button("选择 PDF…") { model.choosePDF() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var printOptions: some View {
        Form {
            Section("打印选项") {
                LabeledContent("打印机", value: NativePrintQueue.title)
                CopiesStepper(copies: $model.copies)
                Picker("纸张大小", selection: $model.paper) {
                    ForEach(model.papers, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("双面", selection: $model.sides) {
                    Text("单面").tag("one-sided")
                    Text("沿长边翻转").tag("two-sided-long-edge")
                    Text("沿短边翻转").tag("two-sided-short-edge")
                }
                .disabled(!model.canDuplex)
                .help("自动双面适用于 A4 或 Letter 的普通纸和再生纸。")
                Picker("打印质量", selection: $model.quality) {
                    Text("草稿").tag(3)
                    Text("普通").tag(4)
                    Text("高").tag(5)
                }
            }
            Section("更多设置") {
                DisclosureGroup("介质与省粉") {
                    Picker("纸张类型", selection: $model.stock) {
                        Text("普通纸").tag("Stationery")
                        Text("再生纸").tag("StationeryRecycled")
                        Text("厚纸").tag("StationeryHeavyweight")
                        Text("标签纸").tag("Labels")
                    }
                    overridePicker("省粉", selection: $model.toner)
                }
                DisclosureGroup("布局与纸张处理") {
                    overridePicker("旋转图像 180°", selection: $model.rotate)
                    overridePicker("单面跳过空白页", selection: $model.skipBlank)
                }
                DisclosureGroup("亮度与灰阶") {
                    Toggle("调整本次色调", isOn: $model.overrideTone)
                    if model.overrideTone {
                        Stepper("亮度 \(-model.tone.darkness)", value: Binding(
                            get: { -model.tone.darkness }, set: { model.tone.darkness = -$0 }), in: -100...100, step: 5)
                        Stepper("浅灰浓度 \(model.tone.low)", value: $model.tone.low, in: -3...3)
                        Stepper("中间调浓度 \(model.tone.middle)", value: $model.tone.middle, in: -3...3)
                        Stepper("深灰浓度 \(model.tone.high)", value: $model.tone.high, in: -3...3)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disclosureGroupStyle(SettingsDisclosureStyle())
        .disabled(model.busy)
    }

    private func overridePicker(_ label: String, selection: Binding<JobOverride>) -> some View {
        Picker(label, selection: selection) {
            ForEach(JobOverride.allCases, id: \.self) { Text($0.label).tag($0) }
        }
    }
}

struct CopiesStepper: View {
    @Binding var copies: Int

    var body: some View {
        LabeledContent("份数") {
            HStack(spacing: 8) {
                Text(copies.formatted()).monospacedDigit().accessibilityHidden(true)
                Stepper("份数", value: $copies, in: 1...99)
                    .labelsHidden()
                    .accessibilityValue(copies.formatted())
            }
            .fixedSize()
        }
    }
}

private struct PrintPDFPreview: View {
    let url: URL
    let pageCount: Int
    @StateObject private var page = Page()

    private final class Page: ObservableObject {
        @Published var index = 0
        @Published var thumbnail: CGImage?
    }

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { available in
                if let thumbnail = page.thumbnail {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                        .frame(width: available.size.width, height: available.size.height)
                        .accessibilityLabel("PDF 第 \(page.index + 1) 页预览")
                }
            }
            if pageCount > 1 {
                HStack(spacing: 12) {
                    Button { page.index -= 1 } label: { Label("上一页", systemImage: "chevron.left") }
                        .disabled(page.index == 0)
                    Text("\(page.index + 1) / \(pageCount)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button { page.index += 1 } label: { Label("下一页", systemImage: "chevron.right") }
                        .disabled(page.index + 1 == pageCount)
                }
                .labelStyle(.iconOnly)
            }
        }
        .padding(16)
        .task(id: page.index) {
            page.thumbnail = nil
            let index = page.index
            let render = Task.detached(priority: .userInitiated) { PDFPreviewImage.render(url: url, index: index, size: CGSize(width: 1050, height: 1400)) }
            let image = await withTaskCancellationHandler {
                await render.value
            } onCancel: {
                render.cancel()
            }
            if !Task.isCancelled, page.index == index { page.thumbnail = image }
        }
    }

}

enum PDFPreviewImage {
    static func render(url: URL, index: Int, size: CGSize, box: PDFDisplayBox = .cropBox) -> CGImage? {
        guard !Task.isCancelled, let pdf = PDFDocument(url: url), let page = pdf.page(at: index) else { return nil }
        return withExtendedLifetime(pdf) {
            let image = page.thumbnail(of: size, for: box)
            return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
    }
}
