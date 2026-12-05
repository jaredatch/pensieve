import Foundation
import SwiftData
import XCTest
@testable import Pensieve

extension PinnedDownloadScopeTests {
    func testNonFilteringServerUsesOneFetchAndProducesSameDiff() throws {
        let fixture = try prepareFilteredSkillFixture(allowFilter: false)
        let harness = try ScopedGitHarness(root: tempDir, name: "nofilter")
        let service = makeInstallService(
            git: harness.gitService(askpassHelperPath: tempDir + "/askpass"),
            storeRoot: fixture.storeRoot,
            scratchRoot: tempDir + "/nofilter-scratch"
        )
        let update = try PinnedSkillUpdate(skill: fixture.skill)

        let diff = try NativeTestWork.run { try service.previewUpdate(update) }
        XCTAssertEqual(try harness.fetchCount(), 1, "A server ignoring --filter must not trigger a second fetch")
        XCTAssertEqual(try harness.cloneCount(), 0)
        XCTAssertEqual(Set(diff.files.map(\.path)), ["SKILL.md", "guide.md", "run.sh"])
        XCTAssertTrue(diff.files.allSatisfy { $0.diff != nil })
        try assertFolderBytesMatch(
            actual: harness.checkedOutCopy + "/skills/vendor",
            expected: fixture.fullCheckout + "/skills/vendor"
        )
    }

    func testEmptyPathDownloadsWholeRepositoryAndLiteralPathsMatchNoSiblings() throws {
        let repository = tempDir + "/literal-repo"
        _ = try ScopedGitHarness.rawGit(["init", "--initial-branch=main", repository])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "config", "uploadpack.allowFilter", "true"])

        let paths = [
            "SKILL.md": "---\nname: Root\ndescription: Root skill\n---\nroot\n",
            "skills/a*b [c] d/SKILL.md": "---\nname: Glob\ndescription: Glob\n---\nglob\n",
            "skills/aXb [c] d/SKILL.md": "---\nname: Sib\ndescription: Sib\n---\nsibling\n",
            "!bang/skill/SKILL.md": "---\nname: Bang\ndescription: Bang\n---\nbang\n",
            "#hash/skill/SKILL.md": "---\nname: Hash\ndescription: Hash\n---\nhash\n",
            "other/extra.txt": "EXTRA_CONTENT\n"
        ]
        for (rel, content) in paths {
            try fileService.writeFile(at: repository + "/" + rel, content: content)
        }
        let commitSHA = try commit(repository, message: "literal paths")

        // Empty path checks out everything in the commit.
        let emptyDest = tempDir + "/empty-path-dest"
        let git = GitService(fileService: fileService, askpassHelperPath: tempDir + "/askpass")
        try NativeTestWork.run {
            try git.downloadPinnedCommit(remote: "file://" + repository, commit: commitSHA,
                                         path: "", into: emptyDest, credential: nil)
        }
        let emptyFiles = Set(try ScopedGitHarness.snapshotDirectory(emptyDest, files: fileService).keys)
        XCTAssertEqual(emptyFiles, Set(paths.keys))

        // Each special-character folder matches literally and pulls in no sibling or other folder.
        for (index, folder) in ["skills/a*b [c] d", "!bang/skill", "#hash/skill"].enumerated() {
            let dest = tempDir + "/literal-dest-\(index)"
            try NativeTestWork.run {
                try git.downloadPinnedCommit(remote: "file://" + repository, commit: commitSHA,
                                             path: folder, into: dest, credential: nil)
            }
            let filesOnDisk = Set(try ScopedGitHarness.snapshotDirectory(dest, files: fileService).keys)
            XCTAssertEqual(filesOnDisk, [folder + "/SKILL.md"])
            let objects = try ScopedGitHarness.rawGit([
                "-C", dest, "cat-file", "--batch-all-objects", "--batch-check=%(objecttype) %(objectname)"
            ], env: ["GIT_NO_LAZY_FETCH": "1"])
            let blobs = Set(objects.split(whereSeparator: \.isNewline).compactMap { line -> String? in
                let parts = line.split(separator: " ")
                return parts.count == 2 && parts[0] == "blob" ? String(parts[1]) : nil
            })
            let expectedBlob = try ScopedGitHarness.blobOID(in: repository, revision: commitSHA, path: folder + "/SKILL.md")
            XCTAssertEqual(blobs, [expectedBlob], "Literal path \(folder) must pull in no sibling blobs")
        }
    }

    func testUpdateRefusesSymlinkParentAndLeafWithoutInstalling() throws {
        let fixture = try prepareFilteredSkillFixture()
        let beforeFiles = try ScopedGitHarness.snapshotDirectory(fixture.storeRoot + "/skills/vendor", files: fileService)

        for relative in ["skills/vendor", "skills"] {
            try fileService.deleteDirectory(at: fixture.repository + "/" + relative)
            try fileService.createSymlink(at: fixture.repository + "/" + relative, pointingTo: "/etc")
            let badCommit = try commit(fixture.repository, message: "symlink \(relative)")
            fixture.skill.upstreamCommit = badCommit
            try context.save()

            let service = makeInstallService(
                git: GitService(fileService: fileService, askpassHelperPath: tempDir + "/askpass"),
                storeRoot: fixture.storeRoot,
                scratchRoot: tempDir + "/symlink-scratch"
            )
            let update = try PinnedSkillUpdate(skill: fixture.skill)

            XCTAssertThrowsError(try NativeTestWork.run { try service.previewUpdate(update) }) { error in
                XCTAssertEqual(error.localizedDescription, "Unsafe upstream directory: \(relative)")
            }
            XCTAssertThrowsError(try NativeTestWork.run(container: container) { jobContext in
                try service.applyUpdate(update, allowLocalOverwrite: false, context: jobContext)
            }) { error in
                XCTAssertEqual(error as? SkillInstallError, .noSkillMarkdown(path: "skills/vendor"))
            }
            let afterFiles = try ScopedGitHarness.snapshotDirectory(fixture.storeRoot + "/skills/vendor", files: fileService)
            XCTAssertEqual(Set(afterFiles.keys), Set(beforeFiles.keys))
            for (path, entry) in beforeFiles {
                XCTAssertEqual(afterFiles[path]?.0, entry.0)
            }
        }
    }

    func testSecondFetchFailureKeepsMessagesAndPreservesLocalEdits() throws {
        let fixture = try prepareFilteredSkillFixture()
        let scratchRoot = tempDir + "/second-fail-scratch"
        let cases: [(stderr: String, expected: String)] = [
            ("remote: untrusted second fetch " + scratchRoot, "Couldn't fetch the upstream repository."),
            ("fatal: Authentication failed for 'https://github.com/o/r.git/'",
             SkillInstallError.authenticationFailed.localizedDescription),
            ("fatal: unable to access 'https://github.com/o/r.git/': Could not resolve host: github.com",
             SkillInstallError.networkUnavailable.localizedDescription),
            ("remote: Repository not found.", SkillInstallError.repositoryNotFound.localizedDescription)
        ]

        for (index, item) in cases.enumerated() {
            let wrapper = try writeSecondFetchFailingWrapper(name: "case-\(index)", stderr: item.stderr)
            let git = GitService(fileService: fileService, askpassHelperPath: tempDir + "/askpass", executablePath: wrapper)
            let service = makeInstallService(git: git, storeRoot: fixture.storeRoot, scratchRoot: scratchRoot)
            let update = try PinnedSkillUpdate(skill: fixture.skill)
            XCTAssertThrowsError(try NativeTestWork.run { try service.previewUpdate(update) }) { error in
                XCTAssertEqual(error.localizedDescription, item.expected)
                XCTAssertFalse(error.localizedDescription.contains(scratchRoot))
                XCTAssertFalse(error.localizedDescription.contains("untrusted"))
            }
            XCTAssertEqual(try fileService.listDirectory(at: scratchRoot), [])
        }

        // Local edits survive byte-for-byte when Update's second fetch fails.
        let editedPath = fixture.storeRoot + "/skills/vendor/SKILL.md"
        try fileService.writeFile(at: editedPath, content: "---\nname: Edited\ndescription: Local\n---\nlocal edit\n")
        let beforeFiles = try ScopedGitHarness.snapshotDirectory(fixture.storeRoot + "/skills/vendor", files: fileService)
        let wrapper = try writeSecondFetchFailingWrapper(name: "apply", stderr: "remote: second fetch failed")
        let git = GitService(fileService: fileService, askpassHelperPath: tempDir + "/askpass", executablePath: wrapper)
        let service = makeInstallService(git: git, storeRoot: fixture.storeRoot, scratchRoot: scratchRoot)
        let update = try PinnedSkillUpdate(skill: fixture.skill)
        XCTAssertThrowsError(try NativeTestWork.run(container: container) { jobContext in
            try service.applyUpdate(update, allowLocalOverwrite: true, context: jobContext)
        })
        let afterFiles = try ScopedGitHarness.snapshotDirectory(fixture.storeRoot + "/skills/vendor", files: fileService)
        XCTAssertEqual(Set(afterFiles.keys), Set(beforeFiles.keys))
        for (path, entry) in beforeFiles {
            XCTAssertEqual(afterFiles[path]?.0, entry.0, "Second fetch failure must preserve local edits for \(path)")
        }
        XCTAssertEqual(try fileService.listDirectory(at: scratchRoot), [])
    }

    func testLocalGitReadersDisableLazyFetch() throws {
        let repository = tempDir + "/nolazy-remote"
        _ = try ScopedGitHarness.rawGit(["init", "--initial-branch=main", repository])
        _ = try ScopedGitHarness.rawGit(["-C", repository, "config", "uploadpack.allowFilter", "true"])
        try fileService.writeFile(at: repository + "/skills/vendor/SKILL.md", content: "v1\n")
        _ = try commit(repository, message: "v1")

        let clone = tempDir + "/nolazy-local"
        _ = try ScopedGitHarness.rawGit(["clone", "--quiet", "--filter=blob:none", "--no-checkout",
                                         "file://" + repository, clone])
        let envTrace = tempDir + "/nolazy-env"
        let wrapper = tempDir + "/nolazy-git"
        try fileService.writeExecutableFile(at: wrapper, content: """
        #!/bin/sh
        printf '%s\\t%s\\n' "${GIT_NO_LAZY_FETCH:-unset}" "$*" >> '\(envTrace)'
        exec /usr/bin/git "$@"
        """)
        let git = GitService(fileService: fileService, askpassHelperPath: tempDir + "/askpass", executablePath: wrapper)
        try NativeTestWork.run {
            _ = try git.commitSHA(at: clone)
            _ = try git.treeHash(at: clone, path: "skills/vendor")
            _ = try git.commitDate(at: clone)
        }
        let lines = try fileService.readFile(at: envTrace).split(whereSeparator: \.isNewline)
        XCTAssertEqual(lines.count, 3)
        for line in lines {
            XCTAssertTrue(line.hasPrefix("1\t"), "Reader must pass GIT_NO_LAZY_FETCH=1: \(line)")
        }
    }

    private func writeSecondFetchFailingWrapper(name: String, stderr: String) throws -> String {
        let dir = tempDir + "/fail-second-" + name
        try fileService.createDirectory(at: dir)
        let path = dir + "/git"
        try fileService.writeExecutableFile(at: path, content: """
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
        if [ "$cmd" = "fetch" ]; then
          if ! mkdir '\(dir)/first-fetch' 2>/dev/null; then
            printf '%s\\n' '\(stderr)' >&2
            exit 128
          fi
        fi
        exec /usr/bin/git "$@"
        """)
        return path
    }
}
