import Darwin
import Foundation
import QuarkFSCore

struct SaveChannelTestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
func ssRequire(_ ok: Bool, _ description: String) throws {
    guard ok else { throw SaveChannelTestError(description) }
}
func ssUntil(_ condition: () -> Bool) -> Bool {
    let end = ContinuousClock.now.advanced(by: .seconds(5))
    repeat { if condition() { return true }; usleep(4_000) } while ContinuousClock.now < end
    return condition()
}
func ssFile(_ url: URL) throws -> [String: Any] {
    guard let o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        else { throw SaveChannelTestError("invalid discovery record") }
    return o
}
func ssFrame(_ bytes: Data) -> Data {
    var n = UInt32(bytes.count).bigEndian
    return withUnsafeBytes(of: &n) { Data($0) } + bytes
}
func ssRequest(_ token: String, id: String = "s", op: String = "status", version: Int = 1) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["protocolVersion": version, "requestId": id, "op": op, "token": token])
}
func ssKind(_ reply: [String: Any]) -> String? { (reply["error"] as? [String: Any])?["kind"] as? String }

final class SaveSmokeSocket {
    private(set) var fd: Int32
    init(_ url: URL, bindOnly: Bool = false) throws {
        fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SaveChannelTestError("fixture socket creation failed") }
        do {
            var yes: Int32 = 1, timeout = timeval(tv_sec: 7, tv_usec: 0)
            try ssRequire(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4) == 0, "fixture SO_NOSIGPIPE")
            try ssRequire(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0, "fixture read bound")
            try ssRequire(setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0, "fixture write bound")
            var addr = sockaddr_un()
            let bytes = Array(url.path.utf8CString)
            try ssRequire(bytes.count <= MemoryLayout.size(ofValue: addr.sun_path), "fixture socket path too long")
            addr.sun_family = sa_family_t(AF_UNIX)
            let length = socklen_t((MemoryLayout<sockaddr_un>.size - MemoryLayout.size(ofValue: addr.sun_path)) + bytes.count)
            addr.sun_len = UInt8(length)
            withUnsafeMutableBytes(of: &addr.sun_path) { target in bytes.withUnsafeBytes { target.copyBytes(from: $0) } }
            let ok = withUnsafePointer(to: &addr) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bindOnly ? Darwin.bind(fd, $0, length) : Darwin.connect(fd, $0, length)
            } }
            try ssRequire(ok == 0, "fixture connect/bind failed (errno \(errno))")
        } catch { finish(); throw error }
    }
    func finish() { if fd >= 0 { Darwin.close(fd); fd = -1 } }
    deinit { finish() }
    func write(_ data: Data, chunk: Int = 65_536, file: StaticString = #fileID, line: UInt = #line) throws {
        try data.withUnsafeBytes { bytes in
            var i = 0
            while i < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: i), min(chunk, bytes.count - i))
                if n < 0 && errno == EINTR { continue }
                try ssRequire(n > 0, "fixture write failed at \(file):\(line), errno \(errno), offset \(i)/\(bytes.count)")
                i += n
            }
        }
    }
    private func exact(_ size: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: size), i = 0
        while i < size {
            let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: i), size-i) }
            if n < 0 && errno == EINTR { continue }
            try ssRequire(n > 0, "expected a complete response")
            i += n
        }
        return Data(bytes)
    }
    func receive() throws -> [String: Any] {
        let n = try exact(4).reduce(0) { ($0 << 8) | Int($1) }
        try ssRequire((1...2_097_152).contains(n), "invalid response size")
        guard let o = try JSONSerialization.jsonObject(with: exact(n)) as? [String: Any] else {
            throw SaveChannelTestError("response is not a JSON envelope")
        }
        return o
    }
    func round(_ data: Data, chunk: Int = 65_536, file: StaticString = #fileID, line: UInt = #line) throws -> [String: Any] {
        try write(ssFrame(data), chunk: chunk, file: file, line: line); return try receive()
    }
    /// Verify the first result after stop is an actual EOF, never a response, reset, or socket timeout.
    func cleanEOF(by deadline: DispatchTime) -> Bool {
        while true {
            let end = deadline.uptimeNanoseconds, now = DispatchTime.now().uptimeNanoseconds
            guard end > now else { return false }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ms = Int32(min(UInt64(Int32.max), (end - now + 999_999) / 1_000_000))
            let ready = poll(&p, 1, ms)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return false }
            var byte: UInt8 = 0
            let n = recv(fd, &byte, 1, MSG_DONTWAIT)
            if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            return n == 0 && DispatchTime.now().uptimeNanoseconds <= end
        }
    }
    func isEOF() -> Bool {
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            return n == 0 || (n < 0 && errno == ECONNRESET)
        }
    }
}

/// The fixture receives logical read endpoints only, with no network capability or credential source.
final class SaveSocketStub: @unchecked Sendable {
    let lock = NSLock()
    private var held = false, stops: [CheckedContinuation<Void, Never>] = []
    private var large = false, emitted = 0
    var parked: Int { lock.withLock { stops.count } }
    var largeCount: Int { lock.withLock { emitted } }
    func hold() { lock.withLock { held = true } }
    func release() {
        let all = lock.withLock { held = false; let a = stops; stops.removeAll(); return a }
        for c in all { c.resume() }
    }
    func big(_ value: Bool) { lock.withLock { large = value } }
    func version() -> String {
        let add = lock.withLock { if large { emitted += 1 }; return large }
        return add ? String(repeating: "v", count: 1_500_000) : "fixture"
    }
    func response(_ endpoint: SaveShareEndpoint) async throws -> SaveShareFixtureResponse {
        let json: String
        switch endpoint {
        case .member: json = #"{"code":0,"status":200,"data":{"total_capacity":1000,"use_capacity":20}}"#
        case .accountInfo: json = #"{"success":true,"code":"OK","msg":"","data":{"user_id":"private-account-fixture"}}"#
        case .list:
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if held { stops.append(c); lock.unlock() } else { lock.unlock(); c.resume() }
            }
            json = #"{"code":0,"status":200,"data":{"list":[{"dir":true,"fid":"f1","file_name":"电影"}]}}"#
        }
        return .init(status: 200, body: Data(json.utf8))
    }
}
