/// Coalesce repeated usage refreshes to one scan in flight and, if requested,
/// one follow-up. A scan that predates a successful clear must never restore
/// its old byte count. All state and publications belong to the main actor.
@MainActor
public final class CacheUsageRefresh {
    public typealias Completion = @MainActor @Sendable (Int64) -> Void
    private let scan: (@escaping Completion) -> Void
    private let publish: (Int64) -> Void
    private var scanning = false
    private var refreshAgain = false
    private var discardCurrent = false

    public init(scan: @escaping (@escaping Completion) -> Void, publish: @escaping (Int64) -> Void) {
        self.scan = scan
        self.publish = publish
    }

    public func request() {
        guard !scanning else { refreshAgain = true; return }
        scanning = true
        discardCurrent = false
        scan { [weak self] bytes in self?.finished(bytes) }
    }

    public func cleared() {
        refreshAgain = false
        discardCurrent = true
        publish(0)
    }

    private func finished(_ bytes: Int64) {
        // Keep the scan marked active until publication returns. An observer
        // can synchronously request a refresh or report another clear.
        if !discardCurrent { publish(bytes) }
        scanning = false
        if refreshAgain {
            refreshAgain = false
            request()
        }
    }
}
