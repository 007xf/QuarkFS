import Foundation

/// The fast start applies only to local listener ownership checks, never HTTP.
public enum WebDAVReadiness: Equatable, Sendable {
    case ready
    case failed(String)
    case bindTimeout
    case healthTimeout
    case cancelled

    /// Run in the model's isolation domain. Recheck the process generation after
    /// every suspension; checking only a port does not authorize a credential.
    @MainActor public static func wait(
        isCurrent: () -> Bool,
        ownsListener: () async -> Bool,
        check: (ContinuousClock.Instant) async -> WebDAVHealth,
        now: () -> ContinuousClock.Instant = { ContinuousClock().now },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> Self {
        let firstDelays: [Duration] = [.milliseconds(20), .milliseconds(30), .milliseconds(60), .milliseconds(120)]
        let regularDelay = Duration.milliseconds(150)
        var shortWaits = 0
        var deadline = now().advanced(by: .seconds(10))
        var bound = false
        var timeout: Self { bound ? .healthTimeout : .bindTimeout }
        func current() -> Bool { !Task.isCancelled && isCurrent() }

        while current() {
            guard now() < deadline else { return timeout }
            let owned = await ownsListener()
            guard current() else { return .cancelled }
            let observed = now()
            guard observed < deadline else { return timeout }
            if owned {
                if !bound {
                    deadline = observed.advanced(by: .seconds(22))
                    bound = true
                }
                let health = await check(deadline)
                guard current() else { return .cancelled }
                let stillOwned = await ownsListener()
                guard current() else { return .cancelled }
                // A lost listener invalidates even an apparently successful 207.
                // Never replay a rejected request because this second check failed.
                guard stillOwned else { return .failed("本机连接的监听进程已变更，请检查端口后重试") }
                switch health {
                case .ready: return now() < deadline ? .ready : timeout
                case .failed(let reason): return .failed(reason)
                case .waiting: break
                }
            }

            let remaining = now().duration(to: deadline)
            guard remaining > .zero else { return timeout }
            var delay = regularDelay
            if !bound, shortWaits < firstDelays.count {
                delay = firstDelays[shortWaits]
                shortWaits += 1
            }
            do { try await sleep(min(delay, remaining)) }
            catch { return .cancelled }
        }
        return .cancelled
    }
}
