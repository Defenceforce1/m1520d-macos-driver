import CoreGraphics
import Foundation
import ImageIO
import dnssd

private let name = "Lenovo M1520D Native Scanner"
private let scannerID = "942ea7fe-284b-4c12-ad32-655e5a8924d1"
private let resolutions = [150, 300, 600]
private let platenWidth = 2480
private let platenHeight = 3506
private let port: UInt16 = 18632
private let xmlNamespaces = """
xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm"
"""

private func advertise() throws -> DNSServiceRef {
    let strings = ["txtvers=1", "vers=2.63", "rs=eSCL", "ty=\(name)", "uuid=\(scannerID)",
                   "pdl=image/jpeg", "cs=color,grayscale", "is=platen", "duplex=F"]
    let txt = strings.flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) }
    var ref: DNSServiceRef?
    let result = txt.withUnsafeBytes { bytes in
        DNSServiceRegister(&ref, 0, kDNSServiceInterfaceIndexLocalOnly, name, "_uscan._tcp", "local.",
                           "localhost.", port.bigEndian, UInt16(bytes.count), bytes.baseAddress,
                           { _, _, result, _, _, _, _ in
                               if result != kDNSServiceErr_NoError {
                                   log("Bonjour registration failed: \(result)")
                                   exit(1)
                               }
                           }, nil)
    }
    guard result == kDNSServiceErr_NoError, let ref else {
        throw NSError(domain: "Bonjour", code: Int(result))
    }
    return ref
}

private let resolutionCapabilities = resolutions.map { dpi in
    "<scan:DiscreteResolution><scan:XResolution>\(dpi)</scan:XResolution><scan:YResolution>\(dpi)</scan:YResolution></scan:DiscreteResolution>"
}.joined(separator: "\n")

private let capabilities = """
<?xml version="1.0" encoding="UTF-8"?>
<scan:ScannerCapabilities \(xmlNamespaces)>
  <pwg:Version>2.63</pwg:Version>
  <pwg:MakeAndModel>\(name)</pwg:MakeAndModel>
  <scan:UUID>\(scannerID)</scan:UUID>
  <scan:Platen><scan:PlatenInputCaps>
    <scan:MinWidth>16</scan:MinWidth><scan:MaxWidth>\(platenWidth)</scan:MaxWidth>
    <scan:MinHeight>16</scan:MinHeight><scan:MaxHeight>\(platenHeight)</scan:MaxHeight>
    <scan:MaxScanRegions>1</scan:MaxScanRegions>
    <scan:SettingProfiles><scan:SettingProfile>
      <scan:ColorModes><scan:ColorMode>Grayscale8</scan:ColorMode><scan:ColorMode>RGB24</scan:ColorMode></scan:ColorModes>
      <scan:DocumentFormats><pwg:DocumentFormat>image/jpeg</pwg:DocumentFormat><scan:DocumentFormatExt>image/jpeg</scan:DocumentFormatExt></scan:DocumentFormats>
      <scan:SupportedResolutions><scan:DiscreteResolutions>
        \(resolutionCapabilities)
      </scan:DiscreteResolutions></scan:SupportedResolutions>
    </scan:SettingProfile></scan:SettingProfiles>
    <scan:SupportedIntents><scan:Intent>Document</scan:Intent><scan:Intent>Preview</scan:Intent></scan:SupportedIntents>
    <scan:MaxOpticalXResolution>600</scan:MaxOpticalXResolution><scan:MaxOpticalYResolution>600</scan:MaxOpticalYResolution>
  </scan:PlatenInputCaps></scan:Platen>
</scan:ScannerCapabilities>
"""

private enum ScanMode: String {
    case grayscale = "Grayscale8"
    case color = "RGB24"

    var argument: String { self == .color ? "rgb" : "gray" }
    var channels: Int { self == .color ? 3 : 1 }
    var netpbmMagic: String { self == .color ? "P6" : "P5" }
    var colorSpace: CGColorSpace? {
        self == .color ? CGColorSpace(name: CGColorSpace.sRGB) : CGColorSpaceCreateDeviceGray()
    }
}

private struct ScanRegion {
    let dpi: Int
    let mode: ScanMode
    let imageRect: CGRect
    var imageWidth: Int { platenWidth * dpi / 300 }
    var imageHeight: Int { platenHeight * dpi / 300 }

    init?(settings: Data) {
        let xml = String(decoding: settings, as: UTF8.self)
        guard xml.range(of: "<([A-Za-z0-9_]+:)?ScanSettings[ >]", options: .regularExpression) != nil,
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { return nil }
        func tag(_ name: String) -> String? {
            let pattern = "<(?:[A-Za-z0-9_]+:)?\(name)>([^<]*)</"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
                  let range = Range(match.range(at: 1), in: xml) else { return nil }
            return xml[range].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let xResolution = tag("XResolution")
        let yResolution = tag("YResolution")
        guard let dpi = Int(xResolution ?? yResolution ?? "150"), resolutions.contains(dpi),
              yResolution == nil || Int(yResolution ?? "") == dpi,
              let mode = ScanMode(rawValue: tag("ColorMode") ?? ScanMode.grayscale.rawValue) else { return nil }
        if let source = tag("InputSource"), !["Platen", "Flatbed"].contains(source) { return nil }
        if let format = tag("DocumentFormatExt") ?? tag("DocumentFormat"), format != "image/jpeg" { return nil }
        func number(_ name: String, fallback: Int, maximum: Int) -> Int? {
            guard let value = tag(name) else { return fallback }
            guard let n = Int(value), n >= 0, n <= maximum else { return nil }
            return n
        }
        guard let x = number("XOffset", fallback: 0, maximum: platenWidth - 1),
              let y = number("YOffset", fallback: 0, maximum: platenHeight - 1),
              let w = number("Width", fallback: platenWidth - x, maximum: platenWidth + 4),
              let h = number("Height", fallback: platenHeight - y, maximum: platenHeight + 4) else { return nil }
        let left = x * dpi / 300
        let top = y * dpi / 300
        let right = min(x + w, platenWidth) * dpi / 300
        let bottom = min(y + h, platenHeight) * dpi / 300
        guard w > 0, h > 0, right > left, bottom > top else { return nil }
        self.dpi = dpi
        self.mode = mode
        imageRect = CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}

private func capture(region: ScanRegion, binary: URL) throws -> Data {
    let process = Process()
    let output = Pipe()
    process.executableURL = binary
    process.arguments = [String(region.dpi), region.mode.argument]
    process.standardOutput = output
    process.standardError = FileHandle.standardError
    try process.run()
    let pixels = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let header = Data("\(region.mode.netpbmMagic)\n\(region.imageWidth) \(region.imageHeight)\n255\n".utf8)
    let rowBytes = region.imageWidth * region.mode.channels
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "M1520D USB capture", code: Int(process.terminationStatus))
    }
    guard pixels.count == header.count + rowBytes * region.imageHeight,
          pixels.starts(with: header), let provider = CGDataProvider(data: Data(pixels.dropFirst(header.count)) as CFData),
          let space = region.mode.colorSpace,
          let flatbed = CGImage(width: region.imageWidth, height: region.imageHeight, bitsPerComponent: 8,
                                bitsPerPixel: region.mode.channels * 8, bytesPerRow: rowBytes, space: space,
                                bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false,
                                intent: .defaultIntent), let image = flatbed.cropping(to: region.imageRect) else {
        throw NSError(domain: "M1520D scan", code: 1)
    }
    let jpeg = NSMutableData()
    guard let writer = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) else {
        throw NSError(domain: "M1520D JPEG", code: 2)
    }
    CGImageDestinationAddImage(writer, image, [kCGImagePropertyDPIWidth: region.dpi, kCGImagePropertyDPIHeight: region.dpi,
                                               kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(writer) else { throw NSError(domain: "M1520D JPEG", code: 3) }
    return jpeg as Data
}

private final class ScanService {
    private final class Job {
        let id = UUID().uuidString.lowercased()
        let time = Date()
        var state = "Processing"
        var image: Data?
        var delivered = false
    }
    private let condition = NSCondition()
    private let binary: URL
    private var jobs: [String: Job] = [:]
    private var busy = false

    init(binary: URL) { self.binary = binary }

    func respond(_ request: HTTPRequest) -> HTTPResponse {
        // XML content types are required so a browser's cross-origin form posts cannot trigger a scan.
        guard request.headers["origin"] == nil else { return .empty(400) }
        switch (request.method, request.path) {
        case ("GET", "/eSCL/ScannerCapabilities"): return .xml(capabilities)
        case ("GET", "/eSCL/ScannerStatus"): return .xml(status())
        case ("POST", "/eSCL/ScanJobs"):
            let type = request.headers["content-type"]?.split(separator: ";").first?.lowercased()
            guard ["text/xml", "application/xml"].contains(type ?? ""),
                  let region = ScanRegion(settings: request.body) else { return .empty(400) }
            condition.lock()
            guard !busy else { condition.unlock(); return .empty(503) }
            jobs = jobs.filter { Date().timeIntervalSince($0.value.time) < 180 }
            busy = true
            let job = Job()
            jobs[job.id] = job
            condition.unlock()
            DispatchQueue.global(qos: .userInitiated).async {
                let image: Data?
                do {
                    image = try capture(region: region, binary: self.binary)
                } catch {
                    log("Capture failed: \(error.localizedDescription)")
                    image = nil
                }
                self.condition.lock()
                if job.state == "Processing" {
                    job.image = image
                    job.state = image == nil ? "Aborted" : "Completed"
                }
                self.busy = false
                self.condition.broadcast()
                self.condition.unlock()
            }
            return HTTPResponse(status: 201, headers: [("Location", "/eSCL/ScanJobs/\(job.id)")])
        default:
            let path = request.path.split(separator: "/")
            guard path.count >= 3, path[0] == "eSCL", path[1] == "ScanJobs" else { return .empty(404) }
            condition.lock()
            defer { condition.unlock() }
            guard let job = jobs[String(path[2])] else { return .empty(404) }
            if request.method == "DELETE", path.count == 3 {
                job.state = "Canceled"
                job.image = nil
                condition.broadcast()
                return .empty(200)
            }
            guard request.method == "GET", path.count == 4, path[3] == "NextDocument" else { return .empty(404) }
            let deadline = Date().addingTimeInterval(110)
            while job.state == "Processing" && condition.wait(until: deadline) {}
            if job.state == "Processing" { return .empty(503) }
            guard let image = job.image else { return .empty(404) }
            job.image = nil
            job.delivered = true
            return HTTPResponse(status: 200, headers: [("Content-Type", "image/jpeg")], body: image)
        }
    }

    private func status() -> String {
        condition.lock()
        defer { condition.unlock() }
        jobs = jobs.filter { Date().timeIntervalSince($0.value.time) < 180 }
        let entries = jobs.values.map { job in
            """
            <scan:JobInfo><pwg:JobUri>/eSCL/ScanJobs/\(job.id)</pwg:JobUri><pwg:JobUuid>\(job.id)</pwg:JobUuid>
            <pwg:JobState>\(job.state)</pwg:JobState><pwg:ImagesCompleted>\(job.state == "Completed" ? 1 : 0)</pwg:ImagesCompleted>
            <pwg:ImagesToTransfer>\(job.state == "Completed" && !job.delivered ? 1 : 0)</pwg:ImagesToTransfer></scan:JobInfo>
            """
        }.joined()
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScannerStatus \(xmlNamespaces)><pwg:Version>2.63</pwg:Version>
        <pwg:State>\(busy ? "Processing" : "Idle")</pwg:State><scan:Jobs>\(entries)</scan:Jobs></scan:ScannerStatus>
        """
    }
}

let tool = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    .deletingLastPathComponent().appendingPathComponent("m1520d-capture")
guard FileManager.default.isExecutableFile(atPath: tool.path) else {
    log("The M1520D capture executable is missing.")
    exit(1)
}
private let service = ScanService(binary: tool)
let server = try HTTPServer(port: port, handler: service.respond)
server.start()
let dns = try advertise()
DispatchQueue.global().async {
    while DNSServiceProcessResult(dns) == kDNSServiceErr_NoError {}
    DNSServiceRefDeallocate(dns)
    exit(1)
}
dispatchMain()
