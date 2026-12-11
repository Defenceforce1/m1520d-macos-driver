import Foundation

@main
struct ScanRetentionTest {
    private static let jobs = "/eSCL/ScanJobs"
    private static let status = "/eSCL/ScannerStatus"
    private static let settings = Data("<ScanSettings><XResolution>75</XResolution></ScanSettings>".utf8)

    static func main() {
        let small = ScanService { _, _ in Data([1, 2, 3]) }
        let first = accepted(small)
        waitFor(small, first, toContain: "Completed")
        let second = accepted(small)
        waitFor(small, second, toContain: "Completed")

        let blocked = call(small, "POST", jobs)
        precondition(blocked.status == 503 && header(blocked, "Retry-After") == "1")
        precondition(String(decoding: blocked.body, as: UTF8.self).contains("Retrieve or cancel"))

        let interrupted = call(small, "GET", first + "/NextDocument")
        precondition(interrupted.body == Data([1, 2, 3]))
        precondition(header(interrupted, "Cache-Control") == "no-store")
        precondition(call(small, "GET", first + "/NextDocument").status == 503)
        interrupted.onSent?(false)
        let retry = call(small, "GET", first + "/NextDocument")
        precondition(retry.status == 200 && retry.body == interrupted.body)
        retry.onSent?(true)
        precondition(call(small, "GET", first + "/NextDocument").status == 404)

        let third = accepted(small)
        precondition(call(small, "DELETE", third).status == 200)
        let retained = call(small, "GET", second + "/NextDocument")
        precondition(retained.status == 200 && retained.body == interrupted.body)
        retained.onSent?(true)

        let large = ScanService { _, _ in Data(count: 33 * 1024 * 1024) }
        let largeJob = accepted(large)
        waitFor(large, largeJob, toContain: "Completed")
        precondition(call(large, "POST", jobs).status == 503)
        let sending = call(large, "GET", largeJob + "/NextDocument")
        precondition(sending.status == 200)
        precondition(call(large, "DELETE", largeJob).status == 200)
        precondition(call(large, "POST", jobs).status == 503)
        sending.onSent?(false)
        precondition(call(large, "GET", largeJob + "/NextDocument").status == 404)
        _ = accepted(large)

        let released = DispatchSemaphore(value: 0)
        let expiring = ScanService(resultLifetime: .milliseconds(500)) { _, _ in
            let count = 64 * 1024
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
            bytes.initializeMemory(as: UInt8.self, repeating: 0, count: count)
            return Data(bytesNoCopy: bytes, count: count, deallocator: .custom { pointer, _ in
                pointer.deallocate()
                released.signal()
            })
        }
        let expired = accepted(expiring)
        waitFor(expiring, expired, toContain: "Completed")
        // A foreground service must release the pixels even with no incoming HTTP traffic.
        precondition(released.wait(timeout: .now() + .seconds(3)) == .success)
        let gone = call(expiring, "GET", expired + "/NextDocument")
        precondition(gone.status == 410 && String(decoding: gone.body, as: UTF8.self).contains("expired"))
        waitFor(expiring, expired, toContain: "AbortedBySystem")
        _ = accepted(expiring)
        print("Scan retention: second result, bounded admission, failed-send retry, explicit cancellation and idle expiry: OK")
    }

    private static func call(_ service: ScanService, _ method: String, _ path: String) -> HTTPResponse {
        let body = method == "POST" ? settings : Data()
        let fields = method == "POST" ? ["content-type": "application/xml"] : [:]
        return service.respond(HTTPRequest(method: method, path: path, headers: fields, body: body))
    }

    private static func accepted(_ service: ScanService) -> String {
        let response = call(service, "POST", jobs)
        precondition(response.status == 201)
        return header(response, "Location")!
    }

    private static func header(_ response: HTTPResponse, _ name: String) -> String? {
        response.headers.first { $0.0 == name }?.1
    }

    private static func waitFor(_ service: ScanService, _ job: String, toContain value: String) {
        let deadline = DispatchTime.now() + .seconds(2)
        while DispatchTime.now() < deadline {
            let xml = String(decoding: call(service, "GET", status).body, as: UTF8.self)
            let entries = xml.components(separatedBy: "</scan:JobInfo>")
            if entries.contains(where: { $0.contains(job) && $0.contains(">\(value)<") }) { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
        preconditionFailure("Missing status \(value) for the mock job.")
    }
}
