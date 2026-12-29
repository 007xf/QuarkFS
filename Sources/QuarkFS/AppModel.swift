import AppKit
import Foundation
import QuarkFSCore

enum MountStatus: Equatable {
    case notMounted
    case mounting
    case mounted
    case unmounting
    case failed(String)

    var title: String {
        switch self {
        case .notMounted: "未挂载"
        case .mounting: "正在挂载"
        case .mounted: "已挂载"
        case .unmounting: "正在卸载"
        case .failed: "需要处理"
        }
    }

    var symbol: String {
        switch self {
        case .notMounted: "externaldrive"
        case .mounting, .unmounting: "arrow.triangle.2.circlepath"
        case .mounted: "externaldrive.fill.badge.checkmark"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

}

struct PreflightState: Sendable {
    var hasCompletedCheck = false
    var engine = EngineInspection(
        path: nil,
        isQuarkCapable: false,
        mountCommand: nil,
        version: nil,
        problem: "正在检查"
    )
    var macFUSEInstalled = false
    var macFUSEReady = false
    var hasCredential = false
    var mountDirectoryReady = false
    var mountDirectoryProblem: String?

    var setupReady: Bool {
        engine.isQuarkCapable && engine.mountCommand == "cmount" && macFUSEReady && hasCredential
    }

    var needsSetup: Bool { hasCompletedCheck && !setupReady }

    var ready: Bool { setupReady && mountDirectoryReady }
}

/// The operating-system tools AppModel relies on. The behaviour checks replace
/// them to exercise busy or unreadable mounts without macFUSE.
struct SystemServices: Sendable {
    var mountTable = URL(fileURLWithPath: "/sbin/mount")
    var mountRead: MountTableProbe.Read?
    var confirmationBudget: Duration = .seconds(30)
    var unmount = URL(fileURLWithPath: "/sbin/umount")
    var macFUSEStatus: @Sendable () -> (installed: Bool, ready: Bool) = {
        (EngineLocator.isMacFUSEInstalled, EngineLocator.isMacFUSEReady)
    }

    var saveShareSession: @Sendable () -> URLSessionConfiguration = { .ephemeral }
    var loginTiming = LoginRenewal.Timing()

    static let live = SystemServices()
}

/// What the window says about the entry that players use to save shares.
enum SaveShareStatus: Equatable {
    case off, on, unreadableCredential, failed(isPathTooLong: Bool), paused(SaveShareEntry.Pause)

    var notice: String? {
        switch self {
        case .off, .on: nil
        case .unreadableCredential: "读取不到登录信息，播放器暂时不能转存。请允许 QuarkFS 读取钥匙串，然后重试。"
        case .failed(isPathTooLong: true): "个人文件夹的路径太长，无法开启播放器转存。"
        case .failed: "未能开启转存入口，请重试。如果仍然失败，请重新启动 QuarkFS。"
        case let .paused(.until(end)):
            "保存已暂停：防止重复保存的记录文件损坏，已另存。为避免同一个分享存两次，\(Self.clock.string(from: end)) 后自动恢复。查看分享和目录不受影响。"
        case .paused(.untilRestart):
            "保存已暂停：防止重复保存的记录文件损坏，而且无法另存。请确认磁盘可以写入，然后重新启动 QuarkFS。查看分享和目录不受影响。"
        }
    }
    var canRetry: Bool { self == .unreadableCredential || self == .failed(isPathTooLong: false) }

    /// "明天 14:05"
    private static let clock: DateFormatter = {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "zh_CN")
        clock.dateStyle = .medium
        clock.timeStyle = .short
        clock.doesRelativeDateFormatting = true
        return clock
    }()
}

@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings {
        didSet {
            // Even A → B → A must invalidate a read that started for the first A.
            if settings.mountPath != oldValue.mountPath {
                invalidateMountWork()
                if status == .mounting {
                    status = engineProcess == nil ? .notMounted : .failed("挂载位置已变更，请重新检查")
                }
            }
        }
    }
    @Published private(set) var status: MountStatus = .notMounted
    @Published private(set) var preflight = PreflightState()
    @Published private(set) var cacheBytes: Int64 = 0
    private lazy var cacheUsageRefresh: CacheUsageRefresh = {
        let manager = SafeCacheManager(cacheRoot: paths.cacheDirectory, allowedParent: paths.supportDirectory)
        return CacheUsageRefresh(scan: { completed in
            Task.detached(priority: .utility) {
                let bytes = manager.allocatedBytes()
                await completed(bytes)
            }
        }, publish: { [weak self] bytes in self?.cacheBytes = bytes })
    }()
    @Published private(set) var infuseBridgeRunning = false
    @Published private(set) var infuseBridgeActive = false
    @Published private(set) var hasActiveMount = false
    @Published private var operationBusy = false
    @Published private var finishingMount = false
    var isBusy: Bool { operationBusy || finishingMount }
    @Published private(set) var isChecking = false
    @Published private(set) var infuseBridgeDetail = "尚未运行"
    @Published private(set) var bridgeCacheCleanupIssue: String?
    /// The latest read failure an engine logged, such as Quark refusing a
    /// large file; nil until one occurs after an engine starts.
    @Published private(set) var readIssue: String?
    /// Whether an engine that runs now has said so.
    @Published private(set) var isLoginExpired = false
    @Published private(set) var isReadingSlowly = false
    /// Why the login that Quark has renewed is not in the Keychain.
    @Published private(set) var loginSaveIssue: LoginSaveIssue?
    @Published private(set) var shortcuts: ShortcutPreferences
    @Published private(set) var logs: [String] = []
    @Published var cookieInput = ""
    @Published var showingLogin = false
    @Published private(set) var isCheckingForUpdates = false
    @Published private(set) var saveShareStatus = SaveShareStatus.off
    @Published private(set) var updateResult: UpdateChecker.Result?
    @Published private(set) var knownNewerRelease: UpdateChecker.Release?
    @Published private(set) var automaticUpdateBanner: UpdateChecker.Release?
    @Published private(set) var lastUpdateCheck: Date?
    @Published private(set) var pendingUpdateCardFocus = false

    let paths: AppPaths
    let runningVersion: String?

    var displayVersion: String {
        guard let runningVersion, !runningVersion.isEmpty else { return "未知版本" }
        return ReleaseVersion(runningVersion)?.display ?? runningVersion
    }

    var availableUpdate: UpdateChecker.Release? {
        if case .newerAvailable(let release) = updateResult { return release }
        return knownNewerRelease
    }

    private let credentialStore: any CredentialStoring
    private let system: SystemServices
    private let mountProbe: MountTableProbe
    private let defaults: UserDefaults
    private let openURL: @MainActor (URL) -> Void
    private let updateClock: () -> Date
    private let updateReevaluationInterval: TimeInterval
    private let wakeGracePeriod: TimeInterval
    private var previousAutomaticUpdateCheck: Bool
    private var lastWakeAt: Date?
    private var updateRecord: UpdateRecord
    private var updateChecker: UpdateChecker!
    private var updateScheduleTask: Task<Void, Never>?
    private var wakeCheckTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var previousCacheProfile: CacheProfile
    private var engineProcess: Process?
    private var ownedMountCache: SafeCacheManager.PinnedRoot?
    private var preserveReplacedCache = false
    private var infuseBridgeProcess: Process?
    /// A deliberate stop and the termination handler share one stop operation.
    private var bridgeStopTask: Task<Bool, Never>?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var mountDiagnostics: MountAttemptDiagnostics?
    private var mountNeedsRecovery = false
    private var mayRetryBusyMount = true
    private var mountRetryTask: Task<Void, Never>?
    private var mountLogMonitor: Task<Void, Never>?
    private var bridgeLogMonitor: Task<Void, Never>?
    @Published private var mountStateKnown = true
    private var activeMountPath: String?
    private var infuseBridgeSettings: AppSettings?
    private let renewal: LoginRenewal
    /// The entry that players use to save shares, from the launch on.
    private var saveShare: SaveShareEntry?
    /// Where the switch has been applied; the setting can be ahead of it.
    private var isSaveShareOn = false
    private var saveShareFailure: SaveShareStatus?
    private var isCredentialUnreadable = false
    /// The Keychain may ask the user, so its answer can come after a later
    /// sign-in, sign-out or turn of the switch. Such an answer is not used.
    private var credentialRevision: UInt64 = 0
    private var credentialRead: Task<Void, Never>?
    /// What the launch found in the Keychain, until the engine has it too, so
    /// that macOS does not ask twice.
    private var launchCredential: Result<String?, Error>?
    private var isLaunching = false
    private var hasBootstrapped = false
    private var quitGeneration: UInt64 = 0
    private var isShuttingDown = false
    private struct MountScope: Equatable {
        let path: String
        let generation: UInt64
        let engine: ObjectIdentifier?
        let shuttingDown: Bool
    }
    private var mountGeneration: UInt64 = 0
    private var mountConfirmation: Task<Void, Never>?
    private var preflightRevision: UInt64 = 0
    private var pendingPreflight: Task<(PreflightState, MountPresence), Never>?
    private var preflightWaiters = Set<UUID>()
    private var mountScope: MountScope {
        let target = activeMountPath ?? settings.mountPath
        return MountScope(
            path: URL(fileURLWithPath: (target as NSString).expandingTildeInPath, isDirectory: true).standardized.path,
            generation: mountGeneration, engine: engineProcess.map(ObjectIdentifier.init), shuttingDown: isShuttingDown
        )
    }

    private func invalidateMountWork() {
        mountGeneration &+= 1
        mountConfirmation?.cancel()
        mountConfirmation = nil
        mountRetryTask?.cancel()
        mountRetryTask = nil
        invalidatePreflight()
    }

    private func invalidatePreflight() {
        preflightWaiters.removeAll()
        pendingPreflight?.cancel()
        pendingPreflight = nil
        isChecking = false
    }

    /// A nil result belongs to a superseded operation. Unknown is an actual
    /// observation failure for the current operation; neither authorizes work.
    private func inspectMount(_ scope: MountScope) async -> MountPresence? {
        guard scope == mountScope, !Task.isCancelled else { return nil }
        let result = await mountProbe.presence(at: scope.path)
        guard scope == mountScope, !Task.isCancelled else { return nil }
        return result
    }

    private let settingsKey = "QuarkFS.settings.v1"
    private let bridgeCacheCleanupKey = "QuarkFS.bridgeCacheCleanupPending"
    private let shortcutsKey = "QuarkFS.shortcuts.v1"
    private let updateKey = "QuarkFS.update.v1"

    /// The running WebDAV engine, for diagnostics and the behaviour checks.
    var infuseBridgeProcessIdentifier: Int32? {
        infuseBridgeProcess?.isRunning == true ? infuseBridgeProcess?.processIdentifier : nil
    }

    var mountOperationInProgress: Bool {
        finishingMount || status == .mounting || status == .unmounting || (engineProcess != nil && !hasActiveMount)
    }

    var shouldOfferUnmount: Bool {
        hasActiveMount || mountOperationInProgress
    }

    var canEditMountPath: Bool {
        mountStateKnown && !hasActiveMount && !mountOperationInProgress && !isBusy
    }

    var canClearCache: Bool {
        mountStateKnown && !hasActiveMount && !mountOperationInProgress && !isBusy
    }

    init(
        credentialStore: any CredentialStoring = KeychainCredentialStore(),
        defaults: UserDefaults = .standard,
        paths: AppPaths = AppPaths(),
        system: SystemServices = .live,
        runningVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        updateClock: @escaping () -> Date = { Date() },
        updateReevaluationInterval: TimeInterval = 3600,
        wakeGracePeriod: TimeInterval = 60,
        openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        updateTransport: @escaping UpdateChecker.Transport
    ) {
        self.credentialStore = credentialStore
        self.system = system
        renewal = LoginRenewal(store: credentialStore, timing: system.loginTiming)
        mountProbe = MountTableProbe(tool: system.mountTable, read: system.mountRead)
        self.defaults = defaults
        self.paths = paths
        self.runningVersion = runningVersion
        self.updateClock = updateClock
        self.updateReevaluationInterval = updateReevaluationInterval
        self.wakeGracePeriod = wakeGracePeriod
        self.openURL = openURL
        let initialSettings: AppSettings
        if let data = defaults.data(forKey: settingsKey),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            initialSettings = decoded
        } else {
            initialSettings = AppSettings()
        }
        settings = initialSettings
        previousCacheProfile = initialSettings.profile
        previousAutomaticUpdateCheck = initialSettings.automaticUpdateCheck
        if let data = defaults.data(forKey: shortcutsKey),
           let decoded = try? JSONDecoder().decode(ShortcutPreferences.self, from: data) {
            shortcuts = decoded
        } else {
            shortcuts = ShortcutPreferences()
        }
        if let data = defaults.data(forKey: updateKey),
           let decoded = try? JSONDecoder().decode(UpdateRecord.self, from: data) {
            updateRecord = decoded
        } else {
            updateRecord = UpdateRecord()
        }
        lastUpdateCheck = [updateRecord.lastCheck, updateRecord.lastOfflineAutomaticAttempt].compactMap { $0 }.max()

        // Restore the last known newer release across relaunches while it is
        // still newer than the running version; drop it once upgraded or invalid.
        if let saved = updateRecord.latestKnownRelease {
            if let running = runningVersion.flatMap(ReleaseVersion.init),
               let savedVersion = ReleaseVersion(saved.version),
               let pageURL = UpdateChecker.validateReleasePage(saved.pageURL),
               running < savedVersion {
                let restored = UpdateChecker.Release(
                    parsedVersion: savedVersion,
                    pageURL: pageURL,
                    publishedAt: saved.publishedAt,
                    notes: ""
                )
                knownNewerRelease = restored
                updateResult = .newerAvailable(restored)
            } else {
                updateRecord.latestKnownRelease = nil
                if let data = try? JSONEncoder().encode(updateRecord) {
                    defaults.set(data, forKey: updateKey)
                }
            }
        }

        renewal.changed = { [weak self] in self?.saveShare?.renew($0) }
        renewal.saved = { [weak self] in self?.appendLog("登录信息已更新并保存") }
        renewal.issueChanged = { [weak self] in self?.loginSaveIssue = $0 }

        updateChecker = UpdateChecker(
            runningVersion: runningVersion,
            readSchedule: { [weak self] in
                guard let self else {
                    return UpdateChecker.Schedule(automaticEnabled: false, lastCheck: nil, lastAnnouncedVersion: nil)
                }
                return UpdateChecker.Schedule(
                    automaticEnabled: self.settings.automaticUpdateCheck,
                    lastCheck: self.updateRecord.lastCheck,
                    lastAnnouncedVersion: self.updateRecord.lastAnnouncedVersion,
                    lastOfflineAutomaticAttempt: self.updateRecord.lastOfflineAutomaticAttempt,
                    offlineAutomaticRetryCount: self.updateRecord.offlineAutomaticRetryCount
                )
            },
            recordCheck: { [weak self] date in
                self?.recordUpdateCheck(at: date)
            },
            recordOfflineAutomaticAttempt: { [weak self] date, count in
                self?.recordOfflineAutomaticUpdateAttempt(at: date, retryCount: count)
            },
            recordAnnouncement: { [weak self] version in
                self?.recordAnnouncedUpdateVersion(version)
            },
            clock: updateClock,
            onCheckingChanged: { [weak self] checking in
                self?.isCheckingForUpdates = checking
            },
            onCheckFinished: { [weak self] result in
                self?.recordFinishedUpdateCheck(result)
            },
            transport: updateTransport
        )
    }

    func shortcut(for action: ShortcutAction) -> AppShortcut {
        shortcuts[action]
    }

    @discardableResult
    func setShortcut(_ shortcut: AppShortcut, for action: ShortcutAction) -> Bool {
        guard let key = shortcut.key?.lowercased(),
              key.count == 1,
              key.first?.isLetter == true || key.first?.isNumber == true,
              shortcut.control || shortcut.option || shortcut.shift || shortcut.command else {
            return false
        }

        var normalized = shortcut
        normalized.key = key
        guard !ShortcutAction.allCases.contains(where: {
            $0 != action && shortcuts[$0] == normalized
        }) else { return false }

        shortcuts[action] = normalized
        persistShortcuts()
        return true
    }

    func clearShortcut(for action: ShortcutAction) {
        shortcuts[action] = .disabled
        persistShortcuts()
    }

    func resetShortcuts() {
        shortcuts = ShortcutPreferences()
        persistShortcuts()
    }

    private func persistShortcuts() {
        if let data = try? JSONEncoder().encode(shortcuts) {
            defaults.set(data, forKey: shortcutsKey)
        }
    }

    func bootstrap() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        let lifetime = quitGeneration
        isLaunching = true
        defer { isLaunching = false; launchCredential = nil }
        do {
            try paths.prepare()
        } catch {
            status = .failed(error.localizedDescription)
            appendLog("初始化失败：\(error.localizedDescription)")
        }
        // A crash or force quit skips the cleanup on quit. Each engine start
        // writes the config again, so a leftover copy or temp file is never needed.
        RuntimeConfiguration.remove(at: paths.runtimeConfig)
        RuntimeConfiguration.remove(at: paths.mountRuntimeConfig)
        await prepareSaveShare(lifetime)
        // By itself: the entry is open now, also if this launch gets no further.
        Task { await readSaveShareCredential() }
        await refreshPreflight()
        guard !Task.isCancelled, !isShuttingDown, lifetime == quitGeneration else { return }
        refreshCacheUsage()
        await restartInfuseBridge()
        guard !Task.isCancelled, !isShuttingDown, lifetime == quitGeneration else { return }
        startAutomaticUpdateSchedule()
    }

    func checkForUpdatesManually() async {
        let result = await updateChecker.checkManually()
        if case .newerAvailable(let release) = result,
           let banner = automaticUpdateBanner,
           !(release.parsedVersion < banner.parsedVersion) {
            automaticUpdateBanner = nil
        }
    }

    func checkForUpdatesAutomaticallyIfDue() async {
        guard !isShuttingDown else { return }
        if let lastWakeAt {
            let elapsedSinceWake = updateClock().timeIntervalSince(lastWakeAt)
            if elapsedSinceWake >= 0 && elapsedSinceWake < wakeGracePeriod {
                return
            }
        }
        guard await updateChecker.checkAutomaticallyIfDue() != nil else { return }
        if let notice = updateChecker.takeAutomaticNotice() {
            automaticUpdateBanner = notice
        }
    }

    func openReleasePage(_ release: UpdateChecker.Release) {
        guard let validated = UpdateChecker.validateReleasePage(release.pageURL.absoluteString) else { return }
        updateChecker.markAnnounced(release)
        if let banner = automaticUpdateBanner, !(release.parsedVersion < banner.parsedVersion) {
            automaticUpdateBanner = nil
        }
        openURL(validated)
    }

    func dismissAutomaticUpdateBanner() {
        if let banner = automaticUpdateBanner {
            updateChecker.markAnnounced(banner)
        }
        automaticUpdateBanner = nil
    }

    func requestUpdateCardFocus() {
        pendingUpdateCardFocus = true
    }

    @discardableResult
    func consumeUpdateCardFocus() -> Bool {
        guard pendingUpdateCardFocus else { return false }
        pendingUpdateCardFocus = false
        return true
    }

    /// Delays automatic update re-evaluation briefly after system wake so
    /// Wi-Fi has time to associate before a check runs.
    func handleSystemWake() {
        lastWakeAt = updateClock()
        wakeCheckTask?.cancel()
        let grace = max(0, wakeGracePeriod)
        wakeCheckTask = Task { @MainActor [weak self] in
            if grace > 0 {
                do { try await Task.sleep(for: .seconds(grace)) } catch { return }
            }
            guard !Task.isCancelled, let current = self else { return }
            await current.checkForUpdatesAutomaticallyIfDue()
        }
    }

    private func startAutomaticUpdateSchedule() {
        updateScheduleTask?.cancel()
        let interval = max(1, updateReevaluationInterval)
        let tolerance = min(300, interval / 4)
        updateScheduleTask = Task { @MainActor [weak self] in
            await self?.checkForUpdatesAutomaticallyIfDue()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval), tolerance: .seconds(tolerance)) } catch { return }
                guard !Task.isCancelled, let current = self else { return }
                await current.checkForUpdatesAutomaticallyIfDue()
            }
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemWake()
                }
            }
        }
    }

    private func stopAutomaticUpdateSchedule() {
        updateScheduleTask?.cancel()
        updateScheduleTask = nil
        wakeCheckTask?.cancel()
        wakeCheckTask = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func recordUpdateCheck(at date: Date) {
        updateRecord.lastCheck = date
        updateRecord.lastOfflineAutomaticAttempt = nil
        updateRecord.offlineAutomaticRetryCount = 0
        lastUpdateCheck = date
        persistUpdateRecord()
    }

    private func recordOfflineAutomaticUpdateAttempt(at date: Date, retryCount: Int) {
        updateRecord.lastOfflineAutomaticAttempt = date
        updateRecord.offlineAutomaticRetryCount = retryCount
        lastUpdateCheck = [updateRecord.lastCheck, date].compactMap { $0 }.max()
        persistUpdateRecord()
    }

    private func recordAnnouncedUpdateVersion(_ version: String) {
        updateRecord.lastAnnouncedVersion = version
        persistUpdateRecord()
    }

    private func recordFinishedUpdateCheck(_ result: UpdateChecker.Result) {
        updateResult = result
        switch result {
        case .upToDate:
            knownNewerRelease = nil
            automaticUpdateBanner = nil
            if updateRecord.latestKnownRelease != nil {
                updateRecord.latestKnownRelease = nil
                persistUpdateRecord()
            }
        case .newerAvailable(let release):
            knownNewerRelease = release
            updateRecord.latestKnownRelease = UpdateRecord.KnownRelease(
                version: release.version,
                pageURL: release.pageURL.absoluteString,
                publishedAt: release.publishedAt
            )
            persistUpdateRecord()
        case .couldNotCheck:
            break
        }
        appendLog("更新检查：\(result.message)")
    }

    private func persistUpdateRecord() {
        if let data = try? JSONEncoder().encode(updateRecord) {
            defaults.set(data, forKey: updateKey)
        }
    }

    func persistSettings() async {
        let isTurnedOn = applySaveShareSwitch()
        let shouldRestartBridge = infuseBridgeProcess?.isRunning == true && infuseBridgeSettings.map {
            $0.profile != settings.profile
                || $0.autoCleanup != settings.autoCleanup
                || $0.cleanupDelaySeconds != settings.cleanupDelaySeconds
                || $0.infusePort != settings.infusePort
        } == true
        let autoCheckTurnedOn = !previousAutomaticUpdateCheck && settings.automaticUpdateCheck
        previousAutomaticUpdateCheck = settings.automaticUpdateCheck
        let switchedToZeroResidual = previousCacheProfile != .zeroResidual && settings.profile == .zeroResidual
        previousCacheProfile = settings.profile
        if switchedToZeroResidual {
            defaults.set(true, forKey: bridgeCacheCleanupKey)
        }
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: settingsKey)
        }
        if shouldRestartBridge {
            await restartInfuseBridge()
        } else if switchedToZeroResidual, !isBusy, !isShuttingDown {
            operationBusy = true
            defer { operationBusy = false }
            if await stopInfuseBridge() {
                _ = await recoverPreviousInfuseBridge()
            }
        }
        if autoCheckTurnedOn {
            Task { @MainActor [weak self] in
                await self?.checkForUpdatesAutomaticallyIfDue()
            }
        }
        if isTurnedOn { await readSaveShareCredential() }
    }

    private func prepareSaveShare(_ lifetime: UInt64) async {
        let paths = paths, version = runningVersion ?? "", store = credentialStore, session = system.saveShareSession
        let report: @Sendable (SaveShareEntry.Event) -> Void = { [weak self] event in
            Task { @MainActor [weak self] in self?.appendLog(Self.text(event)) }
        }
        let renewed: @Sendable ([String], Int64, UInt64) -> Void = { [weak self] headers, time, generation in
            Task { @MainActor [weak self] in
                // Not if there has been another sign-in since the request.
                guard let self, let held = self.saveShare?.held(generation) else { return }
                self.renewal.receive(headers, at: time, held: held)
            }
        }
        let entry = await Task.detached {
            try? SaveShareEntry(paths: paths, appVersion: version, session: session(), credentialPresent: { try store.contains() },
                                report: report, renewed: renewed)
        }.value
        // Not if the window has been closed or a quit has only begun: the app may go on.
        guard lifetime == quitGeneration else { return }
        saveShare = entry
        if settings.allowPlayerSaveShare {
            openSaveShare()
        } else {
            do { try entry?.launchClosed() }
            catch { appendLog("无法更新播放器转存的状态文件：\(error.localizedDescription)") }
        }
        if case let .until(end) = entry?.pause {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow) + 0.1))
                self?.updateSaveShareStatus()
            }
        }
    }

    /// True if it has been turned on.
    private func applySaveShareSwitch() -> Bool {
        guard settings.allowPlayerSaveShare != isSaveShareOn else { return false }
        if settings.allowPlayerSaveShare { openSaveShare(); return true }
        isSaveShareOn = false
        dropCredentialRead()
        do { try saveShare?.close() }
        catch { appendLog("播放器转存已关闭，但未能清理它的运行文件：\(error.localizedDescription)") }
        updateSaveShareStatus()
        return false
    }

    private func openSaveShare() {
        isSaveShareOn = true
        saveShareFailure = nil
        do {
            guard let saveShare else { throw CocoaError(.featureUnsupported) }
            try saveShare.open()
        } catch {
            saveShareFailure = .failed(isPathTooLong: (error as? POSIXError)?.code == .ENAMETOOLONG)
            appendLog("未能开启播放器转存：\(error.localizedDescription)")
        }
        updateSaveShareStatus()
    }

    /// Looks into the Keychain for the entry: at the launch, when the switch is
    /// turned on and when the user tries again, never for a player's request.
    private func readSaveShareCredential() async {
        guard isSaveShareOn, saveShareFailure == nil else { return }
        if let credentialRead { return await credentialRead.value }
        let revision = credentialRevision, store = credentialStore
        let read = Task {
            let found = await Task.detached { Result { try store.load() } }.value
            guard revision == credentialRevision else { return }
            credentialRead = nil
            if case let .success(cookie) = found {
                // The app can have a renewed one that is not in the Keychain yet.
                saveShare?.install(cookie.map { renewal.cookie ?? $0 } ?? "")
            } else { isCredentialUnreadable = true }
            if isLaunching { launchCredential = found }
            updateSaveShareStatus()
        }
        credentialRead = read
        await read.value
    }

    /// What was read, or is being read, is no longer the sign-in to use.
    private func dropCredentialRead() {
        credentialRevision &+= 1
        credentialRead = nil
        launchCredential = nil
        isCredentialUnreadable = false
    }

    /// After signing in, or out with nil.
    private func replaceSaveShareCredential(_ cookie: String?) {
        dropCredentialRead()
        if let cookie, isSaveShareOn, saveShareFailure == nil { saveShare?.install(cookie) } else { saveShare?.forgetCookie() }
        updateSaveShareStatus()
    }

    private func updateSaveShareStatus() {
        if !isSaveShareOn { saveShareStatus = .off }
        else if let saveShareFailure { saveShareStatus = saveShareFailure }
        else if isCredentialUnreadable { saveShareStatus = .unreadableCredential }
        else if let pause = saveShare?.pause { saveShareStatus = .paused(pause) }
        else { saveShareStatus = .on }
    }

    func retrySaveShare() async {
        guard saveShareStatus.canRetry else { return }
        isCredentialUnreadable = false
        if saveShareFailure == nil { updateSaveShareStatus() } else { openSaveShare() }
        await readSaveShareCredential()
    }

    /// The records are for the user only; what prevents saving twice stays.
    func clearSaveRecords() {
        guard let saveShare else { return }
        do {
            try saveShare.clearRecords()
            appendLog("已清除保存记录")
        } catch { appendLog("无法清除保存记录：\(error.localizedDescription)") }
    }

    static func text(_ event: SaveShareEntry.Event) -> String {
        switch event {
        case let .saved(files?) where files > 0: "转存完成：\(files) 个文件"
        case .saved: "转存完成，但没有找到文件，请到网盘里查看"
        case .createdFolder: "已新建文件夹"
        case let .unclear(isFolder, isFromEarlierRun):
            "\(isFromEarlierRun ? "上次退出前的" : "")\(isFolder ? "新建文件夹" : "转存")结果未知，请到网盘里查看"
        }
    }

    func refreshPreflight() async {
        guard !operationBusy else { return }
        _ = await checkPreflight()
    }

    private func checkPreflight() async -> MountPresence? {
        guard !Task.isCancelled, !isShuttingDown, !finishingMount else { return nil }
        let scope = mountScope
        let reportMount = status != .mounting && status != .unmounting
        let job: Task<(PreflightState, MountPresence), Never>
        if let pendingPreflight {
            job = pendingPreflight
        } else {
            let support = paths.supportDirectory
            let rawPath = activeMountPath ?? settings.mountPath
            let store = credentialStore
            let system = system
            let probe = mountProbe
            job = Task.detached {
                var result = PreflightState()
                result.engine = EngineLocator.inspect(EngineLocator.locate())
                let macFUSE = system.macFUSEStatus()
                result.macFUSEInstalled = macFUSE.installed
                result.macFUSEReady = macFUSE.ready
                result.hasCredential = (try? store.contains()) == true
                let presence = await probe.presence(at: scope.path)
                switch presence {
                case .quark: result.mountDirectoryReady = true
                case .unknown: result.mountDirectoryProblem = "无法读取系统挂载状态，请重新检查；挂载和缓存清理已暂停"
                case .conflict: result.mountDirectoryProblem = "挂载位置被其他磁盘占用，请更换目录"
                case .none:
                    do {
                        _ = try MountDirectory.validate(path: rawPath, supportDirectory: support)
                        result.mountDirectoryReady = true
                    } catch {
                        result.mountDirectoryProblem = error.localizedDescription
                    }
                }
                result.hasCompletedCheck = true
                return (result, presence)
            }
            preflightRevision &+= 1
            pendingPreflight = job
            isChecking = true
        }
        let revision = preflightRevision
        let waiter = UUID()
        preflightWaiters.insert(waiter)
        let (snapshot, presence) = await withTaskCancellationHandler {
            await job.value
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.pendingPreflight == job else { return }
                self.preflightWaiters.remove(waiter)
                if self.preflightWaiters.isEmpty { self.invalidatePreflight() }
            }
        }
        preflightWaiters.remove(waiter)
        guard revision == preflightRevision, scope == mountScope, !job.isCancelled else { return nil }
        if pendingPreflight == job {
            pendingPreflight = nil
            isChecking = false
        }
        guard !Task.isCancelled, pendingPreflight == nil else { return nil }
        preflight = snapshot
        // Confirmation, unmount and cleanup each own their own state. A
        // manual refresh must not overwrite an operation while it is suspended.
        if reportMount, status != .mounting, status != .unmounting, !finishingMount {
            publishMountStatus(presence, at: scope.path)
        }
        return presence
    }

    func applyMountPath(_ path: String) async {
        guard canEditMountPath else { return }
        do {
            let url = try MountDirectory.validate(path: path, supportDirectory: paths.supportDirectory)
            settings.mountPath = url.path
            let scope = mountScope
            await persistSettings()
            guard scope == mountScope, !Task.isCancelled else { return }
            status = .notMounted
            await refreshPreflight()
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func chooseMountFolder() {
        guard canEditMountPath else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "设为挂载位置"
        panel.message = "选择个人文件夹内的空文件夹"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in await self?.applyMountPath(url.path) }
        }
    }

    func applyInfusePort(_ text: String) async {
        guard !isBusy else { return }
        guard let port = Int(text), (1024...65535).contains(port) else {
            infuseBridgeDetail = "端口应为 1024–65535 之间的整数"
            return
        }
        guard port != settings.infusePort else { return }
        // Check before stopping a working bridge or saving a port that would
        // fail on every launch.
        guard WebDAVHealth.isPortAvailable(port) else {
            infuseBridgeDetail = "端口 \(port) 已被其他程序占用，仍使用端口 \(settings.infusePort)"
            appendLog(infuseBridgeDetail)
            return
        }
        let previousPort = settings.infusePort
        let bridgeWasRunning = infuseBridgeRunning
        settings.infusePort = port
        await persistSettings()
        // The probe binds 127.0.0.1 only and can miss a listener on all
        // addresses; restore the working port if the restart failed.
        if bridgeWasRunning, !infuseBridgeRunning {
            let failure = infuseBridgeDetail
            settings.infusePort = previousPort
            await persistSettings()
            await restartInfuseBridge()
            appendLog("端口 \(port) 无法使用（\(failure)），已恢复端口 \(previousPort)")
        }
    }

    /// The local WebDAV server requires these credentials; players such as
    /// Infuse store them once, since they persist across launches.
    func webDAVCredentials() throws -> WebDAVCredentials {
        try paths.prepare()
        return try WebDAVCredentials.loadOrCreate(at: paths.webDAVCredentials)
    }

    func infuseConnectionText() throws -> String {
        let credentials = try webDAVCredentials()
        return "WebDAV\n服务器：127.0.0.1\n端口：\(settings.infusePort)\n路径：/\nHTTPS：关闭\n"
            + "用户名：\(credentials.username)\n密码：\(credentials.password)"
    }

    func copyInfuseConnection(to pasteboard: NSPasteboard = .general) {
        do {
            let text = try infuseConnectionText()
            // The text contains the WebDAV password. Clipboard managers that
            // follow the nspasteboard.org conventions skip concealed and
            // transient items instead of recording and syncing them.
            let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
            let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
            pasteboard.declareTypes([.string, concealed, transient], owner: nil)
            pasteboard.setString(text, forType: .string)
            pasteboard.setData(Data(), forType: concealed)
            pasteboard.setData(Data(), forType: transient)
            appendLog("Infuse 连接信息已复制（含用户名和密码）")
        } catch {
            appendLog("无法读取本机连接密码：\(error.localizedDescription)")
        }
    }

    func openInfuse() {
        let app = URL(fileURLWithPath: "/Applications/Infuse.app")
        if FileManager.default.fileExists(atPath: app.path) {
            NSWorkspace.shared.openApplication(at: app, configuration: .init()) { _, _ in }
        } else {
            NSWorkspace.shared.open(URL(string: "https://firecore.com/infuse")!)
        }
    }

    func disconnectInfuseBridge() async {
        guard !isBusy, !isShuttingDown else { return }
        operationBusy = true
        defer { operationBusy = false }
        _ = await stopInfuseBridge()
    }

    func saveCookie() async {
        let cookie = cookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cookie.isEmpty else {
            status = .failed("请粘贴完整的夸克 Cookie")
            return
        }
        await saveCredential(cookie, message: "登录信息已保存到 macOS 钥匙串")
    }

    /// Returns false when the login could not be saved; the reason is shown
    /// in the status so the login sheet can offer a new QR code.
    @discardableResult
    func saveCookieFromQR(_ cookie: String) async -> Bool {
        await saveCredential(cookie, message: "夸克扫码登录成功，凭据已写入钥匙串")
    }

    @discardableResult
    private func saveCredential(_ cookie: String, message: String) async -> Bool {
        // A scan can complete while another operation, such as cache cleanup,
        // is still running. Wait for it rather than dropping a valid login.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(60))
        while isBusy, !isShuttingDown, clock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        guard !Task.isCancelled, !isShuttingDown else { return false }
        guard canEditMountPath else {
            let reason = !mountStateKnown ? "无法读取系统挂载状态，请点“重新检查”"
                : (hasActiveMount || mountOperationInProgress) ? "请先卸载 Quark"
                : "其他操作仍在进行"
            status = .failed("登录信息尚未保存：\(reason)，然后重新扫码或保存 Cookie")
            appendLog("登录信息尚未保存：\(reason)")
            return false
        }
        operationBusy = true
        defer { operationBusy = false }
        // No write begins from here on, not even for the last renewal at the stop.
        renewal.pause()
        defer { renewal.resume() }
        let wasRunning = infuseBridgeRunning
        // Dismissing the sheet cancels the QR task, but it must not cancel
        // restoration of the old account or startup of a committed new one.
        // Await the independently owned task while the operation gate is held.
        func startCommittedBridge() async {
            await Task { @MainActor in await self.startInfuseBridge() }.value
        }
        do {
            // A write that macOS holds back would replace the new login later.
            // Before the stop, so that a refusal does not interrupt playback.
            guard await renewal.writeEnded() else {
                reportWaitingKeychain()
                return false
            }
            guard await stopInfuseBridge() else {
                status = .failed("登录信息尚未保存：无法停止本机连接，请重试")
                return false
            }
            guard !Task.isCancelled, !isShuttingDown else {
                if wasRunning && !isShuttingDown { await startCommittedBridge() }
                return false
            }
            try credentialStore.save(cookie)
            invalidatePreflight()
            forgetRenewedLogin()
            cookieInput = ""
            showingLogin = false
            RuntimeConfiguration.remove(at: paths.runtimeConfig)
            appendLog(message)
            replaceSaveShareCredential(cookie)
            await startCommittedBridge()
            return true
        } catch {
            if wasRunning && !isShuttingDown { await startCommittedBridge() }
            status = .failed(error.localizedDescription)
            return false
        }
    }

    private func forgetRenewedLogin() {
        renewal.forget()
        updateLoginState()
    }

    private func reportWaitingKeychain() {
        let message = "钥匙串正在等待确认，请先处理系统弹窗再试"
        status = .failed(message)
        appendLog(message)
    }

    func retryLoginSave() { renewal.retry() }

    private func updateLoginState() {
        if isLoginExpired != renewal.isLoginExpired { isLoginExpired = renewal.isLoginExpired }
        if isReadingSlowly != renewal.isReadingSlowly { isReadingSlowly = renewal.isReadingSlowly }
    }

    func forgetCredential() async {
        guard canEditMountPath else {
            status = .failed("请先卸载 Quark")
            return
        }
        operationBusy = true
        defer { operationBusy = false }
        renewal.pause()
        defer { renewal.resume() }
        let wasRunning = infuseBridgeRunning
        do {
            guard await renewal.writeEnded() else {
                reportWaitingKeychain()
                return
            }
            guard await stopInfuseBridge() else { return }
            try credentialStore.delete()
            invalidatePreflight()
            forgetRenewedLogin()
            RuntimeConfiguration.remove(at: paths.runtimeConfig)
            appendLog("已从钥匙串删除夸克登录信息")
            replaceSaveShareCredential(nil)
            _ = await checkPreflight()
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func mount(retryBusyMount: Bool = true) async {
        guard !mountOperationInProgress, !hasActiveMount, !isBusy, !isChecking,
              !isShuttingDown, engineProcess == nil, !Task.isCancelled else { return }
        operationBusy = true
        defer { operationBusy = false }
        invalidateMountWork()
        guard let presence = await checkPreflight(), presence == .none, !hasActiveMount else { return }
        guard preflight.ready,
              let enginePath = preflight.engine.path,
              let command = preflight.engine.mountCommand else {
            status = .failed("请先完成下方所有运行条件")
            return
        }

        do {
            try prepareMountDirectory()
            let mountSettings = settings
            let mountPath = mountSettings.mountPath
            let engine = URL(fileURLWithPath: enginePath)
            let scope = mountScope
            try await prepareLogin()
            let manager = SafeCacheManager(cacheRoot: paths.mountCacheDirectory, allowedParent: paths.supportDirectory)
            let cache = try await Task.detached { try manager.pinExistingRoot() }.value
            // Credential preparation may suspend. An earlier preflight cannot
            // authorize occupying a path after that suspension.
            let latest = await inspectMount(scope)
            guard latest == MountPresence.none else {
                if let latest { publishMountStatus(latest, at: scope.path) }
                return
            }
            try cache.validate()
            let plan = MountPlanBuilder.make(settings: mountSettings, paths: paths, command: command)
            let process = Process()
            let stdout = Pipe()
            let stderr = Pipe()
            let diagnostics = MountAttemptDiagnostics(logFile: paths.logFile)
            let logTail = EngineLogTail(url: paths.logFile)
            process.executableURL = engine
            process.arguments = [plan.command] + plan.arguments
            process.environment = RuntimeConfiguration.engineEnvironment(inheriting: ProcessInfo.processInfo.environment)
            process.standardOutput = stdout
            process.standardError = stderr

            // Reserve both readers before starting the child: a very short
            // failure may otherwise be classified before its stderr arrives.
            let readers = DispatchGroup()
            readers.enter()
            readers.enter()
            process.terminationHandler = { [weak self] terminated in
                DispatchQueue.global().async {
                    _ = readers.wait(timeout: .now() + 2)
                    Task { @MainActor [weak self] in
                        await self?.handleTermination(process: terminated, status: terminated.terminationStatus)
                    }
                }
            }

            try renewal.start(.mount, config: paths.mountRuntimeConfig, tail: logTail)
            try process.run()
            let deadline = ContinuousClock.now.advanced(by: system.confirmationBudget)
            invalidateMountWork()
            engineProcess = process
            ownedMountCache = cache
            preserveReplacedCache = false
            activeMountPath = mountPath
            outputPipe = stdout
            errorPipe = stderr
            mountDiagnostics = diagnostics
            mountNeedsRecovery = false
            mayRetryBusyMount = retryBusyMount
            status = .mounting
            readIssue = nil
            mountLogMonitor?.cancel()
            mountLogMonitor = monitorEngineLog(logTail, source: "磁盘挂载", engine: .mount) { [weak self] in
                self?.engineProcess === process
            }
            appendLog("正在挂载 \(mountPath)")
            for pipe in [stdout, stderr] {
                DispatchQueue.global().async { [weak self] in
                    defer { readers.leave() }
                    let handle = pipe.fileHandleForReading
                    while true {
                        let data = handle.availableData
                        guard !data.isEmpty else { break }
                        diagnostics.append(data)
                        let line = String(decoding: data, as: UTF8.self)
                        Task { @MainActor [weak self] in
                            guard let self, !self.isShuttingDown, self.engineProcess === process else { return }
                            self.appendEngineOutput(line)
                        }
                    }
                    try? handle.close()
                }
            }

            let owner = mountScope
            mountConfirmation = Task { [weak self] in
                await self?.confirmMount(process: process, scope: owner,
                                         openFinder: mountSettings.openFinderAfterMount, deadline: deadline)
            }
        } catch {
            if engineProcess == nil { finishEngineLogin(.mount) }
            status = .failed(error.localizedDescription)
            appendLog("挂载失败：\(error.localizedDescription)")
        }
    }

    func unmount() {
        guard !isBusy, !isShuttingDown else { return }
        // Claim the transition synchronously. A second click must not launch
        // another command or a new engine while this one is suspended.
        finishingMount = true
        invalidateMountWork()
        let scope = mountScope
        status = .unmounting
        appendLog("正在卸载 Quark")
        Task { @MainActor in
            defer { finishingMount = false }
            _ = await releaseMount(scope, quitting: false)
        }
    }

    /// The unmount or quit transaction owns the current engine's termination
    /// even if its pipe readers finish later. Never act on an exit code alone.
    private func releaseMount(_ scope: MountScope, quitting: Bool) async -> Bool {
        let process = engineProcess
        defer {
            if let process, !process.isRunning { retireMount(process) }
            if status == .unmounting || status == .mounting {
                mountStateKnown = false
                status = .failed("挂载状态已变更，请重新检查")
            }
        }
        guard let initial = await inspectMount(scope) else { return false }
        mountStateKnown = initial != .unknown
        if initial == .unknown {
            status = .failed(quitting ? "无法确认系统挂载状态，退出已取消；请重新检查"
                                      : "无法读取系统挂载状态，已保留文件系统引擎，请重新检查")
            return false
        }
        if initial == .conflict {
            hasActiveMount = false
            status = .failed("挂载位置被其他磁盘占用，QuarkFS 不会卸载它")
            appendLog("拒绝卸载：挂载位置不是 Quark macFUSE 磁盘")
            guard quitting else { return false }
            // Quit may stop our own child, but never umount another volume.
            if process == nil { return true }
        }
        if initial == .quark {
            let tool = system.unmount
            let result = await Task.detached {
                try? ProcessRunner.run(executable: tool, arguments: [scope.path], timeout: 8)
            }.value
            guard let remaining = await inspectMount(scope) else { return false }
            guard remaining == .none else {
                mountStateKnown = remaining != .unknown
                if mountStateKnown { hasActiveMount = remaining == .quark }
                let detail: String
                switch remaining {
                case .unknown: detail = "无法确认卸载结果，已保留文件系统引擎；请重新检查"
                case .conflict: detail = "卸载期间目标位置被其他磁盘占用，请重新检查"
                default: detail = result == nil ? "无法执行卸载命令，请重新检查后安全卸载"
                    : "卸载未完成，请关闭正在使用磁盘的窗口或播放器后重试"
                }
                let message = quitting ? detail + "（退出已取消）" : detail
                status = .failed(message)
                appendLog(message)
                return false
            }
        }
        if let process, process.isRunning {
            let stopped = await ProcessRunner.stop(process)
            guard scope == mountScope, !Task.isCancelled else { return false }
            guard stopped else {
                status = .failed("文件系统引擎尚未停止，请稍后重试")
                return false
            }
        }
        guard let remaining = await verifyRelease(scope, clean: process != nil && !quitting) else { return false }
        mountStateKnown = remaining != .unknown
        guard remaining == .none else {
            if mountStateKnown { hasActiveMount = remaining == .quark }
            mountNeedsRecovery = remaining == .quark
            if quitting, initial == .conflict, remaining == .conflict { return true }
            status = .failed("挂载状态仍需处理；请重新检查后安全卸载")
            return false
        }
        hasActiveMount = false
        activeMountPath = nil
        mountNeedsRecovery = false
        status = .notMounted
        return true
    }

    func clearCache() async {
        guard !isBusy else { return }
        guard canClearCache else {
            status = .failed("请先卸载，再清理磁盘缓存")
            return
        }
        operationBusy = true
        defer { operationBusy = false }
        invalidateMountWork()
        let scope = mountScope
        guard await canClearAfterProbe(scope) else { return }
        let restartBridge = infuseBridgeProcess?.isRunning == true
        guard await stopInfuseBridge() else { return }
        if await canClearAfterProbe(scope) {
            do {
                let paths = paths
                try await Task.detached(priority: .utility) {
                    try SafeCacheManager(cacheRoot: paths.cacheDirectory, allowedParent: paths.supportDirectory).clear()
                    try paths.prepare()
                }.value
                defaults.removeObject(forKey: bridgeCacheCleanupKey)
                bridgeCacheCleanupIssue = nil
                preserveReplacedCache = false
                cacheUsageRefresh.cleared()
                appendLog("QuarkFS 磁盘缓存已清理")
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
        if restartBridge { await Task { @MainActor in await self.startInfuseBridge() }.value }
    }

    private func canClearAfterProbe(_ scope: MountScope) async -> Bool {
        guard engineProcess == nil, let presence = await inspectMount(scope) else { return false }
        publishMountStatus(presence, at: scope.path)
        guard presence == .none else {
            appendLog("挂载位置仍在使用或无法确认，已保留磁盘缓存")
            return false
        }
        return true
    }

    func refreshCacheUsage() {
        cacheUsageRefresh.request()
    }

    func openMountFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: activeMountPath ?? settings.mountPath))
    }

    func openMacFUSEWebsite() {
        NSWorkspace.shared.open(URL(string: "https://macfuse.github.io/")!)
    }

    func restartInfuseBridge() async {
        guard !isBusy, !isShuttingDown else { return }
        operationBusy = true
        defer { operationBusy = false }
        guard await stopInfuseBridge() else { return }
        await startInfuseBridge()
    }

    private func startInfuseBridge() async {
        guard infuseBridgeProcess?.isRunning != true else { return }
        guard await recoverPreviousInfuseBridge() else { return }

        // WebDAV requires the current engine and login, not a working Finder
        // mount table. In particular, don't repeat bootstrap's mount read here.
        let store = credentialStore
        let (inspection, signedIn) = await Task.detached {
            (EngineLocator.inspect(EngineLocator.locate()), (try? store.contains()) == true)
        }.value
        guard !isShuttingDown, !Task.isCancelled else { return }
        preflight.engine = inspection
        preflight.hasCredential = signedIn
        guard preflight.hasCredential,
              preflight.engine.isQuarkCapable,
              let enginePath = preflight.engine.path else {
            infuseBridgeRunning = false
            infuseBridgeDetail = preflight.hasCredential ? "未找到可用引擎" : "请先登录夸克账号"
            return
        }

        guard WebDAVHealth.isPortAvailable(settings.infusePort) else {
            infuseBridgeDetail = "端口 \(settings.infusePort) 不可用或已被占用，请确认没有运行另一份 QuarkFS.app，或更换端口"
            appendLog(infuseBridgeDetail)
            return
        }

        do {
            let engine = URL(fileURLWithPath: enginePath)
            try await prepareLogin()
            let credentials = try webDAVCredentials()
            let process = Process()
            process.executableURL = engine
            let bridgeSettings = settings
            process.arguments = InfusePlanBuilder.make(settings: bridgeSettings, paths: paths)
            process.environment = RuntimeConfiguration.engineEnvironment(inheriting: ProcessInfo.processInfo.environment)
                .merging(credentials.engineEnvironment) { _, required in required }
            let logTail = EngineLogTail(url: paths.webDAVLogFile)

            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] terminated in
                Task { @MainActor [weak self] in
                    guard let self, self.infuseBridgeProcess === terminated,
                          self.bridgeStopTask == nil else { return }
                    _ = await self.stopInfuseBridge(terminated, unexpectedExit: true)
                }
            }

            guard !Task.isCancelled, !isShuttingDown, settings.infusePort == bridgeSettings.infusePort else { return }
            try renewal.start(.bridge, config: paths.runtimeConfig, tail: logTail)
            try process.run()
            infuseBridgeProcess = process
            infuseBridgeActive = true
            infuseBridgeSettings = bridgeSettings
            let record: EngineProcessRecord
            do {
                guard let observed = EngineProcessRecord(runningProcess: process.processIdentifier,
                                                         cacheProfile: bridgeSettings.profile,
                                                         listenerPort: bridgeSettings.infusePort, version: runningVersion) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try observed.save(to: paths.webDAVEngineRecord)
                record = observed
            } catch {
                // A player must not send a credential when it cannot identify this
                // listener. Keep the normal stop/cleanup path, not a half-ready bridge.
                guard await stopInfuseBridge() else { return }
                infuseBridgeDetail = "无法保存本机连接的进程记录；已停止连接，请检查运行目录能否写入"
                appendLog(infuseBridgeDetail)
                return
            }
            if bridgeCacheCleanupIssue != nil {
                let expiry = bridgeSettings.profile == .zeroResidual ? "，引擎仍按 60 秒最大闲置时间清理缓存" : ""
                appendLog("本机连接缓存重试清理失败，已启动连接\(expiry)")
            }
            infuseBridgeDetail = "正在检查本机连接…"
            readIssue = nil
            bridgeLogMonitor?.cancel()
            bridgeLogMonitor = monitorEngineLog(logTail, source: "Infuse 连接", engine: .bridge) { [weak self] in
                self?.infuseBridgeProcess === process
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.connectionProxyDictionary = [:]
            let session = URLSession(configuration: configuration)
            var expiry: Task<Void, Never>?
            defer {
                expiry?.cancel()
                session.invalidateAndCancel()
            }
            func isCurrent() -> Bool {
                infuseBridgeProcess === process && process.isRunning && bridgeStopTask == nil
                    && !isShuttingDown && settings.infusePort == bridgeSettings.infusePort
            }
            let result = await WebDAVReadiness.wait(
                isCurrent: isCurrent,
                ownsListener: {
                    // Scan only the recorded PID/start time, off the UI thread.
                    await Task.detached {
                        record.ownsLoopbackListener(port: bridgeSettings.infusePort)
                    }.value
                },
                check: { deadline in
                    // URLRequest's inactivity timeout alone doesn't bound a trickling
                    // body. One timer covers this session, including all its retries.
                    if expiry == nil {
                        expiry = Task {
                            do { try await Task.sleep(until: deadline, clock: .continuous) }
                            catch { return }
                            session.invalidateAndCancel()
                        }
                    }
                    return await WebDAVHealth.check(
                        url: URL(string: "http://127.0.0.1:\(bridgeSettings.infusePort)/")!, session: session,
                        authorization: credentials.authorization
                    )
                }
            )
            guard infuseBridgeProcess === process, process.isRunning, bridgeStopTask == nil else { return }
            let detail: String
            switch isCurrent() && !Task.isCancelled ? result : .cancelled {
            case .ready:
                infuseBridgeRunning = true
                // The check has listed the drive, so Quark takes this login. A
                // disk that appears does not show that: its engine asks later.
                renewal.works(.bridge)
                updateLoginState()
                saveShare?.use(record)
                infuseBridgeDetail = "已就绪 · 127.0.0.1:\(bridgeSettings.infusePort)"
                appendLog("Infuse 本机连接已通过目录读取检查")
                return
            case .failed(let reason): detail = reason
            case .cancelled: detail = "本机连接启动已取消"
            case .bindTimeout: detail = "无法确认本机引擎已监听 \(bridgeSettings.infusePort) 端口，已停止连接，请检查端口后重试"
            case .healthTimeout: detail = "启动超时，请检查 \(bridgeSettings.infusePort) 端口和夸克登录状态后重试"
            }
            guard await stopInfuseBridge(), infuseBridgeProcess == nil else { return }
            infuseBridgeDetail = detail
            appendLog(detail)
        } catch {
            if infuseBridgeProcess == nil { finishEngineLogin(.bridge) }
            infuseBridgeRunning = false
            infuseBridgeDetail = "启动失败：\(error.localizedDescription)"
            appendLog("Infuse 本机连接\(infuseBridgeDetail)")
        }
    }

    private func stopInfuseBridge() async -> Bool {
        if let bridgeStopTask { return await bridgeStopTask.value }
        guard let process = infuseBridgeProcess else {
            infuseBridgeRunning = false
            infuseBridgeActive = false
            return true
        }
        return await stopInfuseBridge(process, unexpectedExit: false)
    }

    private func stopInfuseBridge(_ process: Process, unexpectedExit: Bool) async -> Bool {
        let task = Task { @MainActor in
            defer { bridgeStopTask = nil }
            if !unexpectedExit {
                infuseBridgeDetail = "正在停止本机连接…"
                guard await ProcessRunner.stop(process) else {
                    infuseBridgeDetail = "无法停止本机连接，已保留缓存，请重试"
                    appendLog(infuseBridgeDetail)
                    return false
                }
            }

            infuseBridgeRunning = false
            bridgeLogMonitor?.cancel()
            bridgeLogMonitor = nil
            finishEngineLogin(.bridge)
            if infuseBridgeSettings?.profile == .zeroResidual {
                await clearStoppedBridgeCache()
            }
            guard infuseBridgeProcess === process else { return false }
            EngineProcessRecord.remove(at: paths.webDAVEngineRecord)
            infuseBridgeProcess = nil
            infuseBridgeSettings = nil
            infuseBridgeActive = false
            if unexpectedExit {
                infuseBridgeDetail = "连接已停止（代码 \(process.terminationStatus)），请重新启动并检查端口或登录状态"
                appendLog(infuseBridgeDetail)
            } else {
                infuseBridgeDetail = "尚未运行"
            }
            return true
        }
        bridgeStopTask = task
        return await task.value
    }

    private func recoverPreviousInfuseBridge() async -> Bool {
        // Stop a recorded leftover before clearing its cache, even when signed out.
        if let previousEngine = EngineProcessRecord.load(from: paths.webDAVEngineRecord) {
            switch await previousEngine.stopIfOrphan(requiredArgument: paths.runtimeConfig.path) {
            case .stopped:
                appendLog("已停止上次异常退出后遗留的 Infuse 连接引擎")
            case .stillRunning:
                infuseBridgeDetail = "上次的 Infuse 连接引擎尚未停止，已保留缓存，请重试"
                appendLog(infuseBridgeDetail)
                return false
            case .inactive:
                break
            }
            // Older records lack a profile. Use the current selection for them.
            if (previousEngine.cacheProfile ?? settings.profile) == .zeroResidual {
                defaults.set(true, forKey: bridgeCacheCleanupKey)
            }
        }
        if defaults.bool(forKey: bridgeCacheCleanupKey) {
            await clearStoppedBridgeCache()
        }
        EngineProcessRecord.remove(at: paths.webDAVEngineRecord)
        return true
    }

    private func clearStoppedBridgeCache() async {
        // The retry must outlive this engine record and a normal app quit.
        defaults.set(true, forKey: bridgeCacheCleanupKey)
        let manager = SafeCacheManager(cacheRoot: paths.infuseCacheDirectory, allowedParent: paths.supportDirectory)
        do {
            try await Task.detached { try manager.clear() }.value
            defaults.removeObject(forKey: bridgeCacheCleanupKey)
            bridgeCacheCleanupIssue = nil
            refreshCacheUsage()
        } catch {
            let issue = "无法清理本机连接缓存：\(error.localizedDescription)"
            bridgeCacheCleanupIssue = issue
            appendLog(issue)
        }
    }

    private func prepareMountDirectory() throws {
        let url = try MountDirectory.validate(path: settings.mountPath, supportDirectory: paths.supportDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        settings.mountPath = url.path
    }

    /// Makes sure that the login is here before an engine starts. Its
    /// configuration is written right before the start, by `renewal`.
    private func prepareLogin() async throws {
        if renewal.obscured == nil {
            // The switch can have been turned off and on again meanwhile, with a new question.
            while let credentialRead { await credentialRead.value }
        }
        if renewal.obscured == nil {
            let found = launchCredential ?? Result { try credentialStore.load() }
            launchCredential = nil
            guard let cookie = try found.get()?.trimmingCharacters(in: .whitespacesAndNewlines), !cookie.isEmpty else {
                throw QuarkLoginError.missingCookie
            }
            try renewal.load(cookie)
        }
        try paths.prepare()
    }

    /// Reads the last renewal of an engine that is gone and removes its configuration.
    private func finishEngineLogin(_ engine: LoginRenewal.Engine) {
        renewal.finish(engine)
        updateLoginState()
    }

    func shutdownNow() async -> Bool {
        guard !isBusy, !isShuttingDown else {
            appendLog("操作正在进行，请完成后再退出")
            return false
        }
        guard !Task.isCancelled else { return false }
        isShuttingDown = true
        operationBusy = true
        invalidateMountWork()
        defer { operationBusy = false; isShuttingDown = false }
        // A refused quit must leave an independent player connection running.
        let ownedCache = ownedMountCache
        guard await releaseMount(mountScope, quitting: true) else { return false }
        let scope = mountScope
        let restartBridge = infuseBridgeProcess?.isRunning == true
        guard await stopInfuseBridge() else { return false }
        if !preserveReplacedCache, settings.profile == .zeroResidual || settings.autoCleanup {
            // Stopping WebDAV can suspend. Only a fresh observation can
            // authorize clearing both caches after the stop.
            let latest = await inspectMount(scope)
            if latest == MountPresence.none {
                let manager = SafeCacheManager(cacheRoot: paths.cacheDirectory, allowedParent: paths.supportDirectory)
                do {
                    try await Task.detached(priority: .utility) {
                        try ownedCache?.validate()
                        try manager.clear()
                    }.value
                } catch { appendLog("退出时未能清理磁盘缓存：\(error.localizedDescription)") }
            } else if latest != .conflict {
                if let latest { publishMountStatus(latest, at: scope.path) }
                appendLog("挂载状态已变更或无法确认，已保留缓存并取消退出")
                isShuttingDown = false
                if restartBridge { await Task { @MainActor in await self.startInfuseBridge() }.value }
                return false
            }
        }
        // Nothing refuses the quit from here on. What the save-share entry has
        // received so far already waits for this actor, and comes first.
        await Task.yield()
        await renewal.settle()
        RuntimeConfiguration.remove(at: paths.runtimeConfig)
        RuntimeConfiguration.remove(at: paths.mountRuntimeConfig)
        quitGeneration &+= 1
        dropCredentialRead()
        stopAutomaticUpdateSchedule()
        // Whatever this leaves names a process that is gone.
        try? saveShare?.quit()
        saveShare = nil
        forgetRenewedLogin()
        return true
    }

    private func confirmMount(process: Process, scope: MountScope, openFinder: Bool,
                              deadline: ContinuousClock.Instant) async {
        let clock = ContinuousClock()
        func current() -> Bool {
            !Task.isCancelled && scope == mountScope && engineProcess === process
                && process.isRunning && status == .mounting
        }
        // Reserve headroom for a final, bounded read rather than starting a
        // 15-second command at t=30. A slow last command is *not* a negative.
        let lastRead = deadline.advanced(by: .milliseconds(-50))
        while current(), clock.now < deadline {
            let next = min(clock.now.advanced(by: .milliseconds(250)), lastRead)
            do { try await clock.sleep(until: next) } catch { return }
            guard current() else { return }
            let presence = await mountProbe.presence(at: scope.path, until: deadline)
            guard current() else { return }
            guard clock.now < deadline else { break }
            switch presence {
            case .unknown:
                mountStateKnown = false
                if next < lastRead { continue }
            case .quark:
                mountStateKnown = true
                hasActiveMount = true
                status = .mounted
                appendLog("Quark 已作为本地磁盘挂载")
                if openFinder { openURL(URL(fileURLWithPath: scope.path, isDirectory: true)) }
                return
            case .conflict:
                hasActiveMount = false
                status = .failed("挂载位置被其他磁盘占用，请更换目录")
                appendLog("挂载失败：目标位置被非 Quark 磁盘占用")
                process.terminate()
                return
            case .none:
                if next < lastRead { continue }
                mountStateKnown = true
                status = .failed("挂载未在 30 秒内完成，请查看运行记录")
                appendLog("挂载超时，正在停止未完成的文件系统引擎")
                _ = await ProcessRunner.stop(process)
                return
            }
            break
        }
        guard current() else { return }
        mountStateKnown = false
        status = .failed("无法确认挂载是否完成，已保留文件系统引擎；请重新检查")
    }

    /// Hold the old owner and the exclusive transition flag through the last
    /// read and the entire recursive clear. Only this engine's own subdirectory
    /// may be touched; never clean an adopted mount or the independent bridge.
    private func verifyRelease(_ scope: MountScope, clean: Bool) async -> MountPresence? {
        guard let observed = await inspectMount(scope) else { return nil }
        guard observed == .none, clean, let process = engineProcess, !process.isRunning,
              finishingMount, settings.profile == .zeroResidual || settings.autoCleanup else { return observed }
        guard let cache = ownedMountCache else {
            appendLog("无法确认挂载缓存归属，已保留缓存")
            return .unknown
        }
        guard let latest = await inspectMount(scope) else { return nil }
        guard latest == .none else { return latest }
        do {
            try await Task.detached(priority: .utility) { try cache.clear() }.value
        } catch {
            // Do not retry automatically or clear a replacement indirectly on
            // quit. Keep ownership uncertain until the user rechecks.
            preserveReplacedCache = true
            guard scope == mountScope else { return nil }
            mountStateKnown = false
            hasActiveMount = false
            activeMountPath = nil
            let issue = "无法清理挂载缓存：\(error.localizedDescription)；请重新检查"
            status = .failed(issue)
            appendLog(issue)
            refreshCacheUsage()
            return nil
        }
        refreshCacheUsage()
        return await inspectMount(scope)
    }

    private func retireMount(_ process: Process) {
        guard engineProcess === process, !process.isRunning else { return }
        invalidateMountWork()
        mountLogMonitor?.cancel()
        mountLogMonitor = nil
        outputPipe = nil
        errorPipe = nil
        mountDiagnostics = nil
        engineProcess = nil
        ownedMountCache = nil
        finishEngineLogin(.mount)
    }

    private func handleTermination(process: Process, status terminationStatus: Int32) async {
        guard engineProcess === process, !process.isRunning, !finishingMount, !isShuttingDown else { return }
        finishingMount = true
        invalidateMountWork()
        defer { retireMount(process); finishingMount = false }
        let failedDuringStartup = status == .mounting
        let scope = mountScope
        let diagnosticOutput = mountDiagnostics?.text ?? ""
        guard let presence = await verifyRelease(scope, clean: true) else { return }
        mountStateKnown = presence != .unknown

        if presence == .none, failedDuringStartup, terminationStatus != 0, mayRetryBusyMount,
           MountAttemptDiagnostics.isBusyFailure(output: diagnosticOutput) {
            hasActiveMount = false
            activeMountPath = nil
            retireMount(process)
            scheduleBusyRetry(scope: mountScope)
            return
        }

        switch presence {
        case .quark:
            hasActiveMount = true
            activeMountPath = scope.path
            mountNeedsRecovery = true
            status = .failed("文件系统引擎已停止，但 Quark 挂载仍在；请先卸载后重新挂载")
            appendLog("检测到残留 Quark 挂载，已保留缓存并等待安全卸载")
        case .unknown:
            status = .failed("文件系统引擎已停止，无法确认挂载状态；已保留缓存，请重新检查")
        case .conflict:
            hasActiveMount = false
            activeMountPath = nil
            status = .failed("挂载位置被其他磁盘占用，QuarkFS 不会卸载它")
        case .none:
            hasActiveMount = false
            activeMountPath = nil
            if terminationStatus == 0 {
                status = .notMounted
            } else if case .failed = status {
                // Keep a more specific diagnostic (e.g. confirmation timeout).
            } else {
                status = .failed(MountAttemptDiagnostics.failureMessage(status: terminationStatus, output: diagnosticOutput))
            }
        }
        if case .failed(let detail) = status { appendLog(detail) }
        appendLog("文件系统引擎已停止")
    }

    private func scheduleBusyRetry(scope: MountScope) {
        appendLog("macFUSE 暂时忙碌；已确认旧引擎退出且没有挂载，稍候自动重试一次")
        mountRetryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard let self, !Task.isCancelled, scope == self.mountScope else { return }
            self.mountRetryTask = nil
            guard !self.isBusy, !self.isChecking, self.engineProcess == nil else {
                self.status = .failed("挂载资源仍需检查，自动重试已暂停；请重新检查后挂载")
                return
            }
            self.status = .notMounted
            // mount() owns a new epoch and probes again before retry and launch.
            await self.mount(retryBusyMount: false)
        }
    }

    private func publishMountStatus(_ presence: MountPresence, at mountPath: String) {
        mountStateKnown = presence != .unknown
        switch presence {
        case .unknown:
            status = .failed("无法读取系统挂载状态，请重新检查；挂载和缓存清理已暂停")
        case .quark:
            let newlyAdopted = !hasActiveMount
            hasActiveMount = true
            activeMountPath = mountPath
            if mountNeedsRecovery {
                status = .failed("文件系统引擎已停止，但 Quark 挂载仍在；请先卸载后重新挂载")
            } else if status != .mounting && status != .unmounting {
                status = .mounted
            }
            if newlyAdopted {
                appendLog("检测到已有 Quark 挂载点，已接管状态")
            }
        case .conflict:
            hasActiveMount = false
            activeMountPath = nil
            if !mountOperationInProgress {
                status = .failed("挂载位置被其他磁盘占用，请更换目录")
            }
        case .none:
            hasActiveMount = false
            mountNeedsRecovery = false
            if engineProcess == nil { activeMountPath = nil }
            if status == .mounted || status == .unmounting { status = .notMounted }
        }
    }

    /// Engines write read failures only to their log files. Follow the log
    /// while the engine is current and report each distinct issue once. Look at
    /// the same time whether the engine has renewed the login in its configuration.
    func monitorEngineLog(
        _ tail: EngineLogTail,
        source: String,
        engine: LoginRenewal.Engine? = nil,
        interval: Duration = .seconds(1),
        read: @escaping @Sendable (EngineLogTail) async -> [EngineIssue] = { tail in
            await Task.detached(priority: .utility) { tail.readNewLines().compactMap(EngineIssue.classify) }.value
        },
        isCurrent: @escaping @MainActor () -> Bool
    ) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            var reported: Set<EngineIssue> = []
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, isCurrent() else { return }
                // A quit can be declined. Keep monitoring the surviving engine.
                if self.isShuttingDown { continue }
                let issues = await read(tail)
                // A replacement, stop, or quit can run on MainActor while the file is read.
                // The detached I/O can finish after its owning task has been cancelled.
                guard !Task.isCancelled, isCurrent() else { return }
                if self.isShuttingDown { continue }
                // The cap bounds per-file reports; an expired login is reported once
                // however many other issues came first.
                for issue in issues where reported.count < 20 || issue == .loginExpired {
                    guard reported.insert(issue).inserted else { continue }
                    // "Too many errors" follows the actual cause; keep showing the cause.
                    if !reported.contains(.loginExpired) || issue == .loginExpired {
                        if case .repeatedReadFailures(let file) = issue,
                           reported.contains(.downloadSizeLimit(file: file)) ||
                           reported.contains(.accessDenied(file: file)) ||
                           reported.contains(.rateLimited(file: file)) ||
                           reported.contains(.incompleteRead(file: file)) {
                            // Only a known cause for the same file takes precedence.
                        } else {
                            self.readIssue = issue.message
                        }
                    }
                    self.appendLog("\(source)：\(issue.message)")
                    if issue == .loginExpired, source == "Infuse 连接", self.infuseBridgeRunning {
                        self.infuseBridgeDetail = issue.message
                    }
                }
                if let engine {
                    self.renewal.poll(engine)
                    self.updateLoginState()
                }
            }
        }
    }

    private static let activityLogLimit = 120
    // DateFormatter is confined to MainActor; follow the user's locale and time zone.
    private static let activityLogClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func appendEngineOutput(_ text: String) {
        let lines = text.split(whereSeparator: \.isNewline).suffix(Self.activityLogLimit)
        guard !lines.isEmpty else { return }
        // A pipe read is one arrival. Publish once and never timestamp lines already
        // outside the visible window. Keep each line's text and original order.
        let prefix = Self.activityLogClock.string(from: Date()) + "  "
        var visible = Array(logs.suffix(Self.activityLogLimit - lines.count))
        visible.append(contentsOf: lines.map { prefix + $0 })
        logs = visible
    }

    private func appendLog(_ line: String) {
        let entry = Self.activityLogClock.string(from: Date()) + "  " + line
        if logs.count < Self.activityLogLimit {
            logs.append(entry)
        } else {
            logs = Array(logs.suffix(Self.activityLogLimit - 1)) + [entry]
        }
    }
}

#if QUARKFS_SNAPSHOTS
extension AppModel {
    /// Prepares a deterministic offline state for README window snapshots.
    /// Runs real preflight against injected SystemServices without starting a
    /// live WebDAV listener on port 8686 or touching any real mount folder.
    func bootstrapReadmeFixture(cacheBytes: Int64, logs: [String]) async {
        hasBootstrapped = true
        try? paths.prepare()
        await refreshPreflight()
        infuseBridgeRunning = true
        infuseBridgeActive = true
        infuseBridgeDetail = "已就绪 · 127.0.0.1:\(settings.infusePort)"
        self.cacheBytes = cacheBytes
        self.logs = logs
        readIssue = nil
    }

    /// Shows a save-share state without opening the entry.
    func showSaveShareFixture(_ status: SaveShareStatus) {
        settings.allowPlayerSaveShare = status != .off
        saveShareStatus = status
    }
}
#endif
