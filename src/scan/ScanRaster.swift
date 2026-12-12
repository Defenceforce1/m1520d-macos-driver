import CoreGraphics
import Darwin
import Foundation
import ImageIO

let resolutions = [75, 100, 150, 200, 300, 600, 1200]

func verticalScanDPI(_ dpi: Int) -> Int { min(dpi, 600) }

func scanResolutionLabel(_ dpi: Int) -> String {
    dpi == verticalScanDPI(dpi) ? "\(dpi) dpi" : "\(dpi) × \(verticalScanDPI(dpi)) dpi"
}
let fullPlatenWidth = 2550
let platenWidth = 2480
let platenHeight = 3506

enum ScanImageFormat: String, CaseIterable {
    case jpeg = "image/jpeg"
    case png = "image/png"

    var typeIdentifier: CFString { (self == .jpeg ? "public.jpeg" : "public.png") as CFString }
}

enum ScanMode: String, CaseIterable {
    case grayscale = "Grayscale8"
    case color = "RGB24"
    case blackAndWhite = "BlackAndWhite1"

    var argument: String { self == .color ? "rgb" : "gray" }
    var channels: Int { self == .color ? 3 : 1 }
    var netpbmMagic: String { self == .color ? "P6" : "P5" }
    var colorSpace: CGColorSpace? {
        self == .color ? CGColorSpace(name: CGColorSpace.sRGB) : CGColorSpaceCreateDeviceGray()
    }
}

enum ScanPreferences {
    static let defaultWhitePaperCorrection = true
    static let whitePaperKey = "scanWhitePaperCorrection"

    static func whitePaperCorrection(in bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard let identifier = bundleIdentifier, identifier.hasSuffix(".ica") else {
            return UserDefaults.standard.object(forKey: whitePaperKey) as? Bool ?? defaultWhitePaperCorrection
        }
        let settingsDomain = String(identifier.dropLast(".ica".count))
        CFPreferencesAppSynchronize(settingsDomain as CFString)
        return CFPreferencesCopyAppValue(whitePaperKey as CFString, settingsDomain as CFString) as? Bool ?? defaultWhitePaperCorrection
    }
}

// Exit statuses from capture.c. Signal numbers are handled separately.
enum ScanCaptureFailure: Int32, LocalizedError {
    case busy = 20
    case warmingUp = 21
    case stopped = 22
    case unavailable = 23
    case cancelled = 24
    case unsettled = 25
    case homeFault = 26
    case sleeping = 27
    case sleepingAfterHomeFault = 28

    var errorDescription: String? {
        switch self {
        case .busy: return "扫描器仍忙，无法开始扫描。"
        case .warmingUp: return "扫描器仍在预热。"
        case .stopped: return "设备已停止扫描会话。"
        case .unavailable: return "扫描器的 USB 接口不可用。"
        case .cancelled: return "扫描已取消。"
        case .unsettled: return "未确认设备就绪，本次未启动扫描。请等设备安静、面板就绪后再试。如有异响，请停止使用扫描功能。"
        case .homeFault: return "扫描器报告无法归位（0xE5），本次未开始扫描。请在设备空闲时重新开机。若再次报错或有异响，请停止试扫并联系售后。"
        case .sleeping: return "设备仍在休眠，未能确认扫描器就绪。请唤醒设备，确认面板正常后再试。"
        case .sleepingAfterHomeFault: return "设备仍在休眠，上次报告的归位故障（0xE5）尚未确认恢复。可短按一次电源键唤醒后再试。"
        }
    }
}

struct ScanRegion {
    let dpi: Int
    let mode: ScanMode
    let format: ScanImageFormat
    let imageRect: CGRect
    let outputDPIY: Int
    let threshold: UInt8
    let whitePaperCorrection: Bool
    let useFullWidth: Bool
    var imageWidth: Int { (useFullWidth ? fullPlatenWidth : platenWidth) * dpi / 300 }
    var verticalDPI: Int { verticalScanDPI(dpi) }
    var imageHeight: Int { platenHeight * verticalDPI / 300 }
    let outputRows: Int
    var rowRepeat: Int { outputDPIY / verticalDPI }

    init?(dpi: Int, mode: ScanMode, format: ScanImageFormat,
          x: Int = 0, y: Int = 0, width: Int = platenWidth, height: Int = platenHeight,
          outputDPIY: Int? = nil, threshold: UInt8 = 128, whitePaperCorrection: Bool = false, useFullWidth: Bool = false,
          outputPixels: Bool = false) {
        self.useFullWidth = useFullWidth
        let maxWidth = useFullWidth ? fullPlatenWidth : platenWidth
        let outputDPIY = outputDPIY ?? verticalScanDPI(dpi)
        guard resolutions.contains(dpi), x >= 0, y >= 0, width > 0, height > 0,
              outputDPIY == verticalScanDPI(dpi) || outputDPIY == dpi else { return nil }
        let left, top, right, bottom: Int
        let repeatCount = outputDPIY / verticalScanDPI(dpi)
        if outputPixels {
            // At 1200 dpi ICA offsets lie on native 600 dpi row boundaries.
            // Read the final native row once even when only half is requested.
            let columns = maxWidth * dpi / 300, rows = platenHeight * outputDPIY / 300
            guard x < columns, y < rows, width <= columns - x, height <= rows - y,
                  y % repeatCount == 0 else { return nil }
            left = x
            top = y / repeatCount
            right = x + width
            bottom = top + (height + repeatCount - 1) / repeatCount
            outputRows = height
        } else {
            guard x < maxWidth, y < platenHeight, width <= maxWidth + 4, height <= platenHeight + 4 else { return nil }
            left = x * dpi / 300
            top = y * verticalScanDPI(dpi) / 300
            right = min(x + width, maxWidth) * dpi / 300
            bottom = min(y + height, platenHeight) * verticalScanDPI(dpi) / 300
            outputRows = (bottom - top) * repeatCount
        }
        guard right > left, bottom > top else { return nil }
        self.dpi = dpi
        self.mode = mode
        self.format = format
        self.outputDPIY = outputDPIY
        self.threshold = threshold
        self.whitePaperCorrection = whitePaperCorrection && mode == .color
        imageRect = CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}

private func paperReference(_ pixels: Data, width: Int, height: Int) -> [Int]? {
    let step = max(1, min(width, height) / 64)
    var counts = Array(repeating: Array(repeating: 0, count: 256), count: 3)
    var samples = 0
    var bright = 0
    pixels.withUnsafeBytes { bytes in
        let rgb = bytes.bindMemory(to: UInt8.self)
        for y in stride(from: step / 2, to: height, by: step) {
            for x in stride(from: step / 2, to: width, by: step) {
                let i = (y * width + x) * 3
                let r = Int(rgb[i]), g = Int(rgb[i + 1]), b = Int(rgb[i + 2])
                samples += 1
                guard min(r, g, b) >= 190, (0...25).contains(r - g),
                      (10...55).contains(b - g), b >= r else { continue }
                counts[0][r] += 1
                counts[1][g] += 1
                counts[2][b] += 1
                bright += 1
            }
        }
    }
    guard bright >= max(64, samples / 4) else { return nil }
    return counts.map { channel in
        var seen = 0
        for (code, count) in channel.enumerated() {
            seen += count
            if seen > bright / 2 { return code }
        }
        return 0
    }
}

private func correctWhitePaper(_ pixels: inout Data, width: Int, height: Int,
                               shouldCancel: () -> Bool) throws {
    guard let white = paperReference(pixels, width: width, height: height) else { return }
    let linear = (0...255).map { code -> Double in
        let s = Double(code) / 255
        return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
    }
    let luminance = 0.2126 * linear[white[0]] + 0.7152 * linear[white[1]] + 0.0722 * linear[white[2]]
    let tables = white.map { code in
        linear.map { value -> Int in
            let l = min(1, value * luminance / linear[code])
            let s = l <= 0.0031308 ? 12.92 * l : 1.055 * pow(l, 1 / 2.4) - 0.055
            return Int((255 * s).rounded())
        }
    }
    func ramp(_ value: Int, _ low: Int, _ high: Int) -> Int {
        let t = max(0, min(1, Double(value - low) / Double(high - low)))
        return Int((256 * t * t * (3 - 2 * t)).rounded())
    }
    let light = (0...255).map { ramp($0, 174, 218) }
    let affinity = (0..<26).map { 256 - ramp($0, 8, 26) }
    let redBias = white[0] - white[1], blueBias = white[2] - white[1]
    var nextCheck = DispatchTime.now()
    try pixels.withUnsafeMutableBytes { bytes in
        let rgb = bytes.bindMemory(to: UInt8.self)
        for row in 0..<height {
            if (row & 31) == 0 && DispatchTime.now() >= nextCheck {
                if shouldCancel() { throw CancellationError() }
                nextCheck = .now() + .milliseconds(300)
            }
            let start = row * width * 3
            for i in stride(from: start, to: start + width * 3, by: 3) {
                let r = Int(rgb[i]), g = Int(rgb[i + 1]), b = Int(rgb[i + 2])
                let brightness = light[min(r, g, b)]
                guard brightness > 0 else { continue }
                let distance = max(abs(r - g - redBias), abs(b - g - blueBias))
                guard distance < affinity.count else { continue }
                let weight = brightness * affinity[distance] / 256
                rgb[i] = UInt8((r * (256 - weight) + tables[0][r] * weight + 128) / 256)
                rgb[i + 1] = UInt8((g * (256 - weight) + tables[1][g] * weight + 128) / 256)
                rgb[i + 2] = UInt8((b * (256 - weight) + tables[2][b] * weight + 128) / 256)
            }
        }
    }
}

private func blackAndWhiteImage(pixels: Data, region: ScanRegion) -> CGImage? {
    let rect = region.imageRect
    let width = Int(rect.width), height = region.outputRows
    let stride = (width + 7) / 8
    var bitmap = Data(count: stride * height)
    bitmap.withUnsafeMutableBytes { destination in
        pixels.withUnsafeBytes { source in
            let gray = source.bindMemory(to: UInt8.self)
            let mono = destination.bindMemory(to: UInt8.self)
            for y in 0..<height {
                let row = y / region.rowRepeat * width
                for x in 0..<width where gray[row + x] >= region.threshold {
                    mono[y * stride + x / 8] |= 0x80 >> (x % 8)
                }
            }
        }
    }
    guard let provider = CGDataProvider(data: bitmap as CFData) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: stride,
                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider, decode: nil,
                   shouldInterpolate: false, intent: .defaultIntent)
}

// A sequential provider lets ImageIO consume the repeated rows without
// materializing the full square-pixel raster.
private final class ScanRows {
    private let pixels: Data
    private let stride: Int
    private let rowRepeat: Int
    private let byteCount: Int
    private let lock = NSLock()
    private var position = 0

    init(pixels: Data, region: ScanRegion) {
        self.pixels = pixels
        stride = Int(region.imageRect.width) * region.mode.channels
        rowRepeat = region.rowRepeat
        byteCount = stride * region.outputRows
    }

    func read(into buffer: UnsafeMutableRawPointer, count: Int) -> Int {
        lock.withLock {
            let length = min(count, byteCount - position)
            guard length > 0 else { return 0 }
            return pixels.withUnsafeBytes { source in
                guard let start = source.baseAddress else { return 0 }
                var copied = 0
                while copied < length {
                    let column = position % stride
                    let row = position / stride / rowRepeat
                    let chunk = min(length - copied, stride - column)
                    (buffer + copied).copyMemory(from: start + row * stride + column, byteCount: chunk)
                    position += chunk
                    copied += chunk
                }
                return length
            }
        }
    }

    func skip(_ count: off_t) -> off_t {
        lock.withLock {
            guard count > 0 else { return 0 }
            let moved = min(count, off_t(byteCount - position))
            position += Int(moved)
            return moved
        }
    }

    func rewind() {
        lock.withLock { position = 0 }
    }
}

private func repeatedProvider(pixels: Data, region: ScanRegion) -> CGDataProvider? {
    let info = Unmanaged.passRetained(ScanRows(pixels: pixels, region: region))
    var callbacks = CGDataProviderSequentialCallbacks(
        version: 0,
        getBytes: { info, buffer, count in
            guard let info else { return 0 }
            return Unmanaged<ScanRows>.fromOpaque(info).takeUnretainedValue().read(into: buffer, count: count)
        },
        skipForward: { info, count in
            guard let info else { return 0 }
            return Unmanaged<ScanRows>.fromOpaque(info).takeUnretainedValue().skip(count)
        },
        rewind: { info in
            if let info { Unmanaged<ScanRows>.fromOpaque(info).takeUnretainedValue().rewind() }
        },
        releaseInfo: { info in
            if let info { Unmanaged<ScanRows>.fromOpaque(info).release() }
        }
    )
    guard let provider = CGDataProvider(sequentialInfo: info.toOpaque(), callbacks: &callbacks) else {
        info.release()
        return nil
    }
    return provider
}

private struct ScanPixels {
    let header: Data
    let inputStride: Int
    let outputStride: Int
    let firstRow: Int
    let rowEnd: Int
    let firstColumn: Int
    let limit: Int
    var readCount = 0
    var actualHeader = Data()
    var pixels = Data()

    init(region: ScanRegion) {
        header = Data("\(region.mode.netpbmMagic)\n\(region.imageWidth) \(region.imageHeight)\n255\n".utf8)
        inputStride = region.imageWidth * region.mode.channels
        outputStride = Int(region.imageRect.width) * region.mode.channels
        firstRow = Int(region.imageRect.minY)
        rowEnd = Int(region.imageRect.maxY)
        firstColumn = Int(region.imageRect.minX) * region.mode.channels
        limit = header.count + inputStride * region.imageHeight
        pixels.reserveCapacity(outputStride * (rowEnd - firstRow))
    }

    mutating func append(_ buffer: ArraySlice<UInt8>) throws {
        let start = readCount
        guard buffer.count <= limit - start else { throw POSIXError(.EOVERFLOW) }
        readCount += buffer.count
        if start < header.count {
            actualHeader.append(contentsOf: buffer.prefix(header.count - start))
        }

        let first = header.count + firstRow * inputStride
        let last = header.count + rowEnd * inputStride
        var position = max(first, start)
        let end = min(last, readCount)
        guard position < end else { return }
        if inputStride == outputStride {
            pixels.append(contentsOf: buffer[(position - start)..<(end - start)])
            return
        }

        while position < end {
            let column = (position - header.count) % inputStride
            let row = position - column
            let left = max(position, row + firstColumn)
            let right = min(end, row + firstColumn + outputStride)
            if left < right { pixels.append(contentsOf: buffer[(left - start)..<(right - start)]) }
            position = row + inputStride
        }
    }

    var isValid: Bool {
        readCount == limit && actualHeader == header && pixels.count == outputStride * (rowEnd - firstRow)
    }
}

// Serialize the handoff across ICA and the settings app, including the
// interval between a cancellation callback and the helper actually exiting.
// Only one state byte is stored. No document, image or device ID goes here.
enum CaptureShutdown {
    fileprivate static let pending = DispatchGroup()
    static var draining: Bool { pending.wait(timeout: .now()) == .timedOut }
}

private struct ScanDrain: Sendable {
    private static let pending: UInt8 = 0x50
    private static let recheck: UInt8 = 0x52
    private static let homeFault: UInt8 = 0x48
    private static let pendingHomeFault: UInt8 = 0x68
    private let path: String
    private let fd: Int32
    let needsCheck: Bool
    let hadHomeFault: Bool

    private static func mark(_ fd: Int32, _ state: UInt8) throws {
        var value = state
        guard pwrite(fd, &value, 1, 0) == 1 else { throw ScanCaptureFailure.unsettled }
    }

    init(binary: URL, shouldCancel: (() -> Bool)?) throws {
        path = FileManager.default.temporaryDirectory
            .appendingPathComponent("io.github.m1520d.\(binary.lastPathComponent).draining").path
        let deadline = DispatchTime.now() + .seconds(110)
        while true {
            let handle = open(path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if handle < 0 {
                if errno == EINTR { continue }
                guard errno == EWOULDBLOCK, DispatchTime.now() < deadline else { throw ScanCaptureFailure.busy }
                Thread.sleep(forTimeInterval: 0.15)
                if shouldCancel?() == true { throw CancellationError() }
                continue
            }
            do {
                var info = stat(), current = stat()
                guard fstat(handle, &info) == 0, info.st_uid == getuid(),
                      (info.st_mode & S_IFMT) == S_IFREG, (info.st_mode & 0o077) == 0,
                      info.st_nlink == 1, info.st_size <= 1, lstat(path, &current) == 0,
                      info.st_ino == current.st_ino, info.st_dev == current.st_dev else {
                    throw ScanCaptureFailure.unsettled
                }
                var state: UInt8 = 0
                if info.st_size == 1 {
                    guard pread(handle, &state, 1, 0) == 1 else { throw ScanCaptureFailure.unsettled }
                    if state == Self.pending || state == Self.pendingHomeFault {
                        // Interrupted owner or unconfirmed drain. Reject this
                        // request. A later explicit request still has to pass the recovery checks.
                        try Self.mark(handle, state == Self.pendingHomeFault ? Self.homeFault : Self.recheck)
                        throw ScanCaptureFailure.unsettled
                    }
                    guard state == Self.recheck || state == Self.homeFault else { throw ScanCaptureFailure.unsettled }
                }
                // Preserve a known home fault even if the next owner dies.
                try Self.mark(handle, state == Self.homeFault ? Self.pendingHomeFault : Self.pending)
                hadHomeFault = state == Self.homeFault
                needsCheck = state != 0
                fd = handle
                return
            } catch {
                close(handle)
                throw error
            }
        }
    }

    private func release(recheck: Bool, homeFault: Bool = false) {
        defer { close(fd) }
        if recheck {
            // A failed write leaves the more restrictive pending marker.
            try? Self.mark(fd, homeFault || hadHomeFault ? Self.homeFault : Self.recheck)
        } else {
            var file = stat(), current = stat()
            if fstat(fd, &file) == 0, lstat(path, &current) == 0,
               current.st_ino == file.st_ino, current.st_dev == file.st_dev {
                unlink(path)
            }
        }
    }

    func finish(started process: Process? = nil) {
        let success = process.map { $0.terminationReason == .exit && $0.terminationStatus == 0 } ?? false
        let homeFault = process.map { $0.terminationReason == .exit &&
            $0.terminationStatus == ScanCaptureFailure.homeFault.rawValue } ?? false
        release(recheck: !success && (process != nil || needsCheck), homeFault: homeFault)
    }

    func finishCancelled(_ process: Process, waitForRelease: Bool) {
        let finish: @Sendable () -> Void = {
            process.waitUntilExit()
            let status = process.terminationStatus
            if process.terminationReason == .exit && status == ScanCaptureFailure.homeFault.rawValue {
                release(recheck: true, homeFault: true)
            } else if process.terminationReason == .exit && (status == 0 || status == ScanCaptureFailure.cancelled.rawValue) {
                release(recheck: true)
            } else {
                // Do not let a short page, an unconfirmed unlock or a killed
                // helper silently pass the baton to an already queued rescan.
                close(fd)
            }
        }
        if waitForRelease { finish() }
        else { DispatchQueue.global(qos: .utility).async(group: CaptureShutdown.pending, execute: finish) }
    }
}

private func readScanOutput(_ input: FileHandle, rowInput: FileHandle?,
                            region: ScanRegion, onRows: ((Int) -> Bool)?,
                            shouldCancel: () -> Bool) throws -> ScanPixels {
    var raster = ScanPixels(region: region)
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var statusBuffer = [UInt8](repeating: 0, count: 1024)
    var descriptors = [
        pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0),
        pollfd(fd: rowInput?.fileDescriptor ?? -1, events: Int16(POLLIN), revents: 0),
    ]
    let prefix = "M1520D_SCAN_ROWS "
    var statusFragment = ""
    var lastRows = 0
    var lastCroppedRows = 0
    var nextCheck = DispatchTime.now() + .milliseconds(150)

    while true {
        if DispatchTime.now() >= nextCheck {
            nextCheck = .now() + .milliseconds(150)
            if shouldCancel() { throw CancellationError() }
        }
        let ready = poll(&descriptors, 2, 100)
        if ready == 0 || (ready < 0 && errno == EINTR) { continue }
        guard ready > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if descriptors[1].revents != 0 {
            let count = statusBuffer.withUnsafeMutableBytes { read(descriptors[1].fd, $0.baseAddress, $0.count) }
            if count > 0, let onRows {
                statusFragment += String(decoding: statusBuffer.prefix(count), as: UTF8.self)
                let lines = statusFragment.split(separator: "\n", omittingEmptySubsequences: false)
                statusFragment = String(lines.last?.suffix(64) ?? "")
                for line in lines.dropLast() where line.hasPrefix(prefix) {
                    guard let rows = Int(line.dropFirst(prefix.count)), rows > lastRows, rows <= region.imageHeight else { continue }
                    lastRows = rows
                    let croppedRows = min(region.outputRows, max(0, min(rows, raster.rowEnd) - raster.firstRow) * region.rowRepeat)
                    if croppedRows <= lastCroppedRows { continue }
                    lastCroppedRows = croppedRows
                    if onRows(croppedRows) { throw CancellationError() }
                }
            } else if count == 0 || (count < 0 && errno != EINTR) {
                descriptors[1].fd = -1
            }
        }
        guard descriptors[0].revents != 0 else { continue }
        let count = buffer.withUnsafeMutableBytes { read(descriptors[0].fd, $0.baseAddress, $0.count) }
        if count == 0 { break }
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try raster.append(buffer.prefix(count))
    }
    if shouldCancel() { throw CancellationError() }
    return raster
}

func capture(region: ScanRegion, binary: URL, onRows: ((Int) -> Bool)? = nil, waitForRelease: Bool = false,
             shouldCancel: (() -> Bool)? = nil) throws -> Data {
    let image = try captureRasterImage(region: region, binary: binary, onRows: onRows,
                                       waitForRelease: waitForRelease, shouldCancel: shouldCancel)
    let encoded = try encodeScanImage(image, region: region)
    if shouldCancel?() == true { throw CancellationError() }
    return encoded
}

func captureRasterImage(region: ScanRegion, binary: URL, onRows: ((Int) -> Bool)? = nil, waitForRelease: Bool = false,
             shouldCancel: (() -> Bool)? = nil) throws -> CGImage {
    if shouldCancel?() == true { throw CancellationError() }
    let drain = try ScanDrain(binary: binary, shouldCancel: shouldCancel)
    let process = Process()
    // Closing this private pipe requests cancellation between USB frames.
    // Do not interrupt a bulk transfer with a process signal.
    let cancellation = Pipe()
    let output = Pipe()
    let rowStatus = onRows == nil ? nil : Pipe()
    process.executableURL = binary
    process.arguments = [String(region.dpi), region.mode.argument]
    var environment = ProcessInfo.processInfo.environment
    environment["M1520D_SCAN_FULL_WIDTH"] = region.useFullWidth ? "1" : nil
    environment["M1520D_SCAN_OWNER_PID"] = String(ProcessInfo.processInfo.processIdentifier)
    environment["M1520D_SCAN_CANCEL_PIPE"] = "1"
    environment["M1520D_SCAN_AFTER_CANCEL"] = drain.needsCheck ? "1" : nil
    environment["M1520D_SCAN_AFTER_HOME_FAULT"] = drain.hadHomeFault ? "1" : nil
    environment["M1520D_SCAN_ROW_PROGRESS"] = rowStatus == nil ? nil : "1"
    process.environment = environment
    process.standardInput = cancellation
    process.standardOutput = output
    if let rowStatus {
        process.standardError = rowStatus
    } else {
        process.standardError = FileHandle.standardError
    }
    do {
        if shouldCancel?() == true { throw CancellationError() }
        try process.run()
    } catch {
        drain.finish()
        throw error
    }
    let input = output.fileHandleForReading
    var raster: ScanPixels
    do {
        raster = try readScanOutput(input, rowInput: rowStatus?.fileHandleForReading,
            region: region, onRows: onRows, shouldCancel: shouldCancel ?? { false })
    } catch {
        try? cancellation.fileHandleForWriting.close()
        try? input.close()
        try? rowStatus?.fileHandleForReading.close()
        drain.finishCancelled(process, waitForRelease: waitForRelease)
        throw error
    }
    process.waitUntilExit()
    drain.finish(started: process)
    try? cancellation.fileHandleForWriting.close()
    guard process.terminationStatus == 0 else {
        if process.terminationReason == .uncaughtSignal {
            throw NSError(domain: "M1520D USB capture", code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "扫描采集进程被系统终止（信号 \(process.terminationStatus)）。"])
        }
        if let failure = ScanCaptureFailure(rawValue: process.terminationStatus) {
            if failure == .sleeping && drain.hadHomeFault { throw ScanCaptureFailure.sleepingAfterHomeFault }
            throw failure
        }
        throw NSError(domain: "M1520D USB capture", code: Int(process.terminationStatus))
    }
    guard raster.isValid else { throw NSError(domain: "M1520D scan", code: 1) }
    if shouldCancel?() == true { throw CancellationError() }
    if region.whitePaperCorrection {
        try correctWhitePaper(&raster.pixels, width: Int(region.imageRect.width), height: Int(region.imageRect.height),
                              shouldCancel: shouldCancel ?? { false })
    }
    let image: CGImage?
    if region.mode == .blackAndWhite {
        image = blackAndWhiteImage(pixels: raster.pixels, region: region)
    } else {
        let provider = region.rowRepeat > 1 ? repeatedProvider(pixels: raster.pixels, region: region)
            : CGDataProvider(data: raster.pixels as CFData)
        image = byteImage(provider, region: region)
    }
    guard let image else { throw NSError(domain: "M1520D scan image", code: 2) }
    if shouldCancel?() == true { throw CancellationError() }
    return image
}

private func byteImage(_ provider: CGDataProvider?, region: ScanRegion) -> CGImage? {
    guard let provider, let space = region.mode.colorSpace else { return nil }
    let width = Int(region.imageRect.width)
    return CGImage(width: width, height: region.outputRows,
                   bitsPerComponent: 8, bitsPerPixel: region.mode.channels * 8,
                   bytesPerRow: width * region.mode.channels, space: space, bitmapInfo: [],
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
}

private func encodeScanImage(_ image: CGImage?, region: ScanRegion) throws -> Data {
    let outputData = NSMutableData()
    guard let image, let writer = CGImageDestinationCreateWithData(outputData, region.format.typeIdentifier, 1, nil) else {
        throw NSError(domain: "M1520D scan image", code: 2)
    }
    var properties: [CFString: Any] = [kCGImagePropertyDPIWidth: region.dpi, kCGImagePropertyDPIHeight: region.outputDPIY]
    if region.format == .jpeg {
        properties[kCGImageDestinationLossyCompressionQuality] = region.mode == .blackAndWhite ? 1.0 : 0.9
    }
    CGImageDestinationAddImage(writer, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(writer) else { throw NSError(domain: "M1520D scan image", code: 3) }
    return outputData as Data
}

