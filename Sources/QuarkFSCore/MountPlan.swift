import Foundation

public struct MountPlan: Equatable, Sendable {
    public let command: String
    public let arguments: [String]

    public init(command: String, arguments: [String]) {
        self.command = command
        self.arguments = arguments
    }
}

/// Engine logs persist in Application Support across sessions. NOTICE keeps
/// errors and startup messages without the cache cleaner's routine INFO line,
/// and rotation bounds each engine to about 20 MB.
public enum EngineLogOptions {
    public static let arguments = [
        "--log-level", "NOTICE",
        "--log-file-max-size", "10M",
        "--log-file-max-backups", "1"
    ]
}

private func vfsCacheLimitArguments(settings: AppSettings, limit: String, fixedMaxAge: String? = nil) -> [String] {
    [
        "--vfs-cache-max-size", limit,
        "--vfs-cache-poll-interval", "15s",
        "--vfs-cache-max-age", fixedMaxAge ?? (settings.autoCleanup ? "\(settings.cleanupDelaySeconds)s" : "24h")
    ]
}

public enum MountPlanBuilder {
    public static func make(
        settings: AppSettings,
        paths: AppPaths,
        command: String = "cmount"
    ) -> MountPlan {
        var arguments = [
            "quark:",
            settings.mountPath,
            "--config", paths.mountRuntimeConfig.path,
            "--read-only",
            "--volname", "Quark",
            "--cache-dir", paths.mountCacheDirectory.path,
            "--vfs-cache-mode", settings.profile.vfsCacheMode,
            "--buffer-size", settings.profile.bufferSize,
            "--dir-cache-time", "30m",
            "--poll-interval", "0",
            "--vfs-read-chunk-size", "16M",
            "--vfs-read-chunk-size-limit", "64M",
            "--log-file", paths.logFile.path
        ] + EngineLogOptions.arguments

        if let streams = settings.profile.mountChunkStreams {
            arguments += ["--vfs-read-chunk-streams", streams]
        }
        // In full mode the memory buffer also sets the downloader reuse window.
        // Read ahead on disk to keep that window small for seeks.
        if let readAhead = settings.profile.mountReadAhead {
            arguments += ["--vfs-read-ahead", readAhead]
        }
        if let limit = settings.profile.diskCacheLimit {
            arguments += vfsCacheLimitArguments(settings: settings, limit: limit)
        }

        return MountPlan(command: command, arguments: arguments)
    }
}

public enum InfusePlanBuilder {
    public static func make(settings: AppSettings, paths: AppPaths) -> [String] {
        let arguments = [
            "--config", paths.runtimeConfig.path,
            "serve", "webdav", "quark:",
            "--addr", "127.0.0.1:\(settings.infusePort)",
            "--read-only",
            "--cache-dir", paths.infuseCacheDirectory.path,
            "--vfs-cache-mode", "full",
            "--buffer-size", settings.profile.webDAVBufferSize,
            "--vfs-read-ahead", settings.profile.webDAVReadAhead,
            "--vfs-read-chunk-size", "16M",
            "--vfs-read-chunk-size-limit", "64M",
            "--vfs-read-chunk-streams", settings.profile.webDAVChunkStreams,
            "--dir-cache-time", "30m",
            "--log-file", paths.webDAVLogFile.path
        ] + EngineLogOptions.arguments

        return arguments + vfsCacheLimitArguments(
            settings: settings,
            limit: settings.profile.diskCacheLimit ?? "2G",
            fixedMaxAge: settings.profile == .zeroResidual ? "60s" : nil
        )
    }
}
