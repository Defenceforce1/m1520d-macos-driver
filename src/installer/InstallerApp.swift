import AppKit
import SwiftUI

enum DriverInstallation {
    struct Result: Sendable {
        let succeeded: Bool
        let log: String
    }

    static func run(script: URL, shareAirPrint: Bool) async throws -> Result {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script.path, "install-session"] + (shareAirPrint ? ["--airprint"] : [])

            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Result(succeeded: process.terminationStatus == 0,
                          log: String(decoding: data, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines))
        }.value
    }

    static func existingAirPrintChoice() -> Bool {
        let session = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Lenovo M1520D Native/session-mode")
        if let mode = try? String(contentsOf: session, encoding: .utf8) {
            return mode.trimmingCharacters(in: .whitespacesAndNewlines) == "airprint"
        }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/io.github.m1520d.printer.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let settings = plist as? [String: Any],
              let arguments = settings["ProgramArguments"] as? [String] else { return false }
        return arguments.dropFirst().first == "airprint"
    }
}

@MainActor
final class InstallerModel: ObservableObject {
    enum Phase: Equatable {
        case ready
        case installing
        case installed
        case failed(String)
    }

    @Published var shareAirPrint = DriverInstallation.existingAirPrintChoice()
    @Published private(set) var phase: Phase = .ready
    @Published private(set) var installedApp: URL?

    func install(from script: URL?) async {
        guard phase != .installing, phase != .installed else { return }
        guard let script, FileManager.default.isReadableFile(atPath: script.path) else {
            phase = .failed("找不到驱动文件。请重新打开下载的 DMG。")
            return
        }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.m1520d.settings").isEmpty {
            phase = .failed("请先退出 M1520D，再点「安装驱动」。")
            return
        }

        phase = .installing
        do {
            let result = try await DriverInstallation.run(script: script, shareAirPrint: shareAirPrint)
            let prefix = "M1520D_APP_PATH="
            let path = result.log.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(prefix) })
                .map { String($0.dropFirst(prefix.count)) }
            if result.succeeded, let path {
                installedApp = URL(fileURLWithPath: path, isDirectory: true)
                phase = .installed
            } else {
                phase = .failed(result.log)
            }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }
}

@MainActor
final class InstallerLifecycle: NSObject, NSApplicationDelegate {
    var model: InstallerModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model?.phase == .installing ? .terminateCancel : .terminateNow
    }
}

@main
struct InstallerApp: App {
    @NSApplicationDelegateAdaptor(InstallerLifecycle.self) private var lifecycle
    @StateObject private var model = InstallerModel()

    var body: some Scene {
        Window("M1520D 驱动安装器", id: "installer") {
            InstallerView(model: model)
                .onAppear { lifecycle.model = model }
        }
        .windowResizability(.contentSize)
    }
}

private struct InstallerView: View {
    @ObservedObject var model: InstallerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 16) {
                Image(systemName: model.phase == .installed ? "checkmark.circle.fill" : "printer.fill")
                    .font(.system(size: 31))
                    .foregroundStyle(model.phase == .installed ? Color.green : Color.accentColor)
                    .frame(width: 48, height: 48)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Lenovo M1520D")
                        .font(.title2.weight(.semibold))
                    Text("Apple 芯片 Mac 的打印与扫描驱动")
                        .foregroundStyle(.secondary)
                }
            }

            switch model.phase {
            case .installed:
                Text("安装完成。打印时选 Lenovo M1520D (Native)。扫描从系统的「打印机与扫描仪」打开。")
            case .ready, .installing, .failed:
                Text("用 USB 把 M1520D 连接到 Mac，并打开打印机电源。")
                Toggle("开启局域网 AirPrint 打印", isOn: $model.shareAirPrint)
                    .disabled(model.phase == .installing)
                    .help("允许同一局域网内的 iPhone 和 iPad 打印。")
            }

            if case .failed(let detail) = model.phase {
                VStack(alignment: .leading, spacing: 6) {
                    Text("安装未完成").fontWeight(.semibold).foregroundStyle(.red)
                    if !detail.isEmpty {
                        ScrollView {
                            Text(detail)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 105)
                    }
                }
            }

            Divider()
            HStack(spacing: 10) {
                if model.phase == .installing {
                    ProgressView().controlSize(.small)
                    Text("正在配置打印和扫描服务…").foregroundStyle(.secondary)
                }
                Spacer()
                if model.phase == .installed {
                    Button("在 Finder 中显示") {
                        if let url = model.installedApp { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                    Button("打开 M1520D") {
                        if let url = model.installedApp { NSWorkspace.shared.open(url) }
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("安装驱动") {
                        let script = Bundle.main.resourceURL?.appendingPathComponent("Driver/scripts/setup.sh")
                        Task { await model.install(from: script) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.phase == .installing)
                }
            }
        }
        .padding(26)
        .frame(width: 480)
    }
}
