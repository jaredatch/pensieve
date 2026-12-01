import XCTest
@testable import Pensieve

extension ManifestDeployIntentTests {
    func testTraceCatchesAMaintenanceLaunch() throws {
        let tracePath = tempDir + "/control-git.trace"
        let wrapperPath = tempDir + "/control-git-wrapper.sh"
        let tracingGit = try ManifestDeployIntentTestSupport.makeTracingGit(
            wrapperPath: wrapperPath,
            tracePath: tracePath,
            ignoreHostConfig: true
        )
        let repo = tempDir + "/control-repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try NativeTestWork.run {
            try tracingGit.initRepository(at: repo)
        }
        let configPath = repo + "/.git/config"
        try ManifestDeployIntentTestSupport.setGitConfig(
            inConfigFile: configPath,
            key: "maintenance.autoDetach",
            value: "false"
        )
        try ManifestDeployIntentTestSupport.setGitConfig(
            inConfigFile: configPath,
            key: "gc.autoDetach",
            value: "false"
        )
        try fileService.writeFile(at: repo + "/hello.txt", content: "control\n")
        XCTAssertTrue(try NativeTestWork.run {
            try tracingGit.stageAllAndCommit(at: repo, message: "trigger foreground maintenance")
        })

        let launches = try ManifestDeployIntentTestSupport.maintenanceLaunches(inTraceAt: tracePath)
        XCTAssertFalse(
            launches.isEmpty,
            "Expected detector to report a git maintenance/gc launch in control repo trace"
        )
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
        do {
            try tearDownWithError()
        } catch {
            caughtError = error
        }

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
        do {
            try tearDownWithError()
        } catch {
            caughtError = error
        }

        let error = try XCTUnwrap(caughtError, "Expected tearDownWithError to throw when removal is refused")
        for text in [String(describing: error), error.localizedDescription] {
            XCTAssertTrue(text.contains("pid=\(expectedPID)"), text)
            XCTAssertTrue(text.contains("hash-object --stdin"), text)
        }
    }
}
