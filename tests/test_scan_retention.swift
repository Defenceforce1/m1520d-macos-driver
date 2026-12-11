import Foundation

@main
struct ScanRetentionTest {
    private static let jobs = "/eSCL/ScanJobs"
    private static let status = "/eSCL/ScannerStatus"
    private static let settings = Data("<ScanSettings><XResolution>75</XResolution></ScanSettings>".utf8)

    static func main() throws {
        try checkCancelledWorker()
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
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) { retry.onSent?(true) }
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

    private static func checkCancelledWorker() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let helper = folder.appendingPathComponent("mock-" + UUID().uuidString)
        defer {
            try? files.removeItem(at: files.temporaryDirectory
                .appendingPathComponent("io.github.m1520d.\(helper.lastPathComponent).draining"))
        }
        let script = """
        #!/bin/sh
        cd "${0%/*}" || exit 1
        touch started
        cat >/dev/null
        touch draining
        for i in 1 2 3 4 5; do
            test -f release && exit 24
            sleep 1
        done
        exit 1
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let service = ScanService(binary: helper)
        let job = accepted(service)
        func awaitState(_ ready: () -> Bool) {
            let deadline = DispatchTime.now() + .seconds(4)
            while !ready() && DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            precondition(ready())
        }
        awaitState { files.fileExists(atPath: folder.appendingPathComponent("started").path) }
        precondition(call(service, "DELETE", job).status == 200)
        precondition(call(service, "GET", job + "/NextDocument").status == 404)
        awaitState { files.fileExists(atPath: folder.appendingPathComponent("draining").path) }
        precondition(service.hasPendingWork && call(service, "POST", jobs).status == 503)
        try Data().write(to: folder.appendingPathComponent("release"))
        awaitState { !service.hasPendingWork }
        print("eSCL cancellation acknowledged; platen stays busy until helper release: OK")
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
