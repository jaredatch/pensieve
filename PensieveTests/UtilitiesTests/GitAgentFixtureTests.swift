import Darwin
import Foundation
import XCTest
@testable import Pensieve

@MainActor
final class GitAgentFixtureTests: XCTestCase {
    func testStartedOffTheMainThreadItStopsFromTheMainActorAndLeavesNothingRunning() throws {
        let agent = try NativeTestWork.run { try GitAgentFixture() }
        let recorded = try recordProcesses(for: agent)
        defer { cleanUpLeakedChildren(recorded) }

        try agent.remove()

        assertNothingRunning(recorded)
    }

    func testStopAfterTheDriverQuitOnItsOwnLeavesNothingRunning() throws {
        let agent = try NativeTestWork.run { try GitAgentFixture() }
        let recorded = try recordProcesses(for: agent)
        defer { cleanUpLeakedChildren(recorded) }

        XCTAssertEqual(kill(recorded.driver.pid, SIGTERM), 0)
        XCTAssertTrue(waitUntilDriverExited(recorded.driver.pid),
                      "Driver did not exit after SIGTERM")

        try agent.remove()

        assertNothingRunning(recorded)
    }

    func testStopClearsTheAgentAndTimerAfterTheDriverWasKilled() throws {
        let agent = try NativeTestWork.run { try GitAgentFixture() }
        let recorded = try recordProcesses(for: agent)
        defer { cleanUpLeakedChildren(recorded) }

        XCTAssertEqual(kill(recorded.driver.pid, SIGKILL), 0)
        XCTAssertTrue(waitUntilDriverExited(recorded.driver.pid),
                      "Driver did not exit after SIGKILL")
        XCTAssertEqual(kill(recorded.agent.pid, 0), 0,
                       "Expected ssh-agent to remain running after the driver was killed")
        XCTAssertEqual(kill(recorded.timer.pid, 0), 0,
                       "Expected sleep timer to remain running after the driver was killed")

        let start = ContinuousClock.now
        try agent.remove()
        let elapsed = ContinuousClock.now - start

        XCTAssertLessThan(elapsed, .seconds(15),
                          "remove() did not return within 15 seconds after the driver was killed")
        assertNothingRunning(recorded)
    }

    func testStopReturnsWithinItsBoundWhenTheDriverIsFrozen() throws {
        let agent = try NativeTestWork.run { try GitAgentFixture() }
        let recorded = try recordProcesses(for: agent)

        XCTAssertEqual(kill(recorded.driver.pid, SIGSTOP), 0)
        XCTAssertTrue(waitUntilDriverStopped(recorded.driver.pid),
                      "Driver did not enter stopped state after SIGSTOP")

        let rescueFlag = RescueFlag()
        let rescueWork = DispatchWorkItem {
            rescueFlag.markFired()
            agent.rescueKillGroup()
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .seconds(30), execute: rescueWork)
        defer {
            rescueWork.cancel()
            agent.rescueKillGroup()
        }

        let start = ContinuousClock.now
        try agent.remove()
        let elapsed = ContinuousClock.now - start
        rescueWork.cancel()

        XCTAssertLessThan(elapsed, .seconds(15),
                          "remove() did not return within 15 seconds when the driver was frozen")
        XCTAssertFalse(rescueFlag.didFire,
                       "Stopping a frozen driver should not need the 30-second rescue")
        assertNothingRunning(recorded)
    }

    private final class RescueFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false

        var didFire: Bool { lock.withLock { fired } }

        func markFired() { lock.withLock { fired = true } }
    }

    private struct ProcessSnapshot {
        let pid: pid_t
        let ppid: pid_t
        let pgid: pid_t
        let state: String
        let command: String
    }

    private struct RecordedAgentProcesses {
        let driver: ProcessSnapshot
        let agent: ProcessSnapshot
        let timer: ProcessSnapshot

        var all: [(label: String, process: ProcessSnapshot)] {
            [("agent-driver", driver), ("ssh-agent", agent), ("sleep", timer)]
        }
    }

    private func recordProcesses(for agent: GitAgentFixture) throws -> RecordedAgentProcesses {
        let agentPID = try XCTUnwrap(pid_t(try agent.agentPID))
        let rows = try processList()
        let agentRow = try XCTUnwrap(rows.first { $0.pid == agentPID },
                                     "Could not find ssh-agent pid \(agentPID) in process list")
        let driverRow = try XCTUnwrap(rows.first { $0.pid == agentRow.ppid },
                                      "Could not find agent-driver pid \(agentRow.ppid) in process list")
        let timerRow = try XCTUnwrap(rows.first { row in
            guard row.ppid == driverRow.pid else { return false }
            let tokens = row.command.split(whereSeparator: { $0.isWhitespace })
            return tokens.count == 2 && tokens[0] == "/bin/sleep"
        }, "Could not find /bin/sleep child of driver pid \(driverRow.pid)")
        return RecordedAgentProcesses(driver: driverRow, agent: agentRow, timer: timerRow)
    }

    private func processList() throws -> [ProcessSnapshot] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid=,pgid=,stat=,args="]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let text = try XCTUnwrap(String(bytes: data, encoding: .utf8))
        return text.split(separator: "\n").compactMap { line -> ProcessSnapshot? in
            let trimmed = line.drop(while: { $0.isWhitespace })
            let fields = trimmed.split(maxSplits: 4, omittingEmptySubsequences: true,
                                       whereSeparator: { $0.isWhitespace })
            guard fields.count == 5,
                  let pid = pid_t(fields[0]),
                  let ppid = pid_t(fields[1]),
                  let pgid = pid_t(fields[2]) else {
                return nil
            }
            return ProcessSnapshot(
                pid: pid,
                ppid: ppid,
                pgid: pgid,
                state: String(fields[3]),
                command: String(fields[4]).trimmingCharacters(in: .whitespaces)
            )
        }
    }

    private func waitUntilDriverExited(_ pid: pid_t) -> Bool {
        let deadline = ContinuousClock.now + .seconds(TestWait.hostedActionTimeoutSeconds)
        while ContinuousClock.now < deadline {
            var info = siginfo_t()
            let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 {
                if info.si_pid == pid
                    && (info.si_code == CLD_EXITED || info.si_code == CLD_KILLED || info.si_code == CLD_DUMPED) {
                    return true
                }
            } else if errno == EINTR {
                continue
            } else if errno == ECHILD {
                return true
            }
            usleep(10_000)
        }
        return false
    }

    private func waitUntilDriverStopped(_ pid: pid_t) -> Bool {
        let deadline = ContinuousClock.now + .seconds(TestWait.hostedActionTimeoutSeconds)
        while ContinuousClock.now < deadline {
            var info = siginfo_t()
            let result = waitid(P_PID, id_t(pid), &info, WSTOPPED | WNOHANG | WNOWAIT)
            if result == 0 {
                if info.si_pid == pid && info.si_code == CLD_STOPPED { return true }
            } else if errno == EINTR {
                continue
            } else {
                return false
            }
            usleep(10_000)
        }
        return false
    }

    private func assertNothingRunning(_ recorded: RecordedAgentProcesses,
                                      file: StaticString = #filePath, line: UInt = #line) {
        for entry in recorded.all {
            XCTAssertEqual(kill(entry.process.pid, 0), -1,
                           "\(entry.label) (pid \(entry.process.pid)) must not remain running",
                           file: file, line: line)
        }
    }

    private func cleanUpLeakedChildren(_ recorded: RecordedAgentProcesses) {
        let survivors = [recorded.agent, recorded.timer].filter { kill($0.pid, 0) == 0 }
        guard !survivors.isEmpty, let rows = try? processList() else { return }
        for child in survivors {
            guard let live = rows.first(where: { $0.pid == child.pid }),
                  live.pgid == child.pgid,
                  live.command == child.command else {
                continue
            }
            _ = kill(child.pid, SIGKILL)
        }
    }
}
