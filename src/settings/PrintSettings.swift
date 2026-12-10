import Foundation
import M1520DTone

struct ToneSettings: Equatable, Sendable {
    var darkness = 0
    var low = 0
    var middle = 0
    var high = 0

    var sampleGrays: [Double] {
        var ink = [UInt8](repeating: 0, count: 256)
        m1520d_build_tone_curve(&ink, Int32(darkness), [Int32(low), Int32(middle), Int32(high)])
        return (0...8).map { 1 - Double(ink[255 - $0 * 255 / 8]) / 255 }
    }
}

struct PageSettings: Equatable, Sendable {
    var rotate = false
    var skipBlank = false
}

enum TonerSetting: String, CaseIterable, Identifiable, Sendable {
    case automatic = "auto"
    case enabled = "on"
    case disabled = "off"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .automatic: "自动"
        case .enabled: "开启"
        case .disabled: "关闭"
        }
    }
}

enum SettingsError: LocalizedError {
    case invalidStoredValue
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidStoredValue: "已有设置包含无法读取的值。"
        case .commandFailed(let detail): detail.isEmpty ? "无法访问打印设置。" : detail
        }
    }
}

struct SettingsStore: Sendable {
    let script: URL

    func tone() async throws -> ToneSettings {
        let fields = try await run(["tone"]).split(whereSeparator: \.isWhitespace)
        let values = fields.compactMap { Int($0) }
        guard fields.count == 4, values.count == 4, (-100...100).contains(values[0]),
              values.dropFirst().allSatisfy({ (-3...3).contains($0) }) else {
            throw SettingsError.invalidStoredValue
        }
        return ToneSettings(darkness: values[0], low: values[1], middle: values[2], high: values[3])
    }

    func pages() async throws -> PageSettings {
        let fields = try await run(["pages"]).split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, ["0", "180"].contains(fields[0]), ["off", "on"].contains(fields[1]) else {
            throw SettingsError.invalidStoredValue
        }
        return PageSettings(rotate: fields[0] == "180", skipBlank: fields[1] == "on")
    }

    func toner() async throws -> TonerSetting {
        let output = try await run(["toner"])
        guard let mode = TonerSetting(rawValue: output) else { throw SettingsError.invalidStoredValue }
        return mode
    }

    func save(_ tone: ToneSettings) async throws {
        _ = try await run(["tone", String(tone.darkness), String(tone.low), String(tone.middle), String(tone.high)])
    }

    func save(_ pages: PageSettings) async throws {
        _ = try await run(["pages", pages.rotate ? "180" : "0", pages.skipBlank ? "on" : "off"])
    }

    func save(_ toner: TonerSetting) async throws {
        _ = try await run(["toner", toner.rawValue])
    }

    private func run(_ arguments: [String]) async throws -> String {
        try await runSettingsCommand(URL(fileURLWithPath: "/bin/sh"), arguments: [script.path] + arguments)
    }
}

func runSettingsCommand(_ executable: URL, arguments: [String] = []) async throws -> String {
    try await Task.detached {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else { throw SettingsError.commandFailed(text) }
        return text
    }.value
}
