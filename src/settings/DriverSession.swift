import AppKit
import SwiftUI

@MainActor
struct DriverSessionSection: View {
    var body: some View {
        Section {
            LabeledContent("macOS 打印与扫描") {
                Button("打开系统设置…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Print-Scan-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .help("在「打印机与扫描仪」中管理 M1520D 或打开系统扫描窗口。")
            }
        }
    }
}
