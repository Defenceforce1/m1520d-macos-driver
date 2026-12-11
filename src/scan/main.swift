import Foundation
import dnssd

private let port: UInt16 = 18632

private func advertise() throws -> DNSServiceRef {
    let strings = ["txtvers=1", "vers=2.63", "rs=eSCL", "ty=\(scannerName)", "uuid=\(scannerID)",
                   "pdl=image/jpeg,image/png", "cs=color,grayscale,binary", "is=platen", "duplex=F"]
    let txt = strings.flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) }
    var ref: DNSServiceRef?
    let result = txt.withUnsafeBytes { bytes in
        DNSServiceRegister(&ref, 0, kDNSServiceInterfaceIndexLocalOnly, scannerName, "_uscan._tcp", "local.",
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

guard let tool = Bundle.main.executableURL?.resolvingSymlinksInPath()
    .deletingLastPathComponent().appendingPathComponent("m1520d-capture"),
    FileManager.default.isExecutableFile(atPath: tool.path) else {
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
