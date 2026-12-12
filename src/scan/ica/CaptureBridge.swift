import Foundation
import os

private let captureLog = Logger(subsystem: "io.github.m1520d.settings.ica", category: "capture")

// The ICA module and the settings app use the same validated USB capture path.
// The Objective-C caller releases the returned CGImage.
@_cdecl("M1520DICACopyImage")
func copyImageForICA(dpi: Int32, pixelType: Int32, threshold: Int32,
                     x: Int32, y: Int32, width: Int32, height: Int32,
                     check: @convention(c) (UnsafeMutableRawPointer?) -> Int32,
                     reportRows: (@convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32)?,
                     context: UnsafeMutableRawPointer?, failureCode: UnsafeMutablePointer<Int32>?) -> UnsafeMutableRawPointer? {
    failureCode?.pointee = 0
    guard let binary = Bundle.main.url(forAuxiliaryExecutable: "m1520d-capture") else { return nil }
    let mode: ScanMode = pixelType == 2 ? .color : pixelType == 0 ? .blackAndWhite : .grayscale
    guard let region = ScanRegion(dpi: Int(dpi), mode: mode, format: .png,
                                  x: Int(x), y: Int(y), width: Int(width), height: Int(height),
                                  outputDPIY: Int(dpi), threshold: UInt8(clamping: threshold),
                                  whitePaperCorrection: mode == .color && ScanPreferences.whitePaperCorrection(),
                                  useFullWidth: Int(x) + Int(width) > platenWidth * Int(dpi) / 300,
                                  outputPixels: true) else { return nil }
    do {
        let onRows: ((Int) -> Bool)? = reportRows.map { report in
            { rows in report(context, Int32(rows)) != 0 }
        }
        let image = try captureRasterImage(region: region, binary: binary, onRows: onRows,
                               shouldCancel: { check(context) != 0 })
        guard check(context) == 0 else { return nil }
        return Unmanaged.passRetained(image).toOpaque()
    } catch is CancellationError {
        failureCode?.pointee = ScanCaptureFailure.cancelled.rawValue
        return nil
    } catch {
        // Only forward known categories. Never include user filenames, paths
        // or arbitrary helper diagnostics in a system notification.
        if let captureFailure = error as? ScanCaptureFailure {
            failureCode?.pointee = captureFailure.rawValue
        }
        let failure = error as NSError
        captureLog.error("Capture did not produce an image: \(failure.domain, privacy: .public) (\(failure.code)): \(failure.localizedDescription, privacy: .private)")
        return nil
    }
}
