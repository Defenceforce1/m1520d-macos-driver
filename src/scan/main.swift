import Foundation
import dnssd

private let name = "Lenovo M1520D Native Scanner"
private let scannerID = "942ea7fe-284b-4c12-ad32-655e5a8924d1"
private let port: UInt16 = 18632
private let xmlNamespaces = """
xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm"
"""

private func advertise() throws -> DNSServiceRef {
    let strings = ["txtvers=1", "vers=2.63", "rs=eSCL", "ty=\(name)", "uuid=\(scannerID)",
                   "pdl=image/jpeg,image/png", "cs=color,grayscale,binary", "is=platen", "duplex=F"]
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

private let documentFormats = ScanImageFormat.allCases.map { format in
    "<pwg:DocumentFormat>\(format.rawValue)</pwg:DocumentFormat><scan:DocumentFormatExt>\(format.rawValue)</scan:DocumentFormatExt>"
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
      <scan:ColorModes><scan:ColorMode>Grayscale8</scan:ColorMode><scan:ColorMode>RGB24</scan:ColorMode><scan:ColorMode>BlackAndWhite1</scan:ColorMode></scan:ColorModes>
      <scan:DocumentFormats>\(documentFormats)</scan:DocumentFormats>
      <scan:SupportedResolutions><scan:DiscreteResolutions>
        \(resolutionCapabilities)
      </scan:DiscreteResolutions></scan:SupportedResolutions>
    </scan:SettingProfile></scan:SettingProfiles>
    <scan:SupportedIntents><scan:Intent>Document</scan:Intent><scan:Intent>Preview</scan:Intent></scan:SupportedIntents>
    <scan:MaxOpticalXResolution>1200</scan:MaxOpticalXResolution><scan:MaxOpticalYResolution>600</scan:MaxOpticalYResolution>
  </scan:PlatenInputCaps></scan:Platen>
</scan:ScannerCapabilities>
"""

private extension ScanRegion {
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
              let outputDPIY = Int(yResolution ?? String(dpi)),
              let mode = ScanMode(rawValue: tag("ColorMode") ?? ScanMode.grayscale.rawValue) else { return nil }
        if let source = tag("InputSource"), !["Platen", "Flatbed"].contains(source) { return nil }
        let mimeType = tag("DocumentFormatExt") ?? tag("DocumentFormat") ?? ScanImageFormat.jpeg.rawValue
        guard let format = ScanImageFormat(rawValue: mimeType) else { return nil }
        func number(_ name: String, fallback: Int, maximum: Int) -> Int? {
            guard let value = tag(name) else { return fallback }
            guard let n = Int(value), n >= 0, n <= maximum else { return nil }
            return n
        }
        guard let x = number("XOffset", fallback: 0, maximum: platenWidth - 1),
              let y = number("YOffset", fallback: 0, maximum: platenHeight - 1),
              let w = number("Width", fallback: platenWidth - x, maximum: platenWidth + 4),
              let h = number("Height", fallback: platenHeight - y, maximum: platenHeight + 4),
              let threshold = number("Threshold", fallback: 128, maximum: 255) else { return nil }
        self.init(dpi: dpi, mode: mode, format: format, x: x, y: y, width: w, height: h,
                  outputDPIY: outputDPIY, threshold: UInt8(threshold))
    }
}

private final class ScanService {
    private final class Job {
        let id = UUID().uuidString.lowercased()
        let time = Date()
        let format: ScanImageFormat
        var state = "Processing"
        var image: Data?
        var delivered = false

        init(format: ScanImageFormat) { self.format = format }
    }
    private let condition = NSCondition()
    private let binary: URL
    private var jobs: [String: Job] = [:]
    private var busy = false

    init(binary: URL) { self.binary = binary }

    var hasPendingWork: Bool {
        condition.lock()
        defer { condition.unlock() }
        return busy || jobs.values.contains {
            $0.image != nil && !$0.delivered && Date().timeIntervalSince($0.time) < 180
        }
    }

    func respond(_ request: HTTPRequest) -> HTTPResponse {
        // XML content types are required so a browser's cross-origin form posts cannot trigger a scan.
        guard request.headers["origin"] == nil else { return .empty(400) }
        switch (request.method, request.path) {
        case ("GET", "/eSCL/ScannerCapabilities"): return .xml(capabilities)
        case ("GET", "/eSCL/ScannerStatus"): return .xml(status())
        case ("POST", "/eSCL/ScanJobs"):
            let type = request.headers["content-type"]?.split(separator: ";").first?.lowercased()
            guard ["text/xml", "application/xml"].contains(type ?? ""),
                  let region = ScanRegion(settings: request.body) else {
                return .empty(400)
            }
            condition.lock()
            guard !busy else { condition.unlock(); return .empty(503) }
            jobs = jobs.filter { Date().timeIntervalSince($0.value.time) < 180 }
            busy = true
            let job = Job(format: region.format)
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
            return HTTPResponse(status: 200, headers: [("Content-Type", job.format.rawValue)], body: image)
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
if CommandLine.arguments.dropFirst() == ["activate"] {
    let activated = try ActivatedHTTPServer(port: port, handler: service.respond) { service.hasPendingWork }
    activated.start()
    dispatchMain()
}
let server = try HTTPServer(port: port, handler: service.respond)
server.start()
let dns = try advertise()
DispatchQueue.global().async {
    while DNSServiceProcessResult(dns) == kDNSServiceErr_NoError {}
    DNSServiceRefDeallocate(dns)
    exit(1)
}
dispatchMain()
