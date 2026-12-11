import Darwin
import Foundation

/// Serves the loopback socket owned by launchd and releases it after inactivity.
final class ActivatedHTTPServer {
    private let listener: Int32
    private let source: DispatchSourceRead
    private let idleTimer: DispatchSourceTimer
    private let queue = DispatchQueue(label: "m1520d.scanner.connections", attributes: .concurrent)
    private let handler: HTTPServer.Handler
    private let working: () -> Bool
    private var connections = 0
    private var lastActivity = DispatchTime.now()
    private let idleSeconds: UInt64 = 12

    init(port: UInt16, handler: @escaping HTTPServer.Handler, working: @escaping () -> Bool) throws {
        let placeholder = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        defer { placeholder.deallocate() }
        var sockets = placeholder
        var count = 0
        let result = launch_activate_socket("Listener", &sockets, &count)
        guard result == 0, sockets != placeholder else { throw Self.socketError(result) }
        defer { free(sockets) }
        guard count == 1, Self.isLoopback(sockets[0], port: port) else {
            for index in 0..<count { close(sockets[index]) }
            throw Self.socketError(EINVAL)
        }

        listener = sockets[0]
        self.handler = handler
        self.working = working
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        idleTimer = DispatchSource.makeTimerSource(queue: .main)
    }

    func start() {
        source.setEventHandler { self.acceptConnection() }
        source.resume()
        idleTimer.setEventHandler { [weak self] in self?.exitIfIdle() }
        idleTimer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        idleTimer.resume()
        log("activated scanner on loopback")
    }

    private func acceptConnection() {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        guard connections < HTTPServer.maxConnections else {
            close(client)
            return
        }
        connections += 1
        queue.async {
            defer {
                close(client)
                DispatchQueue.main.async {
                    self.connections -= 1
                    self.lastActivity = .now()
                }
            }
            self.handle(client)
        }
    }

    private func handle(_ client: Int32) {
        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var deadline = DispatchTime.now() + HTTPServer.idleTimeout
        var buffer = Data()
        var bytes = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            switch HTTPServer.parse(buffer) {
            case .request(let request, let remaining):
                let keepAlive = request.keepAlive
                guard write(handler(request), to: client, keepAlive: keepAlive), keepAlive else { return }
                buffer = remaining
                deadline = .now() + HTTPServer.idleTimeout
            case .error(let status):
                _ = write(.empty(status), to: client, keepAlive: false)
                return
            case .incomplete:
                guard setTimeout(client, SO_RCVTIMEO, deadline: deadline) else { return }
                let count = recv(client, &bytes, bytes.count, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return }
                buffer.append(contentsOf: bytes[..<count])
            }
        }
    }

    private func write(_ response: HTTPResponse, to client: Int32, keepAlive: Bool) -> Bool {
        let deadline = DispatchTime.now() + HTTPServer.sendTimeout
        let sent = sendAll(response.wireHeaders(keepAlive: keepAlive), to: client, deadline: deadline) &&
            sendAll(response.body, to: client, deadline: deadline)
        response.onSent?(sent)
        return sent
    }

    private func setTimeout(_ client: Int32, _ option: Int32, deadline: DispatchTime) -> Bool {
        let now = DispatchTime.now()
        guard now < deadline else { return false }
        let remaining = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000 + 1
        var timeout = timeval(tv_sec: Int(remaining / 1_000_000), tv_usec: Int32(remaining % 1_000_000))
        return setsockopt(client, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
    }

    private func sendAll(_ data: Data, to client: Int32, deadline: DispatchTime) -> Bool {
        if data.isEmpty { return true }
        return data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                guard setTimeout(client, SO_SNDTIMEO, deadline: deadline) else { return false }
                let count = send(client, bytes.baseAddress! + sent, bytes.count - sent, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    private func exitIfIdle() {
        if connections != 0 || working() {
            lastActivity = .now()
            return
        }
        if DispatchTime.now().uptimeNanoseconds - lastActivity.uptimeNanoseconds >= idleSeconds * 1_000_000_000 {
            close(listener)
            exit(0)
        }
    }

    private static func isLoopback(_ socket: Int32, port: UInt16) -> Bool {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        return result == 0 && address.sin_family == sa_family_t(AF_INET) &&
            address.sin_addr.s_addr == UInt32(INADDR_LOOPBACK).bigEndian && address.sin_port == port.bigEndian
    }

    private static func socketError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
