import Foundation
import SwiftData
import XCTest
@testable import Pensieve

@MainActor
final class PinnedDownloadScopeTests: XCTestCase {
    private var tempDir: String!
    private var fileService: FileService!
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUpWithError() throws {
        tempDir = TestTemporaryDirectory.path + "PensievePinnedScopeTests-\(UUID().uuidString)"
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

    func testViewChangesDownloadsOnlyTheSkillsFolder() throws {
        let fixture = try prepareFilteredSkillFixture()
        let harness = try ScopedGitHarness(root: tempDir, name: "preview")
        let service = makeInstallService(
            git: harness.gitService(askpassHelperPath: tempDir + "/askpass"),
            storeRoot: fixture.storeRoot,
            scratchRoot: tempDir + "/preview-scratch"
        )
        let update = try PinnedSkillUpdate(skill: fixture.skill)

        var preview: PinnedSkillDiff?
        do {
            preview = try NativeTestWork.run { try service.previewUpdate(update) }
        } catch {
            XCTFail("View Changes failed: \(error)")
            return
        }

        let diff = try XCTUnwrap(preview)
        XCTAssertEqual(Set(diff.files.map(\.path)), ["SKILL.md", "guide.md", "run.sh"])
        XCTAssertTrue(diff.files.allSatisfy { $0.diff != nil })

        XCTAssertEqual(try harness.fetchCount(), 2, "Filtered preview must take two fetches regardless of file count")
        XCTAssertEqual(try harness.cloneCount(), 0)

        let allowedBlobs = try fixture.allowedBlobs()
        let forbiddenBlobs = try fixture.forbiddenBlobs()
        let downloadedBlobs = try harness.downloadedBlobs()
        XCTAssertTrue(downloadedBlobs.isSubset(of: allowedBlobs),
                      "Download held unexpected blobs: \(downloadedBlobs.subtracting(allowedBlobs))")
        XCTAssertTrue(downloadedBlobs.isDisjoint(with: forbiddenBlobs),
                      "Download fetched blobs outside the skill folder")

        let checkedOut = try harness.checkedOutFiles()
        XCTAssertTrue(checkedOut.isSubset(of: fixture.allowedDiskFiles),
                      "Download wrote unexpected files: \(checkedOut.subtracting(fixture.allowedDiskFiles))")
        XCTAssertTrue(checkedOut.isSuperset(of: fixture.skillFiles))

        try assertFolderBytesMatch(
            actual: harness.checkedOutCopy + "/skills/vendor",
            expected: fixture.fullCheckout + "/skills/vendor"
        )
    }

    func testUpdateInstallsFromOnlyTheSkillsFolder() throws {
        let fixture = try prepareFilteredSkillFixture()
        let harness = try ScopedGitHarness(root: tempDir, name: "update")
        let service = makeInstallService(
            git: harness.gitService(askpassHelperPath: tempDir + "/askpass"),
            storeRoot: fixture.storeRoot,
            scratchRoot: tempDir + "/update-scratch"
        )
        let update = try PinnedSkillUpdate(skill: fixture.skill)

        do {
            try NativeTestWork.run(container: container) { jobContext in
                try service.applyUpdate(update, allowLocalOverwrite: false, context: jobContext)
            }
        } catch {
            XCTFail("Update failed: \(error)")
            return
        }

        XCTAssertEqual(try harness.fetchCount(), 2, "Filtered update must take two fetches regardless of file count")
        XCTAssertEqual(try harness.cloneCount(), 0)

        let allowedBlobs = try fixture.allowedBlobs()
        let forbiddenBlobs = try fixture.forbiddenBlobs()
        let downloadedBlobs = try harness.downloadedBlobs()
        XCTAssertTrue(downloadedBlobs.isSubset(of: allowedBlobs),
                      "Download held unexpected blobs: \(downloadedBlobs.subtracting(allowedBlobs))")
        XCTAssertTrue(downloadedBlobs.isDisjoint(with: forbiddenBlobs),
                      "Download fetched blobs outside the skill folder")

        let checkedOut = try harness.checkedOutFiles()
        XCTAssertTrue(checkedOut.isSubset(of: fixture.allowedDiskFiles),
                      "Download wrote unexpected files: \(checkedOut.subtracting(fixture.allowedDiskFiles))")
        XCTAssertTrue(checkedOut.isSuperset(of: fixture.skillFiles))

        try assertFolderBytesMatch(
            actual: fixture.storeRoot + "/skills/vendor",
            expected: fixture.fullCheckout + "/skills/vendor"
        )
    }

    func testInvalidSavedFolderPathIsRefusedBeforeAnyDownload() throws {
        let pinnedCommit = String(repeating: "a", count: 40)
        let recording = try makeRecordingNoNetworkGit(remoteHeadCommit: pinnedCommit)
        let seeded = try seedInvalidPathSkill(
            path: "../outside", pinnedCommit: pinnedCommit, git: recording.git
        )

        let update = try PinnedSkillUpdate(skill: seeded.skill)
        do {
            try NativeTestWork.run(container: container) { jobContext in
                try seeded.installer.applyUpdate(update, allowLocalOverwrite: false, context: jobContext)
            }
            XCTFail("Update must refuse an invalid saved folder path")
        } catch {
            XCTAssertEqual(error as? SkillInstallError, .invalidRepositoryPath("../outside"))
            XCTAssertEqual(error.localizedDescription, "invalid repository path: ../outside")
        }
        XCTAssertEqual(try recording.downloads(), [], "Update must refuse invalid path before any download starts")

        let checker = UpdateCheckService(
            gitService: recording.git, credentialStore: InMemoryCredentialStore(), fileService: fileService,
            contentHasher: seeded.installer, scratchRoot: tempDir + "/coord-plan-scratch", storeRoot: seeded.storeRoot,
            remoteValidator: { ValidatedInstallRemote(repo: $0, cloneRemote: $0) }
        )
        do {
            _ = try NativeTestWork.run(container: container) { jobContext in
                try checker.planUpdates(slugs: ["vendor"], context: jobContext) { _, _ in
                    XCTFail("Verification must not run for an invalid saved folder path")
                }
            }
            XCTFail("Update planning must refuse an invalid saved folder path")
        } catch {
            XCTAssertEqual(error as? SkillInstallError, .invalidRepositoryPath("../outside"))
            XCTAssertEqual(error.localizedDescription, "invalid repository path: ../outside")
        }
        XCTAssertEqual(try recording.downloads(), [], "Planning must refuse invalid path before any download starts")
    }

    func testPrivateRepositoryPassesTheCredentialOnEveryFetch() throws {
        let fixture = try prepareFilteredSkillFixture()
        let secret = "ghp_secret_\(UUID().uuidString)"
        let harness = try ScopedGitHarness(
            root: tempDir,
            name: "credential",
            expectedCredentialToken: secret
        )
        let credentials = InMemoryCredentialStore()
        try credentials.store(token: secret, username: "installer", forHost: CredentialHost.githubInstall)
        let service = makeInstallService(
            git: harness.gitService(askpassHelperPath: tempDir + "/askpass"),
            credentials: credentials,
            storeRoot: fixture.storeRoot,
            scratchRoot: tempDir + "/cred-scratch"
        )
        let update = try PinnedSkillUpdate(skill: fixture.skill)

        do {
            _ = try NativeTestWork.run { try service.previewUpdate(update) }
        } catch {
            XCTFail("Private preview failed: \(error)")
            return
        }

        let receipts = try harness.credentialReceipts(for: "fetch")
        XCTAssertEqual(receipts.count, 2, "Filtered download must make two credentialed fetches")
        XCTAssertEqual(receipts, ["received", "received"],
                       "Every fetch must receive the credential through the environment")
        XCTAssertFalse(try harness.allArgv().contains(secret), "Token must never appear in any argv")
    }
}

private extension PinnedDownloadScopeTests {
    struct FilteredFixture {
        let repository: String
        let storeRoot: String
        let fullCheckout: String
        let skill: Skill
        let pinnedCommit: String

        var skillFiles: Set<String> {
            ["skills/vendor/SKILL.md", "skills/vendor/guide.md", "skills/vendor/run.sh"]
        }

        var allowedDiskFiles: Set<String> {
            skillFiles.union([".gitattributes", "skills/.gitattributes"])
        }

        func allowedBlobs() throws -> Set<String> {
            var blobs: Set<String> = []
            for path in allowedDiskFiles {
                blobs.insert(try ScopedGitHarness.blobOID(in: repository, revision: pinnedCommit, path: path))
            }
            return blobs
        }

        func forbiddenBlobs() throws -> Set<String> {
            var blobs: Set<String> = []
            for path in ["other/secret.txt", "other/nested/blob.bin", "skills/sibling/SKILL.md"] {
                blobs.insert(try ScopedGitHarness.blobOID(in: repository, revision: pinnedCommit, path: path))
            }
            return blobs
        }
    }

    struct SeededInvalidPath {
        let storeRoot: String
        let installer: SkillInstallService
        let skill: Skill
    }

    func seedInvalidPathSkill(path: String, pinnedCommit: String, git: GitService) throws -> SeededInvalidPath {
        let storeRoot = tempDir + "/coord-store"
        try fileService.createDirectory(at: storeRoot + "/skills/vendor")
        try fileService.writeFile(at: storeRoot + "/skills/vendor/SKILL.md",
                                  content: "---\nname: Vendor\ndescription: Local\n---\nbody\n")
        try ManifestService(fileService: fileService).write(
            ManifestSnapshot(schemaVersion: ManifestService.currentSchemaVersion,
                             categories: [], projects: [], skills: []), toRoot: storeRoot)
        let installer = makeInstallService(git: git, storeRoot: storeRoot, scratchRoot: tempDir + "/coord-install-scratch")
        let installedHash = try installer.stableContentHash(at: storeRoot + "/skills/vendor")
        let skill = Skill(name: "Vendor", skillDescription: "Local", directoryName: "vendor")
        skill.installedOrigin = InstalledOrigin(
            repo: "https://github.com/example/repo", path: path, ref: "main",
            installedCommit: String(repeating: "1", count: 40), installedTree: "installed-tree",
            contentHash: installedHash, installedAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        skill.updateAvailable = true
        skill.upstreamCommit = pinnedCommit
        skill.upstreamTree = "upstream-tree"
        context.insert(skill)
        try context.save()
        return SeededInvalidPath(storeRoot: storeRoot, installer: installer, skill: skill)
    }

    func prepareFilteredSkillFixture() throws -> FilteredFixture {
        let repository = try seedFilteredRepository(version: "old")
        let storeRoot = tempDir + "/store"
        let setupService = makeInstallService(
            git: GitService(fileService: fileService, askpassHelperPath: tempDir + "/setup-askpass"),
            storeRoot: storeRoot, scratchRoot: tempDir + "/setup-scratch"
        )
        let installedSource = try NativeTestWork.run {
            try setupService.fetch(repo: "file://" + repository, ref: nil, path: "skills/vendor", credential: nil)
        }
        let installedCandidate = try XCTUnwrap(installedSource.candidates.first)
        _ = try NativeTestWork.run(container: container) { jobContext in
            try setupService.install(candidate: installedCandidate, from: installedSource, context: jobContext)
        }
        let skill = try XCTUnwrap(try context.fetch(FetchDescriptor<Skill>()).first)

        try updateFilteredRepository(repository, version: "fresh")
        let pinnedCommit = try commit(repository, message: "update")
        let upstreamTree = try ScopedGitHarness.rawGit(["-C", repository, "rev-parse", "\(pinnedCommit):skills/vendor"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        skill.updateAvailable = true
        skill.upstreamCommit = pinnedCommit
        skill.upstreamTree = upstreamTree
        skill.upstreamCommitDate = Date(timeIntervalSince1970: 1_860_000_000)
        skill.lastCheckedHead = pinnedCommit
        try context.save()

        let fullCheckout = try cloneFullReference(repository: repository, commit: pinnedCommit)
        return FilteredFixture(
            repository: repository, storeRoot: storeRoot, fullCheckout: fullCheckout,
            skill: skill, pinnedCommit: pinnedCommit
        )
    }

    func seedFilteredRepository(version: String) throws -> String {
        let repository = tempDir + "/repository"
        _ = try ScopedGitHarness.rawGit(["init", "--initial-branch=main", repository])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "config", "uploadpack.allowFilter", "true"])
        try fileService.writeFile(at: repository + "/.gitattributes", content: "* text eol=crlf\n")
        try fileService.writeFile(at: repository + "/skills/.gitattributes", content: "*.sh text eol=lf\n")
        try updateFilteredRepository(repository, version: version)
        _ = try commit(repository, message: "initial")
        return repository
    }

    func updateFilteredRepository(_ repository: String, version: String) throws {
        try writeSkillFiles(in: repository, version: version)
        try fileService.writeFile(at: repository + "/other/secret.txt", content: "OTHER_\(version)_SECRET\n")
        try fileService.writeFile(at: repository + "/other/nested/blob.bin", content: "OTHER_NESTED_\(version)\n")
        try fileService.writeFile(
            at: repository + "/skills/sibling/SKILL.md",
            content: "---\nname: Sibling\ndescription: Other\n---\nsibling \(version)\n"
        )
    }

    func cloneFullReference(repository: String, commit: String) throws -> String {
        let fullCheckout = tempDir + "/full-reference"
        _ = try ScopedGitHarness.rawGit(["clone", "--quiet", "file://" + repository, fullCheckout])
        _ = try ScopedGitHarness.rawGit(["-C", fullCheckout, "checkout", "--quiet", "--detach", commit])
        let fullSkillBytes = try fileService.readData(at: fullCheckout + "/skills/vendor/SKILL.md")
        XCTAssertTrue(fullSkillBytes.contains(0x0D), "Parent .gitattributes must produce CRLF in the full checkout")
        let fullScriptBytes = try fileService.readData(at: fullCheckout + "/skills/vendor/run.sh")
        XCTAssertFalse(fullScriptBytes.contains(0x0D), "skills/.gitattributes must keep LF on run.sh")
        return fullCheckout
    }

    func writeSkillFiles(in repository: String, version: String) throws {
        try fileService.writeFile(
            at: repository + "/skills/vendor/SKILL.md",
            content: "---\nname: Vendor \(version)\ndescription: Desc \(version)\n---\nbody \(version)\nline two\n"
        )
        try fileService.writeFile(
            at: repository + "/skills/vendor/guide.md",
            content: "guide \(version)\nsecond line\n"
        )
        try fileService.writeExecutableFile(
            at: repository + "/skills/vendor/run.sh",
            content: "#!/bin/sh\nprintf '%s\\n' '\(version)'\n"
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: repository + "/skills/vendor/run.sh"
        )
    }

    func commit(_ repository: String, message: String) throws -> String {
        _ = try ScopedGitHarness.rawGit(["-C", repository, "add", "-A"])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "commit", "-m", message])
        return try ScopedGitHarness.rawGit(["-C", repository, "rev-parse", "HEAD"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func makeInstallService(
        git: GitService,
        credentials: CredentialStoreProtocol = InMemoryCredentialStore(),
        storeRoot: String,
        scratchRoot: String
    ) -> SkillInstallService {
        SkillInstallService(
            gitService: git,
            credentialStore: credentials,
            fileService: fileService,
            scratchRoot: scratchRoot,
            storeRoot: storeRoot,
            manifestService: ManifestService(fileService: fileService),
            lockPath: tempDir + "/sync.lock",
            now: { Date(timeIntervalSince1970: 1_850_000_000) },
            remoteValidator: { ValidatedInstallRemote(repo: $0, cloneRemote: $0) }
        )
    }

    func assertFolderBytesMatch(actual: String, expected: String,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let actualMap = try ScopedGitHarness.snapshotDirectory(actual, files: fileService)
        let expectedMap = try ScopedGitHarness.snapshotDirectory(expected, files: fileService)
        XCTAssertEqual(Set(actualMap.keys), Set(expectedMap.keys), "File lists differ", file: file, line: line)
        for (path, expectedEntry) in expectedMap {
            guard let actualEntry = actualMap[path] else { continue }
            XCTAssertEqual(actualEntry.0, expectedEntry.0, "Bytes differ for \(path)", file: file, line: line)
            XCTAssertEqual(actualEntry.1, expectedEntry.1, "Executable bit differs for \(path)", file: file, line: line)
        }
    }

    func makeRecordingNoNetworkGit(remoteHeadCommit: String) throws -> (git: GitService, downloads: () throws -> [String]) {
        let traceDir = tempDir + "/recording-git"
        try fileService.createDirectory(at: traceDir)
        let downloadsFile = traceDir + "/downloads"
        let scriptPath = traceDir + "/git"
        let script = """
        #!/bin/sh
        \(FakeGitScript.skipGlobalOptions)
        case "$1" in
          --version) printf 'git version 2.54.0\\n'; exit 0 ;;
          ls-remote) printf '%s\\trefs/heads/main\\n' '\(remoteHeadCommit)'; exit 0 ;;
          fetch|clone)
            printf '%s\\n' "$*" >> '\(downloadsFile)'
            printf 'unexpected download\\n' >&2
            exit 1
            ;;
          *) exit 0 ;;
        esac
        """
        try fileService.writeExecutableFile(at: scriptPath, content: script)
        let git = GitService(fileService: fileService, askpassHelperPath: traceDir + "/askpass", executablePath: scriptPath)
        let files = fileService!
        return (git, {
            guard files.fileExists(at: downloadsFile) else { return [] }
            return try files.readFile(at: downloadsFile)
                .split(whereSeparator: \.isNewline).map(String.init)
        })
    }
}
