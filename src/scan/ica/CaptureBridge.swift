import Foundation

// The ICA module and the settings app use the same validated USB capture path.
// The Objective-C caller releases the returned CFData.
@_cdecl("M1520DICACopyImage")
func copyImageForICA(dpi: Int32, pixelType: Int32, threshold: Int32,
                     x: Int32, y: Int32, width: Int32, height: Int32) -> UnsafeMutableRawPointer? {
    guard let binary = Bundle.main.url(forAuxiliaryExecutable: "m1520d-capture") else { return nil }
    let mode: ScanMode = pixelType == 2 ? .color : pixelType == 0 ? .blackAndWhite : .grayscale
    guard let region = ScanRegion(dpi: Int(dpi), mode: mode, format: .png,
                                  x: Int(x), y: Int(y), width: Int(width), height: Int(height),
                                  outputDPIY: Int(dpi), threshold: UInt8(clamping: threshold)),
          let data = try? capture(region: region, binary: binary) else { return nil }
    return Unmanaged.passRetained(data as CFData).toOpaque()
}
