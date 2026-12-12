import Foundation
import Darwin

public enum ProcessRunnerError: LocalizedError {
    case timedOut
    case outputTooLarge
    case outputUnreadable

    public var errorDescription: String? {
        switch self {
        case .timedOut: "后台命令响应超时，请重试或检查文件系统引擎"
        case .outputTooLarge: "后台命令输出超过大小上限，无法完整读取结果"
        case .outputUnreadable: "无法完整读取后台命令的输出"
        }
    }
}

private final class ProcessOutput: @unchecked Sendable {
    // The normal consumers need complete text (mount table, version, help). Never
    // turn a truncated response into a successful but misleading command result.
    private static let limit = 4 * 1024 * 1024  // per stream
    private let lock = NSLock()
    private var result: Result<Data, ProcessRunnerError> = .success(Data())

    func drain(_ handle: FileHandle) {
        defer { try? handle.close() }
        var scratch = [UInt8](repeating: 0, count: 64 * 1024)
        let value = scratch.withUnsafeMutableBufferPointer { buffer -> Result<Data, ProcessRunnerError> in
            guard let base = buffer.baseAddress else { return .failure(.outputUnreadable) }
            var data = Data()
            var exceeded = false
            while true {
                let n = Darwin.read(handle.fileDescriptor, base, buffer.count)
                if n == 0 { break }
                if n < 0 {
                    if errno == EINTR { continue }
                    return .failure(.outputUnreadable)
                }
                if exceeded { continue } // drain both pipes to EOF; do not deadlock the child
                if n <= Self.limit - data.count { data.append(base, count: n) }
                else { exceeded = true; data.removeAll(keepingCapacity: false) }
            }
            return exceeded ? .failure(.outputTooLarge) : .success(data)
        }
        lock.withLock { result = value }
    }

    func text() throws -> String {
        let data = try lock.withLock { try result.get() }
        return String(decoding: data, as: UTF8.self)
    }
}

public struct ProcessResult: Sendable {
    public let status: Int32
    public let standardOutput: String
    public let standardError: String

    public init(status: Int32, standardOutput: String, standardError: String) {
        self.status = status
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

public enum ProcessRunner {
    public static func run(
        executable: URL,
        arguments: [String],
        input: Data? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval = 15
    ) throws -> ProcessResult {
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        let inputPipe = Pipe()

        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = error
        if input != nil {
            process.standardInput = inputPipe
        }
        if let environment {
            process.environment = environment
        }

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()

        // Drain both pipes while the child runs: waiting first deadlocks once
        // either pipe fills (for example a long engine help/error response).
        let readers = DispatchGroup()
        let stdout = ProcessOutput()
        let stderr = ProcessOutput()
        for (pipe, captured) in [(output, stdout), (error, stderr)] {
            readers.enter()
            DispatchQueue.global().async {
                captured.drain(pipe.fileHandleForReading)
                readers.leave()
            }
        }
        if let input {
            DispatchQueue.global().async {
                try? inputPipe.fileHandleForWriting.write(contentsOf: input)
                try? inputPipe.fileHandleForWriting.close()
            }
        }
        if finished.wait(timeout: .now() + max(0.1, timeout)) == .timedOut {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 1)
            }
            throw ProcessRunnerError.timedOut
        }
        guard readers.wait(timeout: .now() + 1) == .success else {
            throw ProcessRunnerError.timedOut
        }
        return try ProcessResult(
            status: process.terminationStatus,
            standardOutput: stdout.text(),
            standardError: stderr.text()
        )
    }

    /// Stop only a process owned by this app, without blocking the UI thread.
    public static func stop(_ process: Process) async -> Bool {
        // Stopping is a transaction: a cancelled caller still owes the child its
        // grace period (and the caller still waits for the actual cleanup result).
        await Task.detached { await stopToCompletion(process) }.value
    }

    private static func stopToCompletion(_ process: Process) async -> Bool {
        guard process.isRunning else { return true }
        process.terminate()
        for _ in 0..<60 {
            if !process.isRunning { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        for _ in 0..<20 {
            if !process.isRunning { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !process.isRunning
    }
}
