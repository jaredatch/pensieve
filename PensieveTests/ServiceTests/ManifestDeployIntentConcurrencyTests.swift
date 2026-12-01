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
}
