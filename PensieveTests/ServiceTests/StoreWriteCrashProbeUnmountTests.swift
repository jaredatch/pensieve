import Foundation
import XCTest
@testable import Pensieve

final class StoreWriteCrashProbeUnmountTests: XCTestCase {
    private struct DirectToolOutput {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private var tempDir: String!

    override func setUpWithError() throws {
        tempDir = TestTemporaryDirectory.path + "PensieveUnmountTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir, FileManager.default.fileExists(atPath: tempDir) {
            try FileManager.default.removeItem(atPath: tempDir)
        }
    }

    func testVolumeThatComesFreeInTheGracePeriodIsNotForced() throws {
        let probe = try StoreWriteCrashProbe(directory: tempDir)
        let mountFolder = tempDir + "/grace.volume"
        var clock: TimeInterval = 0
        var calls: [[String]] = []
        var plainSucceeded = false

        probe.detachVolume(
            mountFolder,
            runTool: { arguments in
                calls.append(arguments)
                if arguments.contains("-force") {
                    return .init(arguments: arguments, status: 0, stdout: "forced", stderr: "")
                }
                if clock >= 1.0 {
                    plainSucceeded = true
                    return .init(arguments: arguments, status: 0, stdout: "detached", stderr: "")
                }
                return .init(arguments: arguments, status: 16, stdout: "", stderr: "busy at \(clock)")
            },
            wait: { delay in
                XCTAssertGreaterThan(delay, 0)
                clock += delay
            }
        )

        XCTAssertTrue(plainSucceeded, "Plain detach should succeed once the volume comes free")
        XCTAssertFalse(
            calls.contains { $0.contains("-force") },
            "Force detach must not run when the volume frees inside the grace period"
        )
        XCTAssertGreaterThanOrEqual(clock, 1.0)
        XCTAssertLessThan(clock, 2.0)
    }

    func testVolumeThatStaysBusyIsForcedOnceAfterTheGracePeriod() throws {
        let probe = try StoreWriteCrashProbe(directory: tempDir)
        let mountFolder = tempDir + "/forced.volume"
        var clock: TimeInterval = 0
        var calls: [(arguments: [String], time: TimeInterval)] = []

        probe.detachVolume(
            mountFolder,
            runTool: { arguments in
                calls.append((arguments, clock))
                if arguments == ["detach", "-force", mountFolder] {
                    return .init(arguments: arguments, status: 0, stdout: "forced", stderr: "")
                }
                return .init(arguments: arguments, status: 16, stdout: "", stderr: "busy at \(clock)")
            },
            wait: { delay in
                XCTAssertGreaterThan(delay, 0)
                clock += delay
            }
        )

        let forcedRuns = calls.filter { $0.arguments.contains("-force") }
        XCTAssertEqual(forcedRuns.count, 1, "Expected exactly one forced detach")
        let lastRun = try XCTUnwrap(calls.last)
        XCTAssertEqual(lastRun.arguments, ["detach", "-force", mountFolder], "Forced detach must be the last run")
        XCTAssertGreaterThanOrEqual(lastRun.time, 2.0, "Forced detach must follow at least 2.0 s of waits")
        XCTAssertLessThanOrEqual(lastRun.time, 2.5, "Forced detach must occur within 2.5 s of waits")
        for earlier in calls.dropLast() {
            XCTAssertEqual(earlier.arguments, ["detach", mountFolder])
        }
    }

    func testUnmountThatFailsEvenForcedIsARecordedFailureWithBothOutputs() throws {
        let probe = try StoreWriteCrashProbe(directory: tempDir)
        let mountFolder = tempDir + "/failing.volume"
        var clock: TimeInterval = 0
        var plainCount = 0
        var forcedCount = 0
        var lastPlainStdout = ""
        var lastPlainStderr = ""
        let forcedStatus: Int32 = 23
        let forcedStdout = "forced-stdout-final"
        let forcedStderr = "forced-stderr-final"
        var matchedFailures = 0
        var recordedDescription = ""

        let options = XCTExpectedFailure.Options()
        options.isStrict = true
        options.issueMatcher = { issue in
            let message = issue.compactDescription
            recordedDescription = message
            let required = [
                "16", lastPlainStderr, lastPlainStdout,
                "\(forcedStatus)", forcedStderr, forcedStdout, mountFolder
            ]
            let matches = !lastPlainStderr.isEmpty && !lastPlainStdout.isEmpty
                && required.allSatisfy { message.contains($0) }
            if matches { matchedFailures += 1 }
            return matches
        }

        XCTExpectFailure("Unmount failing even after force must record one failure with both outputs", options: options) {
            probe.detachVolume(mountFolder, runTool: { arguments in
                if arguments.contains("-force") {
                    forcedCount += 1
                    return .init(arguments: arguments, status: forcedStatus, stdout: forcedStdout, stderr: forcedStderr)
                }
                plainCount += 1
                lastPlainStdout = "plain-stdout-[\(plainCount)]"
                lastPlainStderr = "plain-stderr-[\(plainCount)]"
                return .init(arguments: arguments, status: 16, stdout: lastPlainStdout, stderr: lastPlainStderr)
            }, wait: { clock += $0 })
        }

        XCTAssertEqual(matchedFailures, 1, "Expected exactly one recorded failure")
        XCTAssertGreaterThan(plainCount, 1, "Expected plain retries before forcing detach")
        XCTAssertEqual(forcedCount, 1, "Expected one forced detach attempt")
        XCTAssertFalse(recordedDescription.contains("plain-stderr-[1]"), "Failure must report the last plain stderr")
        XCTAssertFalse(recordedDescription.contains("plain-stdout-[1]"), "Failure must report the last plain stdout")
    }

    func testRealToolErrorsCarryTheToolsOwnStatusAndOutput() throws {
        let probe = try StoreWriteCrashProbe(directory: tempDir)
        let unmountedFolder = tempDir + "/never-mounted"
        try FileService().createDirectory(at: unmountedFolder)
        let missingImage = tempDir + "/missing.sparseimage"

        let cases: [(subcommand: String, arguments: [String])] = [
            ("detach", ["detach", unmountedFolder]),
            ("attach", ["attach", "-nobrowse", missingImage])
        ]

        for testCase in cases {
            XCTAssertFalse(testCase.arguments.contains("-force"))
            let expected = try Self.runRealHdiutil(testCase.arguments, tempDirectory: tempDir)
            XCTAssertNotEqual(expected.status, 0, "Expected real hdiutil \(testCase.subcommand) to fail")
            XCTAssertFalse(
                expected.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "Expected real hdiutil \(testCase.subcommand) to write stderr"
            )

            XCTAssertThrowsError(try probe.diskTool(testCase.arguments)) { error in
                guard let toolError = error as? StoreWriteCrashProbe.DiskToolError else {
                    XCTFail("Expected DiskToolError for \(testCase.subcommand), got \(error)")
                    return
                }
                XCTAssertEqual(toolError.subcommand, testCase.subcommand)
                XCTAssertEqual(toolError.status, expected.status)
                XCTAssertEqual(toolError.stderr, expected.stderr)
                XCTAssertEqual(toolError.stdout, expected.stdout)
                let description = String(describing: error)
                XCTAssertTrue(description.contains(testCase.subcommand), description)
                XCTAssertTrue(description.contains("\(expected.status)"), description)
                XCTAssertTrue(description.contains(expected.stderr), description)
            }
        }
    }

    private static func runRealHdiutil(_ arguments: [String], tempDirectory: String) throws -> DirectToolOutput {
        let fileService = FileService()
        let prefix = tempDirectory + "/direct-hdiutil-\(UUID().uuidString)"
        let stdoutPath = prefix + ".stdout"
        let stderrPath = prefix + ".stderr"
        try fileService.writeData(at: stdoutPath, data: Data())
        try fileService.writeData(at: stderrPath, data: Data())
        defer {
            try? fileService.deleteFile(at: stdoutPath)
            try? fileService.deleteFile(at: stderrPath)
        }

        let stdoutHandle = try XCTUnwrap(FileHandle(forWritingAtPath: stdoutPath))
        let stderrHandle = try XCTUnwrap(FileHandle(forWritingAtPath: stderrPath))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle
        try process.run()
        process.waitUntilExit()
        try stdoutHandle.close()
        try stderrHandle.close()

        let stdoutData = try fileService.readData(at: stdoutPath)
        let stderrData = try fileService.readData(at: stderrPath)
        let stdout = String(bytes: stdoutData, encoding: .utf8) ?? String(bytes: stdoutData, encoding: .isoLatin1) ?? ""
        let stderr = String(bytes: stderrData, encoding: .utf8) ?? String(bytes: stderrData, encoding: .isoLatin1) ?? ""
        return DirectToolOutput(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }
}
