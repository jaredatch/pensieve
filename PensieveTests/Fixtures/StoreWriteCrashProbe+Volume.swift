import Foundation
import XCTest
@testable import Pensieve

extension StoreWriteCrashProbe {
    struct DiskToolResult: Equatable {
        let arguments: [String]
        let status: Int32
        let stdout: String
        let stderr: String

        var subcommand: String { arguments.first ?? "" }
    }

    struct DiskToolError: Error, CustomStringConvertible, LocalizedError, Equatable {
        let result: DiskToolResult

        var subcommand: String { result.subcommand }
        var status: Int32 { result.status }
        var stdout: String { result.stdout }
        var stderr: String { result.stderr }

        var description: String {
            "hdiutil \(subcommand) exited \(status); stderr: \(stderr); stdout: \(stdout)"
        }

        var errorDescription: String? { description }
    }

    /// Waits between plain `hdiutil detach` attempts (six plain attempts in total).
    /// Their sum is 2.0 s of waits between tries; each `hdiutil` run adds its own time on top,
    /// so there is no wall-clock bound on unmount.
    static let detachRetryWaits: [TimeInterval] = [0.1, 0.2, 0.4, 0.6, 0.7]

    /// Mounts only a new fixture image beside this probe; the real system allocator chooses its temp location.
    /// Unmounting retries every failed plain `hdiutil detach` attempt—whether `hdiutil` exited non-zero for
    /// any reason or could not be started, not limited to "Resource busy"—across six plain attempts separated
    /// by `detachRetryWaits` (`[0.1, 0.2, 0.4, 0.6, 0.7]`, 2.0 s of waits between tries; each `hdiutil` run adds
    /// its own time on top, so there is no wall-clock bound). After the last plain failure, it tries
    /// `hdiutil detach -force` once and records a single test failure with the last plain and forced attempts
    /// if that also fails.
    func withVolume(_ body: (String) throws -> Void) throws {
        let volume = try attachVolume()
        defer { detachVolume(volume) }
        try body(volume)
    }

    func withVolume(_ body: (String) async throws -> Void) async throws {
        let volume = try attachVolume()
        defer { detachVolume(volume) }
        try await body(volume)
    }

    private func attachVolume() throws -> String {
        let volume = library + ".volume"
        let disk = library + ".sparseimage"
        try FileService().createDirectory(at: volume)
        try diskTool(["create", "-size", "64m", "-fs", "APFS", "-type", "SPARSE", "-volname", "WriterFixture", disk])
        try diskTool(["attach", "-nobrowse", "-mountpoint", volume, disk])
        return volume
    }

    func detachVolume(
        _ volume: String,
        runTool: (([String]) throws -> DiskToolResult)? = nil,
        wait: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        let run = runTool ?? { try self.runDiskTool($0) }
        guard var lastPlainFailure = Self.runDetachAttempt(["detach", volume], using: run) else {
            return
        }

        for delay in Self.detachRetryWaits {
            wait(delay)
            guard let failure = Self.runDetachAttempt(["detach", volume], using: run) else {
                return
            }
            lastPlainFailure = failure
        }

        guard let forcedFailure = Self.runDetachAttempt(["detach", "-force", volume], using: run) else {
            let summary = Self.singleLine(lastPlainFailure)
            print("Fixture detach forced for \(volume) after busy unmount: \(summary)")
            return
        }

        XCTFail(
            "Fixture detach failed for \(volume) (image may still be attached). "
            + "Last plain attempt: \(lastPlainFailure). "
            + "Forced attempt: \(forcedFailure)."
        )
    }

    func diskTool(_ arguments: [String]) throws {
        let result = try runDiskTool(arguments)
        guard result.status == 0 else { throw DiskToolError(result: result) }
    }

    func runDiskTool(_ arguments: [String]) throws -> DiskToolResult {
        let fileService = FileService()
        let prefix = library + ".hdiutil-\(UUID().uuidString)"
        let stdoutPath = prefix + ".stdout"
        let stderrPath = prefix + ".stderr"
        try fileService.writeData(at: stdoutPath, data: Data())
        try fileService.writeData(at: stderrPath, data: Data())
        defer {
            try? fileService.deleteFile(at: stdoutPath)
            try? fileService.deleteFile(at: stderrPath)
        }

        guard let stdoutHandle = FileHandle(forWritingAtPath: stdoutPath) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard let stderrHandle = FileHandle(forWritingAtPath: stderrPath) else {
            try? stdoutHandle.close()
            throw CocoaError(.fileWriteUnknown)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle
        do {
            try process.run()
        } catch {
            try? stdoutHandle.close()
            try? stderrHandle.close()
            throw error
        }

        process.waitUntilExit()
        try? stdoutHandle.close()
        try? stderrHandle.close()

        let stdout = readCapturedOutput(at: stdoutPath)
        let stderr = readCapturedOutput(at: stderrPath)
        return DiskToolResult(
            arguments: arguments,
            status: process.terminationStatus,
            stdout: stdout,
            stderr: stderr
        )
    }

    private func readCapturedOutput(at path: String) -> String {
        do {
            let data = try readToolOutput(path)
            return String(bytes: data, encoding: .utf8)
                ?? String(bytes: data, encoding: .isoLatin1)
                ?? ""
        } catch {
            return "<unreadable output: \(error)>"
        }
    }

    private static func runDetachAttempt(
        _ arguments: [String],
        using run: ([String]) throws -> DiskToolResult
    ) -> String? {
        do {
            let result = try run(arguments)
            return result.status == 0 ? nil : DiskToolError(result: result).description
        } catch {
            return String(describing: error)
        }
    }

    private static func singleLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}
