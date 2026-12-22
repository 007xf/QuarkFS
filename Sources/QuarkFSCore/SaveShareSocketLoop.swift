import Darwin
import Foundation

/// A single poll loop owns all socket descriptors. The wake pipe carries no user
/// data: it lets lifecycle and completed operations interrupt the exact next deadline.
/// A slow provider never runs on this queue, and a stale completion cannot reuse a descriptor.
final class SaveShareSocketLoop: @unchecked Sendable {
    typealias Responder = @Sendable (SaveShareParsedRequest, SaveShareSession) async -> Data
    private enum Phase { case reading, processing, writing, draining }
    private final class Client {
        let fd: Int32, session: SaveShareSession, rejected: Bool
        var deadline: Double?, phase: Phase = .reading, input = Data(), expected: Int?
        var output = Data(), offset = 0, closeAfterWrite = false, disabled = false
        var requestId = "", op: Task<Void, Never>?
        /// Such an answer is never replaced: what was sent has happened, whatever
        /// becomes of the switch. A write that was not sent says so itself, at once.
        var isWrite = false
        init(_ fd: Int32, _ session: SaveShareSession, _ deadline: Double, rejected: Bool) {
            self.fd = fd; self.session = session; self.deadline = deadline; self.rejected = rejected
        }
    }
    private let limits: SaveShareLimits, responder: Responder
    private let lock = NSLock(), stopped = DispatchSemaphore(value: 0)
    private let wakeRead: Int32, wakeWrite: Int32
    private var inbox: [() -> Void] = [], inboxClosed = false
    // The worker alone may touch state below this point.
    private var exiting = false, listener: Int32 = -1, session: SaveShareSession?
    private var clients: [Int32: Client] = [:]
    private var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

    init(limits: SaveShareLimits, responder: @escaping Responder) throws {
        self.limits = limits; self.responder = responder
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw SaveSocketPOSIX.failure() }
        do { try SaveSocketPOSIX.flags(fds[0]); try SaveSocketPOSIX.flags(fds[1]) }
        catch { close(fds[0]); close(fds[1]); throw error }
        wakeRead = fds[0]; wakeWrite = fds[1]
        DispatchQueue(label: "QuarkFS.SaveShare.socket").async { self.run() }
    }
    @discardableResult private func enqueue(_ operation: @escaping () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !inboxClosed else { return false }
        let wake = inbox.isEmpty
        inbox.append(operation)
        if wake {
            var byte: UInt8 = 1
            while Darwin.write(wakeWrite, &byte, 1) < 0 && errno == EINTR {}
            // EAGAIN means another still-pending wake is already readable.
        }
        return true
    }
    private func perform(_ operation: @escaping () -> Void) {
        let done = DispatchSemaphore(value: 0)
        if enqueue({ operation(); done.signal() }) { done.wait() }
    }
    func attach(fd: Int32, session: SaveShareSession) {
        perform { self.listener = fd; self.session = session }
    }
    func detach(quitting: Bool) {
        perform { self.detachOnLoop(quitting: quitting) }
    }
    func finish() {
        perform {
            self.lock.withLock { self.inboxClosed = true }
            self.exiting = true
            self.detachOnLoop(quitting: true)
        }
        stopped.wait()
    }
    private func detachOnLoop(quitting: Bool) {
        session?.disable()
        session = nil
        if listener >= 0 { close(listener); listener = -1 }
        for c in Array(clients.values) {
            if quitting || c.rejected { drop(c); continue }
            if c.disabled { continue }
            c.disabled = true
            switch c.phase {
            case .reading:
                if c.input.isEmpty { drop(c) } else { c.closeAfterWrite = true }
            case .processing:
                if c.isWrite { continue }
                c.op?.cancel()
                c.op = nil
                writeResponse(SaveShareWire.error(.entryDisabled, requestId: c.requestId), to: c, thenClose: true)
            case .writing:
                // Bytes already written belong to the completed operation; don't splice two frames.
                if c.offset == 0, !c.isWrite {
                    writeResponse(SaveShareWire.error(.entryDisabled, requestId: c.requestId), to: c, thenClose: true)
                } else { c.closeAfterWrite = true }
            case .draining: break
            }
        }
    }
    private func drop(_ c: Client) {
        guard clients[c.fd] === c else { return }
        clients.removeValue(forKey: c.fd)
        c.op?.cancel(); c.op = nil
        close(c.fd)
    }
    private func processInbox() {
        var bytes = [UInt8](repeating: 0, count: 256)
        while true {
            let n = Darwin.read(wakeRead, &bytes, bytes.count)
            if n > 0 || (n < 0 && errno == EINTR) { continue }
            break
        }
        let work = lock.withLock { let batch = inbox; inbox.removeAll(); return batch }
        for f in work { f() }
    }
    private func run() {
        defer { close(wakeRead); close(wakeWrite); stopped.signal() }
        while !exiting {
            let oldSession = session, oldListener = listener, snapshot = Array(clients.values)
            // Bound rejected descriptors as well: excess connections wait in the listen backlog.
            let accepts = listener >= 0 && snapshot.filter(\.rejected).count < 4
            var p = [pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
            if accepts { p.append(pollfd(fd: listener, events: Int16(POLLIN), revents: 0)) }
            let pending = snapshot.filter { $0.phase != .processing }
            for c in pending {
                p.append(pollfd(fd: c.fd, events: c.phase == .writing ? Int16(POLLOUT) : Int16(POLLIN), revents: 0))
            }
            let deadline = snapshot.compactMap(\.deadline).min()
            let millis = deadline.map { Int32(min(Double(Int32.max), max(0, ceil(($0 - now) * 1000)))) } ?? -1
            let n = p.withUnsafeMutableBufferPointer { poll($0.baseAddress, nfds_t($0.count), millis) }
            if n < 0 && errno == EINTR { continue }
            if p[0].revents != 0 { processInbox() }
            if exiting { break }
            let time = now
            for c in snapshot where clients[c.fd] === c {
                if let d = c.deadline, d <= time { drop(c) }
            }
            // Reap peers which closed in this poll batch before assigning slots to fresh arrivals.
            let base = accepts ? 2 : 1
            for (i, c) in pending.enumerated() where clients[c.fd] === c && p[base+i].revents != 0 {
                switch c.phase {
                case .reading: readFrame(c)
                case .writing: sendFrame(c)
                case .draining: drain(c)
                case .processing: break
                }
            }
            if accepts, p[1].revents != 0, listener == oldListener, let oldSession, session === oldSession {
                acceptAvailable(oldSession)
            }
        }
    }
    private func acceptAvailable(_ live: SaveShareSession) {
        for _ in 0..<8 {
            if clients.values.filter(\.rejected).count >= 4 { return }
            let fd = accept(listener, nil, nil)
            if fd < 0 { if errno == EINTR { continue }; return }
            var uid = uid_t.max, gid = gid_t.max
            guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { close(fd); continue }
            // On Darwin SO_NOSIGPIPE can return EINVAL after an immediate peer disconnect.
            do { try SaveSocketPOSIX.configure(fd) } catch { close(fd); continue }
            let reject = clients.values.filter { !$0.rejected }.count >= limits.maxConnections
            let c = Client(fd, live, now + limits.idleTimeout, rejected: reject)
            clients[fd] = c
            if reject { writeResponse(SaveShareWire.error(.busy), to: c, thenClose: true) }
        }
    }
    private func readFrame(_ c: Client) {
        var buf = [UInt8](repeating: 0, count: 16_384)
        while true {
            let needed = (c.expected.map { 4 + $0 } ?? 4) - c.input.count
            let n = Darwin.read(c.fd, &buf, min(buf.count, needed))
            if n < 0 {
                if errno == EINTR { continue }
                if errno != EWOULDBLOCK && errno != EAGAIN { drop(c) }
                return
            }
            guard n != 0 else { drop(c); return }
            if c.input.isEmpty { c.deadline = now + limits.frameTimeout }
            c.input.append(contentsOf: buf.prefix(n))
            if c.expected == nil && c.input.count == 4 {
                let count = c.input.reduce(0) { ($0 << 8) | Int($1) }
                guard count > 0 && count <= limits.maxRequestBytes else {
                    writeResponse(SaveShareWire.error(.invalidRequest), to: c, thenClose: true)
                    return
                }
                c.expected = count
            }
            if let count = c.expected, c.input.count == count + 4 {
                let payload = Data(c.input.dropFirst(4))
                c.input.removeAll(); c.expected = nil; c.phase = .processing; c.deadline = nil
                // The same bounded parse supplies the switch-off echo and the operation.
                let request = SaveShareParsedRequest(payload, limit: limits.maxRequestBytes)
                c.requestId = request.echoID; c.isWrite = request.writeOp != nil
                let respond = responder, started = c.session
                c.op = Task { [weak self, weak c] in
                    let data = await respond(request, started)
                    guard let self, let c else { return }
                    self.enqueue { [weak self, weak c] in
                        guard let self, let c, self.clients[c.fd] === c, c.phase == .processing else { return }
                        c.op = nil
                        self.writeResponse(data, to: c, thenClose: c.disabled)
                    }
                }
                return
            }
            if let d = c.deadline, now >= d { drop(c); return }
        }
    }
    private func writeResponse(_ data: Data, to c: Client, thenClose: Bool) {
        let payload = data.count <= limits.maxResponseBytes && !data.isEmpty
            ? data : SaveShareWire.error(.unknownCause, requestId: c.requestId)
        var size = UInt32(payload.count).bigEndian
        c.output = withUnsafeBytes(of: &size) { Data($0) }
        c.output.append(payload)
        c.phase = .writing; c.offset = 0; c.closeAfterWrite = thenClose
        c.deadline = now + limits.writeTimeout
        sendFrame(c)
    }
    private func sendFrame(_ c: Client) {
        // Bound work per readiness event so a multi-megabyte response never monopolizes the loop.
        let remaining = c.output.count - c.offset
        let n = c.output.withUnsafeBytes {
            Darwin.write(c.fd, $0.baseAddress!.advanced(by: c.offset), min(65_536, remaining))
        }
        if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { return }
        guard n > 0 else { drop(c); return }
        c.offset += n
        guard c.offset == c.output.count else { return }
        c.output.removeAll(); c.requestId = ""; c.offset = 0
        if c.closeAfterWrite {
            _ = shutdown(c.fd, SHUT_WR)
            c.phase = .draining; c.deadline = now + min(0.075, limits.writeTimeout)
        } else {
            c.phase = .reading; c.deadline = now + limits.idleTimeout
        }
    }
    private func drain(_ c: Client) {
        var remainder = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(c.fd, &remainder, remainder.count)
        if n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) { drop(c) }
    }
}
