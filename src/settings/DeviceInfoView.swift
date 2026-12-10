import SwiftUI

struct DeviceInfo: Decodable {
    let offline: Bool
    let tonerPercent: Int
    let drumPercent: Int
    let totalPages: Int64

    var statusMessage: String {
        if offline { return "未连接到 M1520D，请检查电源和 USB。" }
        if tonerPercent < 0 && drumPercent < 0 && totalPages < 0 {
            return "设备暂未返回耗材和计数数据。"
        }
        return "读数来自通过 USB 连接的 M1520D。"
    }
}

@MainActor
final class DeviceInfoModel: ObservableObject {
    @Published private(set) var info: DeviceInfo?
    @Published private(set) var busy = false
    @Published private(set) var failed = false

    private let binary: URL

    init(binary: URL) {
        self.binary = binary
    }

    func refresh() async {
        guard !busy else { return }
        busy = true
        failed = false
        info = nil
        defer { busy = false }
        do {
            let output = try await runSettingsCommand(binary)
            info = try JSONDecoder().decode(DeviceInfo.self, from: Data(output.utf8))
        } catch {
            failed = true
        }
    }

    var message: String {
        if busy { return "正在读取设备信息…" }
        if failed { return "暂时无法读取。等设备空闲后可再刷新。" }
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
            LabeledContent("黑色碳粉", value: model.tonerLabel)
            LabeledContent("硒鼓剩余寿命", value: model.drumLabel)
            LabeledContent("累计打印页数", value: model.totalPagesLabel)
            HStack(spacing: 8) {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
                Spacer()
                Button("刷新设备信息") { Task { await model.refresh() } }
                    .disabled(model.busy)
            }
            DisclosureGroup("设备维护") {
                LabeledContent("打印配置页") {
                    Text("设备就绪时，在 1 秒内按电源键 3 次。")
                }
                LabeledContent("更换耗材后复位") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("设备待机时打开上盖。")
                        Text("换碳粉盒后，在 1 秒内按电源键 2 次。")
                        Text("换硒鼓后，在 2 秒内按电源键 5 次。")
                        Text("合盖后等设备回到待机，再刷新设备信息。")
                    }
                }
                Link("联想 M1520D 用户手册",
                     destination: URL(string: "https://pro.lenovoimage.com/Manuals/M100_Series_Manuals_20210518102743.pdf#page=87")!)
            }
        }
        .task { await model.refresh() }
    }
}
