import XCTest
@testable import Pensieve

extension UpdatesViewModelTests {
    func testEveryPreviewFailureHidesScratchPaths() throws {
        let fixture = try prepareRealPinnedUpdate()
        let scratch = tempDir + "/preview-scratch"
        let steps = ["scratch", "session", "clone", "head", "skills", "vendor", "tree", "admission",
                     "comparison", "comparison-raw", "unusable-clone", "unusable-head", "unusable-tree"]
        for step in steps {
            let spy = ImportBoundedReadSpy()
            func failure(_ path: String) -> NSError {
                NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [
                    NSFilePathErrorKey: path, NSLocalizedDescriptionKey: "Denied at " + path
                ])
            }
            spy.creationFailure = { path in
                if (step == "scratch" && path == scratch) || (step == "session" && path != scratch) {
                    throw failure(path)
                }
            }
            spy.entryFailure = { path in
                if ["skills", "vendor"].contains(step), path.hasPrefix(scratch + "/"), path.hasSuffix("/" + step) {
                    throw failure(path)
                }
            }
            spy.prefixFailure = { if step == "admission" { throw failure($0) } }
            spy.comparisonFailure = { _, upstream in
                if step == "comparison" { throw failure(upstream + "/nested/file") }
                if step == "comparison-raw" {
                    throw GitError.commandFailed(args: [upstream], exitCode: 1,
                                                 stderr: "remote: untrusted comparison " + upstream)
                }
            }
            let git = PreviewFailingGit(step: step)
            let service = SkillInstallService(gitService: git, credentialStore: InMemoryCredentialStore(),
                fileService: spy, scratchRoot: scratch, storeRoot: fixture.storeRoot, lockPath: tempDir + "/sync.lock",
                remoteValidator: { ValidatedInstallRemote(repo: $0, cloneRemote: $0) })
            XCTAssertThrowsError(try nativePreview(service, skill: fixture.skill)) { error in
                assertPreviewFailure(error, step: step, scratch: scratch)
            }
        }
        try assertReusedCheckoutFailures(fixture: fixture, scratch: scratch)
    }

    private func assertReusedCheckoutFailures(fixture: RealFixture, scratch: String) throws {
        let update = try PinnedSkillUpdate(skill: fixture.skill)
        for step in ["head", "skills", "vendor"] {
            let spy = ImportBoundedReadSpy()
            spy.entryFailure = { path in
                if path.hasSuffix("/" + step) {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES),
                        userInfo: [NSFilePathErrorKey: path])
                }
            }
            let service = SkillInstallService(gitService: PreviewFailingGit(step: step),
                credentialStore: InMemoryCredentialStore(), fileService: spy, scratchRoot: scratch,
                storeRoot: fixture.storeRoot, lockPath: tempDir + "/sync.lock")
            XCTAssertThrowsError(try NativeTestWork.run {
                try service.previewUpdate(update, checkout: fixture.repository)
            }) { error in
                if step == "head" {
                    XCTAssertEqual(error.localizedDescription, "Couldn't verify the pinned commit.")
                } else {
                    XCTAssertTrue(error.localizedDescription.contains("upstream path .:"), error.localizedDescription)
                }
                XCTAssertFalse(error.localizedDescription.contains(self.tempDir))
            }
        }
    }

    private func assertPreviewFailure(_ error: Error, step: String, scratch: String) {
        XCTAssertFalse(error.localizedDescription.contains(scratch),
                       "\(step): no preview error may reveal its scratch root")
        XCTAssertFalse(error.localizedDescription.contains(tempDir),
                       "\(step): messages must name skill-relative paths")
        XCTAssertFalse(error.localizedDescription.contains("remote:"), "Upstream-controlled stderr must never appear")
        XCTAssertFalse(error.localizedDescription.contains("untrusted"), "Upstream-controlled error text must never appear")
        if step == "vendor" { XCTAssertTrue(error.localizedDescription.contains(".")) }
        if step == "admission" { XCTAssertTrue(error.localizedDescription.contains("SKILL.md")) }
        if step == "comparison" { XCTAssertTrue(error.localizedDescription.contains("nested/file")) }
        if step == "comparison-raw" {
            XCTAssertEqual(error.localizedDescription, "Couldn't compare the skill's files.",
                           "An unclassified comparison error must name only its operation")
        }
        if step.hasPrefix("unusable-") {
            XCTAssertEqual(error.localizedDescription,
                           "Git isn't working on this Mac. Install the Command Line Tools "
                            + "by running xcode-select --install in Terminal.",
                           "Unusable git must show the same recovery message as install")
        }
        if ["clone", "head", "tree"].contains(step) {
            let expected = step == "clone" ? "Couldn't fetch the upstream repository."
                : step == "head" ? "Couldn't verify the pinned commit." : "Couldn't check the upstream tree hash."
            XCTAssertEqual(error.localizedDescription, expected, "Preview git failures must name only the operation")
        }
    }

}

/// Uses real clones; only the selected failing Git boundary throws a path-bearing production error.
private struct PreviewFailingGit: SkillInstallGitServing {
    let step: String
    let git = TestPaths.git
    func remoteHead(remote: String, ref: String, credential: GitCredential?) throws -> String? {
        try git.remoteHead(remote: remote, ref: ref, credential: credential)
    }
    func pinnedCommitIsReachable(_ commit: String, from tip: String, remote: String,
                                 into path: String, credential: GitCredential?) throws -> Bool? {
        try git.pinnedCommitIsReachable(commit, from: tip, remote: remote, into: path, credential: credential)
    }
    func downloadPinnedCommit(remote: String, commit: String, path: String, into destination: String,
                              credential: GitCredential?) throws {
        if step == "unusable-clone" { throw GitError.unusable(.developerToolsMissing) }
        if step == "clone" {
            throw GitError.repositoryUnreadable(path: destination, detail: "remote: untrusted fetch text " + destination)
        }
        try git.downloadPinnedCommit(remote: remote, commit: commit, path: path,
                                     into: destination, credential: credential)
    }
    func cloneShallow(remote: String, branch: String?, into path: String, credential: GitCredential?) throws {
        try git.cloneShallow(remote: remote, branch: branch, into: path, credential: credential)
    }
    func commitSHA(at path: String) throws -> String {
        if step == "unusable-head" { throw GitError.unusable(.developerToolsMissing) }
        if step == "head" { throw GitError.repositoryUnreadable(path: path, detail: "remote: untrusted HEAD text " + path) }
        return try git.commitSHA(at: path)
    }
    func currentBranch(at path: String) throws -> String { try git.currentBranch(at: path) }
    func treeHash(at repositoryPath: String, path: String) throws -> String {
        if step == "unusable-tree" { throw GitError.unusable(.developerToolsMissing) }
        if step == "tree" {
            throw GitError.commandFailed(args: ["-C", repositoryPath, "rev-parse", "HEAD:" + path],
                                         exitCode: 1, stderr: "remote: untrusted tree text " + repositoryPath)
        }
        return try git.treeHash(at: repositoryPath, path: path)
    }
}
