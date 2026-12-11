import Foundation

let scannerName = "Lenovo M1520D Native Scanner"
let scannerID = "942ea7fe-284b-4c12-ad32-655e5a8924d1"
private let xmlNamespaces = """
xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm"
"""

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
  <pwg:MakeAndModel>\(scannerName)</pwg:MakeAndModel>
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

private final class SettingsParser: NSObject, XMLParserDelegate {
    private static let scan = "http://schemas.hp.com/imaging/escl/2011/05/03"
    private static let pwg = "http://www.pwg.org/schemas/2010/12/sm"
    private static let fields: Set<String> = ["XResolution", "YResolution", "ColorMode", "InputSource",
        "DocumentFormatExt", "DocumentFormat", "XOffset", "YOffset", "Width", "Height", "Threshold"]
    private var depth = 0
    private var field: String?
    private var value = ""
    private var regions = 0
    private var values: [String: String] = [:]

    static func parse(_ settings: Data) -> [String: String]? {
        guard let xml = String(data: settings, encoding: .utf8), !xml.contains("\0"),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { return nil }
        let reader = SettingsParser()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = reader
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        return parser.parse() ? reader.values : nil
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let namespace = namespaceURI ?? ""
        if depth == 0 {
            guard name == "ScanSettings", namespace.isEmpty || namespace == Self.scan else {
                parser.abortParsing()
                return
            }
        }
        guard field == nil, depth < 24 else {
            parser.abortParsing()
            return
        }
        let standard = namespace.isEmpty || namespace == Self.scan || namespace == Self.pwg
        if standard && name == "ScanRegion" {
            regions += 1
            if regions > 1 { parser.abortParsing(); return }
        }
        if standard && Self.fields.contains(name) {
            guard values[name] == nil else { parser.abortParsing(); return }
            field = name
            value = ""
        }
        depth += 1
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if field != nil { value += string }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if let string = String(data: data, encoding: .utf8) { self.parser(parser, foundCharacters: string) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if field == name {
            values[name] = value.trimmingCharacters(in: .whitespacesAndNewlines)
            field = nil
        }
        depth -= 1
    }
}

private extension ScanRegion {
    init?(settings: Data) {
        guard let values = SettingsParser.parse(settings) else { return nil }
        func tag(_ name: String) -> String? { values[name] }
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

final class ScanService {
    typealias CaptureImage = (ScanRegion, @escaping () -> Bool) throws -> Data

    private enum State: String {
        case processing = "Processing", completed = "Completed", aborted = "Aborted", canceled = "Canceled"
    }

    private final class Job {
        let id = UUID().uuidString.lowercased()
        let format: ScanImageFormat
        let finished = DispatchGroup()
        var state = State.processing
        var expiresAt = DispatchTime.distantFuture
        var image: Data?
        var delivery: DispatchWorkItem?
        var expired = false
        var scanned = false

        init(format: ScanImageFormat) {
            self.format = format
            finished.enter()
        }

        func finish(_ state: State, expiresAt: DispatchTime) {
            self.state = state
            self.expiresAt = expiresAt
            finished.leave()
        }
    }
    private let lock = NSLock()
    private let captureImage: CaptureImage
    private var jobs: [String: Job] = [:]
    private var active: Job?

    private let resultLifetime: DispatchTimeInterval
    private let historyLifetime = DispatchTimeInterval.seconds(30)
    private let pendingByteLimit = 32 * 1024 * 1024

    convenience init(binary: URL) {
        self.init { region, shouldCancel in
            // DELETE already wakes the client. Keep reporting Processing
            // until the capture worker has actually released the platen.
            try capture(region: region, binary: binary, waitForRelease: true, shouldCancel: shouldCancel)
        }
    }

    init(resultLifetime: DispatchTimeInterval = .seconds(180), captureImage: @escaping CaptureImage) {
        self.captureImage = captureImage
        self.resultLifetime = resultLifetime
    }

    var hasPendingWork: Bool {
        lock.withLock {
            pruneExpired()
            return active != nil || jobs.values.contains { $0.image != nil || $0.expired }
        }
    }

    func respond(_ request: HTTPRequest) -> HTTPResponse {
        // XML content types are required so a browser's cross-origin form posts cannot trigger a scan.
        guard request.headers["origin"] == nil else { return .empty(400) }
        switch (request.method, request.path) {
        case ("GET", "/eSCL/ScannerCapabilities"): return .xml(capabilities)
        case ("GET", "/eSCL/ScannerStatus"): return .xml(status())
        case ("POST", "/eSCL/ScanJobs"):
            let type = request.headers["content-type"]?.split(separator: ";", maxSplits: 1,
                omittingEmptySubsequences: false).first?.trimmingCharacters(in: .whitespaces).lowercased()
            guard ["text/xml", "application/xml"].contains(type ?? ""),
                  let region = ScanRegion(settings: request.body) else {
                return .empty(400)
            }
            let (job, rejection) = lock.withLock { () -> (Job?, String) in
                pruneExpired()
                guard active == nil else { return (nil, "A scan is still in progress.") }
                // Permit a second scan when the previous image is small. Its
                // size plus one full capture is the maximum image storage.
                let pending = jobs.values.compactMap { $0.image?.count }
                guard pending.count < 2, pending.reduce(0, +) <= pendingByteLimit else {
                    return (nil, "Previous scan results are still available. Retrieve or cancel them before starting another scan.")
                }
                if jobs.count >= 32,
                   let oldest = jobs.values.filter({ $0.image == nil }).min(by: { $0.expiresAt < $1.expiresAt }) {
                    jobs.removeValue(forKey: oldest.id)
                }
                let job = Job(format: region.format)
                jobs[job.id] = job
                active = job
                return (job, "")
            }
            guard let job else { return .message(503, rejection, retry: true) }
            DispatchQueue.global(qos: .userInitiated).async {
                let image: Data?
                do {
                    image = try self.captureImage(region) {
                        self.lock.withLock { job.state == .canceled }
                    }
                } catch is CancellationError {
                    image = nil
                } catch {
                    log("Capture failed: \(error.localizedDescription)")
                    image = nil
                }
                self.lock.withLock {
                    if job.state == .processing {
                        job.image = image
                        job.scanned = image != nil
                        let deadline = DispatchTime.now() + (image == nil ? self.historyLifetime : self.resultLifetime)
                        job.finish(image == nil ? .aborted : .completed, expiresAt: deadline)
                        self.schedulePrune(at: deadline)
                    }
                    self.active = nil
                }
            }
            return HTTPResponse(status: 201, headers: [("Location", "/eSCL/ScanJobs/\(job.id)")])
        default:
            let path = request.path.split(separator: "/", omittingEmptySubsequences: false)
            guard path.count >= 4, path[0].isEmpty,
                  path[1] == "eSCL", path[2] == "ScanJobs" else { return .empty(404) }
            let id = String(path[3])
            if request.method == "DELETE", path.count == 4 {
                return lock.withLock {
                    pruneExpired()
                    guard let job = jobs[id] else { return .empty(404) }
                    if job.state == .processing {
                        job.finish(.canceled, expiresAt: .now() + historyLifetime)
                    } else if job.image != nil {
                        job.state = .canceled
                        if job.delivery == nil { job.image = nil }
                        job.expiresAt = .now() + historyLifetime
                    }
                    return .empty(200)
                }
            }
            guard request.method == "GET", path.count == 5, path[4] == "NextDocument" else { return .empty(404) }
            let job = lock.withLock {
                pruneExpired()
                return jobs[id]
            }
            guard let job else { return .empty(404) }
            guard job.finished.wait(timeout: .now() + .seconds(110)) == .success else {
                return .message(503, "The scan is still in progress.", retry: true)
            }
            // A client can receive the last bytes before the transport reports
            // completion. Give that callback time to clear the delivered page.
            if let delivery = lock.withLock({ job.delivery }) {
                _ = delivery.wait(timeout: .now() + .milliseconds(250))
            }
            return lock.withLock {
                pruneExpired()
                if job.expired { return .message(410, "The scan result expired before retrieval. Scan the document again.") }
                guard job.state != .canceled, let image = job.image else { return .empty(404) }
                guard job.delivery == nil else {
                    return .message(503, "This scan result is already being transferred.", retry: true)
                }
                let delivery = DispatchWorkItem {}
                job.delivery = delivery
                return HTTPResponse(status: 200, headers: [("Content-Type", job.format.rawValue), ("Cache-Control", "no-store")],
                                    body: image, onSent: { [weak self, weak job] sent in
                    guard let self, let job else { return }
                    self.lock.withLock {
                        guard job.delivery === delivery else { return }
                        if sent || job.state == .canceled { job.image = nil }
                        job.delivery = nil
                        self.pruneExpired()
                        delivery.perform()
                    }
                })
            }
        }
    }

    private func schedulePrune(at deadline: DispatchTime) {
        DispatchQueue.global().asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.pruneExpired() }
        }
    }

    private func pruneExpired() {
        let now = DispatchTime.now()
        jobs = jobs.filter { _, job in
            if job === active || job.delivery != nil || job.expiresAt > now { return true }
            guard job.image != nil else { return false }
            job.image = nil
            job.expired = true
            job.state = .aborted
            job.expiresAt = now + historyLifetime
            return true
        }
    }

    private func status() -> String {
        lock.lock()
        defer { lock.unlock() }
        pruneExpired()
        let entries = jobs.values.map { job in
            let reason = job.expired ? "<pwg:JobStateReasons><pwg:JobStateReason>AbortedBySystem</pwg:JobStateReason></pwg:JobStateReasons>" : ""
            return """
            <scan:JobInfo><pwg:JobUri>/eSCL/ScanJobs/\(job.id)</pwg:JobUri><pwg:JobUuid>\(job.id)</pwg:JobUuid>
            <pwg:JobState>\(job.state.rawValue)</pwg:JobState>\(reason)<pwg:ImagesCompleted>\(job.scanned ? 1 : 0)</pwg:ImagesCompleted>
            <pwg:ImagesToTransfer>\(job.image != nil ? 1 : 0)</pwg:ImagesToTransfer></scan:JobInfo>
            """
        }.joined()
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScannerStatus \(xmlNamespaces)><pwg:Version>2.63</pwg:Version>
        <pwg:State>\(active != nil ? "Processing" : "Idle")</pwg:State><scan:Jobs>\(entries)</scan:Jobs></scan:ScannerStatus>
        """
    }
}
