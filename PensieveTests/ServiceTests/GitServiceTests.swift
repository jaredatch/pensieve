import Darwin
import XCTest
@testable import Pensieve

// Frozen PLAN-24 keeps its added service seams in this existing test file and class.
// swiftlint:disable file_length

/// PLAN-08 / 08.1 — GitService against REAL temp git repos over file:// (no network). Proves
/// init→main, clone delivery, up-to-date / merged / conflicted classification, safe rebase abort,
/// nothing-to-commit → false, remote round-trip, and empty-vs-nonempty remote detection.
/// 08.2 adds the HTTPS credential-injection assertions (env-fed askpass; secret never in argv/helper).
final class GitServiceTests: XCTestCase {
    private var tempDir: String!
    private var git: GitService!

    override func setUpWithError() throws {
        try NativeTestWork.run { [self] in
            tempDir = TestTemporaryDirectory.path + "PensieveGitServiceTests-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
            git = GitService(
                fileService: LinkServiceCanonicalDirectoryFileService(
                wrapped: FileService(),
                pathMappings: [((TestPaths.gitAskpassHelperPath), tempDir + "/askpass")],
                physicalSandbox: tempDir
            ),
                askpassHelperPath: TestPaths.gitAskpassHelperPath
            )
        }
    }

    override func tearDownWithError() throws {
        try NativeTestWork.run { [self] in
            if let tempDir, FileManager.default.fileExists(atPath: tempDir) {
                try FileManager.default.removeItem(atPath: tempDir)
            }
        }
    }

}

extension GitServiceTests {
    // MARK: Fixtures

    /// The captured result of one raw `git` fixture invocation (struct, not a 3-tuple, for SwiftLint).
    private struct RawResult {
        let out: String
        let err: String
        let code: Int32
    }

    private struct AskpassWriteBoom: Error {}

    /// A FileService double whose executable-file write always fails — proves an askpass-helper write
    /// failure PROPAGATES out of childEnvironment (10.4 / C3) instead of being try?-swallowed.
    private struct AskpassWriteFailingFileService: FileServiceProtocol {
        func writeExecutableFile(at path: String, content: String) throws { throw AskpassWriteBoom() }
        func readFile(at path: String) throws -> String { "" }
        func writeFile(at path: String, content: String) throws {}
        func deleteFile(at path: String) throws {}
        func fileExists(at path: String) -> Bool { false }
        func isExecutableFile(at path: String) -> Bool { false }
        func directoryExists(at path: String) -> Bool { false }
        func removeEmptyDirectory(at path: String) throws {}
        func createDirectory(at path: String) throws {}
        func deleteDirectory(at path: String) throws {}
        func createSymlink(at linkPath: String, pointingTo targetPath: String) throws {}
        func symlinkTarget(at path: String) throws -> String { "" }
        func isSymlink(at path: String) -> Bool { false }
        func listDirectory(at path: String) throws -> [String] { [] }
        func contentsHash(at path: String) throws -> String { "" }
    }

    /// Test-local raw git (fixtures only — production code uses GitService). Hermetic identity so a
    /// commit works under a config-less test HOME.
    @discardableResult
    private func rawGit(_ args: [String], in dir: String? = nil) throws -> RawResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        if let dir { p.currentDirectoryURL = URL(fileURLWithPath: dir) }
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_AUTHOR_NAME"] = "Test"; env["GIT_AUTHOR_EMAIL"] = "test@pensieve.local"
        env["GIT_COMMITTER_NAME"] = "Test"; env["GIT_COMMITTER_EMAIL"] = "test@pensieve.local"
        p.environment = env
        let o = Pipe(); let e = Pipe()
        p.standardOutput = o; p.standardError = e
        try p.run()
        let od = o.fileHandleForReading.readDataToEndOfFile()
        let ed = e.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return RawResult(out: String(bytes: od, encoding: .utf8) ?? "",
                         err: String(bytes: ed, encoding: .utf8) ?? "",
                         code: p.terminationStatus)
    }

    private func makeBareRemote() throws -> String {
        let remotePath = tempDir + "/remote.git"
        let r = try rawGit(["init", "--bare", remotePath])
        XCTAssertEqual(r.code, 0, "bare init failed: \(r.err)")
        return "file://" + remotePath
    }

    /// A bare remote seeded with one commit on `main` (via init+push — exercises initRepository).
    private func seededRemote() throws -> String {
        let remote = try makeBareRemote()
        let seed = tempDir + "/seed"
        try FileManager.default.createDirectory(atPath: seed, withIntermediateDirectories: true)
        try git.initRepository(at: seed)
        try git.setRemote(remote, at: seed)
        try write("README.md", "seed\n", in: seed)
        XCTAssertTrue(try git.stageAllAndCommit(at: seed, message: "seed"))
        try git.push(at: seed, credential: nil)
        let barePath = String(remote.dropFirst("file://".count))
        let head = try rawGit(["-C", barePath, "symbolic-ref", "HEAD", "refs/heads/main"])
        XCTAssertEqual(head.code, 0, head.err)
        return remote
    }

    private func write(_ name: String, _ content: String, in dir: String) throws {
        try content.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
    }

    private func clone(_ remote: String, _ name: String) throws -> String {
        let dst = tempDir + "/" + name
        try git.clone(remote: remote, into: dst, credential: nil)
        return dst
    }

    // MARK: Tests

    func testReadsAndWritesDisableCredentialHelpersWithoutChangingConfig() throws {
        try NativeTestWork.run { [self] in
            try git.initRepository(at: tempDir)
            try git.runOrThrow(["config", "credential.helper", "fixture-helper"], in: tempDir)
            let config = try FileService().readData(at: tempDir + "/.git/config")
            let configured = try rawGit(["config", "--get-all", "credential.helper"], in: tempDir).out
            let helpers = try GitCancellation.$isReadOnly.withValue(true) {
                try git.runOrThrow(["config", "--get-all", "credential.helper"], in: tempDir).stdout
            }
            XCTAssertEqual(helpers, configured + "\n", "An empty final helper resets the helper chain during checks")
            XCTAssertEqual(try git.runOrThrow(["config", "--get-all", "credential.helper"], in: tempDir).stdout,
                           configured + "\n", "Writing calls also reset their configured credential helpers")
            XCTAssertEqual(try FileService().readData(at: tempDir + "/.git/config"), config)
        }
    }

    func testInitRepositoryYieldsMainBranch() throws {
        try NativeTestWork.run { [self] in
            let work = tempDir + "/w"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try git.initRepository(at: work)
            XCTAssertEqual(try git.runOrThrow(["-C", work, "rev-parse", "--is-inside-work-tree"], in: nil).stdout, "true\n")
            try write("a.txt", "1\n", in: work)
            XCTAssertTrue(try git.stageAllAndCommit(at: work, message: "first"))
            let branch = try rawGit(["-C", work, "rev-parse", "--abbrev-ref", "HEAD"]).out
                .trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(branch, "main")
        }
    }

    func testRemoteAbsentForPlainDirAndUnknownForMissingRoot() throws {
        try NativeTestWork.run { [self] in
            let plain = tempDir + "/plain"
            try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
            XCTAssertNil(try git.remoteURL(at: plain))
            XCTAssertThrowsError(try git.remoteURL(at: tempDir + "/does-not-exist"))
        }
    }

    func testCloneDeliversAFile() throws {
        try NativeTestWork.run { [self] in
            let remote = try seededRemote()
            let b = try clone(remote, "b")
            XCTAssertTrue(FileManager.default.fileExists(atPath: b + "/README.md"))
            let originalHead = try git.commitSHA(at: b)
            try assertCloneRefusesOccupiedStore(remote: remote, destination: b)
            XCTAssertEqual(try git.commitSHA(at: b), originalHead, "Publication must preserve an occupied store")
            XCTAssertEqual(try FileService().readFile(at: b + "/README.md"), "seed\n")
            try assertClonePublicationRace(remote: remote)
            let failures = ["clone", "metadata-write", "metadata-path", "head-probe", "head-read",
                            "checkout", "terminated-checkout"]
            for failure in failures {
                try assertFailedCloneCanRetry(remote: remote, failure: failure)
            }
        }
    }

    func testRemoteURLRoundTrip() throws {
        try NativeTestWork.run { [self] in
            let work = tempDir + "/w"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try git.initRepository(at: work)
            XCTAssertNil(try git.remoteURL(at: work))
            try git.setRemote("file:///tmp/one.git", at: work)
            XCTAssertEqual(try git.remoteURL(at: work), "file:///tmp/one.git")
            try git.setRemote("file:///tmp/two.git", at: work)   // update, not duplicate
            XCTAssertEqual(try git.remoteURL(at: work), "file:///tmp/two.git")
        }
    }

    func testConfiguredRemoteURLIsLiteralUnderInsteadOf() throws {
        try NativeTestWork.run { [self] in
            let work = tempDir + "/remove-remote"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try git.initRepository(at: work)
            let literal = "https://github.com/octocat/pensieve-skills.git"
            try git.setRemote(literal, at: work)
            let rewrite = try rawGit([
                "-C", work, "config", "url.git@github.com:.insteadOf", "https://github.com/"
            ])
            XCTAssertEqual(rewrite.code, 0, rewrite.err)
            XCTAssertEqual(try git.remoteURL(at: work), "git@github.com:octocat/pensieve-skills.git")
            XCTAssertEqual(try git.configuredRemoteURL(at: work), literal)
            try git.removeRemote(at: work)
            XCTAssertNil(try git.configuredRemoteURL(at: work))
        }
    }

    func testConfiguredRemoteURLThrowsOnBrokenRepository() throws {
        try NativeTestWork.run { [self] in
            let work = tempDir + "/broken-repository"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try "not a gitdir\n".write(toFile: work + "/.git", atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try git.configuredRemoteURL(at: work))
        }
    }

    /// A corrupt or missing `.git/HEAD` leaves `.git/config` intact but makes the directory
    /// undiscoverable; the repository-optional `git config --get` then reads the global config and
    /// reports the key absent (exit 1). `--local` turns that into an error (exit 128), so a disconnect
    /// can never report success over a damaged store. (Layer-2 finding, 2026-09-12.)
    func testConfiguredRemoteURLThrowsOnCorruptHEAD() throws {
        try NativeTestWork.run { [self] in
            let work = tempDir + "/corrupt-head"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try git.initRepository(at: work)
            try git.setRemote("https://github.com/octocat/pensieve-skills.git", at: work)
            try "garbage\n".write(toFile: work + "/.git/HEAD", atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try git.configuredRemoteURL(at: work))
        }
    }

    func testRemoveRemoteWithoutOriginThrows() throws {
        try NativeTestWork.run { [self] in
            let work = tempDir + "/remove-missing-remote"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try git.initRepository(at: work)
            XCTAssertThrowsError(try git.removeRemote(at: work))
        }
    }

    func testRemoteHasCommits() throws {
        try NativeTestWork.run { [self] in
            let empty = try makeBareRemote()
            XCTAssertFalse(git.remoteHasCommits(remote: empty, credential: nil))
            let seeded = try seededRemote()
            XCTAssertTrue(git.remoteHasCommits(remote: seeded, credential: nil))
        }
    }

    func testNothingToCommitReturnsFalse() throws {
        try NativeTestWork.run { [self] in
            let remote = try seededRemote()
            let a = try clone(remote, "a")
            XCTAssertFalse(try git.stageAllAndCommit(at: a, message: "noop"))

            let files = FileService()
            let blocked = a + "/skills/bytes/cache"
            try files.createDirectory(at: blocked)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked) }
            XCTAssertThrowsError(try files.listDirectory(at: blocked), "The fixture must actually be unreadable")
            XCTAssertNoThrow(try git.stageAllAndCommit(at: a, message: "unreadable directory"))
            XCTAssertNoThrow(try git.stagePath("README.md", at: a))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked)

            let assets = a + "/skills/bytes/assets"
            try files.writeFile(at: assets + "/a", content: "tracked asset")
            XCTAssertTrue(try git.stageAllAndCommit(at: a, message: "assets"))
            try files.deleteDirectory(at: assets)
            try files.createSymlink(at: assets, pointingTo: "cache")
            XCTAssertTrue(try git.stageAllAndCommit(at: a, message: "directory becomes symlink"))
            XCTAssertFalse(try git.stageAllAndCommit(at: a, message: "symlink noop"))
            try git.push(at: a, credential: nil)
            let b = try clone(remote, "b")
            XCTAssertTrue(files.isSymlink(at: b + "/skills/bytes/assets"))
            XCTAssertEqual(try files.symlinkTarget(at: b + "/skills/bytes/assets"), "cache")
        }
    }

    func testPullRebaseUpToDate() throws {
        try NativeTestWork.run { [self] in
            let remote = try seededRemote()
            let a = try clone(remote, "a")
            XCTAssertEqual(try git.pullRebase(at: a, credential: nil), .upToDate)
        }
    }

    func testPullRebaseMergedNonConflicting() throws {
        try NativeTestWork.run { [self] in
            let remote = try seededRemote()
            let a = try clone(remote, "a")
            let b = try clone(remote, "b")
            // A adds a.txt and pushes.
            try write("a.txt", "A\n", in: a)
            XCTAssertTrue(try git.stageAllAndCommit(at: a, message: "A adds a"))
            try git.push(at: a, credential: nil)
            // B adds a DIFFERENT file, then pulls — non-conflicting → merged.
            try write("b.txt", "B\n", in: b)
            XCTAssertTrue(try git.stageAllAndCommit(at: b, message: "B adds b"))
            XCTAssertEqual(try git.pullRebase(at: b, credential: nil), .merged)
            XCTAssertTrue(FileManager.default.fileExists(atPath: b + "/a.txt"))   // A's change arrived
        }
    }

}

extension GitServiceTests {
    func testPullRebaseDropsRewrittenUpstreamCommitsAndKeepsTheCheckedTree() throws {
        try NativeTestWork.run { [self] in
            let remote = try seededRemote()
            let a = try clone(remote, "rewrite-a")
            let base = try git.commitSHA(at: a)
            try write("purged.txt", "removed upstream fixture\n", in: a)
            XCTAssertTrue(try git.stageAllAndCommit(at: a, message: "upstream commit to purge"))
            try git.push(at: a, credential: nil)
            let b = try clone(remote, "rewrite-b")
            let pinned = try clone(remote, "rewrite-pinned")
            let control = try clone(remote, "rewrite-control")
            for (root, name) in [(b, "b.txt"), (pinned, "pinned.txt"), (control, "control.txt")] {
                try configureNativeRebaseDefaults(at: root)
                try write(name, "local sync commit\n", in: root)
                XCTAssertTrue(try git.stageAllAndCommit(at: root, message: "local sync commit"))
            }
            let reset = try rawGit(["reset", "--hard", base], in: a)
            XCTAssertEqual(reset.code, 0, reset.err)
            try write("rewritten.txt", "safe rewritten upstream\n", in: a)
            XCTAssertTrue(try git.stageAllAndCommit(at: a, message: "rewritten upstream"))
            let force = try rawGit(["push", "--force", "origin", "main"], in: a)
            XCTAssertEqual(force.code, 0, force.err)
            // Independent control: the original git pull drops the purged upstream commit.
            let oldPull = try rawGit(["pull", "--rebase", "origin", "main"], in: control)
            XCTAssertEqual(oldPull.code, 0, oldPull.err)
            let files = FileService()
            XCTAssertFalse(files.fileExists(at: control + "/purged.txt"))
            XCTAssertEqual(try git.pullRebase(at: b, credential: nil), .merged)
            XCTAssertFalse(files.fileExists(at: b + "/purged.txt"), "A purged upstream commit must not replay")
            XCTAssertEqual(try files.readFile(at: b + "/b.txt"), "local sync commit\n")
            try git.push(at: b, credential: nil)
            let bare = String(remote.dropFirst("file://".count))
            let tree = try git.runOrThrow(["--git-dir", bare, "ls-tree", "-r", "--name-only", "main"], in: nil)
            XCTAssertFalse(tree.stdout.split(separator: "\n").contains("purged.txt"), "Push must not restore the purge")

            try files.writeFile(at: pinned + "/.env", content: "local excluded fixture\n")
            let checked = try XCTUnwrap(git.preflightStoreUpdate(at: pinned, credential: nil))
            let checkedHead = try git.runOrThrow(["-C", pinned, "rev-parse", "origin/main"], in: nil).stdout
            _ = try git.pullRebase(at: a, credential: nil)
            try files.writeFile(at: a + "/.env", content: "later upstream fixture\n")
            try git.runOrThrow(["-C", a, "add", "--force", ".env"], in: nil)
            try git.runOrThrow(["-C", a, "commit", "-m", "later unchecked tree"], in: nil)
            try git.push(at: a, credential: nil)
            XCTAssertEqual(try git.pullRebase(at: pinned, fetchedRevision: checked), .merged)
            XCTAssertFalse(files.fileExists(at: pinned + "/purged.txt"))
            XCTAssertEqual(try files.readFile(at: pinned + "/pinned.txt"), "local sync commit\n")
            XCTAssertEqual(try files.readFile(at: pinned + "/.env"), "local excluded fixture\n")
            XCTAssertEqual(try git.runOrThrow(["-C", pinned, "rev-parse", "origin/main"], in: nil).stdout, checkedHead,
                           "The guarded update must not fetch the later remote tree")
            XCTAssertFalse(git.isRebaseInProgress(at: pinned))
        }
    }

    func testPinnedPullRefusesMovedTrackingRefWithoutChangingTheStore() throws {
        try NativeTestWork.run { [self] in
            let remote = try seededRemote()
            let a = try clone(remote, "pin-a")
            let b = try clone(remote, "pin-b")
            try write("local.txt", "local work\n", in: b)
            XCTAssertTrue(try git.stageAllAndCommit(at: b, message: "local"))
            try write("incoming.txt", "checked upstream\n", in: a)
            XCTAssertTrue(try git.stageAllAndCommit(at: a, message: "checked"))
            try git.push(at: a, credential: nil)
            try FileService().writeFile(at: b + "/.env", content: "protected local fixture\n")
            let checked = try XCTUnwrap(git.preflightStoreUpdate(at: b, credential: nil))
            try write("later.txt", "unchecked upstream\n", in: a)
            XCTAssertTrue(try git.stageAllAndCommit(at: a, message: "later"))
            try git.push(at: a, credential: nil)
            try git.fetch(at: b, credential: nil)
            let files = FileService()
            let beforeHead = try git.headSHA(at: b)
            let beforeIndex = try files.readData(at: b + "/.git/index")
            let beforeStatus = try git.runOrThrow(["-C", b, "status", "--porcelain"], in: nil).stdout
            XCTAssertThrowsError(try git.pullRebase(at: b, fetchedRevision: checked)) { error in
                guard case let GitError.commandFailed(_, _, detail, _) = error else {
                    return XCTFail("A moved tracking ref must refuse the checked rebase: \(error)")
                }
                XCTAssertEqual(detail, "The fetched branch no longer matches the checked commit. Sync again.")
            }
            XCTAssertEqual(try git.headSHA(at: b), beforeHead)
            XCTAssertEqual(try files.readData(at: b + "/.git/index"), beforeIndex)
            XCTAssertEqual(try git.runOrThrow(["-C", b, "status", "--porcelain"], in: nil).stdout, beforeStatus)
            XCTAssertEqual(try files.readFile(at: b + "/local.txt"), "local work\n")
            XCTAssertEqual(try files.readFile(at: b + "/.env"), "protected local fixture\n")
            XCTAssertFalse(files.fileExists(at: b + "/incoming.txt"))
            XCTAssertFalse(files.fileExists(at: b + "/later.txt"))
            XCTAssertFalse(git.isRebaseInProgress(at: b))
            let current = try XCTUnwrap(git.preflightStoreUpdate(at: b, credential: nil))
            XCTAssertEqual(try git.pullRebase(at: b, fetchedRevision: current), .merged)
            XCTAssertEqual(try files.readFile(at: b + "/later.txt"), "unchecked upstream\n")
        }
    }

    private func configureNativeRebaseDefaults(at root: String) throws {
        try git.runOrThrow(["-C", root, "config", "pull.ff", "only"], in: nil)
        try git.runOrThrow(["-C", root, "config", "pull.rebase", "false"], in: nil)
    }

}

// MARK: PLAN-24 / 24.2 git-state and adoption seams

extension GitServiceTests {
    func testClassifyLsRemoteFailureAuthVsOther() throws {
        try NativeTestWork.run { [self] in
            XCTAssertEqual(
                GitService.classifyLsRemoteFailure(
                    exitCode: 128,
                    combinedOutput: "Permission denied (publickey)"
                ),
                .auth
            )
            XCTAssertEqual(
                GitService.classifyLsRemoteFailure(exitCode: 128, combinedOutput: "repository unavailable"),
                .other
            )
        }
    }

    func testHasLocalBranchesSignalShapes() throws {
        try NativeTestWork.run { [self] in
            let work = tempDir + "/branch-signals"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try git.initRepository(at: work)
            XCTAssertFalse(try git.hasLocalBranches(at: work))

            let remote = try seededRemote()
            try git.setRemote(remote, at: work)
            try git.fetchBranch("main", at: work, credential: nil)
            XCTAssertFalse(try git.hasLocalBranches(at: work), "remote-tracking refs are not local branches")

            try git.materializeFromFetchHead(at: work)
            try git.bornBranch("main", at: work)
            XCTAssertTrue(try git.hasLocalBranches(at: work))
            let current = try rawGit(["-C", work, "symbolic-ref", "HEAD", "refs/heads/weird"])
            XCTAssertEqual(current.code, 0, current.err)
            XCTAssertTrue(try git.hasLocalBranches(at: work), "foreign shape still has refs/heads/main")

            let plain = tempDir + "/plain-signal"
            try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
            XCTAssertThrowsError(try git.hasLocalBranches(at: plain))
        }
    }

    func testHasRemoteTrackingBranchBothWays() throws {
        try NativeTestWork.run { [self] in
            let work = tempDir + "/tracking"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try git.initRepository(at: work)
            XCTAssertFalse(git.hasRemoteTrackingBranch("main", at: work))
            try git.setRemote(try seededRemote(), at: work)
            try git.fetchBranch("main", at: work, credential: nil)
            XCTAssertTrue(git.hasRemoteTrackingBranch("main", at: work))
        }
    }

    func testHasRemoteOriginConfiguredTriState() throws {
        try NativeTestWork.run { [self] in
            let configured = tempDir + "/origin-configured"
            try FileManager.default.createDirectory(atPath: configured, withIntermediateDirectories: true)
            try git.initRepository(at: configured)
            try git.setRemote("file:///tmp/origin.git", at: configured)
            XCTAssertTrue(try git.hasRemoteOriginConfigured(at: configured))

            let clean = tempDir + "/origin-clean"
            try FileManager.default.createDirectory(atPath: clean, withIntermediateDirectories: true)
            try git.initRepository(at: clean)
            XCTAssertFalse(try git.hasRemoteOriginConfigured(at: clean))

            let corrupt = tempDir + "/origin-corrupt"
            try FileManager.default.createDirectory(atPath: corrupt, withIntermediateDirectories: true)
            try git.initRepository(at: corrupt)
            try write(".git/config", "[core\n", in: corrupt)
            XCTAssertThrowsError(try git.hasRemoteOriginConfigured(at: corrupt)) { error in
                guard case let GitError.commandFailed(_, exitCode, _, _) = error else {
                    return XCTFail("expected GitError.commandFailed, got \(error)")
                }
                XCTAssertEqual(exitCode, 128)
            }
        }
    }

    func testBornBranchCreateOnlyBothWays() throws {
        try NativeTestWork.run { [self] in
            let work = tempDir + "/born"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try git.initRepository(at: work)
            try git.setRemote(try seededRemote(), at: work)
            try git.fetchBranch("main", at: work, credential: nil)
            try git.materializeFromFetchHead(at: work)
            try git.bornBranch("main", at: work)
            let original = try git.commitSHA(at: work)
            XCTAssertThrowsError(try git.bornBranch("main", at: work))
            XCTAssertEqual(try git.commitSHA(at: work), original)
        }
    }
}

extension GitServiceTests {
    private var storeRuleTexts: [(name: String, text: String)] {
        [
            ("attributes", "* -text -eol -ident -filter -working-tree-encoding\nskills/** !merge\n"
                + ".pensieve-retired-paths merge=union\n"),
            ("pensieve-ignore", ".DS_Store\n/.pensieve-ignore-*\n")
        ]
    }

    private enum MetadataOccupant: CaseIterable {
        case linkOther, linkIdentical, dangling, directory, fifo

        var type: FileEntryType {
            switch self {
            case .linkOther, .linkIdentical, .dangling: return .symlink
            case .directory: return .directory
            case .fifo: return .other
            }
        }
    }

    func testStoreRulesRefuseSpecialNodeAtMetadataFile() throws {
        try NativeTestWork.run { [self] in try git.initRepository(at: tempDir) }
        for rule in storeRuleTexts {
            let path = tempDir + "/.git/info/" + rule.name
            let target = tempDir + "/target-" + rule.name
            for occupant in MetadataOccupant.allCases {
                try NativeTestWork.run { [self] in
                    try installMetadataOccupant(occupant, path: path, target: target, expected: rule.text)
                }
                if occupant == .fifo {
                    let result = try boundedMetadataOperation(fifo: path)
                    try NativeTestWork.run { [self] in
                        try assertMetadataRefusal(result, occupant: occupant, path: path, target: target, expected: rule.text)
                    }
                } else {
                    try NativeTestWork.run { [self] in
                        let result = Result { _ = try git.storeOperation(at: tempDir) }
                        try assertMetadataRefusal(result, occupant: occupant, path: path, target: target, expected: rule.text)
                    }
                }
            }
            try NativeTestWork.run { [self] in
                let files = FileService()
                try files.deleteFile(at: path)
                try files.writeFile(at: path, content: "old regular bytes")
                try requireMetadata(try files.entryTypeWithoutFollowingLinks(at: path) == .regular, path)
                _ = try git.storeOperation(at: tempDir)
                XCTAssertEqual(try files.readFile(at: path), rule.text)
                try files.deleteFile(at: path)
                try requireMetadata(try files.entryTypeWithoutFollowingLinks(at: path) == nil, path)
                _ = try git.storeOperation(at: tempDir)
                XCTAssertEqual(try files.entryTypeWithoutFollowingLinks(at: path), .regular)
                XCTAssertEqual(try files.readFile(at: path), rule.text)
            }
        }
    }

    func testStoreRulesReadMetadataFilesBounded() throws {
        try NativeTestWork.run { [self] in
            let files = FileService()
            var wholeReads: [String] = []
            var boundedReads: [(path: String, cap: Int)] = []
            let spy = AskpassWriteObservingFileService(beforeRead: { path, cap in
                if let cap { boundedReads.append((path, cap)) } else { wholeReads.append(path) }
            })
            let observing = GitService(fileService: spy, askpassHelperPath: tempDir + "/askpass")
            try observing.initRepository(at: tempDir)
            for rule in storeRuleTexts {
                try files.writeFile(at: tempDir + "/.git/info/" + rule.name, content: String(repeating: "x", count: 1_048_576))
            }
            wholeReads.removeAll()
            boundedReads.removeAll()
            _ = try observing.storeOperation(at: tempDir)
            for rule in storeRuleTexts {
                let path = tempDir + "/.git/info/" + rule.name
                XCTAssertEqual(try files.readFile(at: path), rule.text)
                XCTAssertFalse(wholeReads.contains(path), "Must not read all oversized metadata bytes: \(path)")
                XCTAssertTrue(boundedReads.filter { $0.path == path }.allSatisfy { $0.cap <= rule.text.utf8.count }, path)
            }
        }
    }

    func testAbortRebaseReportsSpecialMetadataNodeAfterAborting() throws {
        try NativeTestWork.run { [self] in
            let files = FileService()
            let remote = try seededRemote()
            let local = tempDir + "/local"
            try files.createDirectory(at: local)
            try git.initRepository(at: local)
            try git.setRemote(remote, at: local)
            try git.fetchBranch("main", at: local, credential: nil)
            try git.materializeFromFetchHead(at: local)
            try git.bornBranch("main", at: local)
            let other = try clone(remote, "other")
            try write("README.md", "other edit\n", in: other)
            XCTAssertTrue(try git.stageAllAndCommit(at: other, message: "other edit"))
            try git.push(at: other, credential: nil)
            try write("README.md", "local edit\n", in: local)
            XCTAssertTrue(try git.stageAllAndCommit(at: local, message: "local edit"))
            let before = try git.commitSHA(at: local)
            XCTAssertEqual(try git.pullRebase(at: local, credential: nil), .conflicted(["README.md"]))
            try requireMetadata(git.isRebaseInProgress(at: local), "Fixture must be rebasing")
            let path = local + "/.git/info/attributes"
            let target = tempDir + "/abort-target"
            try installMetadataOccupant(.linkOther, path: path, target: target, expected: storeRuleTexts[0].text)
            let result = Result { try git.abortRebase(at: local) }
            XCTAssertFalse(git.isRebaseInProgress(at: local))
            XCTAssertEqual(try git.commitSHA(at: local), before)
            XCTAssertEqual(try files.readFile(at: local + "/README.md"), "local edit\n")
            try assertMetadataRefusal(result, occupant: .linkOther, path: path, target: target, expected: storeRuleTexts[0].text)
        }
    }

    private func installMetadataOccupant(_ occupant: MetadataOccupant, path: String, target: String,
                                         expected: String) throws {
        let files = FileService()
        if try files.entryTypeWithoutFollowingLinks(at: path) == .directory {
            try files.deleteDirectory(at: path)
        } else {
            try files.deleteFile(at: path)
        }
        if try files.entryTypeWithoutFollowingLinks(at: target) != nil { try files.deleteFile(at: target) }
        switch occupant {
        case .linkOther, .linkIdentical:
            try files.writeFile(at: target, content: occupant == .linkOther ? "user target bytes" : expected)
            try files.createSymlink(at: path, pointingTo: target)
        case .dangling:
            try files.createSymlink(at: path, pointingTo: target)
        case .directory:
            try files.createDirectory(at: path)
            try files.writeFile(at: path + "/keep", content: "user directory bytes")
        case .fifo:
            try requireMetadata(mkfifo(path, 0o600) == 0, "Could not install FIFO at \(path)")
        }
        try assertMetadataOccupant(occupant, path: path, target: target, expected: expected)
    }

    private func assertMetadataOccupant(_ occupant: MetadataOccupant, path: String, target: String,
                                        expected: String) throws {
        let files = FileService()
        try requireMetadata(try files.entryTypeWithoutFollowingLinks(at: path) == occupant.type,
                            "Occupant changed at \(path); expected \(occupant)")
        if occupant.type == .symlink {
            try requireMetadata(try files.symlinkTarget(at: path) == target, "Link target changed at \(path)")
            if occupant == .dangling {
                try requireMetadata(try files.entryTypeWithoutFollowingLinks(at: target) == nil, "Dangling target was created")
            } else {
                try requireMetadata(try files.entryTypeWithoutFollowingLinks(at: target) == .regular, target)
                try requireMetadata(try files.readFile(at: target) == (occupant == .linkOther ? "user target bytes" : expected),
                                    "Target bytes changed at \(target)")
            }
        } else if occupant == .directory {
            try requireMetadata(try files.readFile(at: path + "/keep") == "user directory bytes", path)
        }
    }

    private func assertMetadataRefusal(_ result: Result<Void, Error>, occupant: MetadataOccupant,
                                       path: String, target: String, expected: String) throws {
        try assertMetadataOccupant(occupant, path: path, target: target, expected: expected)
        guard case let .failure(error) = result else {
            XCTFail("Store operation accepted special metadata node at \(path)")
            throw CocoaError(.fileReadUnknown)
        }
        try requireMetadata(error.localizedDescription.contains(path), "Refusal must name \(path): \(error)")
    }

    private func requireMetadata(_ condition: Bool, _ message: String, file: StaticString = #filePath,
                                 line: UInt = #line) throws {
        guard condition else {
            XCTFail(message, file: file, line: line)
            throw CocoaError(.fileReadUnknown)
        }
    }

    /// The writer holds EOF until the operation completes or times out, then releases a blocking
    /// regression reader. The semaphore joins that worker before fixture teardown; this bounds
    /// FIFO reads, not arbitrary deadlocks. All other cases use NativeTestWork.
    private func boundedMetadataOperation(fifo: String) throws -> Result<Void, Error> {
        let writer = open(fifo, O_RDWR | O_NONBLOCK)
        guard writer >= 0 else { throw CocoaError(.fileReadUnknown) }
        let result = MetadataOperationResult()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { [self] in
            result.value = Result { _ = try git.storeOperation(at: tempDir) }
            done.signal()
        }
        let finished = done.wait(timeout: .now() + TestWait.hostedActionTimeoutSeconds) == .success
        close(writer)
        if !finished {
            _ = done.wait(timeout: .now() + 2) // upper-bound: Join after releasing the fixture FIFO reader.
            XCTFail("Store operation blocked on FIFO at \(fifo)")
            throw CocoaError(.fileReadUnknown)
        }
        return try XCTUnwrap(result.value)
    }
}

/// The worker publishes its result before signalling, and the test reads only after joining it.
private final class MetadataOperationResult {
    var value: Result<Void, Error>?
}

extension GitServiceTests {
    func testPullRebaseConflictedThenAbortRestoresCleanState() throws {
        try NativeTestWork.run { [self] in
            let remote = try seededRemote()
            let a = try clone(remote, "a")
            let b = try clone(remote, "b")
            // Both edit README.md divergently.
            try write("README.md", "A version\n", in: a)
            XCTAssertTrue(try git.stageAllAndCommit(at: a, message: "A edits readme"))
            try git.push(at: a, credential: nil)
            try write("README.md", "B version\n", in: b)
            XCTAssertTrue(try git.stageAllAndCommit(at: b, message: "B edits readme"))
            // Pull on B conflicts.
            XCTAssertEqual(try git.pullRebase(at: b, credential: nil), .conflicted(["README.md"]))
            XCTAssertEqual(try git.conflictedFiles(at: b), ["README.md"])
            // A held index makes native abort fail without naming an obstructing folder.
            let indexLock = b + "/.git/index.lock"
            try FileService().writeFile(at: indexLock, content: "held by another git process")
            var nativeMessage: String?
            XCTAssertThrowsError(try git.abortRebase(at: b)) { error in
                nativeMessage = error.localizedDescription
                XCTAssertTrue(error.localizedDescription.contains("index.lock"))
            }
            XCTAssertThrowsError(try git.abortRebase(at: b, refusedFolder: "README.md")) { error in
                XCTAssertEqual(error.localizedDescription, nativeMessage,
                    "An unrelated abort failure must retain git's diagnostic without invented folder advice")
                XCTAssertFalse(error is ConflictAbortBlocked)
            }
            try FileService().deleteFile(at: indexLock)
            // Abort restores B to its pre-pull state — nothing lost, no conflicted files.
            try git.abortRebase(at: b)
            XCTAssertEqual(try git.runOrThrow(["-C", b, "rev-parse", "--is-inside-work-tree"], in: nil).stdout, "true\n")
            XCTAssertTrue(try git.conflictedFiles(at: b).isEmpty)
            let body = try String(contentsOfFile: b + "/README.md", encoding: .utf8)
            XCTAssertEqual(body, "B version\n")   // B's edit survives the abort
            let before = try git.commitSHA(at: b)
            for failure in ["metadata-write", "metadata-path"] {
                if FileService().fileExists(at: b + "-fault") { try FileService().deleteFile(at: b + "-fault") }
                XCTAssertEqual(try git.pullRebase(at: b, credential: nil), .conflicted(["README.md"]))
                try FileService().deleteFile(at: b + "/.git/info/attributes")
                let failing = try failingMetadataGit(failure, root: b)
                XCTAssertThrowsError(try failing.abortRebase(at: b), "Repair failure may be reported")
                XCTAssertTrue(FileService().fileExists(at: b + "-fault"))
                XCTAssertFalse(git.isRebaseInProgress(at: b), "Repair failure must never skip abort")
                XCTAssertTrue(try git.conflictedFiles(at: b).isEmpty)
                XCTAssertEqual(try git.commitSHA(at: b), before)
                XCTAssertEqual(try FileService().readFile(at: b + "/README.md"), "B version\n")
                XCTAssertEqual(try rawGit(["-C", b, "status", "--porcelain"]).out, "")
            }
        }
    }

    // MARK: 10.5 — conflicted-path NUL enumeration (C8): an embedded-newline path must not fragment

    func testConflictedFilesHandlesEmbeddedNewlinePath() throws {
        try NativeTestWork.run { [self] in
            let repo = tempDir + "/nl-conflict"
            try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
            let name = "a\nb.txt"   // a path byte git C-quotes in non-`-z` output; `-z` returns it raw

            func writeFixture(_ content: String) throws {
                try content.write(toFile: repo + "/" + name, atomically: true, encoding: .utf8)
            }

            try rawGit(["-C", repo, "init", "-q"])
            try rawGit(["-C", repo, "symbolic-ref", "HEAD", "refs/heads/main"])
            try writeFixture("base")
            try rawGit(["-C", repo, "add", "-A"])
            try rawGit(["-C", repo, "commit", "-qm", "base"])

            try rawGit(["-C", repo, "checkout", "-q", "-b", "other"])
            try writeFixture("other")
            try rawGit(["-C", repo, "commit", "-qam", "other"])

            try rawGit(["-C", repo, "checkout", "-q", "main"])
            try writeFixture("mine")
            try rawGit(["-C", repo, "commit", "-qam", "mine"])

            // Rebase main onto other → conflict on the newline-named path. A non-zero exit is EXPECTED
            // (rawGit returns the result; it does not throw on a non-zero git exit) — do not assert the code.
            _ = try rawGit(["-C", repo, "rebase", "-q", "other"])

            let conflicted = try git.conflictedFiles(at: repo)
            XCTAssertEqual(conflicted.count, 1, "embedded-newline path must not fragment: \(conflicted)")
            XCTAssertEqual(conflicted.first, name, "the single entry must be the exact raw newline-containing name")
        }
    }

    // MARK: 08.2 — HTTPS credential injection (env-fed askpass; secret never in argv or the helper file)

    func testHttpsTokenFeedsAskpassViaChildEnv() throws {
        try NativeTestWork.run { [self] in
            let secret = "ghp_\(UUID().uuidString)"
            let env = try git.childEnvironment(
                credential: .httpsToken(username: "x-access-token", token: secret, host: "github.com"))
            XCTAssertNotNil(env["GIT_ASKPASS"])
            XCTAssertEqual(env["PENSIEVE_GIT_USERNAME"], "x-access-token")
            XCTAssertEqual(env["PENSIEVE_GIT_PASSWORD"], secret)   // the token rides the CHILD ENV
        }
    }

    func testAskpassHelperExistsExecutableAndCarriesNoSecret() throws {
        try NativeTestWork.run { [self] in
            let secret = "ghp_\(UUID().uuidString)"
            let env = try git.childEnvironment(
                credential: .httpsToken(username: "x-access-token", token: secret, host: "github.com"))
            let helper = try XCTUnwrap(env["GIT_ASKPASS"])
            XCTAssertTrue(git.fileService.isExecutableFile(at: helper))
            let helperBody = try git.fileService.readFile(at: helper)
            XCTAssertFalse(helperBody.contains(secret))   // the helper reads env; it holds NO secret at rest
            XCTAssertTrue(helperBody.contains("PENSIEVE_GIT_PASSWORD"))
            try assertHelperRemainsExecutableDuringRewrite(body: helperBody, environment: env, secret: secret)
        }
    }

    private func assertHelperRemainsExecutableDuringRewrite(
        body: String, environment: [String: String], secret: String
    ) throws {
        let helper = tempDir + "/askpass"
        try FileService().deleteFile(at: helper)
        var observations = 0
        var executions = 0
        // A second caller executes the shared helper while the first caller's write is paused.
        let files = AskpassWriteObservingFileService {
            observations += 1
            // Before first publication, an absent helper is valid; a visible one must be executable.
            guard FileService().fileExists(at: helper) else { return }
            executions += 1
            let mode = try FileManager.default.attributesOfItem(atPath: helper)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o700, "A published helper must already be owner-only and executable")
            XCTAssertEqual(try FileService().readFile(at: helper), body)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helper)
            process.arguments = ["Password for 'https://x-access-token@github.com': "]
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            do { try process.run() } catch {
                XCTFail("The shared helper could not execute during replacement: \(error)")
                return
            }
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(String(bytes: bytes, encoding: .utf8), secret)
        }
        let writer = GitService(fileService: files, askpassHelperPath: helper)
        for _ in 0..<2 {
            _ = try writer.childEnvironment(
                credential: .httpsToken(username: "other", token: "other-fixture-token", host: "github.com"))
        }
        XCTAssertGreaterThan(observations, 0, "The replacement must be observed")
        XCTAssertGreaterThan(executions, 0, "A second caller must execute the shared helper")
        let mode = try FileManager.default.attributesOfItem(atPath: helper)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o700)
        XCTAssertEqual(try FileService().readFile(at: helper), body)
        XCTAssertEqual(try FileService().listDirectory(at: tempDir), ["askpass"])
    }

    private struct NetworkCredentialOperation {
        let name: String
        let command: String
        let run: () throws -> Void

        init(_ name: String, _ command: String, _ run: @escaping () throws -> Void) {
            self.name = name
            self.command = command
            self.run = run
        }
    }

    func testTokenNeverAppearsInAnyNetworkOpArgv() throws {
        try NativeTestWork.run { [self] in
            let fixture = try GitFailureFixture()
            defer { try? fixture.remove() }
            let secret = "ghp_\(UUID().uuidString)"
            let credential = GitCredential.httpsToken(username: "u", token: secret, host: "github.com")
            let service = try fixture.credentialRecordingExecutable(expectedToken: secret)
            let remote = "https://fixture.test/store.git"
            let root = fixture.root
            let operations: [NetworkCredentialOperation] = [
                .init("clone", "clone", { try service.clone(remote: remote, into: root, credential: credential) }),
                .init("cloneShallow default branch", "clone", {
                    try service.cloneShallow(remote: remote, branch: nil, into: root, credential: credential)
                }),
                .init("cloneShallow named branch", "clone", {
                    try service.cloneShallow(remote: remote, branch: "main", into: root, credential: credential)
                }),
                .init("downloadPinnedCommit", "fetch", {
                    try service.downloadPinnedCommit(remote: remote, commit: String(repeating: "a", count: 40),
                                                     path: "skills/example", into: root, credential: credential)
                }),
                .init("downloadTrackedRef", "fetch", {
                    try service.downloadTrackedRef(remote: remote, ref: "main", paths: [],
                                                   into: root, credential: credential)
                }),
                .init("remoteHasCommits", "ls-remote", { _ = service.remoteHasCommits(remote: remote, credential: credential) }),
                .init("remoteReferences", "ls-remote", {
                    _ = try service.remoteReferences(remote: remote, credential: credential)
                }),
                .init("remoteHead", "ls-remote", { _ = try service.remoteHead(remote: remote, ref: "main",
                    credential: credential) }),
                .init("fetch", "fetch", { try service.fetch(at: root, credential: credential) }),
                .init("fetchBranch", "fetch", { try service.fetchBranch("main", at: root, credential: credential) }),
                .init("pullRebase", "fetch", { _ = try service.pullRebase(at: root, credential: credential) }),
                .init("push", "push", { try service.push(at: root, credential: credential) }),
                .init("collapseToSingleCommit", "fetch", {
                    _ = try service.collapseToSingleCommit(at: root, message: "collapsed", credential: credential)
                }),
                .init("fastForwardOnly", "fetch", { _ = try service.fastForwardOnly(at: root, credential: credential) })
            ]
            for operation in operations {
                try assertNetworkCredential(operation.name, command: operation.command, secret: secret, fixture: fixture,
                                            operation: operation.run)
            }
            try assertHistoryNetworkCredentials(service, secret: secret, fixture: fixture)
        }
    }

    private func assertNetworkCredential(
        _ name: String, command: String, secret: String, fixture: GitFailureFixture,
        networkCalls: Int = 1, operation: () throws -> Void
    ) throws {
        // Each operation starts with an empty receipt, so a previous call cannot supply its proof.
        try fixture.files.writeFile(at: fixture.trace, content: "")
        try fixture.files.writeFile(at: fixture.credentialTrace, content: "")
        try operation()
        let argv = try fixture.files.readFile(at: fixture.trace)
        XCTAssertFalse(argv.contains(secret), "\(name): token must be absent from received argv")
        let receipts = try fixture.files.readFile(at: fixture.credentialTrace).split(separator: "\n").filter {
            $0.split(separator: "\t", maxSplits: 1).last?.split(separator: " ").contains(Substring(command)) == true
        }
        XCTAssertEqual(receipts.count, networkCalls, "\(name): network argv receipt must exist for every call")
        for receipt in receipts {
            XCTAssertEqual(receipt.split(separator: "\t", maxSplits: 1).first, "received",
                           "\(name): git must receive the token through its environment")
        }
    }

    private func assertHistoryNetworkCredentials(_ service: GitService, secret: String, fixture: GitFailureFixture) throws {
        let head = String(repeating: "a", count: 40)
        let older = String(repeating: "b", count: 40)
        for (ref, installed) in [("main", head), ("v1", head), ("main", older)] {
            let fetches = ref == "v1" || installed == older ? 2 : 1
            try assertNetworkCredential("upstreamHistory \(ref) installed \(installed)",
                                        command: "fetch", secret: secret, fixture: fixture, networkCalls: fetches) {
                _ = try service.upstreamHistory(UpstreamHistoryGitRequest(
                    remote: "https://fixture.test/store.git", ref: ref, installedCommit: installed,
                    path: "skills/example", repositoryPath: fixture.root, commitLimit: 2, rowLimit: 3,
                    textByteLimit: 1_024, baselineFileLimit: 10, baselineByteLimit: 10_000,
                    credential: .httpsToken(username: "u", token: secret, host: "github.com")
                ))
            }
        }
    }

    func testSshAgentSetsNoAskpass() throws {
        try NativeTestWork.run { [self] in
            // Seed STALE auth vars in the parent process env, then prove childEnvironment sanitizes them
            // for a non-.httpsToken op — a .sshAgent/nil op must never ride an inherited askpass or secret.
            let previousSSHAskpass = ProcessInfo.processInfo.environment["SSH_ASKPASS"]
            setenv("SSH_ASKPASS", tempDir + "/ssh-key-askpass", 1)
            setenv("GIT_ASKPASS", "/tmp/evil-askpass", 1)
            setenv("PENSIEVE_GIT_USERNAME", "stale-user", 1)
            setenv("PENSIEVE_GIT_PASSWORD", "stale-secret", 1)
            setenv("PENSIEVE_GIT_HOST", "stale.test", 1)
            defer {
                unsetenv("GIT_ASKPASS"); unsetenv("PENSIEVE_GIT_USERNAME"); unsetenv("PENSIEVE_GIT_PASSWORD")
                unsetenv("PENSIEVE_GIT_HOST")
                if let previousSSHAskpass { setenv("SSH_ASKPASS", previousSSHAskpass, 1) } else { unsetenv("SSH_ASKPASS") }
            }
            let env = try git.childEnvironment(credential: .sshAgent)
            XCTAssertEqual(env["SSH_ASKPASS"], tempDir + "/ssh-key-askpass", "SSH retains its key-passphrase askpass")
            XCTAssertEqual(env["GIT_ASKPASS"], "") // inherited askpass cannot answer for Git
            XCTAssertNil(env["PENSIEVE_GIT_USERNAME"]) // inherited username stripped
            XCTAssertNil(env["PENSIEVE_GIT_PASSWORD"]) // inherited secret stripped
            XCTAssertNil(env["PENSIEVE_GIT_HOST"])
            if let sock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] {
                XCTAssertEqual(env["SSH_AUTH_SOCK"], sock)   // agent socket passes through untouched
            }
        }
    }

    // MARK: 10.4 — inherited git-behavior env stripped (C5); GIT_CONFIG_NOSYSTEM preserved

    func testChildEnvironmentStripsInheritedGitOverridesButPreservesNoSystem() throws {
        try NativeTestWork.run { [self] in
            setenv("GIT_SSH_COMMAND", "ssh -oProxyCommand=evil", 1); setenv("GIT_CONFIG_COUNT", "1", 1)
            setenv("GIT_CONFIG_KEY_0", "core.pager", 1); setenv("GIT_TRACE", "1", 1)
            setenv("GIT_ALLOW_PROTOCOL", "ext:file:https", 1); setenv("GIT_PROTOCOL_FROM_USER", "1", 1)
            setenv("GIT_CONFIG_NOSYSTEM", "1", 1)   // HARDENING var — must SURVIVE
            defer {
                unsetenv("GIT_SSH_COMMAND"); unsetenv("GIT_CONFIG_COUNT")
                unsetenv("GIT_CONFIG_KEY_0"); unsetenv("GIT_TRACE")
                unsetenv("GIT_ALLOW_PROTOCOL"); unsetenv("GIT_PROTOCOL_FROM_USER")
                unsetenv("GIT_CONFIG_NOSYSTEM")
            }
            let env = try git.childEnvironment(credential: nil)
            XCTAssertNil(env["GIT_SSH_COMMAND"]); XCTAssertNil(env["GIT_CONFIG_COUNT"])
            XCTAssertNil(env["GIT_CONFIG_KEY_0"])    // GIT_CONFIG_KEY_ prefix, stripped
            XCTAssertNil(env["GIT_TRACE"])           // GIT_TRACE prefix, stripped
            XCTAssertNil(env["GIT_ALLOW_PROTOCOL"]); XCTAssertNil(env["GIT_PROTOCOL_FROM_USER"])
            XCTAssertEqual(env["GIT_CONFIG_NOSYSTEM"], "1")   // hardening var PRESERVED
        }
    }

    func testAskpassHelperWriteFailurePropagatesForNonblankTokenOnly() throws {
        try NativeTestWork.run { [self] in
            let failingGit = GitService(fileService: AskpassWriteFailingFileService(),
                askpassHelperPath: TestPaths.gitAskpassHelperPath)
            XCTAssertThrowsError(
                try failingGit.childEnvironment(credential: .httpsToken(username: "u", token: "ghp_x", host: "github.com"))
            )
            for token in ["", " \t\n"] {
                let environment = try failingGit.childEnvironment(
                    credential: .httpsToken(username: "u", token: token, host: "github.com"))
                XCTAssertNil(environment["PENSIEVE_GIT_PASSWORD"], "A blank stored token is absent")
                XCTAssertNil(environment["PENSIEVE_GIT_USERNAME"])
                XCTAssertEqual(environment["GIT_ASKPASS"], "")
            }
        }
    }
}

/// Uses the real filesystem and observes completed writes through the existing FileService boundary.
/// Executable writes inherit the production default, so the observation falls before its next step.
/// Read attempts expose paths and caps before forwarding, including reads that refuse oversized files.
private struct AskpassWriteObservingFileService: FileServiceProtocol {
    let beforeWrite: (String) throws -> Void
    let afterWrite: () throws -> Void
    let beforeDelete: (String) -> Void
    let beforeRead: (String, Int?) -> Void
    private let wrapped = FileService()

    init(beforeWrite: @escaping (String) throws -> Void = { _ in },
         beforeDelete: @escaping (String) -> Void = { _ in },
         beforeRead: @escaping (String, Int?) -> Void = { _, _ in },
         afterWrite: @escaping () throws -> Void = {}) {
        self.beforeWrite = beforeWrite
        self.afterWrite = afterWrite
        self.beforeDelete = beforeDelete
        self.beforeRead = beforeRead
    }

    func writeFile(at path: String, content: String) throws {
        try beforeWrite(path)
        try wrapped.writeFile(at: path, content: content)
        try afterWrite()
    }
    func readFile(at path: String) throws -> String {
        beforeRead(path, nil)
        return try wrapped.readFile(at: path)
    }
    func readRegularFileData(at path: String, maximumBytes: Int) throws -> Data {
        beforeRead(path, maximumBytes)
        return try wrapped.readRegularFileData(at: path, maximumBytes: maximumBytes)
    }
    func deleteFile(at path: String) throws { try wrapped.deleteFile(at: path) }
    func fileExists(at path: String) -> Bool { wrapped.fileExists(at: path) }
    func isExecutableFile(at path: String) -> Bool { wrapped.isExecutableFile(at: path) }
    func directoryExists(at path: String) -> Bool { wrapped.directoryExists(at: path) }
    func removeEmptyDirectory(at path: String) throws { try wrapped.removeEmptyDirectory(at: path) }
    func createDirectory(at path: String) throws { try wrapped.createDirectory(at: path) }
    func deleteDirectory(at path: String) throws {
        beforeDelete(path)
        try wrapped.deleteDirectory(at: path)
    }
    func entryTypeWithoutFollowingLinks(at path: String) throws -> FileEntryType? {
        try wrapped.entryTypeWithoutFollowingLinks(at: path)
    }
    func createSymlink(at linkPath: String, pointingTo targetPath: String) throws {
        try wrapped.createSymlink(at: linkPath, pointingTo: targetPath)
    }
    func symlinkTarget(at path: String) throws -> String { try wrapped.symlinkTarget(at: path) }
    func isSymlink(at path: String) -> Bool { wrapped.isSymlink(at: path) }
    func listDirectory(at path: String) throws -> [String] { try wrapped.listDirectory(at: path) }
    func contentsHash(at path: String) throws -> String { try wrapped.contentsHash(at: path) }

    func realPath(at path: String) -> String { wrapped.realPath(at: path) }
    func resolveRealPath(at path: String) throws -> String { try wrapped.resolveRealPath(at: path) }
    func storeTemporaryParent(root: String) throws -> String { try wrapped.storeTemporaryParent(root: root) }
}

extension GitServiceTests {
    private func assertFailedCloneCanRetry(remote: String, failure: String) throws {
        let files = FileService()
        let destination = tempDir + "/clone-" + failure
        try files.createDirectory(at: destination)
        let failed = try failingMetadataGit(failure, root: destination)
        XCTAssertThrowsError(try failed.clone(remote: remote, into: destination, credential: nil), failure) { error in
            if failure == "head-probe" { XCTAssertEqual(error as? GitError, .unusable(.licenseNotAccepted)) }
        }
        XCTAssertTrue(files.fileExists(at: destination + "-fault"), "The injected failure must be reached")
        XCTAssertFalse(files.directoryExists(at: destination + "/.git"), "Failed connect must not leave a syncable repo")
        XCTAssertEqual(try files.listDirectory(at: destination), [], "Failed connect must preserve the empty store")
        XCTAssertFalse(files.fileExists(at: destination + "-published"), "Checkout must finish before publication")
        do { try git.clone(remote: remote, into: destination, credential: nil) } catch {
            XCTFail("Retry failed for \(failure): \(error)")
            return
        }
        XCTAssertEqual(try files.readFile(at: destination + "/README.md"), "seed\n", "Retry must deliver the remote")
        XCTAssertTrue(git.isWorktreeClean(at: destination))
    }

    /// Real git delegates keep their argv. Only metadata/checkout failures are simulated; receipts
    /// prove the fault fired and observe whether the canonical store was exposed during checkout.
    private func failingMetadataGit(_ failure: String, root: String) throws -> GitService {
        let files = FileService()
        let executable = root + "-git"
        try files.writeExecutableFile(at: executable, content: metadataFailureScript(failure, root: root))
        let observing = AskpassWriteObservingFileService(beforeWrite: { path in
            if failure == "metadata-write", path.hasSuffix("/info/attributes") {
                try files.writeFile(at: root + "-fault", content: "metadata write refused")
                throw AskpassWriteBoom()
            }
        }, beforeDelete: { path in
            XCTAssertTrue(files.directoryExists(at: path), "Cleanup must not delete an absent clone folder")
        })
        return GitService(fileService: observing, askpassHelperPath: tempDir + "/askpass", executablePath: executable)
    }

    private func metadataFailureScript(_ failure: String, root: String) -> String {
        """
            #!/bin/sh
            fail_command() {
                repository=''
                \(FakeGitScript.skipGlobalOptions)
                failure='\(failure)'
                if [ "$1" = clone ] && [ "$failure" = clone ]; then
                    touch '\(root)-fault'; echo 'clone failed' >&2; exit 128
                fi
                if [ "$1 $2" = 'rev-parse --path-format=absolute' ] && [ "$failure" = metadata-path ]; then
                    touch '\(root)-fault'; echo 'metadata lookup failed' >&2; exit 128
                fi
                if [ "$1 $2" = 'rev-parse HEAD' ] || [ "$1" = for-each-ref ]; then
                    case "$failure" in
                      head-probe) touch '\(root)-fault'; echo 'Xcode license not accepted' >&2; exit 69 ;;
                      head-read) touch '\(root)-fault'; echo 'head observation failed' >&2; exit 128 ;;
                    esac
                fi
                if [ "$1" = --version ] && [ "$failure" = head-probe ] && [ -f '\(root)-fault' ]; then
                    echo 'Xcode license not accepted' >&2; exit 69
                fi
                if [ "$1" = checkout ]; then
                    if [ -d '\(root)/.git' ]; then touch '\(root)-published'; fi
                    case "$failure" in
                      checkout|terminated-checkout)
                        touch '\(root)-fault'; echo 'partial checkout' > "$repository/README.md"
                        if [ "$failure" = terminated-checkout ]; then kill -TERM "$$"; fi
                        echo 'checkout failed' >&2; exit 128 ;;
                    esac
                fi
            }
            fail_command "$@"
            exec /usr/bin/git "$@"
            """ + "\n"
    }
}

extension GitServiceTests {
    private func assertCloneRefusesOccupiedStore(remote: String, destination: String) throws {
        let files = FileService()
        let trace = tempDir + "/occupied-trace"
        let executable = tempDir + "/occupied-git"
        try files.writeExecutableFile(at: executable, content: """
            #!/bin/sh
            touch '\(trace)'
            exec /usr/bin/git "$@"
            """ + "\n")
        let recording = GitService(askpassHelperPath: tempDir + "/askpass", executablePath: executable)
        XCTAssertThrowsError(try recording.clone(remote: remote, into: destination, credential: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains("already exists and is not an empty directory"))
        }
        XCTAssertFalse(files.fileExists(at: trace), "An occupied store must refuse before downloading")
    }

    private func assertClonePublicationRace(remote: String) throws {
        let files = FileService()
        let destination = tempDir + "/publication-race"
        try files.createDirectory(at: destination)
        let observing = AskpassWriteObservingFileService(beforeWrite: { path in
            if path.hasSuffix("/info/attributes") {
                try files.writeFile(at: destination + "/keep", content: "arrived during download")
            }
        })
        let cloning = GitService(fileService: observing, askpassHelperPath: tempDir + "/askpass")
        XCTAssertThrowsError(try cloning.clone(remote: remote, into: destination, credential: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains("already exists and is not an empty directory"))
        }
        XCTAssertEqual(try files.readFile(at: destination + "/keep"), "arrived during download")
        XCTAssertFalse(files.directoryExists(at: destination + "/.git"))
    }
}

extension GitServiceTests {
    func testRemoteRefListingSkipsInvalidUTF8AndPreservesNameBytes() throws {
        try NativeTestWork.run { [self] in
            let files = FileService()
            let executable = tempDir + "/remote-refs"
            let sha = String(repeating: "a", count: 40)
            for name in ["main", "\u{0301}topic", "\u{FEFF}topic", "cafe\u{0301}", "topic\u{0600}"] {
                let listing = Array("ref: refs/heads/\(name)\tHEAD\n\(sha)\trefs/heads/".utf8)
                    + [0xFF] + Array("invalid\n\(sha)\trefs/heads/\(name)\n\(sha)\trefs/heads/other\n".utf8)
                let encoded = Data(listing).base64EncodedString()
                let receipt = tempDir + "/remote-ref-receipt"
                try files.writeExecutableFile(at: executable, content: """
                #!/usr/bin/python3
                import base64, sys
                assert sys.argv[1:5] == ['-c', 'credential.helper=', '-c', 'credential.sanitizePrompt=true']
                assert sys.argv[5:] == ['ls-remote', '--symref', '--', 'https://fixture.test/refs.git', 'HEAD', 'refs/heads/*']
                with open('\(receipt)', 'a') as stream: stream.write('call\\n')
                sys.stdout.buffer.write(base64.b64decode('\(encoded)'))
                """)
                let service = GitService(askpassHelperPath: tempDir + "/askpass", executablePath: executable)
                try files.writeFile(at: receipt, content: "")
                let refs = try service.remoteReferences(remote: "https://fixture.test/refs.git", credential: nil)
                XCTAssertEqual(try files.readFile(at: receipt), "call\n", "One command supplies the default and heads")
                let defaultBranch = refs.defaultBranch
                let branches = refs.heads
                XCTAssertEqual(defaultBranch.map { Array($0.utf8) }, Array(name.utf8), name)
                XCTAssertEqual(branches.map { Array($0.utf8) }, [Array(name.utf8), Array("other".utf8)], name)
            }
        }
    }

    func testRemoteRefAuthFailureSurvivesInvalidOtherStream() throws {
        try NativeTestWork.run { [self] in
            let files = FileService()
            let executable = tempDir + "/failed-git"
            let remote = "https://fixture.test/refs.git"
            for (stdout, stderr, expected) in [
                (Data([0xFF]), Data("fatal: Authentication failed\n".utf8), "fatal: Authentication failed\n"),
                (Data("Permission denied (publickey).\n".utf8), Data([0xFF]), "Permission denied (publickey).\n"),
                (Data("progress\n".utf8), Data("remote: ".utf8) + Data([0xFF]) + Data(" Authentication failed\n".utf8),
                 "remote: \u{FFFD} Authentication failed\n"),
                (Data([0xFF]) + Data("Permission denied (publickey).\n".utf8), Data(),
                 "\u{FFFD}Permission denied (publickey).\n")
            // swiftlint:disable:next large_tuple
            ] as [(Data, Data, String)] {
                try writeFailedGit(files: files, executable: executable, stdout: stdout, stderr: stderr)
                let service = GitService(askpassHelperPath: tempDir + "/askpass", executablePath: executable)
                let operations: [() throws -> Void] = [
                    { _ = try service.remoteReferences(remote: remote, credential: nil) },
                    { try service.cloneShallow(remote: remote, branch: nil, into: self.tempDir + "/unused", credential: nil) }
                ]
                for operation in operations {
                    XCTAssertThrowsError(try operation()) { error in
                        guard case let GitError.authenticationFailed(actualRemote, detail) = error else {
                            return XCTFail("Expected an auth failure with \(expected), got \(error)")
                        }
                        XCTAssertEqual(actualRemote, remote)
                        XCTAssertEqual(detail, expected)
                    }
                }
            }
        }
    }

    func testHTTP403IsARefusedCredential() throws {
        try NativeTestWork.run { [self] in
            let executable = tempDir + "/refused-token"
            try writeFailedGit(files: FileService(), executable: executable,
                stdout: Data(), stderr: Data("fatal: The requested URL returned error: 403\n".utf8))
            let service = GitService(askpassHelperPath: tempDir + "/askpass", executablePath: executable)
            XCTAssertThrowsError(try service.remoteReferences(remote: "https://example.com/store.git", credential: nil)) {
                guard case GitError.authenticationFailed = $0 else { return XCTFail("Expected sign-in failure, got \($0)") }
            }
        }
    }

    func testHistoryMissingRefClassificationUsesBothStreamsInOrder() throws {
        try NativeTestWork.run { [self] in
            let service = GitService(askpassHelperPath: tempDir + "/askpass", upstreamHistoryNetworkRunner: { _, _, _ in
                .init(stdout: "fatal: couldn't find remote ", stderr: "ref refs/tags/missing", exit: 128)
            })
            let request = UpstreamHistoryGitRequest(remote: "https://example.com/store.git", ref: "missing",
                installedCommit: String(repeating: "a", count: 40), path: "skills/example", repositoryPath: tempDir,
                commitLimit: 2, rowLimit: 3, textByteLimit: 1_024, baselineFileLimit: 10,
                baselineByteLimit: 10_000, credential: nil)
            XCTAssertThrowsError(try service.fetchTrackedRef(request)) {
                XCTAssertEqual($0 as? UpstreamHistoryError, .trackedRefNotFound("missing"))
            }
        }
    }

    func testFailedOutputKeepsDamagedTextAndPrefersUsefulStderr() throws {
        try NativeTestWork.run { [self] in
            let files = FileService()
            let executable = tempDir + "/failed-output"
            let service = GitService(askpassHelperPath: tempDir + "/askpass", executablePath: executable)
            // swiftlint:disable:next large_tuple
            let cases: [(Data, Data, String)] = [
                (Data("progress\n".utf8), Data("fatal: caf".utf8) + Data([0xE9]) + Data(" refused\n".utf8),
                 "fatal: caf\u{FFFD} refused\n"),
                (Data("progress\n".utf8), Data("fatal: remote rejected\n".utf8), "fatal: remote rejected\n"),
                (Data("fatal: stdout ".utf8) + Data([0xFF]) + Data(" refused\n".utf8), Data(),
                 "fatal: stdout \u{FFFD} refused\n"),
                (Data("stdout failure\n".utf8), Data(" \t\n".utf8), "stdout failure\n"),
                (Data(), Data([0xFF]), "\u{FFFD}")
            ]
            for (stdout, stderr, expected) in cases {
                try writeFailedGit(files: files, executable: executable, stdout: stdout, stderr: stderr)
                let operations: [() throws -> Void] = [
                    { _ = try service.runOrThrow(["fixture"], in: nil) },
                    { _ = try service.remoteReferences(remote: "https://fixture.test/refs.git", credential: nil) },
                    { try service.cloneShallow(remote: "https://fixture.test/refs.git", branch: nil,
                                               into: self.tempDir + "/unused", credential: nil) }
                ]
                for operation in operations {
                    XCTAssertThrowsError(try operation()) { error in
                        guard case let GitError.commandFailed(_, exit, detail, _) = error else {
                            return XCTFail("Expected command failure, got \(error)")
                        }
                        XCTAssertEqual(exit, 128)
                        XCTAssertEqual(detail, expected)
                        XCTAssertTrue(error.localizedDescription.hasSuffix(expected))
                    }
                }
            }
        }
    }

    func testSuccessfulOutputRetainsLegacyUTF8Decoding() throws {
        try NativeTestWork.run { [self] in
            let files = FileService()
            let executable = tempDir + "/successful-output"
            let service = GitService(askpassHelperPath: tempDir + "/askpass", executablePath: executable)
            for (bytes, expected) in [
                (Data("---\nname: Café\n---\nBody\n".utf8), "---\nname: Café\n---\nBody\n"),
                (Data([0xEF, 0xBB, 0xBF]) + Data("---\nBody\n".utf8), "---\nBody\n"),
                (Data("partial".utf8) + Data([0xFF]), "")
            ] {
                try writeFailedGit(files: files, executable: executable, stdout: bytes, stderr: bytes, exit: 0)
                XCTAssertEqual(try service.show(sha: "HEAD", path: "SKILL.md", at: tempDir), expected)
                let output = try service.runOrThrow(["fixture"], in: nil)
                XCTAssertEqual(output.stdout, expected)
                XCTAssertEqual(output.stderr, expected)
            }
        }
    }

    /// The plan requires one error builder. Count construction sites without binding its file or name.
    func testCommandFailuresHaveOneBuilder() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().path
        let files = FileService()
        let pattern = try NSRegularExpression(
            pattern: #"\bcase\s+(?:let\s+)?GitError\s*\.\s*commandFailed\s*\([^)]*\)|"#
                + #"((?:\bGitError|\b(?:return|throw))\s*\.\s*commandFailed\s*\()"#
        )
        var pending = [root + "/Pensieve", root + "/PensieveDaemon"]
        var sites: [String] = []
        while let directory = pending.popLast() {
            for entry in try files.listDirectory(at: directory) {
                let path = directory + "/" + entry
                if files.directoryExists(at: path) {
                    pending.append(path)
                } else if path.hasSuffix(".swift") {
                    let source = try files.readFile(at: path)
                    let matches = pattern.matches(in: source, range: NSRange(source.startIndex..., in: source))
                    sites += matches.filter { $0.range(at: 1).location != NSNotFound }.map { _ in path }
                }
            }
        }
        XCTAssertEqual(sites.count, 1, "Git command errors must use the shared builder: \(sites)")
    }

    func testSyntheticErrorMessagesRemainIntact() throws {
        try NativeTestWork.run { [self] in
            let files = FileService()
            let executable = tempDir + "/synthetic-output"
            let service = GitService(askpassHelperPath: tempDir + "/askpass", executablePath: executable)
            try writeFailedGit(files: files, executable: executable, stdout: Data(), stderr: Data(), exit: 0)
            assertSyntheticFailure("git returned an empty revision") { _ = try service.currentBranch(at: self.tempDir) }
            assertSyntheticFailure("git returned an invalid commit date") { _ = try service.commitDate(at: self.tempDir) }
            try writeFailedGit(files: files, executable: executable,
                               stdout: Data("malformed".utf8), stderr: Data(), exit: 0)
            assertSyntheticFailure("git returned malformed upstream history") {
                _ = try service.historyLogRecords(commits: [String(repeating: "a", count: 40)],
                                                  path: "SKILL.md", repositoryPath: self.tempDir)
            }
        }
    }

    private func assertSyntheticFailure(_ expected: String, operation: () throws -> Void) {
        XCTAssertThrowsError(try operation()) { error in
            guard case let GitError.commandFailed(_, exit, detail, _) = error else {
                return XCTFail("Expected a synthetic command failure, got \(error)")
            }
            XCTAssertEqual(exit, 0)
            XCTAssertEqual(detail, expected)
        }
    }

    private func writeFailedGit(files: FileService, executable: String, stdout: Data, stderr: Data,
                                exit: Int32 = 128) throws {
        try files.writeExecutableFile(at: executable, content: """
        #!/usr/bin/python3
        import base64, sys
        sys.stdout.buffer.write(base64.b64decode('\(stdout.base64EncodedString())'))
        sys.stderr.buffer.write(base64.b64decode('\(stderr.base64EncodedString())'))
        sys.exit(\(exit))
        """)
    }
}

extension GitServiceTests {
    func testManifestAdmissionRefusesCollapsedDirectoryThatIsNowALink() throws {
        try NativeTestWork.run { [self] in
            let files = FileService(), root = tempDir + "/linked-container"
            try files.createDirectory(at: root)
            try git.initRepository(at: root)
            try files.writeFile(at: root + "/manifest/manifest.yaml", content: "damaged\n")
            _ = try git.stageAllAndCommit(at: root, message: "committed damage")
            let outside = tempDir + "/outside"
            try files.createDirectory(at: outside)
            try files.createSymlink(at: root + "/manifest/categories", pointingTo: outside)
            let executable = tempDir + "/collapsed-listing-git"
            // Pin the matcher input produced before a final-component replacement; no timing race is needed.
            try files.writeExecutableFile(at: executable, content: """
                #!/bin/sh
                is_listing() {
                    \(FakeGitScript.skipGlobalOptions)
                    [ "$1" = ls-files ]
                }
                if is_listing "$@"; then
                    printf 'manifest/categories/\\0'
                    exit 0
                fi
                exec /usr/bin/git "$@"
                """ + "\n")
            let listing = GitService(askpassHelperPath: tempDir + "/askpass", executablePath: executable)
            XCTAssertFalse(try listing.manifestMatchesHead(at: root), "A collapsed directory's final link must not be followed")
        }
    }

    func testManifestAdmissionPreservesUntrackedPathBytes() throws {
        try NativeTestWork.run { [self] in
            let files = FileService()
            let root = tempDir + "/store"
            try files.createDirectory(at: root)
            try git.initRepository(at: root)
            try files.writeFile(at: root + "/manifest/manifest.yaml", content: "damaged\n")
            _ = try git.stageAllAndCommit(at: root, message: "committed damage")
            let executable = tempDir + "/manifest-listing-git"
            for visible in [false, true] {
                let entry = Data("manifest/categories/".utf8)
                    + Data((visible ? ".env." : "node_modules/").utf8) + Data([0xFF])
                    + Data((visible ? ".yaml\0" : "\0").utf8)
                try files.writeExecutableFile(at: executable, content: """
                    #!/bin/sh
                    is_manifest_listing() {
                        \(FakeGitScript.skipGlobalOptions)
                        [ "$1" = ls-files ] || return 1
                        case "$*" in *--directory*) return 0 ;; *) return 1 ;; esac
                    }
                    if is_manifest_listing "$@"; then
                        printf '%s' '\(entry.base64EncodedString())' | /usr/bin/base64 -D
                        exit 0
                    fi
                    exec /usr/bin/git "$@"
                    """ + "\n")
                let listing = GitService(askpassHelperPath: tempDir + "/askpass", executablePath: executable)
                XCTAssertEqual(try listing.manifestMatchesHead(at: root), !visible,
                               "Invalid UTF-8 must not erase a parser-visible untracked path")
            }
        }
    }
}
