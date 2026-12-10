import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PrintWorkflowDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published var incoming: URL?
    let driverSession = DriverSession()

    func application(_ application: NSApplication, open urls: [URL]) {
        incoming = urls.first { $0.isFileURL && $0.pathExtension.lowercased() == "pdf" }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

}

@MainActor
struct OpenPrintWorkflow: ViewModifier {
    @ObservedObject var workflow: PrintWorkflowDelegate
    let model: PrintJobModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onReceive(workflow.$incoming) { url in
            guard let url else { return }
            model.select(url, keepLocalCopy: true)
            openWindow(id: "print-job")
            Task { if workflow.incoming == url { workflow.incoming = nil } }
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
    static let name = "Lenovo_M1520D_Native"

    static func isConfigured() async throws -> Bool {
        let route = try await runSettingsCommand(URL(fileURLWithPath: "/usr/bin/lpstat"), arguments: ["-v", name])
        return route.hasSuffix("ipp://127.0.0.1:18631/ipp/print") || route.contains("usb://Lenovo/M1520D?serial=")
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
    @Published var sides = "one-sided"
    @Published var toner = JobOverride.useSaved
    @Published var rotate = JobOverride.useSaved
    @Published var skipBlank = JobOverride.useSaved
    @Published var overrideTone = false
    @Published var tone = ToneSettings()
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    private var workspace: TemporaryWorkspace?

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

    func select(_ url: URL, keepLocalCopy: Bool = false) {
        guard !busy else { return }
        clearDocument()
        guard let document = PDFDocument(url: url), !document.isLocked, document.pageCount > 0 else {
            message = "无法打开此 PDF。请检查文件是否完整、是否需要密码。"
            return
        }
        if keepLocalCopy {
            do {
                let temporary = try TemporaryWorkspace(prefix: "M1520D-print")
                let saved = temporary.directory.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.copyItem(at: url, to: saved)
                file = saved
                workspace = temporary
                previewDocument = PDFDocument(url: saved)
            } catch {
                message = "无法保留打印窗口传来的 PDF。\(error.localizedDescription)"
                return
            }
        } else {
            file = url
            previewDocument = document
        }
        documentPaper = JobPaper.forDocument(document)
        paper = documentPaper
        stock = "Stationery"
        quality = 4
        copies = 1
        sides = "one-sided"
        toner = .useSaved
        rotate = .useSaved
        skipBlank = .useSaved
        overrideTone = false
        tone = ToneSettings()
        message = ""
    }

    func submit() async {
        guard let file, !busy else { return }
        busy = true
        defer { busy = false }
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
            let effectiveSides = canDuplex ? sides : "one-sided"
            var submittedFile = file
            var removed = 0
            var printWorkspace: TemporaryWorkspace?
            defer { withExtendedLifetime(printWorkspace) {} }
            if effectiveSides == "one-sided", await skipBlankBeforeSubmitting() {
                let temporary = try TemporaryWorkspace(prefix: "M1520D-print")
                let filtered = temporary.directory.appendingPathComponent("document.pdf")
                let result = try await Task.detached(priority: .userInitiated) {
                    try BlankPDFPages.removeConfirmedBlanks(from: file, to: filtered)
                }.value
                switch result {
                case .unchanged:
                    break
                case .removed(let pages):
                    submittedFile = filtered
                    removed = pages
                    printWorkspace = temporary
                case .allBlank:
                    message = "已跳过全部空白页。"
                    clearDocument()
                    return
                }
            }
            let reply = try await runSettingsCommand(URL(fileURLWithPath: "/usr/bin/lp"), arguments: [
                "-d", NativePrintQueue.name, "-t", title + suffix, "-n", String(copies),
                "-o", "media=\(paper.size)", "-o", "MediaType=\(stock)", "-o", "print-quality=\(quality)",
                "-o", "sides=\(effectiveSides)", submittedFile.path,
            ])
            let skipped = removed > 0 ? "已跳过 \(removed) 页空白。 " : ""
            message = skipped + "已提交到打印队列。\(reply)"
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
        .onChange(of: model.canDuplex) { if !model.canDuplex { model.sides = "one-sided" } }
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
                    Button("更换 PDF…") { model.choosePDF() }
                        .disabled(model.busy)
                }
                .padding(14)
                .background(.bar)

                Divider()
                PrintPDFPreview(document: document)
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
                LabeledContent("打印机", value: "Lenovo M1520D (Native)")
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
    let document: PDFDocument
    @StateObject private var page = Page()

    private final class Page: ObservableObject {
        @Published var index = 0
        @Published var thumbnail: NSImage?
    }

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { available in
                if let thumbnail = page.thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFit()
                        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                        .frame(width: available.size.width, height: available.size.height)
                        .accessibilityLabel("PDF 第 \(page.index + 1) 页预览")
                }
            }
            if document.pageCount > 1 {
                HStack(spacing: 12) {
                    Button { page.index -= 1 } label: { Label("上一页", systemImage: "chevron.left") }
                        .disabled(page.index == 0)
                    Text("\(page.index + 1) / \(document.pageCount)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button { page.index += 1 } label: { Label("下一页", systemImage: "chevron.right") }
                        .disabled(page.index + 1 == document.pageCount)
                }
                .labelStyle(.iconOnly)
            }
        }
        .padding(16)
        .task(id: page.index) {
            page.thumbnail = document.page(at: page.index)?.thumbnail(
                of: CGSize(width: 1050, height: 1400), for: .cropBox
            )
        }
    }
}
