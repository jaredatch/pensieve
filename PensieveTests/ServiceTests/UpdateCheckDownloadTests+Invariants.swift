import Foundation
import SwiftData
import XCTest
@testable import Pensieve

extension UpdateCheckDownloadTests {
    func testTrackedBranchWinsOverSameNamedTagAndAnnotatedTagResolvesToCommit() throws {
        let repository = tempDir + "/tags-repo"
        _ = try ScopedGitHarness.rawGit(["init", "--initial-branch=main", repository])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "config", "uploadpack.allowFilter", "true"])

        try fileService.writeFile(at: repository + "/skills/alpha/SKILL.md", content: "v1\n")
        let firstDate = Date(timeIntervalSince1970: 1_750_000_000)
        let firstCommit = try commit(repository, message: "v1", timestamp: 1_750_000_000)
        let firstTree = try revision("\(firstCommit):skills/alpha", in: repository)

        try fileService.writeFile(at: repository + "/skills/alpha/SKILL.md", content: "v2\n")
        let secondDate = Date(timeIntervalSince1970: 1_850_000_000)
        let secondCommit = try commit(repository, message: "v2", timestamp: 1_850_000_000)
        let secondTree = try revision("\(secondCommit):skills/alpha", in: repository)

        _ = try ScopedGitHarness.rawGit(["-C", repository, "branch", "same", secondCommit])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "tag", "-a", "same", firstCommit, "-m", "same tag"])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "tag", "-a", "v1-ann", firstCommit, "-m", "annotated"])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "tag", "v2-light", secondCommit])

        let sameSkill = insertSkill(slug: "same", repo: "file://" + repository, path: "skills/alpha",
                                    ref: "same", installedCommit: firstCommit, installedTree: "old", lastCheckedHead: nil)
        let annSkill = insertSkill(slug: "ann", repo: "file://" + repository, path: "skills/alpha",
                                   ref: "v1-ann", installedCommit: secondCommit, installedTree: "old", lastCheckedHead: nil)
        let lightSkill = insertSkill(slug: "light", repo: "file://" + repository, path: "skills/alpha",
                                     ref: "v2-light", installedCommit: firstCommit, installedTree: "old", lastCheckedHead: nil)
        try context.save()

        let harness = try ScopedGitHarness(root: tempDir, name: "tags")
        let service = makeCheckService(git: harness.gitService(askpassHelperPath: tempDir + "/askpass"))
        _ = try NativeTestWork.run(container: container) { jobContext in
            try service.checkAll(context: jobContext)
        }

        let persistedSame = try persistedSkill(id: sameSkill.id)
        XCTAssertEqual(persistedSame.upstreamCommit, secondCommit, "Branch must win over tag of same name")
        XCTAssertEqual(persistedSame.upstreamTree, secondTree)
        XCTAssertEqual(persistedSame.upstreamCommitDate, secondDate)
        XCTAssertNil(persistedSame.checkError)

        let persistedAnn = try persistedSkill(id: annSkill.id)
        XCTAssertEqual(persistedAnn.upstreamCommit, firstCommit, "Annotated tag must peel to commit")
        XCTAssertEqual(persistedAnn.upstreamTree, firstTree)
        XCTAssertEqual(persistedAnn.upstreamCommitDate, firstDate)
        XCTAssertNil(persistedAnn.checkError)

        let persistedLight = try persistedSkill(id: lightSkill.id)
        XCTAssertEqual(persistedLight.upstreamCommit, secondCommit)
        XCTAssertEqual(persistedLight.upstreamTree, secondTree)
        XCTAssertNil(persistedLight.checkError)

        XCTAssertEqual(try harness.downloadedBlobs(), [], "Tag and branch checks must download no file contents")
        XCTAssertEqual(try harness.checkedOutFiles(), [])
    }

    func testUnsafeSavedRefNeverReachesFetchAndReadsAsNotFound() throws {
        let traceDir = tempDir + "/unsafe-ref-trace"
        try fileService.createDirectory(at: traceDir)
        let networkCallsFile = traceDir + "/network"
        let scriptPath = traceDir + "/git"
        try fileService.writeExecutableFile(at: scriptPath, content: """
        #!/bin/sh
        \(FakeGitScript.skipGlobalOptions)
        case "$1" in
          --version) printf 'git version 2.54.0\\n'; exit 0 ;;
          fetch|ls-remote|clone) printf '%s\\n' "$*" >> '\(networkCallsFile)'; exit 1 ;;
          *) exit 0 ;;
        esac
        """)
        let git = GitService(fileService: fileService, askpassHelperPath: traceDir + "/askpass", executablePath: scriptPath)
        let service = makeCheckService(git: git)

        let unsafeRefs = ["--upload-pack=x", "+refs/heads/main:refs/heads/evil", "main..other", "bad ref"]
        for (index, ref) in unsafeRefs.enumerated() {
            let slug = "unsafe-\(index)"
            let skill = insertSkill(slug: slug, repo: "file:///unused", path: "skills/\(slug)",
                                    ref: ref, installedCommit: String(repeating: "1", count: 40),
                                    installedTree: "old", lastCheckedHead: nil)
            try context.save()

            _ = try NativeTestWork.run(container: container) { jobContext in
                try service.checkAll(context: jobContext)
            }
            let persisted = try persistedSkill(id: skill.id)
            XCTAssertEqual(persisted.checkError, "Tracked branch or tag '\(ref)' was not found.")

            XCTAssertThrowsError(try NativeTestWork.run(container: container) { jobContext in
                _ = try service.planUpdates(slugs: [slug], context: jobContext) { _, _ in }
            }) { error in
                XCTAssertEqual(error as? UpdateCheckError, .trackedRefNotFound(ref))
                XCTAssertEqual(error.localizedDescription, "Tracked branch or tag '\(ref)' was not found.")
            }

            XCTAssertThrowsError(try NativeTestWork.run {
                try git.downloadTrackedRef(remote: "file:///unused", ref: ref, paths: [],
                                           into: self.tempDir + "/unused-\(index)", credential: nil)
            }) { error in
                XCTAssertEqual(error as? UpdateCheckError, .trackedRefNotFound(ref))
            }
        }
        XCTAssertFalse(fileService.fileExists(at: networkCallsFile), "Unsafe ref must never reach git fetch or ls-remote")
    }

    func testTrackedRefEmptyPathChecksOutEverythingWhileNoPathsChecksOutNothing() throws {
        let repository = tempDir + "/empty-vs-none"
        _ = try ScopedGitHarness.rawGit(["init", "--initial-branch=main", repository])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "config", "uploadpack.allowFilter", "true"])
        try fileService.writeFile(at: repository + "/SKILL.md", content: "root\n")
        try fileService.writeFile(at: repository + "/nested/file.txt", content: "nested\n")
        _ = try commit(repository, message: "init", timestamp: 1_800_000_000)

        let git = GitService(fileService: fileService, askpassHelperPath: tempDir + "/askpass")
        let noneDir = tempDir + "/dest-none"
        let rootDir = tempDir + "/dest-root"
        try NativeTestWork.run {
            try git.downloadTrackedRef(remote: "file://" + repository, ref: "main", paths: [],
                                       into: noneDir, credential: nil)
            try git.downloadTrackedRef(remote: "file://" + repository, ref: "main", paths: [""],
                                       into: rootDir, credential: nil)
        }
        XCTAssertEqual(Set(try ScopedGitHarness.snapshotDirectory(noneDir, files: fileService).keys), [])
        XCTAssertEqual(Set(try ScopedGitHarness.snapshotDirectory(rootDir, files: fileService).keys),
                       ["SKILL.md", "nested/file.txt"])
    }
}
