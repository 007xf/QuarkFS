import Darwin
import Foundation

/// A read failure that the engine only writes to its log. Without it a player
/// fails while QuarkFS still reports the connection as ready.
public enum EngineIssue: Hashable, Sendable {
    case downloadSizeLimit(file: String?)
    case accessDenied(file: String?)
    case rateLimited(file: String?)
    case loginExpired
    case repeatedReadFailures(file: String?)
    case incompleteRead(file: String?)

    public var message: String {
        switch self {
        case .downloadSizeLimit(let file):
            "夸克拒绝下载\(file.map { "“\($0)”" } ?? "该文件")：下载大小限制（代码 23018）。请在夸克官方应用确认此文件是否可读取。"
        case .accessDenied(let file):
            "夸克拒绝读取\(file.map { "“\($0)”" } ?? "该文件")（403）。请在夸克官方应用确认能否打开。"
        case .rateLimited(let file):
            "读取\(file.map { "“\($0)”" } ?? "文件")时请求过于频繁（429）。请暂停播放或扫描，稍后再试。"
        case .loginExpired:
            "夸克登录已失效，请在“组件与账号”中重新扫码"
        case .incompleteRead(let file):
            "无法确认\(file.map { "“\($0)”" } ?? "文件")的分段数据完整，已停止本次读取。请关闭文件后重新打开。"
        case .repeatedReadFailures(let file):
            "读取\(file.map { "“\($0)”" } ?? "文件")连续失败，播放可能中断；原因见运行记录"
        }
    }

    /// A filename such as "require login.mkv" is not an engine error.
    private static func message(of line: String, file: String?) -> String {
        guard file != nil, let marker = line.range(of: " : "),
              let end = line[marker.upperBound...].range(of: ": ") else { return line.lowercased() }
        return line[end.upperBound...].lowercased()
    }

    /// Whether Quark itself has refused the login. The content host answers 401
    /// also when only a link is too old: the engine then asks for a new link,
    /// and that is refused as well if the login has ended.
    static func hasEndedLogin(_ line: String) -> Bool {
        classify(line) == .loginExpired
            && !hasToken("quark content http_status=401", in: message(of: line, file: fileName(in: line)))
    }

    public static func classify(_ line: String) -> EngineIssue? {
        let file = fileName(in: line), lowercased = message(of: line, file: file)
        // A session expiry or a rate limit ends a link retry sequence,
        // even when the provider repeats the previous size code.
        if lowercased.contains("require login") || hasToken("http_status=401", in: lowercased)
            || hasToken("code=31001", in: lowercased) || hasToken("quark api error: status=401", in: lowercased) {
            return .loginExpired
        }
        func providerStatus(_ status: String) -> Bool {
            guard lowercased.contains("quark ") else { return false }
            return ["quark content http_status=", "quark http error: http_status=", "quark api error: status="].contains {
                hasToken($0 + status, in: lowercased)
            }
        }
        if providerStatus("429") { return .rateLimited(file: file) }
        if hasToken("code=23018", in: lowercased) || lowercased.contains("download file size limit") {
            return .downloadSizeLimit(file: file)
        }
        if providerStatus("403") { return .accessDenied(file: file) }
        if lowercased.contains("quarkfs incomplete read") {
            return .incompleteRead(file: file)
        }
        if lowercased.contains("too many errors") {
            return .repeatedReadFailures(file: file)
        }
        return nil
    }

    /// Numeric provider codes have token boundaries: 230180 is not 23018.
    private static func hasToken(_ token: String, in text: String) -> Bool {
        var start = text.startIndex
        func tokenCharacter(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "_"
        }
        while let range = text.range(of: token, range: start..<text.endIndex) {
            let left = range.lowerBound == text.startIndex || !tokenCharacter(text[text.index(before: range.lowerBound)])
            let right = range.upperBound == text.endIndex || !tokenCharacter(text[range.upperBound])
            if left && right { return true }
            start = range.upperBound
        }
        return false
    }


    /// The engine logs `<date> <time> LEVEL : <object>: <message>`. Only an
    /// object that ends in a file extension is reported, by its last component.
    static func fileName(in line: String) -> String? {
        guard let marker = line.range(of: " : ") else { return nil }
        let rest = line[marker.upperBound...]
        guard let end = rest.range(of: ": ") else { return nil }
        let name = (String(rest[..<end.lowerBound]) as NSString).lastPathComponent
        let fileExtension = (name as NSString).pathExtension
        guard name.count <= 255, (1...5).contains(fileExtension.count),
              fileExtension.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return name
    }
}

/// What the engine says about how fast Quark sends the data.
public enum EngineReadSpeed: Equatable, Sendable {
    case slow, recovered
    /// Only the whole line as our engine writes it, without an object. A state
    /// that comes and goes is not an `EngineIssue`, which is reported once.
    public static func classify(_ line: String) -> EngineReadSpeed? {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count == 3 else { return nil }
        for (prefix, speed) in [("NOTICE: QuarkFS slow read: bps=", Self.slow), ("NOTICE: QuarkFS read recovered: bps=", .recovered)] where parts[2].hasPrefix(prefix) {
            let number = parts[2].dropFirst(prefix.count).utf8
            return !number.isEmpty && number.allSatisfy { (48...57).contains($0) } ? speed : nil
        }
        return nil
    }
}

/// Tail a single generation of a log. Inode replacement restarts even when the new
/// log is longer; bytes from different generations must never share a diagnostic.
public final class EngineLogTail: @unchecked Sendable {
    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    }
    private let lock = NSLock()
    private let url: URL
    private var generation: Identity?
    private var offset: UInt64 = 0
    private var partialLine = Data()
    private var discardFragment = false
    private static let readLimit = 256 * 1024
    // Kept here, so that no line is lost to a reader whose result comes too late.
    private var hasLoginExpired = false, isSlow = false
    public var isLoginExpired: Bool { lock.withLock { hasLoginExpired } }
    public var isReadingSlowly: Bool { lock.withLock { isSlow } }

    public init(url: URL) {
        self.url = url
        if let (handle, info) = Self.snapshot(url) {
            defer { try? handle.close() }
            generation = Identity(info)
            offset = UInt64(info.st_size)
            discardFragment = !Self.isLineStart(handle, at: offset)
        }
    }

    static func snapshot(_ url: URL) -> (FileHandle, stat)? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_size >= 0 else { close(fd); return nil }
        return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), info)
    }

    static func isLineStart(_ handle: FileHandle, at offset: UInt64) -> Bool {
        guard offset > 0 else { return true }
        var byte: UInt8 = 0
        return pread(handle.fileDescriptor, &byte, 1, off_t(offset - 1)) == 1 && byte == UInt8(ascii: "\n")
    }

    /// At most the most recent readLimit bytes of a burst are consumed. If a
    /// burst starts mid-line its first fragment is not a complete diagnosis.
    public func readNewLines() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let (handle, info) = Self.snapshot(url) else { return [] }
        defer { try? handle.close() }
        let size = UInt64(info.st_size)
        let identity = Identity(info)
        if generation != identity || size < offset {
            offset = 0
            partialLine.removeAll()
            discardFragment = false
            generation = identity
        }
        guard size > offset else { return [] }
        let start = max(offset, size > UInt64(Self.readLimit) ? size - UInt64(Self.readLimit) : 0)
        if start > offset {
            partialLine.removeAll()
            discardFragment = !Self.isLineStart(handle, at: start)
        }
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(size - start)) else { return [] }
        offset = start + UInt64(data.count)
        var buffer = partialLine
        buffer.append(data)
        partialLine.removeAll()
        if discardFragment {
            guard let boundary = buffer.firstIndex(of: UInt8(ascii: "\n")) else { return [] }
            buffer = Data(buffer[buffer.index(after: boundary)...])
            discardFragment = false
        }
        guard let lastNewline = buffer.lastIndex(of: UInt8(ascii: "\n")) else {
            if buffer.count > Self.readLimit { discardFragment = true } else { partialLine = buffer }
            return []
        }
        partialLine = Data(buffer[buffer.index(after: lastNewline)...])
        let lines = String(decoding: buffer[..<lastNewline], as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        for line in lines {
            if let speed = EngineReadSpeed.classify(line) { isSlow = speed == .slow }
            if EngineIssue.hasEndedLogin(line) { hasLoginExpired = true }
        }
        return lines
    }
}
