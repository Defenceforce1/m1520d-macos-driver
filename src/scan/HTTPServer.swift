// Adapted from grk/brother-escl under the MIT license.
import Foundation
import Network
import OSLog

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]   // lower-cased keys
    let body: Data
    var keepAlive = true
}

struct HTTPResponse {
    var status: Int
    var headers: [(String, String)] = []
    var body = Data()
    var onSent: ((Bool) -> Void)?

    static func xml(_ s: String) -> HTTPResponse {
        HTTPResponse(status: 200, headers: [("Content-Type", "text/xml")], body: Data(s.utf8))
    }
    static func empty(_ status: Int) -> HTTPResponse { HTTPResponse(status: status) }

    static func message(_ status: Int, _ message: String, retry: Bool = false) -> HTTPResponse {
        var fields = [("Content-Type", "text/plain; charset=utf-8"), ("Cache-Control", "no-store")]
        if retry { fields.append(("Retry-After", "1")) }
        return HTTPResponse(status: status, headers: fields, body: Data((message + "\n").utf8))
    }

    func wireHeaders(keepAlive: Bool) -> Data {
        var head = "HTTP/1.1 \(self.status) \(self.reason)\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(self.body.count)\r\n"
        head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        return Data(head.utf8)
    }

    var reason: String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 410: return "Gone"
        case 413: return "Content Too Large"
        case 431: return "Request Header Fields Too Large"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}

/// Tiny HTTP/1.1 server on Network.framework, advertised via Bonjour.
/// Handlers may block (a scan takes tens of seconds), so each request runs on a concurrent queue.
/// Bind only to loopback. The scanner is intended for clients on this Mac.
final class HTTPServer {
    typealias Handler = (HTTPRequest) -> HTTPResponse

    static let maxHeaderBytes = 16 << 10
    static let maxBodyBytes = 64 << 10      // ScanSettings are ~1 KB
    static let maxConnections = 8
    static let idleTimeout: TimeInterval = 30
    static let sendTimeout: TimeInterval = 30

    private let listener: NWListener
    private let handler: Handler
    private let queue = DispatchQueue(label: "http", attributes: .concurrent)
    private let lock = NSLock()
    private var connections = 0

    init(port: UInt16, handler: @escaping Handler) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: parameters)
        self.handler = handler
    }

    func start() {
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: log("listening on port \(self?.listener.port?.rawValue ?? 0)")
            case .failed(let e): log("listener failed: \(e)"); exit(1)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.start(queue: queue)
    }

    private func accept(_ c: NWConnection) {
        lock.lock()
        let allowed = connections < Self.maxConnections
        if allowed { connections += 1 }
        lock.unlock()
        guard allowed else {
            log("too many connections; rejecting \(c.endpoint)")
            c.cancel()
            return
        }
        c.stateUpdateHandler = { [weak self, weak c] state in
            switch state {
            case .failed: c?.cancel()   // leads to .cancelled, counted there exactly once
            case .cancelled:
                if let self { self.lock.withLock { self.connections -= 1 } }
            default: break
            }
        }
        c.start(queue: queue)
        serve(c, buffer: Data())
    }

    private func serve(_ c: NWConnection, buffer: Data, inputClosed: Bool = false,
                       deadline: DispatchTime = .now() + HTTPServer.idleTimeout) {
        switch Self.parse(buffer) {
        case .request(let req, let rest):
            let resp = handler(req)
            send(resp, on: c, keepAlive: req.keepAlive && !inputClosed) {
                self.serve(c, buffer: rest)
            }
        case .error(let status):
            send(.empty(status), on: c, keepAlive: false) {}
        case .incomplete:
            guard !inputClosed, DispatchTime.now() < deadline else { c.cancel(); return }
            // Drop connections that sit idle (or trickle a request) for too long.
            let timeout = DispatchWorkItem { c.cancel() }
            queue.asyncAfter(deadline: deadline, execute: timeout)
            c.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { data, _, done, err in
                timeout.cancel()
                if err == nil, let data, !data.isEmpty {
                    self.serve(c, buffer: buffer + data, inputClosed: done, deadline: deadline)
                } else {
                    c.cancel()
                }
            }
        }
    }

    private func send(_ r: HTTPResponse, on c: NWConnection, keepAlive: Bool, next: @escaping () -> Void) {
        let timeout = DispatchWorkItem { c.cancel() }
        queue.asyncAfter(deadline: .now() + Self.sendTimeout, execute: timeout)
        let finish: (NWError?) -> Void = { err in
            timeout.cancel()
            r.onSent?(err == nil)
            if err != nil || !keepAlive { c.cancel() } else { next() }
        }
        let headers = r.wireHeaders(keepAlive: keepAlive)
        if r.body.isEmpty {
            c.send(content: headers, completion: .contentProcessed(finish))
        } else {
            c.send(content: headers, isComplete: false, completion: .contentProcessed { error in
                if let error { finish(error); return }
                c.send(content: r.body, completion: .contentProcessed(finish))
            })
        }
    }

    enum ParseResult {
        case request(HTTPRequest, rest: Data)
        case incomplete
        case error(Int)
    }

    static func parse(_ buf: Data) -> ParseResult {
        guard let end = buf.firstRange(of: Data("\r\n\r\n".utf8)) else {
            return buf.count > maxHeaderBytes ? .error(431) : .incomplete
        }
        guard end.lowerBound - buf.startIndex <= maxHeaderBytes else { return .error(431) }
        let lines = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
            .components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return .error(400) }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            guard let colon = l.firstIndex(of: ":") else { return .error(400) }
            let key = l[..<colon].lowercased()
            guard !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) ||
                "!#$%&'*+-.^_|~\u{60}".utf8.contains($0) }) else { return .error(400) }
            let value = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let previous = headers[key] {
                if ["content-length", "content-type", "transfer-encoding", "origin"].contains(key) {
                    return .error(400)
                }
                headers[key] = previous + "," + value
            } else {
                headers[key] = value
            }
        }
        if headers["transfer-encoding"] != nil { return .error(501) }   // chunked bodies unsupported
        var len = 0
        if let cl = headers["content-length"] {
            guard !cl.isEmpty, cl.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(cl) else {
                return .error(400)
            }
            guard n <= maxBodyBytes else { return .error(413) }
            len = n
        }
        let bodyStart = end.upperBound
        guard buf.endIndex - bodyStart >= len else { return .incomplete }
        let body = buf[bodyStart..<(bodyStart + len)]
        let path = String(parts[1]).components(separatedBy: "?")[0]
        let connection = (headers["connection"] ?? "").lowercased().split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let keepAlive = !connection.contains("close") &&
            (parts[2] == "HTTP/1.1" || connection.contains("keep-alive"))
        return .request(HTTPRequest(method: String(parts[0]), path: path, headers: headers, body: Data(body),
                                    keepAlive: keepAlive),
                        rest: Data(buf[(bodyStart + len)...]))
    }
}

private let scannerLog = Logger(subsystem: "io.github.m1520d.scanner", category: "eSCL")
private let scannerLogLock = NSLock()

func log(_ s: String) {
    scannerLog.info("\(s, privacy: .private)")
    scannerLogLock.withLock {
        FileHandle.standardError.write(Data("\(Date().ISO8601Format()) \(s)\n".utf8))
    }
}
