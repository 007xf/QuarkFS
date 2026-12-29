import Darwin
import Foundation

/// The engine configuration written for one app session. Both engines read
/// the `quark:` remote from it; it holds the obscured cookie and must never be
/// logged or kept after the app exits.
public enum RuntimeConfiguration {
    /// QR sign-in keeps the native app identity.
    public static let requestUserAgent = "QuarkFS"

    /// The 1.2.2 file profile is shared by Finder and WebDAV. The same
    /// configured user agent goes to the Drive API and the content server.
    public static let quarkClientUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch"

    /// Set the app's own engine options from its persisted settings rather than
    /// inheriting unrelated options from a shell or a previous launch.
    public static func engineEnvironment(inheriting environment: [String: String]) -> [String: String] {
        environment.filter { !$0.key.uppercased().hasPrefix("RCLONE_") }
    }

    public static func text(obscuredCookie: String) throws -> String {
        guard !obscuredCookie.isEmpty,
              !obscuredCookie.contains(where: { $0.isNewline || $0.isWhitespace }) else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [
                NSLocalizedDescriptionKey: "文件系统引擎返回了无法识别的登录信息"
            ])
        }
        return "[quark]\ntype = quark\ncookie = \(obscuredCookie)\nuser_agent = \(quarkClientUserAgent)\n"
    }

    /// Writes the configuration atomically via a temporary file created with
    /// mode 0600 up front (O_CREAT|O_EXCL|O_NOFOLLOW), so it never exists with
    /// wider umask permissions.
    public static func write(obscuredCookie: String, to url: URL) throws {
        let data = Data(try text(obscuredCookie: obscuredCookie).utf8)
        let directory = url.deletingLastPathComponent()
        let tempURL = directory.appendingPathComponent(".rclone-\(UUID().uuidString).tmp")
        let fd = Darwin.open(
            tempURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let count = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    written += count
                }
            }
            guard Darwin.close(fd) == 0 else {
                closed = true
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            closed = true
            guard Darwin.rename(tempURL.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            if !closed { _ = Darwin.close(fd) }
            _ = Darwin.unlink(tempURL.path)
            throw error
        }
    }

    /// Tells whether the engine has written its file again.
    public struct Stamp: Equatable, Sendable {
        let inode: UInt64, size: Int64
        /// In nanoseconds since 1970.
        let modified: Int64
        fileprivate init(_ info: stat) {
            inode = info.st_ino
            size = info.st_size
            modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        }
    }

    public static func stamp(of url: URL) -> Stamp? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? Stamp(info) : nil
    }

    /// The login in a file that the engine may have written again, with the
    /// stamp of the very file that was read. Nil if there is none for now.
    public static func read(_ url: URL) -> (obscuredCookie: String, stamp: Stamp)? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), (1...65_536).contains(info.st_size),
              let data = try? handle.read(upToCount: Int(info.st_size)), data.count == info.st_size,
              let text = String(data: data, encoding: .utf8), text.hasSuffix("\n") else { return nil }
        var isQuark = false
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("[") { isQuark = line == "[quark]"; continue }
            guard isQuark, let equals = line.firstIndex(of: "="),
                  line[..<equals].trimmingCharacters(in: .whitespaces) == "cookie" else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : (value, Stamp(info))
        }
        return nil
    }

    /// Puts the newest whole file in place if the engine was killed in the
    /// middle of a save. It writes a new file, and then renames both.
    static func restore(at url: URL) {
        let whole = ([url] + leftBehind(at: url)).compactMap { file in read(file).map { (url: file, time: $0.stamp.modified) } }
        guard let newest = whole.max(by: { $0.time < $1.time }), newest.url != url else { return }
        _ = Darwin.rename(newest.url.path, url.path)
    }

    /// `<name><digits>` and `<name>.old<digits>`, as the engine names its files while it saves.
    private static func leftBehind(at url: URL) -> [URL] {
        let directory = url.deletingLastPathComponent(), own = url.lastPathComponent
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { name in
            [own, own + ".old"].contains { prefix in
                guard name.hasPrefix(prefix) else { return false }
                let digits = name.utf8.dropFirst(prefix.utf8.count)
                return !digits.isEmpty && digits.allSatisfy { (48...57).contains($0) }
            }
        }.map(directory.appendingPathComponent)
    }

    /// Removes `url`, what the engine leaves beside it when it is killed while
    /// saving (`<name><digits>`, `<name>.old<digits>`), and any leftover
    /// `.rclone-*.tmp` temporary files in the same runtime directory (for
    /// example after a crash between open and rename).
    public static func remove(at url: URL) {
        _ = Darwin.unlink(url.path)
        let directory = url.deletingLastPathComponent()
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return
        }
        for left in leftBehind(at: url) { _ = Darwin.unlink(left.path) }
        for name in entries where name.hasPrefix(".rclone-") && name.hasSuffix(".tmp") {
            _ = Darwin.unlink(directory.appendingPathComponent(name).path)
        }
    }
}
