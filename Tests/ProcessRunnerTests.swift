import Foundation
import XCTest

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.withLock { value += 1 }
    }

    var count: Int {
        lock.withLock { value }
    }
}

final class ProcessRunnerTests: XCTestCase {
    func testLargeStdoutAndStderrDoNotDeadlock() async throws {
        // 320 KB on both stdout and stderr far exceeds macOS default pipe buffers (16-64 KB).
        let bytesPerStream = 320 * 1024
        let script = """
        import sys
        chunk_out = b'O' * 8192
        chunk_err = b'E' * 8192
        for _ in range(\(bytesPerStream / 8192)):
            sys.stdout.buffer.write(chunk_out)
            sys.stdout.buffer.flush()
            sys.stderr.buffer.write(chunk_err)
            sys.stderr.buffer.flush()
        """
        let settles = AtomicCounter()
        let output = try await ProcessRunner.run(
            .init(
                binary: "/usr/bin/python3",
                arguments: ["-c", script],
                timeoutSeconds: 8,
                maxOutputBytes: 512 * 1024
            ),
            onSettle: { settles.increment() }
        )

        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.stdout.count, bytesPerStream)
        XCTAssertEqual(output.stderr.count, bytesPerStream)
        XCTAssertFalse(output.stdoutTruncated)
        XCTAssertFalse(output.stderrTruncated)
        XCTAssertEqual(settles.count, 1)
    }

    func testRetainedOutputIsBoundedWithoutBlockingChild() async throws {
        let bytesPerStream = 256 * 1024
        let limit = 4096
        let script = """
        import sys
        sys.stdout.buffer.write(b'ABCD' + b'X' * (\(bytesPerStream) - 4))
        sys.stdout.buffer.flush()
        sys.stderr.buffer.write(b'WXYZ' + b'Y' * (\(bytesPerStream) - 4))
        sys.stderr.buffer.flush()
        """
        let settles = AtomicCounter()
        let output = try await ProcessRunner.run(
            .init(
                binary: "/usr/bin/python3",
                arguments: ["-c", script],
                timeoutSeconds: 8,
                maxOutputBytes: limit
            ),
            onSettle: { settles.increment() }
        )

        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.stdout.count, limit)
        XCTAssertEqual(output.stderr.count, limit)
        XCTAssertTrue(output.stdoutTruncated)
        XCTAssertTrue(output.stderrTruncated)
        XCTAssertTrue(output.stdout.starts(with: Data("ABCD".utf8)))
        XCTAssertTrue(output.stderr.starts(with: Data("WXYZ".utf8)))
        XCTAssertEqual(settles.count, 1)
    }

    func testZeroRetentionLimitStillDrainsLargeOutput() async throws {
        let script = """
        import sys
        sys.stdout.buffer.write(b'Z' * (192 * 1024))
        sys.stdout.buffer.flush()
        """
        let output = try await ProcessRunner.run(
            .init(
                binary: "/usr/bin/python3",
                arguments: ["-c", script],
                timeoutSeconds: 8,
                maxOutputBytes: 0
            )
        )

        XCTAssertEqual(output.exitCode, 0)
        XCTAssertTrue(output.stdout.isEmpty)
        XCTAssertTrue(output.stdoutTruncated)
        XCTAssertFalse(output.stderrTruncated)
    }

    func testTimeoutSettlesExactlyOnce() async {
        let settles = AtomicCounter()
        do {
            _ = try await ProcessRunner.run(
                .init(
                    binary: "/bin/sleep",
                    arguments: ["30"],
                    timeoutSeconds: 0.25
                ),
                onSettle: { settles.increment() }
            )
            XCTFail("Expected timeout error")
        } catch let failure as ProcessRunner.Failure {
            XCTAssertEqual(failure, .timedOut(0.25))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Wait briefly to confirm late terminationHandler never triggers a second callback.
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(settles.count, 1)
    }

    func testCancellationSettlesExactlyOnce() async {
        let settles = AtomicCounter()
        let task = Task {
            try await ProcessRunner.run(
                .init(
                    binary: "/bin/sleep",
                    arguments: ["30"],
                    timeoutSeconds: 10
                ),
                onSettle: { settles.increment() }
            )
        }

        try? await Task.sleep(for: .milliseconds(120))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation error")
        } catch let failure as ProcessRunner.Failure {
            XCTAssertEqual(failure, .cancelled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(settles.count, 1)
    }

    func testPreCancelledTaskSettlesExactlyOnceWithoutLaunching() async {
        let settles = AtomicCounter()
        let task = Task {
            try? await Task.sleep(for: .milliseconds(60))
            return try await ProcessRunner.run(
                .init(
                    binary: "/nonexistent/binary/that/would/fail",
                    timeoutSeconds: 5
                ),
                onSettle: { settles.increment() }
            )
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation error")
        } catch let failure as ProcessRunner.Failure {
            XCTAssertEqual(failure, .cancelled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(settles.count, 1)
    }

    func testTimeoutAndExitRaceAlwaysSettlesOnce() async {
        for _ in 0..<15 {
            let settles = AtomicCounter()
            let task = Task {
                try await ProcessRunner.run(
                    .init(
                        binary: "/bin/sleep",
                        arguments: ["0.05"],
                        timeoutSeconds: 0.05
                    ),
                    onSettle: { settles.increment() }
                )
            }
            _ = try? await task.value
            try? await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(settles.count, 1)
        }
    }

    func testNonZeroExitAndLaunchFailure() async throws {
        let nonZero = try await ProcessRunner.run(
            .init(
                binary: "/bin/sh",
                arguments: ["-c", "echo out; echo err >&2; exit 7"],
                timeoutSeconds: 5
            )
        )
        XCTAssertEqual(nonZero.exitCode, 7)
        XCTAssertEqual(nonZero.stdoutText, "out")
        XCTAssertEqual(nonZero.stderrText, "err")

        let settles = AtomicCounter()
        do {
            _ = try await ProcessRunner.run(
                .init(binary: "/nonexistent/sharkode-missing-binary", timeoutSeconds: 5),
                onSettle: { settles.increment() }
            )
            XCTFail("Expected launch failure")
        } catch let failure as ProcessRunner.Failure {
            if case .launchFailed = failure {
                // Expected.
            } else {
                XCTFail("Expected launchFailed, got \(failure)")
            }
        }
        XCTAssertEqual(settles.count, 1)
    }

    func testRunSyncLargeOutputAndTimeout() {
        let bytesPerStream = 256 * 1024
        let script = """
        import sys
        sys.stdout.buffer.write(b'A' * \(bytesPerStream))
        sys.stdout.buffer.flush()
        sys.stderr.buffer.write(b'B' * \(bytesPerStream))
        sys.stderr.buffer.flush()
        """
        let result = ProcessRunner.runSync(
            .init(
                binary: "/usr/bin/python3",
                arguments: ["-c", script],
                timeoutSeconds: 8,
                maxOutputBytes: 2048
            )
        )
        switch result {
        case .success(let output):
            XCTAssertEqual(output.exitCode, 0)
            XCTAssertEqual(output.stdout.count, 2048)
            XCTAssertEqual(output.stderr.count, 2048)
            XCTAssertTrue(output.stdoutTruncated)
            XCTAssertTrue(output.stderrTruncated)
        case .failure(let error):
            XCTFail("Unexpected sync failure: \(error)")
        }

        let timedOut = ProcessRunner.runSync(
            .init(binary: "/bin/sleep", arguments: ["10"], timeoutSeconds: 0.2)
        )
        XCTAssertEqual(timedOut, .failure(.timedOut(0.2)))
    }
}
