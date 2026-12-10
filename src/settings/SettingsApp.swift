import SwiftUI

@main
struct SettingsApp: App {
    @NSApplicationDelegateAdaptor(PrintWorkflowDelegate.self) private var workflow
    @StateObject private var jobModel = PrintJobModel()
    @StateObject private var scanModel = MultiPageScanModel(
        binary: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/m1520d-capture")
    )

    var body: some Scene {
        Window("M1520D 打印设置", id: "print-settings") {
            if let script = Bundle.main.url(forResource: "setup", withExtension: "sh") {
                PrintSettingsView(store: SettingsStore(script: script))
                    .modifier(OpenPrintWorkflow(workflow: workflow, model: jobModel))
            } else {
                ContentUnavailableView("无法打开打印设置", systemImage: "exclamationmark.triangle",
                                       description: Text("请从驱动安装包重新解压此应用。"))
            }
        }
        .defaultSize(width: 570, height: 790)

        Window("M1520D 本次打印", id: "print-job") {
            PrintJobView(model: jobModel)
        }
        .defaultSize(width: 520, height: 640)
        .defaultLaunchBehavior(.suppressed)

        Window("M1520D 多页扫描", id: "multipage-scan") {
            MultiPageScanView(model: scanModel)
        }
        .defaultSize(width: 850, height: 655)
        .defaultLaunchBehavior(.suppressed)
    }
}

@MainActor
final class PrintSettingsModel: ObservableObject {
    let store: SettingsStore
    @Published var tone = ToneSettings()
    @Published var pages = PageSettings()
    @Published var toner = TonerSetting.automatic
    @Published private(set) var savedTone: ToneSettings?
    @Published private(set) var savedPages: PageSettings?
    @Published private(set) var savedToner: TonerSetting?
    @Published private(set) var busy = true
    @Published private(set) var loaded = false
    @Published private(set) var feedback = ""
    @Published private(set) var hasError = false

    init(store: SettingsStore) {
        self.store = store
    }

    var hasUnsavedChanges: Bool {
        savedTone.map { $0 != tone } == true || savedPages.map { $0 != pages } == true || savedToner.map { $0 != toner } == true
    }

    func reload() async {
        busy = true
        defer { busy = false }
        var failed: [String] = []
        do {
            tone = try await store.tone()
            savedTone = tone
        } catch {
            failed.append("色彩平衡")
            savedTone = nil
        }
        do {
            pages = try await store.pages()
            savedPages = pages
        } catch {
            failed.append("纸张处理")
            savedPages = nil
        }
        do {
            toner = try await store.toner()
            savedToner = toner
        } catch {
            failed.append("省粉")
            savedToner = nil
        }
        hasError = !failed.isEmpty
        feedback = hasError ? "无法读取\(failed.joined(separator: "、"))设置。" : ""
        loaded = true
    }

    func saveTone() async {
        let requested = tone
        await apply {
            try await store.save(requested)
            savedTone = requested
        }
    }

    func savePages() async {
        let requested = pages
        await apply {
            try await store.save(requested)
            savedPages = requested
        }
    }

    func saveToner() async {
        let requested = toner
        await apply {
            try await store.save(requested)
            savedToner = requested
        }
    }

    private func apply(_ save: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await save()
            feedback = "已保存，后续作业会使用新设置。"
            hasError = false
        } catch {
            feedback = "保存失败。\(error.localizedDescription)"
            hasError = true
        }
    }
}

@MainActor
struct PrintSettingsView: View {
    @StateObject private var model: PrintSettingsModel
    @Environment(\.openWindow) private var openWindow
    let deviceInfoBinary: URL

    init(store: SettingsStore, deviceInfoBinary: URL = Bundle.main.bundleURL
        .appendingPathComponent("Contents/Helpers/m1520d-device-info")) {
        _model = StateObject(wrappedValue: PrintSettingsModel(store: store))
        self.deviceInfoBinary = deviceInfoBinary
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                DeviceInfoSection(binary: deviceInfoBinary)
                Group {
                    imageQuality
                    colorBalance
                    pageHandling
                }
                .disabled(model.busy || !model.loaded)
            }
            .formStyle(.grouped)

            Divider()
            HStack(alignment: .center, spacing: 12) {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.feedback.isEmpty ? "保存的设置会用于后续打印作业。" : model.feedback)
                    .font(.subheadline)
                    .foregroundStyle(model.hasError ? Color.red : Color.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
                Spacer()
                Button(model.hasUnsavedChanges ? "撤销未保存的更改" : "重新读取") { Task { await model.reload() } }
                    .disabled(model.busy)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .frame(minWidth: 475, minHeight: 450)
        .toolbar {
            Button {
                openWindow(id: "print-job")
            } label: {
                Label("本次打印", systemImage: "printer")
            }
            Button {
                openWindow(id: "multipage-scan")
            } label: {
                Label("多页扫描", systemImage: "scanner")
            }
            .help("打开多页扫描窗口")
        }
        .task { if !model.loaded { await model.reload() } }
    }

    private var imageQuality: some View {
        Section("图像质量") {
            LabeledContent("省粉模式") {
                Picker("省粉模式", selection: $model.toner) {
                    ForEach(TonerSetting.allCases) { mode in Text(mode.label).tag(mode) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            Text("自动模式下仅草稿档省粉。开启后适用于各质量档。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            actions("保存省粉", changed: model.toner != model.savedToner,
                    reset: { model.toner = .automatic }, save: model.saveToner)
        }
    }

    private var colorBalance: some View {
        Section("色彩平衡") {
            brightnessControl
            densityControl("浅灰浓度", value: $model.tone.low)
            densityControl("中间调浓度", value: $model.tone.middle)
            densityControl("深灰浓度", value: $model.tone.high)
            grayPreview
            actions("保存色调", changed: model.tone != model.savedTone,
                    reset: { model.tone = ToneSettings() }, save: model.saveTone)
        }
    }

    private var pageHandling: some View {
        Section("布局与纸张处理") {
            Toggle("旋转图像 180°", isOn: $model.pages.rotate)
            Toggle("单面跳过空白页", isOn: $model.pages.skipBlank)
            Text("双面作业会保留空白页，维持正反面配对。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            actions("保存页面设置", changed: model.pages != model.savedPages,
                    reset: { model.pages = PageSettings() }, save: model.savePages)
        }
    }

    private var brightnessControl: some View {
        let brightness = Binding<Double>(get: { Double(-model.tone.darkness) }, set: { model.tone.darkness = -Int($0.rounded()) })
        return LabeledContent("亮度") {
            HStack {
                Text("暗").foregroundStyle(.secondary)
                Slider(value: brightness, in: -100...100) { Text("亮度") }.labelsHidden()
                Text("亮").foregroundStyle(.secondary)
                Text((-model.tone.darkness).formatted()).monospacedDigit().frame(minWidth: 34, alignment: .trailing)
            }
            .frame(idealWidth: 235, maxWidth: 275)
        }
    }

    private var grayPreview: some View {
        let grays = model.tone.sampleGrays
        return LabeledContent("灰阶预览") {
            HStack(spacing: 2) {
                ForEach(grays.indices, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(white: grays[i]))
                        .overlay { RoundedRectangle(cornerRadius: 2).strokeBorder(.quaternary) }
                }
            }
            .frame(width: 235, height: 18)
            .accessibilityHidden(true)
        }
    }

    private func densityControl(_ label: String, value: Binding<Int>) -> some View {
        LabeledContent(label) {
            HStack {
                Text(value.wrappedValue.formatted(.number.sign(strategy: .always()))).monospacedDigit()
                Stepper(label, value: value, in: -3...3).labelsHidden()
            }
        }
    }

    private func actions(_ label: String, changed: Bool, reset: @escaping () -> Void,
                         save: @escaping () async -> Void) -> some View {
        HStack {
            Button("恢复默认", action: reset)
            Spacer()
            Button(label) { Task { await save() } }
                .buttonStyle(.borderedProminent)
                .disabled(!changed)
        }
    }
}
