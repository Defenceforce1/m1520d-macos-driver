import AppKit
import SwiftUI

@MainActor
final class DriverSession: ObservableObject {
    #if AIRPRINT
    // Native AirPrint has no separate CUPS sharing mode to configure.
    func start(using script: URL) async {}
    #else
    @Published private(set) var managed = false
    @Published private(set) var sharesAirPrint = false
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    private var script: URL?

    func start(using script: URL) async {
        guard self.script == nil else { return }
        self.script = script
        guard let mode = try? await command(["session-mode"]) else { return }
        managed = true
        sharesAirPrint = mode == "airprint"
        if !sharesAirPrint, (try? await command(["system-sharing"])) == "0" {
            status = "要使用 AirPrint，请在「系统设置 → 通用 → 共享」开启打印机共享，再打开此开关。"
        }
    }

    func setAirPrint(_ enabled: Bool) async {
        guard managed, !busy, enabled != sharesAirPrint else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try await command(["session-mode", enabled ? "airprint" : "serve"])
            sharesAirPrint = enabled
            status = enabled ? "AirPrint 已开启。同一 Wi-Fi 下可选择 Lenovo M1520D (AirPrint)。"
                             : "AirPrint 已关闭。"
        } catch {
            status = "无法更改 AirPrint。\(error.localizedDescription)"
        }
    }

    private func command(_ arguments: [String]) async throws -> String {
        guard let script else { throw SettingsError.commandFailed("请重新运行 M1520D 驱动安装器。") }
        return try await runSettingsCommand(URL(fileURLWithPath: "/bin/sh"), arguments: [script.path] + arguments)
    }
    #endif
}

@MainActor
struct DriverSessionSection: View {
    @ObservedObject var session: DriverSession

    var body: some View {
        Section {
            #if !AIRPRINT
            if session.managed {
                Toggle("AirPrint 局域网共享", isOn: Binding(
                    get: { session.sharesAirPrint },
                    set: { enabled in Task { await session.setAirPrint(enabled) } }
                ))
                .disabled(session.busy)
                .help("允许同一网络内的 iPhone、iPad 或 Mac 打印。开启后可以退出 M1520D 设置 App。")
                if !session.status.isEmpty { Text(session.status).font(.subheadline) }
            }
            #endif
            LabeledContent("macOS 打印与扫描") {
                Button("打开系统设置…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Print-Scan-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .help("在「打印机与扫描仪」中管理 M1520D 或打开系统扫描窗口。")
            }
        } header: {
            #if !AIRPRINT
            Text("连接与共享")
            #endif
        }
    }
}
