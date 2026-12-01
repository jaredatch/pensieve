import Darwin
import SwiftData
import XCTest
@testable import Pensieve

extension ManifestDeployIntentTests {
    func testConcurrentRetractVsAddConverges() throws {
        let git = try makeTracedGit()
        let remote = try seedRemote(git: git, intents: [record(slug: "alpha")])
        let cloneA = tempDir + "/retract-a"
        let cloneB = tempDir + "/retract-b"
        try cloneRepository(git: git, remote: remote, into: cloneA)
        try cloneRepository(git: git, remote: remote, into: cloneB)

        try service.write(snapshot([]), toRoot: cloneA)
        XCTAssertTrue(try NativeTestWork.run { [self] in try git.stageAllAndCommit(at: cloneA, message: "retract alpha") })
        try NativeTestWork.run { [self] in try git.push(at: cloneA, credential: nil) }

        try service.write(snapshot([record(slug: "alpha"), record(slug: "beta")]), toRoot: cloneB)
        XCTAssertTrue(try NativeTestWork.run { [self] in try git.stageAllAndCommit(at: cloneB, message: "add beta") })
        XCTAssertEqual(try NativeTestWork.run { [self] in try git.pullRebase(at: cloneB, credential: nil) }, .merged)
        try NativeTestWork.run { [self] in try git.push(at: cloneB, credential: nil) }
        XCTAssertEqual(try NativeTestWork.run { [self] in try git.pullRebase(at: cloneA, credential: nil) }, .merged)

        XCTAssertEqual(try NativeTestWork.run { [self] in
            try service.read(fromRoot: cloneA)
        }.deployIntents.map(\.skillSlug), ["beta"])
        XCTAssertEqual(try NativeTestWork.run { [self] in
            try service.read(fromRoot: cloneB)
        }.deployIntents.map(\.skillSlug), ["beta"])
    }

    func testSameEntryRetractVsModifyConflicts() throws {
        let git = try makeTracedGit()
        let remote = try seedRemote(git: git, intents: [record()])
        let cloneA = tempDir + "/delete-a"
        let cloneB = tempDir + "/modify-b"
        try cloneRepository(git: git, remote: remote, into: cloneA)
        try cloneRepository(git: git, remote: remote, into: cloneB)
        try service.write(snapshot([]), toRoot: cloneA)
        XCTAssertTrue(try NativeTestWork.run { [self] in try git.stageAllAndCommit(at: cloneA, message: "delete") })
        try NativeTestWork.run { [self] in try git.push(at: cloneA, credential: nil) }
        try service.write(snapshot([record(platform: "grok")]), toRoot: cloneB)
        XCTAssertTrue(try NativeTestWork.run { [self] in try git.stageAllAndCommit(at: cloneB, message: "modify") })

        assertIntentConflict(try NativeTestWork.run { [self] in try git.pullRebase(at: cloneB, credential: nil) })
        try NativeTestWork.run { [self] in try git.abortRebase(at: cloneB) }
    }

    func testSameEntryConcurrentEditConflicts() throws {
        let git = try makeTracedGit()
        let remote = try seedRemote(git: git, intents: [record()])
        let cloneA = tempDir + "/edit-a"
        let cloneB = tempDir + "/edit-b"
        try cloneRepository(git: git, remote: remote, into: cloneA)
        try cloneRepository(git: git, remote: remote, into: cloneB)
        try service.write(snapshot([record(platform: "grok")]), toRoot: cloneA)
        XCTAssertTrue(try NativeTestWork.run { [self] in try git.stageAllAndCommit(at: cloneA, message: "edit grok") })
        try NativeTestWork.run { [self] in try git.push(at: cloneA, credential: nil) }
        try service.write(snapshot([record(platform: "cursor")]), toRoot: cloneB)
        XCTAssertTrue(try NativeTestWork.run { [self] in try git.stageAllAndCommit(at: cloneB, message: "edit cursor") })

        assertIntentConflict(try NativeTestWork.run { [self] in try git.pullRebase(at: cloneB, credential: nil) })
        try NativeTestWork.run { [self] in try git.abortRebase(at: cloneB) }

        let tracePath = try XCTUnwrap(gitTracePath)
        let trace = try ManifestDeployIntentTestSupport.readTrace(at: tracePath)
        for words in [["git", "commit"], ["receive-pack"], ["git", "fetch"], ["git", "rebase", "--abort"]] {
            XCTAssertTrue(
                ManifestDeployIntentTestSupport.traceContainsCommand(words, in: trace),
                "Expected trace to record \(words.joined(separator: " "))"
            )
        }
    }

    func testDeploysTreeExcludedFromUnionAttributes() throws {
        let git = try makeTracedGit()
        let remote = try seedRemote(git: git, intents: [])
        let clone = tempDir + "/attributes"
        try cloneRepository(git: git, remote: remote, into: clone)
        let engine = SyncEngine(
            gitService: AllowlistedRemoteGit(wrapping: git),
            manifestService: service,
            storeRebuildService: StoreRebuildService(),
            fileService: fileService,
            lockPath: tempDir + "/attributes.lock"
        )
        _ = try NativeTestWork.run(container: try makeContext().container) { [self] jobContext in
            try engine.sync(root: clone, message: "install controls", credential: nil, context: jobContext)
        }
        let attributes = try fileService.readFile(at: clone + "/.gitattributes")
        XCTAssertFalse(attributes.contains("deploys"))
        XCTAssertTrue(attributes.contains("manifest/categories/*.yaml merge=union"))
    }

    private func makeTracedGit() throws -> GitService {
        let tracePath = tempDir + "/git.trace"
        let wrapperPath = tempDir + "/git-trace-wrapper.sh"
        gitTracePath = tracePath
        return try ManifestDeployIntentTestSupport.makeTracingGit(
            wrapperPath: wrapperPath,
            tracePath: tracePath,
            askpassHelperPath: tempDir + "/git-askpass.sh"
        )
    }

    private func cloneRepository(git: GitService, remote: String, into destination: String) throws {
        try NativeTestWork.run {
            try git.clone(remote: remote, into: destination, credential: nil)
        }
        try ManifestDeployIntentTestSupport.disableAutoMaintenance(inRepository: destination)
    }

    private func assertIntentConflict(
        _ result: PullResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .conflicted(paths) = result else {
            return XCTFail("expected conflict, got \(result)", file: file, line: line)
        }
        XCTAssertEqual(paths, ["manifest/deploys/" + Self.machineA + "/alpha.yaml"], file: file, line: line)
    }

    private func seedRemote(git: GitService, intents: [DeployIntentRecord]) throws -> String {
        let remotePath = tempDir + "/remote-" + UUID().uuidString + ".git"
        try ManifestDeployIntentTestSupport.runScrubbedGit(["init", "--bare", "--initial-branch=main", remotePath])
        try ManifestDeployIntentTestSupport.disableAutoMaintenance(inRepository: remotePath, bare: true)
        let remote = "file://" + remotePath
        let seed = tempDir + "/seed-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: seed, withIntermediateDirectories: true)
        try NativeTestWork.run { [self] in try git.initRepository(at: seed) }
        try ManifestDeployIntentTestSupport.disableAutoMaintenance(inRepository: seed)
        try NativeTestWork.run { [self] in try git.setRemote(remote, at: seed) }
        try service.write(snapshot(intents), toRoot: seed)
        XCTAssertTrue(try NativeTestWork.run { [self] in try git.stageAllAndCommit(at: seed, message: "seed") })
        try NativeTestWork.run { [self] in try git.push(at: seed, credential: nil) }
        return remote
    }

    func testTraceCatchesAMaintenanceLaunch() throws {
        let tracePath = tempDir + "/control-git.trace"
        let tracingGit = try ManifestDeployIntentTestSupport.makeTracingGit(
            wrapperPath: tempDir + "/control-git-wrapper.sh", tracePath: tracePath, ignoreHostConfig: true
        )
        let repo = tempDir + "/control-repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try NativeTestWork.run { try tracingGit.initRepository(at: repo) }
        let configPath = repo + "/.git/config"
        for key in ["maintenance.autoDetach", "gc.autoDetach"] {
            try ManifestDeployIntentTestSupport.setGitConfig(inConfigFile: configPath, key: key, value: "false")
        }
        try fileService.writeFile(at: repo + "/hello.txt", content: "control\n")
        XCTAssertTrue(try NativeTestWork.run {
            try tracingGit.stageAllAndCommit(at: repo, message: "trigger foreground maintenance")
        })
        XCTAssertFalse(
            try ManifestDeployIntentTestSupport.maintenanceLaunches(inTraceAt: tracePath).isEmpty,
            "Expected detector to report a git maintenance/gc launch in control repo trace"
        )
    }

    func testRefusedRemovalNamesTheEntryAndTheReason() throws {
        let (subdir, sentinelFile) = try makeLockedSubdir(name: "locked-subdir", file: "refused-sentinel-entry.txt")
        let error = try catchRefusedTeardown()
        for text in [String(describing: error), error.localizedDescription] {
            for token in ["NSCocoaErrorDomain", "513", sentinelFile, "[file]", "POSIX 13"] {
                XCTAssertTrue(text.contains(token), text)
            }
            XCTAssertFalse(text.contains("\(subdir) [folder] POSIX 66"), text)
        }
    }

    func testRefusedRemovalListsRunningGitProcesses() throws {
        let (subdir, _) = try makeLockedSubdir(name: "locked-proc-subdir", file: "refused-proc-entry.txt")

        let stdinPipe = Pipe()
        let gitProcess = Process()
        gitProcess.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        gitProcess.arguments = ["hash-object", "--stdin"]
        gitProcess.environment = ManifestDeployIntentTestSupport.scrubbedGitEnvironment
        gitProcess.standardInput = stdinPipe
        gitProcess.standardOutput = FileHandle.nullDevice
        gitProcess.standardError = FileHandle.nullDevice
        try gitProcess.run()
        try? stdinPipe.fileHandleForReading.close()
        addTeardownBlock { try? stdinPipe.fileHandleForWriting.close(); gitProcess.waitUntilExit() }
        let childPID = String(gitProcess.processIdentifier)

        let inTempPID = try spawnDetachedGit(workingDirectory: subdir, sentinel: "detached-in-tempdir")
        let outsidePID = try spawnDetachedGit(workingDirectory: "/", sentinel: "outside-privacy-sentinel")
        XCTAssertEqual(kill(inTempPID, 0), 0)
        XCTAssertEqual(kill(outsidePID, 0), 0)

        let error = try catchRefusedTeardown()
        for text in [String(describing: error), error.localizedDescription] {
            for expected in ["pid=\(childPID)", "hash-object --stdin", "pid=\(inTempPID)",
                             "detached-in-tempdir", "other git process"] {
                XCTAssertTrue(text.contains(expected), text)
            }
            for forbidden in ["outside-privacy-sentinel", "pid=\(outsidePID)"] {
                XCTAssertFalse(text.contains(forbidden), text)
            }
        }
    }

    private func makeLockedSubdir(name: String, file: String) throws -> (subdir: String, sentinelFile: String) {
        let subdir = tempDir + "/" + name
        let sentinelFile = subdir + "/" + file
        try FileManager.default.createDirectory(atPath: subdir, withIntermediateDirectories: true)
        try fileService.writeFile(at: sentinelFile, content: "cannot delete\n")
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: subdir) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: subdir)
        return (subdir, sentinelFile)
    }

    private func catchRefusedTeardown() throws -> Error {
        do {
            try tearDownWithError()
            XCTFail("Expected tearDownWithError to throw when removal is refused")
            throw ManifestDeployIntentTestSupport.MessageError(message: "tearDownWithError did not throw")
        } catch { return error }
    }

    private func spawnDetachedGit(workingDirectory: String, sentinel: String) throws -> pid_t {
        let stdinPipe = Pipe(), pidPipe = Pipe(), launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        var env = ManifestDeployIntentTestSupport.scrubbedGitEnvironment
        env["GIT_CEILING_DIRECTORIES"] = workingDirectory == "/" ? "/" : tempDir
        launcher.environment = env
        launcher.arguments = [
            "-c", "/usr/bin/git -c pensieve.sentinel=\(sentinel) hash-object --stdin <&0 >/dev/null 2>&1 & echo $!"
        ]
        launcher.standardInput = stdinPipe
        launcher.standardOutput = pidPipe
        launcher.standardError = FileHandle.nullDevice
        try launcher.run()
        try? stdinPipe.fileHandleForReading.close()
        let pidData = pidPipe.fileHandleForReading.readDataToEndOfFile()
        launcher.waitUntilExit()
        let pidText = ManifestDeployIntentTestSupport.decodeLossyUTF8(pidData).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText), "Expected detached git pid, got: \(pidText)")
        addTeardownBlock { try? stdinPipe.fileHandleForWriting.close(); if kill(pid, 0) == 0 { kill(pid, SIGTERM) } }
        return pid
    }
}

enum ManifestDeployIntentTestSupport {
    static let scrubbedGitEnvironment = [
        "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"
    ]
    struct MessageError: Error, LocalizedError, CustomStringConvertible {
        let message: String
        var description: String { message }
        var errorDescription: String? { message }
    }
    struct GitProcessEntry: Equatable { let pid, ppid, elapsed, command: String }
    struct GitProcessSnapshot: Equatable { let relevant: [GitProcessEntry]; let otherCount: Int }

    static func runScrubbedGit(_ arguments: [String]) throws {
        let process = Process(), outputPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.environment = scrubbedGitEnvironment
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        try process.run()
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = decodeLossyUTF8(outputData).trimmingCharacters(in: .whitespacesAndNewlines)
            let cmd = arguments.joined(separator: " ")
            throw MessageError(message: "/usr/bin/git \(cmd) failed (\(process.terminationStatus)): \(output)")
        }
    }

    static func setGitConfig(inConfigFile configPath: String, key: String, value: String) throws {
        guard FileManager.default.fileExists(atPath: configPath) else {
            throw MessageError(message: "Expected git config file does not exist: \(configPath)")
        }
        try runScrubbedGit(["config", "--file", configPath, key, value])
    }

    static func disableAutoMaintenance(inRepository path: String, bare: Bool = false) throws {
        let configPath = bare ? path + "/config" : path + "/.git/config"
        try setGitConfig(inConfigFile: configPath, key: "maintenance.auto", value: "false")
        try setGitConfig(inConfigFile: configPath, key: "gc.auto", value: "0")
    }

    static func makeTracingGit(
        wrapperPath: String, tracePath: String,
        askpassHelperPath: String = TestPaths.gitAskpassHelperPath, ignoreHostConfig: Bool = false
    ) throws -> GitService {
        var lines = ["#!/bin/sh", "export GIT_TRACE=\(shellSingleQuoted(tracePath))"]
        if ignoreHostConfig { lines += ["export GIT_CONFIG_NOSYSTEM=1", "export GIT_CONFIG_GLOBAL=/dev/null"] }
        lines.append("exec /usr/bin/git \"$@\"")
        try (lines.joined(separator: "\n") + "\n").write(toFile: wrapperPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapperPath)
        return GitService(askpassHelperPath: askpassHelperPath, executablePath: wrapperPath)
    }

    static func readTrace(at path: String) throws -> String {
        decodeLossyUTF8(try Data(contentsOf: URL(fileURLWithPath: path)))
    }

    static func maintenanceLaunches(in traceContent: String) -> [String] {
        traceContent.split(whereSeparator: \.isNewline).map(String.init).filter {
            $0.contains("run_command:") && ($0.contains("maintenance run") || $0.contains("gc --auto"))
        }
    }

    static func maintenanceLaunches(inTraceAt path: String) throws -> [String] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        return maintenanceLaunches(in: try readTrace(at: path))
    }

    static func traceContainsCommand(_ words: [String], in traceContent: String) -> Bool {
        for rawLine in traceContent.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard line.contains("trace: built-in:") || line.contains("trace: run_command:") else { continue }
            var cursor = line.startIndex
            var matched = true
            for word in words {
                guard let range = line.range(of: word, range: cursor..<line.endIndex) else { matched = false; break }
                cursor = range.upperBound
            }
            if matched { return true }
        }
        return false
    }

    static func decodeLossyUTF8(_ data: Data) -> String {
        String(bytes: data, encoding: .utf8) ?? String(bytes: data, encoding: .isoLatin1) ?? ""
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func runningGitProcesses(scopedTo tempDir: String) -> Result<GitProcessSnapshot, Error> {
        let process = Process(), stdoutPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axww", "-o", "pid=,ppid=,etime=,command="]
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                return .failure(MessageError(message: "/bin/ps failed with exit \(process.terminationStatus)"))
            }
            let rows = decodeLossyUTF8(data).split(whereSeparator: \.isNewline).compactMap { splitPSLine(String($0)) }
            return .success(filterGitProcesses(rows, scopedTo: tempDir))
        } catch { return .failure(error) }
    }

    private static func filterGitProcesses(_ rows: [GitProcessEntry], scopedTo tempDir: String) -> GitProcessSnapshot {
        var parentByPID: [pid_t: pid_t] = [:]
        for row in rows { if let pid = pid_t(row.pid), let ppid = pid_t(row.ppid) { parentByPID[pid] = ppid } }
        let myPID = getpid()
        let rawRoot = ManifestDeployIntentTeardownDiagnostics.trimTrailingSlashes(tempDir)
        let resolvedRoot = ManifestDeployIntentTeardownDiagnostics.resolvedPath(rawRoot)
        var relevant: [GitProcessEntry] = []
        var otherCount = 0
        for row in rows where commandNamesGit(row.command) {
            let pid = pid_t(row.pid) ?? 0
            let isDescendant = pid > 0 && ManifestDeployIntentTeardownDiagnostics.descendsFrom(
                myPID, pid: pid, parentByPID: parentByPID
            )
            let mentionsTempDir = row.command.contains(rawRoot) || row.command.contains(resolvedRoot)
            let cwdInTempDir = pid > 0 && (ManifestDeployIntentTeardownDiagnostics.processWorkingDirectory(pid).map {
                let cwd = ManifestDeployIntentTeardownDiagnostics.resolvedPath($0)
                return cwd == resolvedRoot || cwd.hasPrefix(resolvedRoot + "/")
            } ?? false)
            if isDescendant || mentionsTempDir || cwdInTempDir { relevant.append(row) } else { otherCount += 1 }
        }
        return GitProcessSnapshot(relevant: relevant, otherCount: otherCount)
    }

    private static func splitPSLine(_ line: String) -> GitProcessEntry? {
        let parts = line.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard parts.count == 4 else { return nil }
        let command = String(parts[3]).trimmingCharacters(in: .whitespaces)
        return command.isEmpty ? nil : GitProcessEntry(
            pid: String(parts[0]), ppid: String(parts[1]), elapsed: String(parts[2]), command: command
        )
    }

    private static func commandNamesGit(_ command: String) -> Bool {
        for (index, token) in command.split(whereSeparator: \.isWhitespace).prefix(5).enumerated() {
            if index > 0 && token.hasPrefix("-") { break }
            let base = (String(token) as NSString).lastPathComponent.lowercased()
            if base == "git" || base.hasPrefix("git-") { return true }
        }
        return false
    }
}
