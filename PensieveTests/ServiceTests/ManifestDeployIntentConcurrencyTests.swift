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
        XCTAssertTrue(
            ManifestDeployIntentTestSupport.traceContainsCommand(["git", "commit"], in: trace),
            "Expected trace to record commit"
        )
        XCTAssertTrue(
            ManifestDeployIntentTestSupport.traceContainsCommand(["receive-pack"], in: trace),
            "Expected trace to record remote receive-pack"
        )
        XCTAssertTrue(
            ManifestDeployIntentTestSupport.traceContainsCommand(["git", "fetch"], in: trace),
            "Expected trace to record fetch"
        )
        XCTAssertTrue(
            ManifestDeployIntentTestSupport.traceContainsCommand(["git", "rebase", "--abort"], in: trace),
            "Expected trace to record rebase --abort"
        )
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
        let wrapperPath = tempDir + "/control-git-wrapper.sh"
        let tracingGit = try ManifestDeployIntentTestSupport.makeTracingGit(
            wrapperPath: wrapperPath, tracePath: tracePath, ignoreHostConfig: true
        )
        let repo = tempDir + "/control-repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try NativeTestWork.run { try tracingGit.initRepository(at: repo) }
        let configPath = repo + "/.git/config"
        try ManifestDeployIntentTestSupport.setGitConfig(
            inConfigFile: configPath, key: "maintenance.autoDetach", value: "false"
        )
        try ManifestDeployIntentTestSupport.setGitConfig(
            inConfigFile: configPath, key: "gc.autoDetach", value: "false"
        )
        try fileService.writeFile(at: repo + "/hello.txt", content: "control\n")
        XCTAssertTrue(try NativeTestWork.run {
            try tracingGit.stageAllAndCommit(at: repo, message: "trigger foreground maintenance")
        })
        let launches = try ManifestDeployIntentTestSupport.maintenanceLaunches(inTraceAt: tracePath)
        XCTAssertFalse(launches.isEmpty, "Expected detector to report a git maintenance/gc launch in control repo trace")
    }

    func testRefusedRemovalNamesTheEntryAndTheReason() throws {
        let subdir = tempDir + "/locked-subdir"
        let sentinelFile = subdir + "/refused-sentinel-entry.txt"
        try FileManager.default.createDirectory(atPath: subdir, withIntermediateDirectories: true)
        try fileService.writeFile(at: sentinelFile, content: "cannot delete\n")
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: subdir)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: subdir)

        var caughtError: Error?
        do { try tearDownWithError() } catch { caughtError = error }
        let error = try XCTUnwrap(caughtError, "Expected tearDownWithError to throw when removal is refused")
        for text in [String(describing: error), error.localizedDescription] {
            XCTAssertTrue(text.contains("NSCocoaErrorDomain"), text)
            XCTAssertTrue(text.contains("513"), text)
            XCTAssertTrue(text.contains(sentinelFile), text)
            XCTAssertTrue(text.contains("[file]"), text)
            XCTAssertTrue(text.contains("POSIX 13"), text)
            XCTAssertFalse(text.contains("\(subdir) [folder] POSIX 66"), text)
        }
    }

    func testRefusedRemovalListsRunningGitProcesses() throws {
        let subdir = tempDir + "/locked-proc-subdir"
        let sentinelFile = subdir + "/refused-proc-entry.txt"
        try FileManager.default.createDirectory(atPath: subdir, withIntermediateDirectories: true)
        try fileService.writeFile(at: sentinelFile, content: "cannot delete\n")
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: subdir)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: subdir)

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
        addTeardownBlock {
            try? stdinPipe.fileHandleForWriting.close()
            gitProcess.waitUntilExit()
        }
        let expectedPID = String(gitProcess.processIdentifier)

        var caughtError: Error?
        do { try tearDownWithError() } catch { caughtError = error }
        let error = try XCTUnwrap(caughtError, "Expected tearDownWithError to throw when removal is refused")
        for text in [String(describing: error), error.localizedDescription] {
            XCTAssertTrue(text.contains("pid=\(expectedPID)"), text)
            XCTAssertTrue(text.contains("hash-object --stdin"), text)
        }
    }
}

enum ManifestDeployIntentTestSupport {
    static let scrubbedGitEnvironment = [
        "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"
    ]

    struct CommandError: Error, LocalizedError, CustomStringConvertible {
        let executable: String
        let arguments: [String]
        let exitCode: Int32
        let output: String
        var description: String {
            "\(executable) \(arguments.joined(separator: " ")) failed with exit \(exitCode): \(output)"
        }
        var errorDescription: String? { description }
    }

    struct ConfigMissingError: Error, LocalizedError, CustomStringConvertible {
        let path: String
        var description: String { "Expected git config file does not exist: \(path)" }
        var errorDescription: String? { description }
    }

    struct GitProcessEntry: Equatable {
        let pid: String
        let ppid: String
        let elapsed: String
        let command: String
    }

    static func runScrubbedGit(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.environment = scrubbedGitEnvironment
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        try process.run()
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = decodeLossyUTF8(outputData).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CommandError(
                executable: "/usr/bin/git", arguments: arguments, exitCode: process.terminationStatus, output: output
            )
        }
    }

    static func setGitConfig(inConfigFile configPath: String, key: String, value: String) throws {
        guard FileManager.default.fileExists(atPath: configPath) else { throw ConfigMissingError(path: configPath) }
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

    static func runningGitProcesses() -> Result<[GitProcessEntry], Error> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axww", "-o", "pid=,ppid=,etime=,command="]
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                return .failure(CommandError(
                    executable: "/bin/ps", arguments: process.arguments ?? [], exitCode: process.terminationStatus, output: ""
                ))
            }
            return .success(decodeLossyUTF8(data).split(whereSeparator: \.isNewline).compactMap { rawLine in
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, let parsed = splitPSLine(line), commandNamesGit(parsed.command) else { return nil }
                return parsed
            })
        } catch { return .failure(error) }
    }

    private static func splitPSLine(_ line: String) -> GitProcessEntry? {
        var index = line.startIndex
        func nextField() -> String? {
            while index < line.endIndex, line[index].isWhitespace { index = line.index(after: index) }
            guard index < line.endIndex else { return nil }
            let start = index
            while index < line.endIndex, !line[index].isWhitespace { index = line.index(after: index) }
            return String(line[start..<index])
        }
        guard let pid = nextField(), let ppid = nextField(), let elapsed = nextField() else { return nil }
        while index < line.endIndex, line[index].isWhitespace { index = line.index(after: index) }
        guard index < line.endIndex else { return nil }
        return GitProcessEntry(pid: pid, ppid: ppid, elapsed: elapsed, command: String(line[index...]))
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
