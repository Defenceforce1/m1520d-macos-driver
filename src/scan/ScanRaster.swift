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

private func blackAndWhiteImage(pixels: Data, region: ScanRegion, headerBytes: Int) -> CGImage? {
    let rect = region.imageRect
    let width = Int(rect.width), height = Int(rect.height) * region.rowRepeat
    let stride = (width + 7) / 8
    let offset = headerBytes + Int(rect.minY) * region.imageWidth + Int(rect.minX)
    var bitmap = Data(count: stride * height)
    bitmap.withUnsafeMutableBytes { destination in
        pixels.withUnsafeBytes { source in
            let gray = source.bindMemory(to: UInt8.self)
            let mono = destination.bindMemory(to: UInt8.self)
            for y in 0..<height {
                let row = offset + y / region.rowRepeat * region.imageWidth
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

private func squarePixelImage(pixels: Data, region: ScanRegion, headerBytes: Int) -> CGImage? {
    let rect = region.imageRect
    let width = Int(rect.width), height = Int(rect.height) * region.rowRepeat
    let channels = region.mode.channels
    let inputStride = region.imageWidth * channels, outputStride = width * channels
    let offset = headerBytes + Int(rect.minY) * inputStride + Int(rect.minX) * channels
    var output = Data(count: outputStride * height)
    output.withUnsafeMutableBytes { destination in
        pixels.withUnsafeBytes { source in
            guard let start = source.baseAddress, let target = destination.baseAddress else { return }
            for row in 0..<height {
                target.advanced(by: row * outputStride)
                    .copyMemory(from: start.advanced(by: offset + row / region.rowRepeat * inputStride),
                                byteCount: outputStride)
            }
        }
    }
    guard let provider = CGDataProvider(data: output as CFData), let space = region.mode.colorSpace else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: channels * 8,
                   bytesPerRow: outputStride, space: space, bitmapInfo: [], provider: provider,
                   decode: nil, shouldInterpolate: false, intent: .defaultIntent)
}

private func readScanOutput(_ input: FileHandle, from process: Process,
                            shouldCancel: () -> Bool) throws -> Data {
    var pixels = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var fd = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
    var nextCheck = DispatchTime.now() + .milliseconds(300)
    var canceled = false
    while true {
        if !canceled && DispatchTime.now() >= nextCheck {
            nextCheck = .now() + .milliseconds(300)
            if shouldCancel() {
                canceled = true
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
        if !canceled { pixels.append(contentsOf: buffer.prefix(count)) }
    }
    if canceled || shouldCancel() { throw CancellationError() }
    return pixels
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
    let pixels: Data
    do {
        if let shouldCancel {
            pixels = try readScanOutput(input, from: process, shouldCancel: shouldCancel)
        } else {
            pixels = input.readDataToEndOfFile()
        }
    } catch {
        if !(error is CancellationError) && process.isRunning { process.terminate() }
        try? input.close()
        process.waitUntilExit()
        throw error
    }
    process.waitUntilExit()
    let header = Data("\(region.mode.netpbmMagic)\n\(region.imageWidth) \(region.imageHeight)\n255\n".utf8)
    let rowBytes = region.imageWidth * region.mode.channels
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "M1520D USB capture", code: Int(process.terminationStatus))
    }
    guard pixels.count == header.count + rowBytes * region.imageHeight, pixels.starts(with: header) else {
        throw NSError(domain: "M1520D scan", code: 1)
    }
    let image: CGImage?
    if region.mode == .blackAndWhite {
        image = blackAndWhiteImage(pixels: pixels, region: region, headerBytes: header.count)
    } else if region.rowRepeat > 1 {
        // Image Capture asks for square pixels. Reuse each hardware row to preserve physical size.
        image = squarePixelImage(pixels: pixels, region: region, headerBytes: header.count)
    } else if let provider = CGDataProvider(data: Data(pixels.dropFirst(header.count)) as CFData),
              let space = region.mode.colorSpace {
        let flatbed = CGImage(width: region.imageWidth, height: region.imageHeight, bitsPerComponent: 8,
                              bitsPerPixel: region.mode.channels * 8, bytesPerRow: rowBytes, space: space,
                              bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false,
                              intent: .defaultIntent)
        image = flatbed?.cropping(to: region.imageRect)
    } else {
        image = nil
    }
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

