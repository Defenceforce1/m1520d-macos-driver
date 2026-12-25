import AppKit
import SwiftUI

struct DeviceInfo: Decodable {
    let offline: Bool
    let readinessKnown: Bool?
    let idle: Bool?
    let statusUnknown: Bool?
    let coverOpen: Bool?
    let mediaEmpty: Bool?
    let mediaNeeded: Bool?
    let mediaJam: Bool?
    let tonerEmpty: Bool?
    let tonerLow: Bool?
    let drumEmpty: Bool?
    let drumLow: Bool?
    let scannerActive: Bool?
    let tonerPercent: Int
    let drumPercent: Int
    let totalPages: Int64
    let scannerHomeFault: Bool?
    let sleeping: Bool?
    let warmingUp: Bool?

    var statusMessage: String {
        if offline { return "未连接到 M1520D，请检查电源和 USB。" }
        if coverOpen == true { return "上盖已打开，请合上上盖。" }
        if mediaJam == true { return "检测到卡纸，请取出卡纸并合上上盖。" }
        if mediaEmpty == true || mediaNeeded == true { return "缺纸或未进纸，请放入纸张。" }
        if tonerEmpty == true { return "碳粉已用尽，请更换碳粉盒。" }
        if drumEmpty == true { return "碳粉盒未安装或硒鼓已到期，请检查耗材。" }
        if statusUnknown == true || readinessKnown == false {
            return "无法确认设备状态，请检查连接后刷新。"
        }
        if scannerActive == true { return "正在扫描…" }
        if scannerHomeFault == true { return "设备报告归位状态 0xE5。可正常发起扫描；若滑架有异响或扫描反复失败，请联系售后。" }
        if warmingUp == true { return "设备正在预热，请稍后刷新。" }
        if sleeping == true { return "设备已休眠，暂时无法确认扫描器是否就绪。" }
        if tonerLow == true || drumLow == true { return "已就绪（耗材余量偏低）" }
        if tonerPercent < 0 && drumPercent < 0 && totalPages < 0 {
            return "设备暂未返回耗材和计数数据。"
        }
        if idle == true { return "已就绪（闲置）" }
        return "已通过 USB 连接"
    }
}

@MainActor
final class DeviceInfoModel: ObservableObject {
    enum Consumable: String {
        case toner, drum

        var title: String { self == .toner ? "碳粉盒" : "硒鼓" }
    }

    @Published private(set) var info: DeviceInfo?
    @Published private(set) var busy = false
    @Published private(set) var failed = false
    @Published private(set) var maintenanceBusy = false
    @Published private(set) var savedSleep: Int?
    @Published private(set) var maintenanceMessage = ""
    @Published var sleepMinutes = 1
    @Published var confirmReset = false
    @Published var consumable: Consumable?

    private let binary: URL
    private var lastReading: ContinuousClock.Instant?
    @Published private(set) var summaryError = ""

    init(binary: URL) {
        self.binary = binary
    }

    func refresh(force: Bool = false) async {
        guard !busy, !maintenanceBusy else { return }
        if !force, let lastReading, lastReading.duration(to: .now) < .seconds(5) { return }
        busy = true
        failed = false
        defer { busy = false }
        do {
            let output = try await runSettingsCommand(binary)
            info = try JSONDecoder().decode(DeviceInfo.self, from: Data(output.utf8))
            lastReading = .now
        } catch {
            lastReading = nil
            failed = true
        }
    }

    func readSleep() async {
        await maintain(["get-sleep"]) { result in
            updateSleep(result)
            maintenanceMessage = ""
        }
    }

    func saveSleep() async {
        await maintain(["set-sleep", String(sleepMinutes)]) { result in
            updateSleep(result)
            maintenanceMessage = "已从打印机核对休眠时间。"
        }
    }

    func reset(_ consumable: Consumable) async {
        let confirmed = await maintain(["reset-\(consumable.rawValue)", "--confirm-replaced"]) { _ in
            maintenanceMessage = "打印机已确认\(consumable.title)复位。"
        }
        if confirmed {
            lastReading = nil
            await refresh(force: true)
        }
    }

    @discardableResult
    private func maintain(_ arguments: [String], apply: (String) -> Void) async -> Bool {
        guard !maintenanceBusy, !busy else { return false }
        maintenanceBusy = true
        defer { maintenanceBusy = false }
        do {
            let result = try await runSettingsCommand(binary, arguments: arguments)
            apply(result)
            return true
        } catch {
            if arguments.first?.hasSuffix("-sleep") == true { savedSleep = nil }
            maintenanceMessage = "打印机未确认操作。请在设备空闲时重新读取。"
            return false
        }
    }

    private func updateSleep(_ result: String) {
        savedSleep = Int(result)
        if let savedSleep { sleepMinutes = savedSleep }
    }

    func printSummary() async {
        summaryError = ""
        guard (try? await NativePrintQueue.isConfigured()) == true,
              let printer = NSPrinter(name: NativePrintQueue.name) else {
            summaryError = "找不到本机 M1520D 打印队列。请检查驱动安装。"
            return
        }
        let report = NSTextView(frame: NSRect(x: 0, y: 0, width: 460, height: 245))
        report.font = NSFont.systemFont(ofSize: 13)
        report.string = """
        Lenovo M1520D 设备摘要

        黑色碳粉　\(tonerLabel)
        硒鼓剩余寿命　\(drumLabel)
        累计打印页数　\(totalPagesLabel)
        休眠时间　\(savedSleep.map { "\($0) 分钟" } ?? "—")

        \(failed ? "当前读数不可用，摘要保留上次读数。" : (info?.statusMessage ?? "设备读数暂不可用。"))
        """
        guard let settings = NSPrintInfo.shared.copy() as? NSPrintInfo else { return }
        settings.printer = printer
        settings.isVerticallyCentered = false
        let operation = NSPrintOperation(view: report, printInfo: settings)
        operation.jobTitle = "Lenovo M1520D 设备摘要"
        if let window = NSApp.keyWindow {
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            operation.run()
        }
    }

    var message: String {
        if busy { return "正在读取设备信息…" }
        if failed { return info == nil ? "暂时无法读取。等设备空闲后可再刷新。" : "暂时无法读取，显示上次读数。" }
        return info?.statusMessage ?? ""
    }

    var tonerLabel: String { percentLabel(info?.tonerPercent) }
    var drumLabel: String { percentLabel(info?.drumPercent) }

    var totalPagesLabel: String {
        guard let pages = info?.totalPages, pages >= 0 else { return "—" }
        return "\(pages.formatted()) 页"
    }

    private func percentLabel(_ percent: Int?) -> String {
        guard let percent, (0...100).contains(percent) else { return "—" }
        return "\(percent)%"
    }
}

@MainActor
struct DeviceInfoSection: View {
    @StateObject private var model: DeviceInfoModel

    init(binary: URL) {
        _model = StateObject(wrappedValue: DeviceInfoModel(binary: binary))
    }

    var body: some View {
        Section("设备信息") {
            HStack(spacing: 8) {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
                Spacer()
                Button("刷新") { Task { await model.refresh(force: true) } }
                    .accessibilityLabel("刷新设备信息")
                    .disabled(model.busy)
            }
            LabeledContent("黑色碳粉", value: model.tonerLabel).monospacedDigit()
            LabeledContent("硒鼓剩余寿命", value: model.drumLabel).monospacedDigit()
            LabeledContent("累计打印页数", value: model.totalPagesLabel).monospacedDigit()
            DisclosureGroup("设备维护") {
                LabeledContent("设备摘要") {
                    Button("打印…") { Task { await model.printSummary() } }
                        .disabled(model.busy || model.info?.offline != false)
                }
                LabeledContent("休眠时间") {
                    HStack {
                        if model.savedSleep != nil {
                            Stepper("\(model.sleepMinutes) 分钟", value: $model.sleepMinutes, in: 1...30)
                                .fixedSize()
                            Button("保存") { Task { await model.saveSleep() } }
                                .disabled(model.savedSleep == model.sleepMinutes)
                        }
                        Button("读取") { Task { await model.readSleep() } }
                    }
                    .disabled(model.maintenanceBusy)
                }
                LabeledContent("耗材复位") {
                    HStack {
                        resetButton(.toner)
                        resetButton(.drum)
                    }
                    .disabled(model.maintenanceBusy || model.busy)
                }
                if !model.summaryError.isEmpty {
                    Text(model.summaryError).font(.subheadline).foregroundStyle(.secondary)
                }
                if model.maintenanceBusy || !model.maintenanceMessage.isEmpty {
                    HStack {
                        if model.maintenanceBusy { ProgressView().controlSize(.small) }
                        Text(model.maintenanceMessage).font(.subheadline)
                    }
                    .accessibilityAddTraits(.updatesFrequently)
                }
                DisclosureGroup("机身按键操作") {
                    Text("设备就绪时，在 1 秒内按电源键 3 次可打印原厂配置页。")
                    Text("待机时打开上盖。更换碳粉盒后，在 1 秒内按电源键 2 次。更换硒鼓后，在 2 秒内按 5 次。合盖后刷新设备信息。")
                    Link("联想 M1520D 用户手册",
                         destination: URL(string: "https://pro.lenovoimage.com/Manuals/M100_Series_Manuals_20210518102743.pdf#page=87")!)
                }
            }
        }
        .task { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh(force: true) }
        }
        .alert("复位\(model.consumable?.title ?? "耗材")？",
               isPresented: $model.confirmReset, presenting: model.consumable) { item in
            Button("已更换并复位", role: .destructive) { Task { await model.reset(item) } }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text("请在安装新\(item.title)后复位。复位会清除该耗材的使用记录。")
        }
    }

    private func resetButton(_ item: DeviceInfoModel.Consumable) -> some View {
        Button("复位\(item.title)…") {
            model.consumable = item
            model.confirmReset = true
        }
    }
}
