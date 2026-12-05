import Darwin
import Foundation
import SwiftData
import XCTest
@testable import Pensieve

@MainActor
final class ViewChangesCancellationTests: XCTestCase {
    private var tempDir: String!
    private var fileService: FileService!
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUpWithError() throws {
        tempDir = TestTemporaryDirectory.path + "PensieveViewChangesCancelTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        fileService = FileService()
        container = try ModelContainer(
            for: Skill.self, RepoUpdateCursor.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = ModelContext(container)
    }

    override func tearDownWithError() throws {
        if let tempDir, FileManager.default.fileExists(atPath: tempDir) {
            try FileManager.default.removeItem(atPath: tempDir)
        }
    }

    func testClosingOrReopeningWhileLoadingStopsGit() async throws {
        let fixture = try prepareRepositoryAndSkill()
        let control = tempDir + "/control"
        let scratchRoot = tempDir + "/preview-scratch"
        try fileService.createDirectory(at: control)
        defer { cleanupHeldProcesses(control: control) }

        let wrapper = try writeHoldGitWrapper(control: control)
        let viewChanges = makeViewChangesModel(fixture: fixture, executablePath: wrapper, scratchRoot: scratchRoot)

        // Part 1: Closing View Changes while loading ends git's process group and removes scratch.
        viewChanges.open(skillID: fixture.skill.id, context: context)
        let first = try await waitForLiveGroup(control: control, index: 1)
        XCTAssertEqual(try fileService.listDirectory(at: scratchRoot).count, 1)
        viewChanges.close()

        let firstStopped = await waitForGroupExit(parent: first.parent, helper: first.helper, seconds: 4)
        XCTAssertTrue(firstStopped, "Closing View Changes must stop git and its process group")
        let scratchCleared = await waitForCondition(seconds: 4) {
            (try? self.fileService.listDirectory(at: scratchRoot).isEmpty) == true
        }
        XCTAssertTrue(scratchCleared, "Closing View Changes must remove its scratch folder")

        // Part 2: Reopening View Changes while loading stops the first load and completes the second.
        viewChanges.open(skillID: fixture.skill.id, context: context)
        let second = try await waitForLiveGroup(control: control, index: 2)
        let firstReopenSession = try XCTUnwrap(try fileService.listDirectory(at: scratchRoot).first)
        viewChanges.open(skillID: fixture.skill.id, context: context)

        let secondStopped = await waitForGroupExit(parent: second.parent, helper: second.helper, seconds: 4)
        XCTAssertTrue(secondStopped, "Reopening View Changes must stop the earlier git process group")
        let earlierScratchGone = await waitForCondition(seconds: 4) {
            !self.fileService.directoryExists(at: scratchRoot + "/" + firstReopenSession)
        }
        XCTAssertTrue(earlierScratchGone, "Reopening View Changes must remove the earlier load's scratch folder")

        let loaded = await waitForCondition(seconds: 10) {
            if case .loaded = viewChanges.state { return true }
            return false
        }
        XCTAssertTrue(loaded, "Second View Changes load must finish with the diff; state=\(viewChanges.state)")
        assertLoadedFreshBody(viewChanges.state)
    }

    func testCancelledTokenPreviewAllowsSubsequentTokenSignIn() async throws {
        let fixture = try prepareRepositoryAndSkill()
        let control = tempDir + "/token-control"
        let scratchRoot = tempDir + "/token-preview-scratch"
        let tokenTrace = control + "/token-trace"
        let secret = "ghp_cancel_\(UUID().uuidString)"
        try fileService.createDirectory(at: control)
        defer { cleanupHeldProcesses(control: control) }

        let wrapper = try writeHoldGitWrapper(control: control, pauseSlots: 1,
                                              tokenTrace: (token: secret, file: tokenTrace))
        let credentials = InMemoryCredentialStore()
        try credentials.store(token: secret, username: "installer", forHost: CredentialHost.githubInstall)
        let viewChanges = makeViewChangesModel(fixture: fixture, executablePath: wrapper,
                                               scratchRoot: scratchRoot, credentials: credentials)

        viewChanges.open(skillID: fixture.skill.id, context: context)
        let first = try await waitForLiveGroup(control: control, index: 1)
        viewChanges.close()
        let stopped = await waitForGroupExit(parent: first.parent, helper: first.helper, seconds: 4)
        XCTAssertTrue(stopped, "Cancelled token preview must stop git")

        // Next call with a token must still sign in cleanly and load the diff.
        viewChanges.open(skillID: fixture.skill.id, context: context)
        let loaded = await waitForCondition(seconds: 10) {
            if case .loaded = viewChanges.state { return true }
            return false
        }
        XCTAssertTrue(loaded, "Subsequent token preview must succeed; state=\(viewChanges.state)")
        assertLoadedFreshBody(viewChanges.state)
        let receipts = try fileService.readFile(at: tokenTrace).split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertGreaterThanOrEqual(receipts.count, 3, "Cancelled first fetch plus two fetches of subsequent load")
        XCTAssertTrue(receipts.allSatisfy { $0 == "received" }, "Every fetch must receive the token: \(receipts)")
    }

    private func cleanupHeldProcesses(control: String) {
        for index in [1, 2] {
            try? fileService.writeFile(at: "\(control)/release-\(index)", content: "release")
            for kind in ["parent", "helper"] {
                if let pid = readPID(at: "\(control)/\(kind)-\(index)") {
                    kill(-pid, SIGKILL)
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    private func makeViewChangesModel(
        fixture: Fixture,
        executablePath: String,
        scratchRoot: String,
        credentials: CredentialStoreProtocol = InMemoryCredentialStore()
    ) -> ViewChangesViewModel {
        let git = GitService(fileService: fileService, askpassHelperPath: tempDir + "/askpass",
                             executablePath: executablePath)
        let installService = SkillInstallService(
            gitService: git, credentialStore: credentials, fileService: fileService,
            scratchRoot: scratchRoot, storeRoot: fixture.storeRoot,
            manifestService: ManifestService(fileService: fileService),
            lockPath: tempDir + "/sync.lock",
            remoteValidator: { ValidatedInstallRemote(repo: $0, cloneRemote: $0) }
        )
        let library = SkillLibraryViewModel(
            skillStore: SkillStore(fileService: fileService, baseDir: fixture.storeRoot + "/skills",
                                   storeRoot: fixture.storeRoot),
            fileService: fileService,
            fileWatchService: FileWatchService(rootDir: fixture.storeRoot + "/skills"),
            manifestRoot: fixture.storeRoot
        )
        let operations = UpdateReviewOperations(
            diffOperation: { row, container in
                try UpdatesViewModel.defaultDiffOperation(
                    skillInstallService: installService, row: row, container: container
                )
            },
            recheckOperation: { id, _ in
                SkillUpdateRecheckCompletion(
                    row: nil, skillID: id, updateAvailable: false, lastCheckedAt: nil,
                    lastCheckedHead: nil, upstreamTree: nil, upstreamCommit: nil,
                    upstreamCommitDate: nil, checkError: nil
                )
            }
        )
        return ViewChangesViewModel(library: library, operations: operations)
    }

    private func assertLoadedFreshBody(_ state: ViewChangesViewModel.State) {
        guard case let .loaded(diff) = state else { return }
        let markdown = diff.files.first { $0.path == "SKILL.md" }
        if let markdown, case let .text(_, updated) = markdown.content {
            XCTAssertTrue(updated.contains("fresh body"))
        } else {
            XCTFail("Expected SKILL.md text diff in reopened View Changes")
        }
    }
}

private extension ViewChangesCancellationTests {
    struct Fixture {
        let storeRoot: String
        let skill: Skill
    }

    func prepareRepositoryAndSkill() throws -> Fixture {
        let repository = tempDir + "/repository"
        _ = try ScopedGitHarness.rawGit(["init", "--initial-branch=main", repository])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "config", "uploadpack.allowFilter", "true"])
        try fileService.writeFile(
            at: repository + "/skills/vendor/SKILL.md",
            content: "---\nname: Old\ndescription: Old desc\n---\nold body\n"
        )
        _ = try ScopedGitHarness.rawGit(["-C", repository, "add", "-A"])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "commit", "-m", "v1"])

        let storeRoot = tempDir + "/store"
        let setupService = SkillInstallService(
            gitService: GitService(fileService: fileService, askpassHelperPath: tempDir + "/setup-askpass"),
            credentialStore: InMemoryCredentialStore(),
            fileService: fileService,
            scratchRoot: tempDir + "/setup-scratch",
            storeRoot: storeRoot,
            manifestService: ManifestService(fileService: fileService),
            lockPath: tempDir + "/setup.lock",
            remoteValidator: { ValidatedInstallRemote(repo: $0, cloneRemote: $0) }
        )
        let source = try NativeTestWork.run {
            try setupService.fetch(repo: "file://" + repository, ref: nil, path: "skills/vendor", credential: nil)
        }
        let candidate = try XCTUnwrap(source.candidates.first)
        _ = try NativeTestWork.run(container: container) { jobContext in
            try setupService.install(candidate: candidate, from: source, context: jobContext)
        }
        let skill = try XCTUnwrap(try context.fetch(FetchDescriptor<Skill>()).first)

        try fileService.writeFile(
            at: repository + "/skills/vendor/SKILL.md",
            content: "---\nname: Fresh\ndescription: Fresh desc\n---\nfresh body\n"
        )
        _ = try ScopedGitHarness.rawGit(["-C", repository, "add", "-A"])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "commit", "-m", "v2"])
        let commit = try ScopedGitHarness.rawGit(["-C", repository, "rev-parse", "HEAD"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tree = try ScopedGitHarness.rawGit(["-C", repository, "rev-parse", "\(commit):skills/vendor"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        skill.updateAvailable = true
        skill.upstreamCommit = commit
        skill.upstreamTree = tree
        skill.upstreamCommitDate = Date(timeIntervalSince1970: 1_860_000_000)
        try context.save()
        return Fixture(storeRoot: storeRoot, skill: skill)
    }

    private static let holdPythonScript = """
    import os, sys, time
    parent_file, helper_file, release_file = sys.argv[1], sys.argv[2], sys.argv[3]
    def write_pid(path, pid):
        tmp = path + '.tmp'
        with open(tmp, 'w') as f:
            f.write(str(pid))
        os.replace(tmp, path)
    child = os.fork()
    if child == 0:
        write_pid(helper_file, os.getpid())
        while not os.path.exists(release_file):
            time.sleep(0.01)
        os._exit(0)
    write_pid(parent_file, os.getpid())
    os.waitpid(child, 0)
    """

    func writeHoldGitWrapper(control: String, pauseSlots: Int = 2,
                             tokenTrace: (token: String, file: String)? = nil) throws -> String {
        let holdScript = control + "/hold.py"
        try fileService.writeFile(at: holdScript, content: Self.holdPythonScript)
        let tokenCheck: String
        if let trace = tokenTrace {
            tokenCheck = """
            if [ "$cmd" = "fetch" ]; then
              got=$("$GIT_ASKPASS" "Password for 'https://github.com': " 2>/dev/null || true)
              if [ "$got" = '\(trace.token)' ]; then
                printf 'received\\n' >> '\(trace.file)'
              else
                printf 'missing\\n' >> '\(trace.file)'
              fi
            fi
            """
        } else {
            tokenCheck = ""
        }
        let secondPause = pauseSlots >= 2 ? """
          elif mkdir '\(control)/pause-2' 2>/dev/null; then
            exec /usr/bin/python3 '\(holdScript)' '\(control)/parent-2' '\(control)/helper-2' '\(control)/release-2'
        """ : ""
        let wrapper = control + "/git-wrapper"
        try fileService.writeExecutableFile(at: wrapper, content: """
        #!/bin/sh
        cmd=""
        skip_next=0
        for arg in "$@"; do
          if [ "$skip_next" -eq 1 ]; then skip_next=0; continue; fi
          case "$arg" in
            -C|-c) skip_next=1 ;;
            -*) ;;
            *) cmd="$arg"; break ;;
          esac
        done
        \(tokenCheck)
        if [ "$cmd" = "fetch" ]; then
          if mkdir '\(control)/pause-1' 2>/dev/null; then
            exec /usr/bin/python3 '\(holdScript)' '\(control)/parent-1' '\(control)/helper-1' '\(control)/release-1'
        \(secondPause)
          fi
        fi
        exec /usr/bin/git "$@"
        """)
        return wrapper
    }

    func readPID(at path: String) -> pid_t? {
        guard let text = try? fileService.readFile(at: path),
              let value = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              value > 0 else { return nil }
        return pid_t(value)
    }

    func waitForLiveGroup(control: String, index: Int) async throws -> (parent: pid_t, helper: pid_t) {
        let ready = await waitForCondition(seconds: 10) {
            self.readPID(at: "\(control)/parent-\(index)") != nil
                && self.readPID(at: "\(control)/helper-\(index)") != nil
        }
        XCTAssertTrue(ready, "Paused git process group \(index) did not start in time")
        let parent = try XCTUnwrap(readPID(at: "\(control)/parent-\(index)"))
        let helper = try XCTUnwrap(readPID(at: "\(control)/helper-\(index)"))
        XCTAssertEqual(kill(parent, 0), 0, "Git parent \(index) must be alive")
        XCTAssertEqual(kill(helper, 0), 0, "Git helper \(index) must be alive")
        XCTAssertEqual(getpgid(parent), parent)
        XCTAssertEqual(getpgid(helper), parent)
        return (parent, helper)
    }

    func waitForGroupExit(parent: pid_t, helper: pid_t, seconds: TimeInterval) async -> Bool {
        await waitForCondition(seconds: seconds) {
            let parentDead = kill(parent, 0) == -1 && errno == ESRCH
            let helperDead = kill(helper, 0) == -1 && errno == ESRCH
            return parentDead && helperDead
        }
    }

    func waitForCondition(seconds: TimeInterval, predicate: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return predicate()
    }
}
