import Foundation
import os

private let captureLog = Logger(subsystem: "io.github.m1520d.settings.ica", category: "capture")

// The ICA module and the settings app use the same validated USB capture path.
// The Objective-C caller releases the returned CFData.
@_cdecl("M1520DICACopyImage")
func copyImageForICA(dpi: Int32, pixelType: Int32, threshold: Int32,
                     x: Int32, y: Int32, width: Int32, height: Int32,
                     check: @convention(c) (UnsafeMutableRawPointer?) -> Int32,
                     context: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let binary = Bundle.main.url(forAuxiliaryExecutable: "m1520d-capture") else { return nil }
    let mode: ScanMode = pixelType == 2 ? .color : pixelType == 0 ? .blackAndWhite : .grayscale
    guard let region = ScanRegion(dpi: Int(dpi), mode: mode, format: .png,
                                  x: Int(x), y: Int(y), width: Int(width), height: Int(height),
                                  outputDPIY: Int(dpi), threshold: UInt8(clamping: threshold)) else { return nil }
    do {
        let data = try capture(region: region, binary: binary, shouldCancel: { check(context) != 0 })
        guard check(context) == 0 else { return nil }
        return Unmanaged.passRetained(data as CFData).toOpaque()
    } catch is CancellationError {
        return nil
    } catch {
        let failure = error as NSError
        captureLog.error("Capture did not produce an image: \(failure.domain, privacy: .public) (\(failure.code))")
        return nil
    }
}
