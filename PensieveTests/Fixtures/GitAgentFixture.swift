import Darwin
import Foundation
@testable import Pensieve

/// A real, disposable ssh-agent holds a generated key. An offline SSH transport checks that the
/// inherited socket exposes exactly that key before serving upload-pack/receive-pack locally.
/// This tests agent passthrough and git operations, not an SSH server or host-key verification.
final class GitAgentFixture {
    let fixture: GitCredentialFixture
    let socketDirectory: String
    private let driverProcess = AgentDriverProcess()
    var agentPID: String { get throws { try fixture.files.readFile(at: socketDirectory + "/pid") } }
    var socket: String { socketDirectory + "/s" }

    init() throws {
        fixture = try GitCredentialFixture(transport: .ssh)
        socketDirectory = TestTemporaryDirectory.path + "pa-" + UUID().uuidString.prefix(8)
        do {
            try fixture.files.createDirectory(at: socketDirectory)
            try startAgent()
            _ = try Self.tool("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", fixture.base + "/key"])
            _ = try Self.tool("ssh-add", [fixture.base + "/key"], environment: ["SSH_AUTH_SOCK": "s"],
                              workingDirectory: socketDirectory)
            let transport = fixture.base + "/ssh"
            try fixture.files.writeExecutableFile(at: transport, content: """
                #!/bin/sh
                if [ "$SSH_AUTH_SOCK" != '\(socket)' ] ||
                   ! (cd '\(socketDirectory)' && SSH_AUTH_SOCK=s /usr/bin/ssh-add -L) |
                     /usr/bin/cmp -s - '\(fixture.base)/key.pub'; then
                  printf 'Permission denied (publickey).\\n' >&2
                  exit 255
                fi
                printf 'agent\\n' >> '\(fixture.base)/agent-calls'
                for argument in "$@"; do command="$argument"; done
                exec /bin/sh -c "$command"
                """ + "\n")
            let config = try fixture.files.readFile(at: fixture.config)
            try fixture.files.writeFile(at: fixture.config, content: config + "\n[core]\n    sshCommand = \(transport)\n")
        } catch {
            try? stopAgent()
            try? fixture.remove()
            try? fixture.files.deleteDirectory(at: socketDirectory)
            throw error
        }
    }

    func remove() throws {
        defer {
            try? fixture.remove()
            try? fixture.files.deleteDirectory(at: socketDirectory)
        }
        try stopAgent()
    }

    /// Sends SIGKILL to the agent's process group while this fixture still owns the unreaped driver.
    /// Does nothing once the driver has been reaped or if no driver was started.
    func rescueKillGroup() {
        driverProcess.rescueKillGroup()
    }

    private func startAgent() throws {
        // Bind and connect with a relative name: even a deeply nested TestRuns root fits AF_UNIX.
        // The driver owns a foreground agent without parsing ssh-agent's output. Its deadline
        // exceeds test.sh’s 180-second test limit; it stops an orphan after a host crash.
        let driver = fixture.base + "/agent-driver"
        try fixture.files.writeExecutableFile(at: driver, content: """
            #!/bin/sh
            /usr/bin/ssh-agent -D -a s &
            child=$!
            printf '%s' "$child" > pid
            /bin/sleep 3600 &
            timer=$!
            trap 'kill "$child" "$timer" 2>/dev/null; wait "$child" "$timer" 2>/dev/null' EXIT
            trap 'exit 0' HUP INT TERM
            wait "$timer"
            """ + "\n")
        try driverProcess.start(executable: driver, workingDirectory: socketDirectory)
        let deadline = ContinuousClock.now + .seconds(TestWait.timeoutSeconds)
        while !fixture.files.fileExists(at: socket) {
            guard !driverProcess.hasExited(until: deadline), ContinuousClock.now < deadline else {
                throw AgentFailure.noSocket
            }
            AgentDriverPOSIX.sleepPoll(until: deadline)
        }
    }

    private func stopAgent() throws {
        try driverProcess.stop()
    }

    deinit { try? remove() }

    @discardableResult
    private static func tool(_ name: String, _ args: [String], environment: [String: String] = [:],
                             workingDirectory: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/" + name)
        process.arguments = args
        process.currentDirectoryURL = workingDirectory.map { URL(fileURLWithPath: $0) }
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let error = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(args: [name] + args, exitCode: process.terminationStatus,
                                         stderr: String(bytes: error, encoding: .utf8) ?? "")
        }
        return String(bytes: output, encoding: .utf8) ?? ""
    }
}

private final class AgentDriverProcess {
    private static let stopBudget: Duration = .seconds(10)
    private static let termGracePeriod: Duration = .seconds(2)

    private let stateLock = NSLock()
    private var state = DriverState()

    func start(executable: String, workingDirectory: String) throws {
        let child = try AgentDriverPOSIX.spawn(executable, workingDirectory: workingDirectory)
        stateLock.withLock {
            state.pid = child
            state.ownsUnreapedDriver = true
            state.recordedMembers.insert(child)
        }
    }

    func rescueKillGroup() {
        stateLock.withLock {
            guard state.ownsUnreapedDriver, let pid = state.pid else { return }
            _ = killpg(pid, SIGKILL)
        }
    }

    func hasExited(until deadline: ContinuousClock.Instant) -> Bool {
        while true {
            let outcome: ExitObservation = stateLock.withLock {
                guard state.ownsUnreapedDriver, let pid = state.pid else { return .exited }
                var info = siginfo_t()
                let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
                if result == 0 {
                    let exited = info.si_pid == pid
                        && (info.si_code == CLD_EXITED || info.si_code == CLD_KILLED || info.si_code == CLD_DUMPED)
                    return exited ? .exited : .running
                }
                if errno == EINTR { return .interrupted }
                return .exited
            }
            switch outcome {
            case .exited: return true
            case .running: return false
            case .interrupted:
                if ContinuousClock.now >= deadline { return false }
            }
        }
    }

    func stop() throws {
        let action: StopAction = stateLock.withLock {
            guard let pid = state.pid else { return .nothing }
            if state.stoppedCleanly { return .nothing }
            if state.stopDeadline == nil {
                let deadline = ContinuousClock.now + Self.stopBudget
                state.stopDeadline = deadline
                return .firstStop(pid: pid, deadline: deadline)
            }
            return .retryWithoutWaiting(pid: pid)
        }

        switch action {
        case .nothing:
            return
        case .retryWithoutWaiting(let pid):
            guard tryOnePassStopWithoutWaiting(pid: pid) else {
                throw AgentFailure.stopTimedOut
            }
        case .firstStop(let pid, let deadline):
            try performBoundedStop(pid: pid, deadline: deadline)
        }
    }

    private func performBoundedStop(pid: pid_t, deadline: ContinuousClock.Instant) throws {
        recordMembersAndSignalGroup(SIGTERM)

        let graceDeadline = min(ContinuousClock.now + Self.termGracePeriod, deadline)
        while ContinuousClock.now < graceDeadline {
            if hasExited(until: graceDeadline) { break }
            AgentDriverPOSIX.sleepPoll(until: graceDeadline)
        }

        sendForceKillFallback()

        guard reapDriver(until: deadline) else {
            throw AgentFailure.stopTimedOut
        }

        guard waitForRecordedMembersToExit(excluding: pid, until: deadline) else {
            throw AgentFailure.stopTimedOut
        }

        stateLock.withLock { state.stoppedCleanly = true }
    }

    private func sendForceKillFallback() {
        recordMembersAndSignalGroup(SIGKILL)
    }

    private func recordMembersAndSignalGroup(_ signal: Int32) {
        stateLock.withLock {
            guard state.ownsUnreapedDriver, let pid = state.pid else { return }
            state.recordedMembers.formUnion(AgentDriverPOSIX.processGroupMembers(pgid: pid))
            _ = killpg(pid, signal)
        }
    }

    private func tryOnePassStopWithoutWaiting(pid: pid_t) -> Bool {
        let membersToCheck: [pid_t]? = stateLock.withLock {
            if state.ownsUnreapedDriver {
                state.recordedMembers.formUnion(AgentDriverPOSIX.processGroupMembers(pgid: pid))
                _ = killpg(pid, SIGKILL)
                var attempts = 0
                while attempts < 16 && attemptReapLocked() == .interrupted {
                    attempts += 1
                }
            }
            guard !state.ownsUnreapedDriver else { return nil }
            return state.recordedMembers.filter { $0 != pid && $0 > 0 }
        }
        guard let membersToCheck else { return false }
        guard !membersToCheck.contains(where: { kill($0, 0) == 0 }) else { return false }
        stateLock.withLock { state.stoppedCleanly = true }
        return true
    }

    private func reapDriver(until deadline: ContinuousClock.Instant) -> Bool {
        while true {
            let attempt = stateLock.withLock { attemptReapLocked() }
            switch attempt {
            case .reaped:
                return true
            case .interrupted:
                if ContinuousClock.now >= deadline { return false }
            case .stillRunning:
                if ContinuousClock.now >= deadline { return false }
                AgentDriverPOSIX.sleepPoll(until: deadline)
            }
        }
    }

    private func attemptReapLocked() -> ReapAttempt {
        guard state.ownsUnreapedDriver, let pid = state.pid else { return .reaped }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid {
            state.ownsUnreapedDriver = false
            return .reaped
        }
        if result == -1 {
            if errno == EINTR { return .interrupted }
            if errno == ECHILD {
                state.ownsUnreapedDriver = false
                return .reaped
            }
        }
        return .stillRunning
    }

    private func waitForRecordedMembersToExit(excluding driverPID: pid_t,
                                              until deadline: ContinuousClock.Instant) -> Bool {
        let members = stateLock.withLock {
            state.recordedMembers.filter { $0 != driverPID && $0 > 0 }
        }
        while true {
            if !members.contains(where: { kill($0, 0) == 0 }) {
                return true
            }
            if ContinuousClock.now >= deadline {
                return false
            }
            AgentDriverPOSIX.sleepPoll(until: deadline)
        }
    }

    private struct DriverState {
        var pid: pid_t?
        var ownsUnreapedDriver = false
        var stopDeadline: ContinuousClock.Instant?
        var stoppedCleanly = false
        var recordedMembers: Set<pid_t> = []
    }

    private enum StopAction {
        case nothing
        case firstStop(pid: pid_t, deadline: ContinuousClock.Instant)
        case retryWithoutWaiting(pid: pid_t)
    }

    private enum ExitObservation {
        case exited
        case running
        case interrupted
    }

    private enum ReapAttempt {
        case reaped
        case stillRunning
        case interrupted
    }
}

private enum AgentDriverPOSIX {
    private static let pollInterval: Duration = .milliseconds(10)

    static func spawn(_ executable: String, workingDirectory: String) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        try requireZero(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        try requireZero(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        var emptyMask = sigset_t()
        var defaultSignals = sigset_t()
        sigemptyset(&emptyMask)
        sigfillset(&defaultSignals)
        try requireZero(posix_spawnattr_setsigmask(&attributes, &emptyMask))
        try requireZero(posix_spawnattr_setsigdefault(&attributes, &defaultSignals))
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        try requireZero(posix_spawnattr_setflags(&attributes, Int16(flags)))

        try requireZero(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try requireZero(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0))
        try requireZero(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0))
        try requireZero(posix_spawn_file_actions_addchdir(&actions, workingDirectory))

        let argv = [strdup(executable)]
        let env = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
        defer { (argv + env).forEach { free($0) } }
        var child: pid_t = 0
        try (argv + [nil]).withUnsafeBufferPointer { argvBuffer in
            try (env + [nil]).withUnsafeBufferPointer { envBuffer in
                try requireZero(posix_spawn(&child, executable, &actions, &attributes,
                                           argvBuffer.baseAddress, envBuffer.baseAddress))
            }
        }
        return child
    }

    static func processGroupMembers(pgid: pid_t) -> [pid_t] {
        var capacity = 64
        var lastResult: [pid_t] = []
        for _ in 0..<4 {
            // proc_listpgrppids takes a byte buffer size, but both calls return a pid_t count.
            let estimated = proc_listpgrppids(pgid, nil, 0)
            if estimated <= 0 { return lastResult }
            let needed = Int(estimated) + 16
            capacity = max(capacity, needed)
            var buffer = [pid_t](repeating: 0, count: capacity)
            let byteCount = Int32(capacity * MemoryLayout<pid_t>.stride)
            let returned = buffer.withUnsafeMutableBytes { rawBuffer in
                proc_listpgrppids(pgid, rawBuffer.baseAddress, byteCount)
            }
            if returned <= 0 { return lastResult }
            let count = min(Int(returned), capacity)
            lastResult = buffer.prefix(count).filter { $0 > 0 }
            if count < capacity {
                return lastResult
            }
            capacity *= 2
        }
        return lastResult
    }

    static func sleepPoll(until deadline: ContinuousClock.Instant) {
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else { return }
        let step = min(remaining, pollInterval)
        let (seconds, attoseconds) = step.components
        let microseconds = max(1, seconds * 1_000_000 + attoseconds / 1_000_000_000_000)
        usleep(useconds_t(min(microseconds, 10_000)))
    }

    private static func requireZero(_ code: Int32) throws {
        guard code == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
    }
}

private enum AgentFailure: Error {
    case noSocket
    case stopTimedOut
}
