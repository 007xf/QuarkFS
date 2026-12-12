import Foundation

/// One serialized lane per AppModel. Only overlapping preflights may share a
/// lookup (see AppModel); this worker never caches positive or negative results.
public final class MountTableProbe: Sendable {
    public typealias Read = @Sendable (_ path: String, _ timeout: TimeInterval) -> MountPresence
    private let lane = DispatchQueue(label: "com.holmes.QuarkFS.mount-probe", qos: .userInitiated)
    private let read: Read

    public init(tool: URL, read: Read? = nil) {
        self.read = read ?? { path, timeout in
            guard let result = try? ProcessRunner.run(executable: tool, arguments: [], timeout: timeout),
                  result.status == 0, result.standardError.isEmpty else { return .unknown }
            let table = result.standardOutput
            // A successful macOS mount listing always includes the root disk.
            // An empty/truncated/undecodable response is not evidence of absence.
            guard table.hasSuffix("\n"), table.contains(" on / ("), !table.contains("\u{fffd}"),
                  table.split(separator: "\n").allSatisfy({
                      $0.contains(" on /") && $0.contains(" (") && $0.hasSuffix(")")
                  }) else { return .unknown }
            return MountDetector.presence(output: table, path: path)
        }
    }

    public func presence(at path: String, until limit: ContinuousClock.Instant? = nil) async -> MountPresence {
        let clock = ContinuousClock()
        let cap = clock.now.advanced(by: .seconds(15))
        let deadline = min(cap, limit ?? cap)
        guard !Task.isCancelled, clock.now < deadline else { return .unknown }

        // Command teardown (or a previous read on the lane) can exceed the
        // remaining time. The waiter has its own continuous deadline and never
        // joins a blocked child. A late result can reach only its closed stream.
        let (stream, reply) = AsyncStream.makeStream(of: MountPresence.self)
        let work = DispatchWorkItem { [read] in
            defer { reply.finish() }
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { return }
            let seconds = Double(remaining.components.seconds)
                + Double(remaining.components.attoseconds) / 1e18
            let value = read(path, seconds)
            if clock.now < deadline { reply.yield(value) }
        }
        let timer = Task {
            do { try await clock.sleep(until: deadline) } catch { return }
            reply.finish()
        }
        defer { timer.cancel(); work.cancel(); reply.finish() }
        lane.async(execute: work)
        for await value in stream {
            return !Task.isCancelled && clock.now < deadline ? value : .unknown
        }
        return .unknown
    }
}
