import Foundation

public enum CacheProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case zeroResidual
    case balanced
    case performance

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .zeroResidual: "零残留"
        case .balanced: "平衡"
        case .performance: "高性能"
        }
    }

    public var summary: String {
        switch self {
        case .zeroResidual: "磁盘挂载不会把视频数据写入磁盘，每个打开文件最多使用 256 MiB 内存预读。WebDAV 使用约 2 GiB 的临时磁盘缓存、2 路并发分段拉取与 32 MiB 预读，文件关闭约一分钟后清理，服务停止时清空。"
        case .balanced: "磁盘挂载与 WebDAV 各使用约 5 GiB 磁盘缓存并启用 4 路并发分段拉取。挂载额外预读 256 MiB 到磁盘，WebDAV 使用 32 MiB 内存缓冲并预读 128 MiB 到磁盘。"
        case .performance: "磁盘挂载与 WebDAV 各使用约 20 GiB 磁盘缓存并启用 4 路并发分段拉取。挂载额外预读 512 MiB 到磁盘，WebDAV 使用 32 MiB 内存缓冲并预读 256 MiB 到磁盘，适合 4K 高码率流畅播放。"
        }
    }

    public var bufferSize: String {
        switch self {
        case .zeroResidual: "256M"
        case .balanced, .performance: "16M"
        }
    }

    var webDAVBufferSize: String {
        switch self {
        case .zeroResidual: "16M"
        case .balanced, .performance: "32M"
        }
    }

    var webDAVReadAhead: String {
        switch self {
        case .zeroResidual: "32M"
        case .balanced: "128M"
        case .performance: "256M"
        }
    }

    var webDAVChunkStreams: String {
        switch self {
        case .zeroResidual: "2"
        case .balanced, .performance: "4"
        }
    }

    var mountChunkStreams: String? {
        switch self {
        case .zeroResidual: nil
        case .balanced, .performance: "4"
        }
    }

    var mountReadAhead: String? {
        switch self {
        case .zeroResidual: nil
        case .balanced: "256M"
        case .performance: "512M"
        }
    }

    public var vfsCacheMode: String {
        switch self {
        case .zeroResidual: "off"
        case .balanced, .performance: "full"
        }
    }

    public var diskCacheLimit: String? {
        switch self {
        case .zeroResidual: nil
        case .balanced: "5G"
        case .performance: "20G"
        }
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var mountPath: String
    public var profile: CacheProfile
    public var autoCleanup: Bool
    public var cleanupDelaySeconds: Int {
        didSet { cleanupDelaySeconds = Self.normalizedDelay(cleanupDelaySeconds) }
    }
    public var openFinderAfterMount: Bool
    public var infusePort: Int {
        didSet { infusePort = Self.normalizedPort(infusePort) }
    }
    public var automaticUpdateCheck: Bool
    /// Players on this Mac may save shares and create folders.
    public var allowPlayerSaveShare: Bool

    public init(
        mountPath: String = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Quark", isDirectory: true).path,
        profile: CacheProfile = .zeroResidual,
        autoCleanup: Bool = true,
        cleanupDelaySeconds: Int = 60,
        openFinderAfterMount: Bool = true,
        infusePort: Int = 8686,
        automaticUpdateCheck: Bool = true,
        allowPlayerSaveShare: Bool = false
    ) {
        self.mountPath = mountPath
        self.profile = profile
        self.autoCleanup = autoCleanup
        self.cleanupDelaySeconds = Self.normalizedDelay(cleanupDelaySeconds)
        self.openFinderAfterMount = openFinderAfterMount
        self.infusePort = Self.normalizedPort(infusePort)
        self.automaticUpdateCheck = automaticUpdateCheck
        self.allowPlayerSaveShare = allowPlayerSaveShare
    }

    private static func normalizedDelay(_ value: Int) -> Int { min(600, max(15, value)) }
    private static func normalizedPort(_ value: Int) -> Int { (1024...65535).contains(value) ? value : 8686 }

    private enum CodingKeys: String, CodingKey {
        case mountPath, profile, autoCleanup, cleanupDelaySeconds, openFinderAfterMount, infusePort, automaticUpdateCheck, allowPlayerSaveShare
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppSettings()
        // One malformed or newer key must not reset unrelated preferences
        // such as the mount location or an explicit opt-out from update checks.
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? values.decode(T.self, forKey: key)) ?? fallback
        }
        self.init(
            mountPath: value(.mountPath, defaults.mountPath),
            profile: value(.profile, defaults.profile),
            autoCleanup: value(.autoCleanup, defaults.autoCleanup),
            cleanupDelaySeconds: value(.cleanupDelaySeconds, defaults.cleanupDelaySeconds),
            openFinderAfterMount: value(.openFinderAfterMount, defaults.openFinderAfterMount),
            infusePort: value(.infusePort, defaults.infusePort),
            automaticUpdateCheck: value(.automaticUpdateCheck, defaults.automaticUpdateCheck),
            allowPlayerSaveShare: value(.allowPlayerSaveShare, defaults.allowPlayerSaveShare)
        )
    }
}

public struct AppPaths: Sendable {
    public let supportDirectory: URL
    public let cacheDirectory: URL
    public let mountCacheDirectory: URL
    public let infuseCacheDirectory: URL
    public let runtimeDirectory: URL
    /// Each engine rewrites the login in its own file; in a shared one they
    /// would overwrite each other's renewals.
    public let runtimeConfig: URL
    public let mountRuntimeConfig: URL
    public let webDAVEngineRecord: URL
    public let logFile: URL
    public let webDAVLogFile: URL
    public let webDAVCredentials: URL

    public init(baseDirectory: URL? = nil) {
        let base = baseDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!.appendingPathComponent("com.holmes.QuarkFS", isDirectory: true)

        supportDirectory = base
        cacheDirectory = base.appendingPathComponent("Cache", isDirectory: true)
        mountCacheDirectory = cacheDirectory.appendingPathComponent("Mount", isDirectory: true)
        infuseCacheDirectory = cacheDirectory.appendingPathComponent("Infuse", isDirectory: true)
        runtimeDirectory = base.appendingPathComponent("Runtime", isDirectory: true)
        runtimeConfig = runtimeDirectory.appendingPathComponent("rclone.conf")
        mountRuntimeConfig = runtimeDirectory.appendingPathComponent("rclone-mount.conf")
        webDAVEngineRecord = runtimeDirectory.appendingPathComponent("WebDAV-engine.json")
        logFile = base.appendingPathComponent("QuarkFS.log")
        webDAVLogFile = base.appendingPathComponent("Infuse-WebDAV.log")
        webDAVCredentials = base.appendingPathComponent("WebDAV-Credentials.json")
    }

    public func prepare() throws {
        let manager = FileManager.default
        guard (try? manager.destinationOfSymbolicLink(atPath: supportDirectory.path)) == nil else {
            throw SafeCacheError.unsafePath
        }
        for directory in [cacheDirectory, mountCacheDirectory, infuseCacheDirectory, runtimeDirectory] {
            try SafeCacheManager(cacheRoot: directory, allowedParent: supportDirectory).validateRoot()
        }
        try manager.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(at: mountCacheDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(at: infuseCacheDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(at: runtimeDirectory, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDirectory.path)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeDirectory.path)
    }
}
