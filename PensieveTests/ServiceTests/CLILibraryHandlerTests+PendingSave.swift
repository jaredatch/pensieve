import Foundation
import SwiftData
import XCTest
@testable import Pensieve

extension CLILibraryHandlerTests {
    func testBuiltDeleteRefusedWhileASkillSavesSaysRetry() async throws {
        let h = try CLILibraryFixture()
        var heldLock: SyncLock?
        addTeardownBlock { @MainActor in
            heldLock?.release()
            await h.runtime.library.manifestSaves?.waitUntilIdle()
            h.stop()
        }
        try await h.start()
        _ = try await h.run(["install", h.sourceURL, "--yes"])
        _ = try await h.run(["deploy", "foo", "-a", "claude", "-g"])

        let foo = try h.skill("foo")
        let created = try XCTUnwrap(h.runtime.library.createSkill(
            name: "Fresh", description: "Fresh skill", body: "Fresh body.", tags: [], context: h.context))
        let createdSlug = created.directoryName
        let projects = try h.context.fetch(FetchDescriptor<Project>())
        XCTAssertTrue(SkillRenameFlow.rename(
            skill: foo, to: "Bar", library: h.runtime.library,
            platformVM: h.runtime.platformVM, projects: projects, context: h.context))
        let lock = try XCTUnwrap(SyncLock.tryAcquire(at: h.paths.syncLockPath))
        heldLock = lock
        defer { lock.release() }
        XCTAssertEqual(h.runtime.library.manifestSaves?.pendingCount, 2)

        let firstRefused = try await h.run(["skill", "delete", createdSlug, "--yes"], exit: 1)
        assertPendingSaveDeleteRefusal(firstRefused, slug: createdSlug, remainingDeployments: [])
        guard firstRefused.error?.code == "deletion_refused" else { return }
        XCTAssertTrue(h.files.directoryExists(at: h.paths.skillsDir + "/" + createdSlug))
        XCTAssertNil(SyncLock.tryAcquire(at: h.paths.syncLockPath), "Reply arrived while sync.lock was still held")
        XCTAssertEqual(h.runtime.library.manifestSaves?.pendingCount, 2)

        let link = h.root + "/home/.claude/skills/bar"
        let renameRefused = try await h.run(["skill", "delete", "bar", "--yes"], exit: 1)
        assertPendingSaveDeleteRefusal(renameRefused, slug: "bar", remainingDeployments: [link])
        XCTAssertEqual(renameRefused.data?["plan"]?["deployments"]?.array?.map { $0["path"] }, [.string(link)])
        XCTAssertTrue(h.files.isSymlink(at: link))
        XCTAssertTrue(h.files.directoryExists(at: h.paths.skillsDir + "/bar"))
        XCTAssertEqual(h.runtime.library.manifestSaves?.pendingCount, 2)
        XCTAssertNil(h.runtime.library.deletionNotice)

        lock.release()
        await h.runtime.library.manifestSaves?.waitUntilIdle()
        XCTAssertEqual(h.runtime.library.manifestSaves?.pendingCount, 0)

        let firstDeleted = try await h.run(["skill", "delete", createdSlug, "--yes"])
        XCTAssertEqual(firstDeleted.changed, true)
        XCTAssertFalse(h.files.directoryExists(at: h.paths.skillsDir + "/" + createdSlug))

        let renamedDeleted = try await h.run(["skill", "delete", "bar", "--yes"])
        XCTAssertEqual(renamedDeleted.changed, true)
        XCTAssertFalse(h.files.directoryExists(at: h.paths.skillsDir + "/bar"))
        XCTAssertFalse(h.files.isSymlink(at: link))

        try await assertUnrelatedDeleteFailureStaysNonRetryable(h)
    }

    private func assertPendingSaveDeleteRefusal(
        _ reply: CLIEnvelope, slug: String, remainingDeployments: [String],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(reply.ok, file: file, line: line)
        XCTAssertEqual(reply.changed, false, file: file, line: line)
        XCTAssertEqual(reply.error?.code, "deletion_refused", file: file, line: line)
        XCTAssertEqual(reply.error?.message,
            "Pensieve is still saving this skill. Try deleting it again in a moment.", file: file, line: line)
        XCTAssertEqual(reply.error?.hint, "Wait a moment, then run this command again.", file: file, line: line)
        XCTAssertEqual(reply.error?.retryable, true, file: file, line: line)
        XCTAssertEqual(reply.data?["plan"]?["slug"], .string(slug), file: file, line: line)
        XCTAssertEqual(reply.data?["skillRetained"], .bool(true), file: file, line: line)
        XCTAssertEqual(reply.data?["remainingDeployments"]?.array,
            remainingDeployments.map(CLIValue.string), file: file, line: line)
    }

    private func assertUnrelatedDeleteFailureStaysNonRetryable(_ h: CLILibraryFixture) async throws {
        _ = try await h.run(["install", h.sourceURL, "--yes"])
        _ = try await h.run(["deploy", "foo", "-a", "claude", "-g"])
        let claudeSkills = h.root + "/home/.claude/skills"
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: claudeSkills)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claudeSkills) }
        let failed = try await h.run(["skill", "delete", "foo", "--yes"], exit: 1)
        XCTAssertEqual(failed.error?.code, "deletion_refused")
        XCTAssertEqual(failed.changed, false)
        XCTAssertEqual(failed.error?.hint, "Inspect the remaining skill and deployments in Pensieve before retrying.")
        XCTAssertEqual(failed.error?.retryable, false)
        XCTAssertTrue(h.files.isSymlink(at: claudeSkills + "/foo"))
        XCTAssertTrue(h.files.directoryExists(at: h.paths.skillsDir + "/foo"))
    }
}
