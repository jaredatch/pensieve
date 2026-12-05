import Foundation
import SwiftData
import XCTest
@testable import Pensieve

@MainActor
final class UpdateCheckDownloadTests: XCTestCase {
    private var tempDir: String!
    private var fileService: FileService!
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUpWithError() throws {
        tempDir = TestTemporaryDirectory.path + "PensieveUpdateCheckDownloadTests-\(UUID().uuidString)"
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

    func testUpdateCheckDownloadsNoFileContents() throws {
        let repository = tempDir + "/repository"
        _ = try ScopedGitHarness.rawGit(["init", "--initial-branch=main", repository])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "config", "uploadpack.allowFilter", "true"])

        try fileService.writeFile(
            at: repository + "/skills/alpha/SKILL.md",
            content: "---\nname: Alpha\ndescription: v1\n---\nv1\n"
        )
        try fileService.writeFile(at: repository + "/other/payload.txt", content: "PAYLOAD_V1\n")
        let firstCommit = try commit(repository, message: "v1", timestamp: 1_750_000_000)
        let firstTree = try revision("\(firstCommit):skills/alpha", in: repository)

        try fileService.writeFile(
            at: repository + "/skills/alpha/SKILL.md",
            content: "---\nname: Alpha\ndescription: v2\n---\nv2\n"
        )
        try fileService.writeFile(at: repository + "/other/payload.txt", content: "PAYLOAD_V2\n")
        let secondDate = Date(timeIntervalSince1970: 1_850_000_000)
        let secondCommit = try commit(repository, message: "v2", timestamp: 1_850_000_000)
        let secondTree = try revision("\(secondCommit):skills/alpha", in: repository)

        let skill = insertSkill(
            slug: "alpha",
            repo: "file://" + repository,
            path: "skills/alpha",
            installedCommit: firstCommit,
            installedTree: firstTree,
            lastCheckedHead: firstCommit
        )
        try context.save()

        let harness = try ScopedGitHarness(root: tempDir, name: "check")
        let service = makeCheckService(git: harness.gitService(askpassHelperPath: tempDir + "/askpass"))

        do {
            _ = try NativeTestWork.run(container: container) { jobContext in
                try service.checkAll(context: jobContext)
            }
        } catch {
            XCTFail("Update check failed: \(error)")
            return
        }

        let persisted = try persistedSkill(id: skill.id)
        XCTAssertTrue(persisted.updateAvailable)
        XCTAssertEqual(persisted.upstreamCommit, secondCommit)
        XCTAssertEqual(persisted.upstreamTree, secondTree)
        XCTAssertEqual(persisted.upstreamCommitDate, secondDate)
        XCTAssertNil(persisted.checkError)

        XCTAssertEqual(try harness.fetchCount(), 1, "Update check must take one fetch")
        XCTAssertEqual(try harness.cloneCount(), 0)
        XCTAssertEqual(try harness.downloadedBlobs(), [], "Update check must download no file contents")
        XCTAssertEqual(try harness.checkedOutFiles(), [], "Update check must check out nothing")
    }

    func testBranchMovingDuringTheCheckIsStillCaught() throws {
        let repository = tempDir + "/repository"
        _ = try ScopedGitHarness.rawGit(["init", "--initial-branch=main", repository])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "config", "uploadpack.allowFilter", "true"])

        try fileService.writeFile(
            at: repository + "/skills/alpha/SKILL.md",
            content: "---\nname: Alpha\ndescription: v1\n---\nv1\n"
        )
        try fileService.writeFile(at: repository + "/other/payload.txt", content: "PAYLOAD_V1\n")
        let firstCommit = try commit(repository, message: "v1", timestamp: 1_750_000_000)
        let firstTree = try revision("\(firstCommit):skills/alpha", in: repository)

        try fileService.writeFile(
            at: repository + "/skills/alpha/SKILL.md",
            content: "---\nname: Alpha\ndescription: v2\n---\nv2\n"
        )
        let secondCommit = try commit(repository, message: "v2", timestamp: 1_800_000_000)

        let skill = insertSkill(
            slug: "alpha",
            repo: "file://" + repository,
            path: "skills/alpha",
            installedCommit: firstCommit,
            installedTree: firstTree,
            lastCheckedHead: firstCommit
        )
        try context.save()

        let advanceScript = """
        printf '%s\\n' '---' 'name: Alpha' 'description: v3' '---' 'v3' > '\(repository)/skills/alpha/SKILL.md'
        /usr/bin/git -C '\(repository)' add -A
        /usr/bin/git -C '\(repository)' -c user.email=t@t -c user.name=t commit --quiet -m v3
        """
        let harness = try ScopedGitHarness(
            root: tempDir,
            name: "moved",
            onLsRemoteAdvanceRepo: (repo: repository, script: advanceScript)
        )
        let service = makeCheckService(git: harness.gitService(askpassHelperPath: tempDir + "/askpass"))

        do {
            _ = try NativeTestWork.run(container: container) { jobContext in
                try service.checkAll(context: jobContext)
            }
        } catch {
            XCTFail("Update check threw unexpectedly: \(error)")
            return
        }

        // Confirm the older commit is still reachable/fetchable in the remote repository.
        XCTAssertEqual(try revision("HEAD~1", in: repository), secondCommit)

        let persisted = try persistedSkill(id: skill.id)
        XCTAssertEqual(persisted.checkError, "Repository changed during the check — check again.")
        XCTAssertFalse(persisted.updateAvailable, "Must not record an update to the older commit")
        XCTAssertNil(persisted.upstreamCommit, "Must not pin the older commit")
        XCTAssertEqual(try harness.downloadedBlobs(), [], "Must download no file contents when checking moved branch")
        XCTAssertEqual(try harness.checkedOutFiles(), [], "Must check out nothing")
    }

    func testUpdatePlanningDownloadsOnlyThePlannedSkillsFolders() async throws {
        let repository = try seedThreeSkillRepository()
        let harness = try ScopedGitHarness(root: tempDir, name: "plan")
        let git = harness.gitService(askpassHelperPath: tempDir + "/askpass")
        let runtimeHarness = try makeCommandHarness(git: git)
        defer { runtimeHarness.stop() }
        try installThreeSkills(from: repository, storeRoot: runtimeHarness.storeRoot, container: runtimeHarness.runtime.container)

        try writeThreeSkills(in: repository, version: "v2")
        try fileService.writeFile(at: repository + "/other/secret.txt", content: "OTHER_V2\n")
        let secondCommit = try commit(repository, message: "v2", timestamp: 1_850_000_000)

        let fullCheckout = tempDir + "/full-plan-ref"
        _ = try ScopedGitHarness.rawGit(["clone", "--quiet", "file://" + repository, fullCheckout])
        _ = try ScopedGitHarness.rawGit(["-C", fullCheckout, "checkout", "--quiet", "--detach", secondCommit])

        let handler = CLILibraryHandler(runtime: runtimeHarness.runtime, files: fileService)
        let reply = await handler.handle(CLIRequest(
            command: "skill update",
            arguments: ["alpha", "beta"],
            library: CLILibraryOptions(dryRun: true)
        ))

        XCTAssertEqual(reply.exitCode, 0, "Dry-run plan failed: \(String(describing: reply.envelope.error))")
        XCTAssertTrue(reply.envelope.ok)
        let plannedSkills = reply.envelope.data?["skills"]?.array ?? []
        XCTAssertEqual(plannedSkills.compactMap { $0["slug"] }, [.string("alpha"), .string("beta")])
        XCTAssertEqual(plannedSkills.compactMap { $0["action"] }, [.string("update"), .string("update")])
        XCTAssertEqual(plannedSkills.compactMap { $0["commit"] }, [.string(secondCommit), .string(secondCommit)])

        try assertPlannedScope(harness: harness, repository: repository,
                               commit: secondCommit, fullCheckout: fullCheckout)
    }
}

private extension UpdateCheckDownloadTests {
    func writeThreeSkills(in repository: String, version: String) throws {
        try fileService.writeFile(
            at: repository + "/skills/alpha/SKILL.md",
            content: "---\nname: Alpha \(version)\ndescription: Alpha desc\n---\nalpha \(version)\n"
        )
        try fileService.writeExecutableFile(
            at: repository + "/skills/alpha/run.sh",
            content: "#!/bin/sh\necho alpha-\(version)\n"
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repository + "/skills/alpha/run.sh")
        try fileService.writeFile(
            at: repository + "/skills/beta/SKILL.md",
            content: "---\nname: Beta \(version)\ndescription: Beta desc\n---\nbeta \(version)\n"
        )
        try fileService.writeFile(at: repository + "/skills/beta/notes.txt", content: "beta note \(version)\n")
        try fileService.writeFile(
            at: repository + "/skills/gamma/SKILL.md",
            content: "---\nname: Gamma \(version)\ndescription: Gamma desc\n---\ngamma \(version)\n"
        )
        try fileService.writeFile(at: repository + "/skills/gamma/secret.txt", content: "GAMMA_SECRET_\(version)\n")
    }

    func commit(_ repository: String, message: String, timestamp: Int) throws -> String {
        _ = try ScopedGitHarness.rawGit(["-C", repository, "add", "-A"])
        let date = "@\(timestamp) +0000"
        _ = try ScopedGitHarness.rawGit(
            ["-C", repository, "commit", "-m", message],
            env: ["GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date]
        )
        return try revision("HEAD", in: repository)
    }

    func revision(_ spec: String, in repository: String) throws -> String {
        try ScopedGitHarness.rawGit(["-C", repository, "rev-parse", spec])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func insertSkill(slug: String, repo: String, path: String,
                     installedCommit: String, installedTree: String,
                     lastCheckedHead: String?) -> Skill {
        let skill = Skill(name: slug.capitalized, skillDescription: slug, directoryName: slug)
        skill.installedOrigin = InstalledOrigin(
            repo: repo,
            path: path,
            ref: "main",
            installedCommit: installedCommit,
            installedTree: installedTree,
            contentHash: "sha256:installed",
            installedAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        skill.lastCheckedHead = lastCheckedHead
        context.insert(skill)
        return skill
    }

    func makeCheckService(git: GitService) -> UpdateCheckService {
        let installer = SkillInstallService(
            gitService: git,
            credentialStore: InMemoryCredentialStore(),
            fileService: fileService,
            scratchRoot: tempDir + "/install-scratch",
            storeRoot: tempDir + "/store",
            lockPath: tempDir + "/sync.lock",
            remoteValidator: { ValidatedInstallRemote(repo: $0, cloneRemote: $0) }
        )
        return UpdateCheckService(
            gitService: git,
            credentialStore: InMemoryCredentialStore(),
            fileService: fileService,
            contentHasher: installer,
            scratchRoot: tempDir + "/check-scratch",
            storeRoot: tempDir + "/store",
            now: { Date(timeIntervalSince1970: 1_860_000_000) },
            remoteValidator: { ValidatedInstallRemote(repo: $0, cloneRemote: $0) }
        )
    }

    func makeSetupInstaller(storeRoot: String) -> SkillInstallService {
        SkillInstallService(
            gitService: GitService(fileService: fileService, askpassHelperPath: tempDir + "/setup-askpass"),
            credentialStore: InMemoryCredentialStore(),
            fileService: fileService,
            scratchRoot: tempDir + "/setup-scratch",
            storeRoot: storeRoot,
            manifestService: ManifestService(fileService: fileService),
            lockPath: tempDir + "/setup.lock",
            remoteValidator: { ValidatedInstallRemote(repo: $0, cloneRemote: $0) }
        )
    }

    func persistedSkill(id: UUID) throws -> Skill {
        let fresh = ModelContext(container)
        return try XCTUnwrap(try fresh.fetch(FetchDescriptor<Skill>()).first { $0.id == id })
    }

    @MainActor
    struct CommandHarness {
        let storeRoot: String
        let runtime: AppRuntime
        func stop() {
            runtime.commandServer?.stop()
            runtime.library.stopWatching()
        }
    }

    func seedThreeSkillRepository() throws -> String {
        let repository = tempDir + "/repository"
        _ = try ScopedGitHarness.rawGit(["init", "--initial-branch=main", repository])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "config", "uploadpack.allowFilter", "true"])
        try fileService.writeFile(at: repository + "/.gitattributes", content: "* text eol=crlf\n")
        try fileService.writeFile(at: repository + "/skills/.gitattributes", content: "*.sh text eol=lf\n")
        try writeThreeSkills(in: repository, version: "v1")
        try fileService.writeFile(at: repository + "/other/secret.txt", content: "OTHER_V1\n")
        _ = try commit(repository, message: "v1", timestamp: 1_750_000_000)
        return repository
    }

    func installThreeSkills(from repository: String, storeRoot: String, container: ModelContainer) throws {
        let setupInstaller = makeSetupInstaller(storeRoot: storeRoot)
        for slug in ["alpha", "beta", "gamma"] {
            let source = try NativeTestWork.run {
                try setupInstaller.fetch(repo: "file://" + repository, ref: nil, path: "skills/\(slug)", credential: nil)
            }
            let candidate = try XCTUnwrap(source.candidates.first)
            _ = try NativeTestWork.run(container: container) { jobContext in
                try setupInstaller.install(candidate: candidate, from: source, context: jobContext)
            }
        }
    }

    func assertPlannedScope(harness: ScopedGitHarness, repository: String,
                            commit: String, fullCheckout: String) throws {
        XCTAssertEqual(try harness.fetchCount(), 2, "Filtered planning must take two fetches")
        XCTAssertEqual(try harness.cloneCount(), 0)
        let plannedFiles: Set<String> = [
            "skills/alpha/SKILL.md", "skills/alpha/run.sh",
            "skills/beta/SKILL.md", "skills/beta/notes.txt"
        ]
        let allowedDiskFiles = plannedFiles.union([".gitattributes", "skills/.gitattributes"])
        let allowedBlobs = Set(try allowedDiskFiles.map {
            try ScopedGitHarness.blobOID(in: repository, revision: commit, path: $0)
        })
        let forbiddenBlobs = Set(try ["skills/gamma/SKILL.md", "skills/gamma/secret.txt", "other/secret.txt"].map {
            try ScopedGitHarness.blobOID(in: repository, revision: commit, path: $0)
        })
        let downloadedBlobs = try harness.downloadedBlobs()
        XCTAssertTrue(downloadedBlobs.isSubset(of: allowedBlobs),
                      "Planning downloaded unexpected blobs: \(downloadedBlobs.subtracting(allowedBlobs))")
        XCTAssertTrue(downloadedBlobs.isDisjoint(with: forbiddenBlobs),
                      "Planning fetched blobs for unplanned skills or other folders")
        let checkedOut = try harness.checkedOutFiles()
        XCTAssertTrue(checkedOut.isSubset(of: allowedDiskFiles),
                      "Planning wrote unexpected files: \(checkedOut.subtracting(allowedDiskFiles))")
        XCTAssertTrue(checkedOut.isSuperset(of: plannedFiles))
        for slug in ["alpha", "beta"] {
            let actual = try ScopedGitHarness.snapshotDirectory(harness.checkedOutCopy + "/skills/\(slug)", files: fileService)
            let expected = try ScopedGitHarness.snapshotDirectory(fullCheckout + "/skills/\(slug)", files: fileService)
            XCTAssertEqual(Set(actual.keys), Set(expected.keys))
            for (path, entry) in expected {
                XCTAssertEqual(actual[path]?.0, entry.0, "Checked-out bytes differ for \(slug)/\(path)")
                XCTAssertEqual(actual[path]?.1, entry.1, "Executable bit differs for \(slug)/\(path)")
            }
        }
    }

    func makeCommandHarness(git: GitService) throws -> CommandHarness {
        let base = tempDir + "/cli-runtime"
        let storeRoot = base + "/store"
        let support = base + "/support"
        try fileService.createDirectory(at: storeRoot + "/skills")
        try fileService.createDirectory(at: support)
        try fileService.createDirectory(at: base + "/home/.claude")
        let paths = AppRuntimePaths(storeRoot: storeRoot, appSupportDir: support)
        let validator: InstallRemotePolicy.Validator = { ValidatedInstallRemote(repo: $0, cloneRemote: $0) }
        let installer = SkillInstallService(
            gitService: git, credentialStore: InMemoryCredentialStore(), fileService: fileService,
            scratchRoot: base + "/install-scratch", storeRoot: storeRoot,
            manifestService: ManifestService(fileService: fileService), lockPath: paths.syncLockPath,
            remoteValidator: validator
        )
        let checker = UpdateCheckService(
            gitService: git, credentialStore: InMemoryCredentialStore(), fileService: fileService,
            contentHasher: installer, scratchRoot: base + "/update-scratch", storeRoot: storeRoot,
            remoteValidator: validator
        )
        let platform = makeCommandPlatform(base: base, paths: paths, storeRoot: storeRoot, support: support)
        let defaults = try paths.makeDefaults()
        defaults.set(false, forKey: AppRuntime.backgroundSyncEnabledKey)
        defaults.set("off", forKey: UpdateCheckSchedule.frequencyKey)
        let runtime = try AppRuntime(
            container: nil, platformVM: platform, defaults: defaults, paths: paths,
            updateCheckOperation: paths.makeUpdateCheckOperation(service: checker),
            updatesViewModelOperations: .init(updateCheckService: checker, skillInstallService: installer)
        )
        return CommandHarness(storeRoot: storeRoot, runtime: runtime)
    }

    func makeCommandPlatform(base: String, paths: AppRuntimePaths,
                             storeRoot: String, support: String) -> PlatformViewModel {
        let deployPaths = DeployPaths(skillsDirectory: paths.skillsDir,
            userSkillsDirectories: [.claudeCode: base + "/home/.claude/skills"],
            cursorUserRulesDirectory: base + "/home/.cursor/rules")
        let store = SkillStore(fileService: fileService, baseDir: paths.skillsDir, storeRoot: storeRoot)
        return PlatformViewModel(
            fileService: fileService, linkService: LinkService(fileService: fileService, paths: deployPaths),
            cursorCompiler: CursorCompiler(fileService: fileService, skillStore: store,
                                           userRulesDirectory: deployPaths.cursorUserRulesDirectory),
            agentDetection: AgentDetectionService(probe: SystemEnvironmentProbe(fileService: fileService, pathEntries: []),
                homeDirectory: base + "/home", applicationsDirectory: base + "/home/Applications"),
            deployStateStore: DeployStateStore(fileService: fileService, appSupportDir: support),
            skillsDirectory: paths.skillsDir)
    }
}
