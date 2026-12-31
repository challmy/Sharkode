import Darwin
import Foundation

/// Runs a short-lived child process while draining stdout and stderr concurrently.
///
/// Reading both pipes while the process is running prevents full pipe buffers from
/// deadlocking the child into a false timeout. Retained bytes are capped per stream
/// while excess output continues to be drained until EOF. Normal exit, timeout,
/// task cancellation, and launch failure compete through a single-settlement gate so
/// every execution resolves exactly once.
enum ProcessRunner {
    struct Configuration: Sendable {
        var binary: String
        var arguments: [String]
        var currentDirectory: String?
        var environment: [String: String]?
        var timeoutSeconds: Double
        var maxOutputBytes: Int

        init(
            binary: String,
            arguments: [String] = [],
            currentDirectory: String? = nil,
            environment: [String: String]? = nil,
            timeoutSeconds: Double = 15,
            maxOutputBytes: Int = 256 * 1024
        ) {
            self.binary = binary
            self.arguments = arguments
            self.currentDirectory = currentDirectory
            self.environment = environment
            self.timeoutSeconds = timeoutSeconds
            self.maxOutputBytes = maxOutputBytes
        }
    }

    struct Output: Sendable, Equatable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let stdoutTruncated: Bool
        let stderrTruncated: Bool

        var stdoutText: String {
            String(decoding: stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var stderrText: String {
            String(decoding: stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    enum Failure: Error, Equatable, LocalizedError, Sendable {
        case launchFailed(String)
        case timedOut(Double)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .launchFailed(let message):
                return message
            case .timedOut(let seconds):
                let display = seconds >= 1 ? "\(Int(seconds.rounded()))s" : String(format: "%.2fs", seconds)
                return "命令执行超时（\(display)）。"
            case .cancelled:
                return "命令已取消。"
            }
        }
    }

    private struct BoundedBuffer {
        let limit: Int
        private(set) var data = Data()
        private(set) var truncated = false

        init(limit: Int) {
            self.limit = max(0, limit)
        }

        mutating func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            if data.count >= limit {
                truncated = true
                return
            }
            let remaining = limit - data.count
            if chunk.count <= remaining {
                data.append(chunk)
            } else {
                data.append(chunk.prefix(remaining))
                truncated = true
            }
        }
    }

    private final class AsyncExecution: @unchecked Sendable {
        private let config: Configuration
        private let onSettle: (@Sendable () -> Void)?
        private let lock = NSLock()

        private var continuation: CheckedContinuation<Output, Error>?
        private var settled = false
        private var cancelRequested = false
        private var terminated = false
        private var pipesDrained = false
        private var exitCode: Int32 = 0

        private var stdoutBuffer: BoundedBuffer
        private var stderrBuffer: BoundedBuffer

        private var process: Process?
        private var outReadHandle: FileHandle?
        private var errReadHandle: FileHandle?
        private var timeoutWork: DispatchWorkItem?

        init(config: Configuration, onSettle: (@Sendable () -> Void)?) {
            self.config = config
            self.onSettle = onSettle
            self.stdoutBuffer = BoundedBuffer(limit: config.maxOutputBytes)
            self.stderrBuffer = BoundedBuffer(limit: config.maxOutputBytes)
        }

        func start(continuation: CheckedContinuation<Output, Error>) {
            let alreadyCancelled: Bool = lock.withLock {
                if settled {
                    return true
                }
                if cancelRequested {
                    settled = true
                    return true
                }
                self.continuation = continuation
                return false
            }

            if alreadyCancelled {
                continuation.resume(throwing: Failure.cancelled)
                onSettle?()
                return
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: config.binary)
            proc.arguments = config.arguments
            if let cwd = config.currentDirectory, !cwd.isEmpty {
                proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
            }
            if let env = config.environment {
                proc.environment = env
            }

            let outPipe = Pipe()
            let errPipe = Pipe()
            let outRead = outPipe.fileHandleForReading
            let errRead = errPipe.fileHandleForReading
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let timeoutSeconds = max(0.001, config.timeoutSeconds)
            let timer = DispatchWorkItem { [weak self] in
                self?.failAndTerminate(.timedOut(timeoutSeconds))
            }

            let cancelledBeforeLaunch: Bool = lock.withLock {
                if settled || cancelRequested {
                    return true
                }
                self.process = proc
                self.outReadHandle = outRead
                self.errReadHandle = errRead
                self.timeoutWork = timer
                return false
            }

            if cancelledBeforeLaunch {
                try? outRead.close()
                try? errRead.close()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                settle(.failure(Failure.cancelled))
                return
            }

            proc.terminationHandler = { [weak self] finished in
                self?.handleTermination(status: finished.terminationStatus)
            }

            do {
                try proc.run()
            } catch {
                try? outRead.close()
                try? errRead.close()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                settle(.failure(Failure.launchFailed(error.localizedDescription)))
                return
            }

            // Close parent-side write ends after launch so EOF arrives immediately when the child exits.
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()

            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + timeoutSeconds,
                execute: timer
            )

            let drainGroup = DispatchGroup()
            let maxBytes = config.maxOutputBytes

            drainGroup.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let captured = ProcessRunner.drainHandle(outRead, limit: maxBytes)
                self?.storeStdout(captured)
                drainGroup.leave()
            }

            drainGroup.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let captured = ProcessRunner.drainHandle(errRead, limit: maxBytes)
                self?.storeStderr(captured)
                drainGroup.leave()
            }

            drainGroup.notify(queue: DispatchQueue.global(qos: .utility)) { [weak self] in
                self?.handlePipesDrained()
            }
        }

        func cancel() {
            let needsAbort: Bool = lock.withLock {
                cancelRequested = true
                return !settled && continuation != nil
            }
            if needsAbort {
                failAndTerminate(.cancelled)
            }
        }

        private func storeStdout(_ buffer: BoundedBuffer) {
            lock.withLock {
                stdoutBuffer = buffer
            }
        }

        private func storeStderr(_ buffer: BoundedBuffer) {
            lock.withLock {
                stderrBuffer = buffer
            }
        }

        private func handleTermination(status: Int32) {
            let readyOutput: Output? = lock.withLock {
                terminated = true
                exitCode = status
                guard !settled, pipesDrained else { return nil }
                return Output(
                    exitCode: exitCode,
                    stdout: stdoutBuffer.data,
                    stderr: stderrBuffer.data,
                    stdoutTruncated: stdoutBuffer.truncated,
                    stderrTruncated: stderrBuffer.truncated
                )
            }
            if let readyOutput {
                settle(.success(readyOutput))
            }
        }

        private func handlePipesDrained() {
            let readyOutput: Output? = lock.withLock {
                pipesDrained = true
                guard !settled, terminated else { return nil }
                return Output(
                    exitCode: exitCode,
                    stdout: stdoutBuffer.data,
                    stderr: stderrBuffer.data,
                    stdoutTruncated: stdoutBuffer.truncated,
                    stderrTruncated: stderrBuffer.truncated
                )
            }
            if let readyOutput {
                settle(.success(readyOutput))
            }
        }

        private func failAndTerminate(_ failure: Failure) {
            let resources: (Process?, FileHandle?, FileHandle?)? = lock.withLock {
                guard !settled else { return nil }
                return (process, outReadHandle, errReadHandle)
            }
            guard let (proc, outRead, errRead) = resources else { return }

            settle(.failure(failure))

            if let proc {
                ProcessRunner.terminateChild(proc)
            }
            try? outRead?.close()
            try? errRead?.close()
        }

        private func settle(_ result: Result<Output, Error>) {
            let payload: (CheckedContinuation<Output, Error>?, DispatchWorkItem?, (@Sendable () -> Void)?)? = lock.withLock {
                guard !settled else { return nil }
                settled = true
                let cont = continuation
                continuation = nil
                let timer = timeoutWork
                timeoutWork = nil
                process = nil
                outReadHandle = nil
                errReadHandle = nil
                return (cont, timer, onSettle)
            }
            guard let (cont, timer, callback) = payload else { return }
            timer?.cancel()
            cont?.resume(with: result)
            callback?()
        }
    }

    private static func drainHandle(_ handle: FileHandle, limit: Int) -> BoundedBuffer {
        var buffer = BoundedBuffer(limit: limit)
        defer { try? handle.close() }
        while true {
            do {
                guard let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty else {
                    break
                }
                buffer.append(chunk)
            } catch {
                break
            }
        }
        return buffer
    }

    private static func terminateChild(_ proc: Process) {
        guard proc.isRunning else { return }
        let pid = proc.processIdentifier
        proc.terminate()
        guard pid > 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
            if proc.isRunning && proc.processIdentifier == pid {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    static func run(
        _ config: Configuration,
        onSettle: (@Sendable () -> Void)? = nil
    ) async throws -> Output {
        if Task.isCancelled {
            onSettle?()
            throw Failure.cancelled
        }

        let execution = AsyncExecution(config: config, onSettle: onSettle)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                execution.start(continuation: continuation)
            }
        } onCancel: {
            execution.cancel()
        }
    }

    /// Synchronous variant using the same concurrent stdout/stderr drain and bounded retention.
    static func runSync(_ config: Configuration) -> Result<Output, Failure> {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: config.binary)
        proc.arguments = config.arguments
        if let cwd = config.currentDirectory, !cwd.isEmpty {
            proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }
        if let env = config.environment {
            proc.environment = env
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        let outRead = outPipe.fileHandleForReading
        let errRead = errPipe.fileHandleForReading
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let stateLock = NSLock()
        var outBuffer = BoundedBuffer(limit: config.maxOutputBytes)
        var errBuffer = BoundedBuffer(limit: config.maxOutputBytes)

        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }

        do {
            try proc.run()
        } catch {
            try? outRead.close()
            try? errRead.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            return .failure(.launchFailed(error.localizedDescription))
        }

        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let drainGroup = DispatchGroup()
        let maxBytes = config.maxOutputBytes

        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let captured = drainHandle(outRead, limit: maxBytes)
            stateLock.withLock { outBuffer = captured }
            drainGroup.leave()
        }

        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let captured = drainHandle(errRead, limit: maxBytes)
            stateLock.withLock { errBuffer = captured }
            drainGroup.leave()
        }

        let timeoutSeconds = max(0.001, config.timeoutSeconds)
        let deadline = DispatchTime.now() + timeoutSeconds

        let allDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            exited.wait()
            drainGroup.wait()
            allDone.signal()
        }

        if allDone.wait(timeout: deadline) == .timedOut {
            terminateChild(proc)
            try? outRead.close()
            try? errRead.close()
            return .failure(.timedOut(timeoutSeconds))
        }

        return stateLock.withLock {
            .success(Output(
                exitCode: proc.terminationStatus,
                stdout: outBuffer.data,
                stderr: errBuffer.data,
                stdoutTruncated: outBuffer.truncated,
                stderrTruncated: errBuffer.truncated
            ))
        }
    }
}
