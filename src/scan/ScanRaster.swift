import CoreGraphics
import Darwin
import Foundation
import ImageIO

let resolutions = [75, 100, 150, 200, 300, 600, 1200]

func verticalScanDPI(_ dpi: Int) -> Int { min(dpi, 600) }

func scanResolutionLabel(_ dpi: Int) -> String {
    dpi == verticalScanDPI(dpi) ? "\(dpi) dpi" : "\(dpi) × \(verticalScanDPI(dpi)) dpi"
}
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

struct ScanRegion {
    let dpi: Int
    let mode: ScanMode
    let format: ScanImageFormat
    let imageRect: CGRect
    let outputDPIY: Int
    let threshold: UInt8
    var imageWidth: Int { platenWidth * dpi / 300 }
    var verticalDPI: Int { verticalScanDPI(dpi) }
    var imageHeight: Int { platenHeight * verticalDPI / 300 }
    var rowRepeat: Int { outputDPIY / verticalDPI }

    init?(dpi: Int, mode: ScanMode, format: ScanImageFormat,
          x: Int = 0, y: Int = 0, width: Int = platenWidth, height: Int = platenHeight,
          outputDPIY: Int? = nil, threshold: UInt8 = 128) {
        let outputDPIY = outputDPIY ?? verticalScanDPI(dpi)
        guard resolutions.contains(dpi), x >= 0, x < platenWidth, y >= 0, y < platenHeight,
              outputDPIY == verticalScanDPI(dpi) || outputDPIY == dpi,
              width > 0, width <= platenWidth + 4, height > 0, height <= platenHeight + 4 else { return nil }
        let left = x * dpi / 300
        let top = y * verticalScanDPI(dpi) / 300
        let right = min(x + width, platenWidth) * dpi / 300
        let bottom = min(y + height, platenHeight) * verticalScanDPI(dpi) / 300
        guard right > left, bottom > top else { return nil }
        self.dpi = dpi
        self.mode = mode
        self.format = format
        self.outputDPIY = outputDPIY
        self.threshold = threshold
        imageRect = CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}

private func blackAndWhiteImage(pixels: Data, region: ScanRegion) -> CGImage? {
    let rect = region.imageRect
    let width = Int(rect.width), height = Int(rect.height) * region.rowRepeat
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
        byteCount = pixels.count * rowRepeat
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

private func readScanOutput(_ input: FileHandle, from process: Process,
                            region: ScanRegion, shouldCancel: () -> Bool) throws -> ScanPixels {
    var raster = ScanPixels(region: region)
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var fd = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
    var nextCheck = DispatchTime.now() + .milliseconds(300)
    var canceled = false
    while true {
        if !canceled && DispatchTime.now() >= nextCheck {
            nextCheck = .now() + .milliseconds(300)
            if shouldCancel() {
                canceled = true
                raster.pixels = Data()
                if process.isRunning { process.terminate() }
            }
        }
        let ready = poll(&fd, 1, 200)
        if ready == 0 || (ready < 0 && errno == EINTR) { continue }
        guard ready > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let count = buffer.withUnsafeMutableBytes { read(fd.fd, $0.baseAddress, $0.count) }
        if count == 0 { break }
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if !canceled { try raster.append(buffer.prefix(count)) }
    }
    if canceled || shouldCancel() { throw CancellationError() }
    return raster
}

func capture(region: ScanRegion, binary: URL, shouldCancel: (() -> Bool)? = nil) throws -> Data {
    if shouldCancel?() == true { throw CancellationError() }
    let process = Process()
    let output = Pipe()
    process.executableURL = binary
    process.arguments = [String(region.dpi), region.mode.argument]
    process.standardOutput = output
    process.standardError = FileHandle.standardError
    try process.run()
    let input = output.fileHandleForReading
    let raster: ScanPixels
    do {
        raster = try readScanOutput(input, from: process, region: region, shouldCancel: shouldCancel ?? { false })
    } catch {
        if !(error is CancellationError) && process.isRunning { process.terminate() }
        try? input.close()
        process.waitUntilExit()
        throw error
    }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "M1520D USB capture", code: Int(process.terminationStatus))
    }
    guard raster.isValid else { throw NSError(domain: "M1520D scan", code: 1) }
    if shouldCancel?() == true { throw CancellationError() }
    let encoded: Data
    if region.mode == .blackAndWhite {
        encoded = try encodeScanImage(blackAndWhiteImage(pixels: raster.pixels, region: region), region: region)
    } else if region.rowRepeat > 1 {
        encoded = try encodeScanImage(byteImage(repeatedProvider(pixels: raster.pixels, region: region), region: region),
                                      region: region)
    } else {
        // The image and encoder remain within the lifetime of the borrowed buffer.
        encoded = try raster.pixels.withUnsafeBytes { bytes in
            let provider = bytes.baseAddress.flatMap {
                CGDataProvider(dataInfo: nil, data: $0, size: bytes.count, releaseData: { _, _, _ in })
            }
            return try encodeScanImage(byteImage(provider, region: region), region: region)
        }
    }
    if shouldCancel?() == true { throw CancellationError() }
    return encoded
}

private func byteImage(_ provider: CGDataProvider?, region: ScanRegion) -> CGImage? {
    guard let provider, let space = region.mode.colorSpace else { return nil }
    let width = Int(region.imageRect.width)
    return CGImage(width: width, height: Int(region.imageRect.height) * region.rowRepeat,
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

