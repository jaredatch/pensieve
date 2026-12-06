import Foundation
import SwiftData
import XCTest
@testable import Pensieve

extension CLILibraryHandlerTests {
    func testBuiltDeleteDuringASyncSaysSyncRunningAndKeepsTheSkill() async throws {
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
        let link = h.root + "/home/.claude/skills/foo"
        XCTAssertTrue(h.files.isSymlink(at: link))

        let second = try XCTUnwrap(h.runtime.library.createSkill(
            name: "Window Skill", description: "Window skill", body: "Body.", tags: [], context: h.context))
        let secondSlug = second.directoryName
        await h.runtime.library.manifestSaves?.waitUntilIdle()
        XCTAssertEqual(h.runtime.library.manifestSaves?.pendingCount, 0)

        let lock = try XCTUnwrap(SyncLock.tryAcquire(at: h.paths.syncLockPath))
        heldLock = lock
        defer { lock.release() }

        let (preview, token) = try await assertPreviewsWorkDuringSync(h, slug: "foo", link: link)
        let refused = try await runDeleteWhileLocked(h, slug: "foo", lock: lock)
        assertSyncRunningDeleteRefusal(refused, plan: preview.data, link: link)
        XCTAssertTrue(h.files.directoryExists(at: h.paths.skillsDir + "/foo"))
        XCTAssertTrue(h.files.isSymlink(at: link))
        XCTAssertEqual(h.runtime.library.manifestSaves?.pendingCount, 0)
        XCTAssertNil(h.runtime.library.deletionNotice)
        guard refused.error?.code == "sync_running" else { return }

        let projects = try h.context.fetch(FetchDescriptor<Project>())
        XCTAssertTrue(SkillDeletionFlow.delete(
            skill: second, library: h.runtime.library, platformVM: h.runtime.platformVM,
            projects: projects, context: h.context))
        XCTAssertFalse(h.files.directoryExists(at: h.paths.skillsDir + "/" + secondSlug))
        XCTAssertGreaterThan(h.runtime.library.manifestSaves?.pendingCount ?? 0, 0)
        XCTAssertNil(SyncLock.tryAcquire(at: h.paths.syncLockPath), "Window delete must not release the sync lock")

        lock.release()
        await h.runtime.library.manifestSaves?.waitUntilIdle()
        XCTAssertEqual(h.runtime.library.manifestSaves?.pendingCount, 0)

        let deleted = try await h.run(["skill", "delete", "foo", "--yes", "--confirm-plan", token])
        XCTAssertTrue(deleted.ok)
        XCTAssertEqual(deleted.changed, true)
        XCTAssertFalse(h.files.directoryExists(at: h.paths.skillsDir + "/foo"))
        XCTAssertFalse(h.files.isSymlink(at: link))
        XCTAssertEqual(try h.context.fetchCount(FetchDescriptor<Skill>()), 0)
        XCTAssertEqual(h.runtime.library.manifestSaves?.pendingCount, 0)
    }

    func testBuiltDeleteWithAnUnopenableSyncLockChangesNothing() async throws {
        let h = try CLILibraryFixture()
        addTeardownBlock { @MainActor in
            if h.files.directoryExists(at: h.paths.syncLockPath) {
                try? h.files.deleteDirectory(at: h.paths.syncLockPath)
            }
            await h.runtime.library.manifestSaves?.waitUntilIdle()
            h.stop()
        }
        try await h.start()
        _ = try await h.run(["install", h.sourceURL, "--yes"])
        _ = try await h.run(["deploy", "foo", "-a", "claude", "-g"])
        let link = h.root + "/home/.claude/skills/foo"
        XCTAssertTrue(h.files.isSymlink(at: link))
        await h.runtime.library.manifestSaves?.waitUntilIdle()

        let preview = try await h.run(["skill", "delete", "foo", "--dry-run"])
        if h.files.fileExists(at: h.paths.syncLockPath) {
            try h.files.deleteFile(at: h.paths.syncLockPath)
        }
        try h.files.createDirectory(at: h.paths.syncLockPath)

        let refused = try await h.run(["skill", "delete", "foo", "--yes"], exit: 1)
        assertBrokenLockDeleteRefusal(refused, plan: preview.data, link: link)
        XCTAssertTrue(h.files.directoryExists(at: h.paths.skillsDir + "/foo"))
        XCTAssertTrue(h.files.isSymlink(at: link))
        XCTAssertEqual(h.runtime.library.manifestSaves?.pendingCount, 0)
        XCTAssertNil(h.runtime.library.deletionNotice)
        guard refused.error?.code == "deletion_refused" else { return }

        try h.files.deleteDirectory(at: h.paths.syncLockPath)
        let deleted = try await h.run(["skill", "delete", "foo", "--yes"])
        XCTAssertTrue(deleted.ok)
        XCTAssertEqual(deleted.changed, true)
        XCTAssertFalse(h.files.directoryExists(at: h.paths.skillsDir + "/foo"))
        XCTAssertFalse(h.files.isSymlink(at: link))
        XCTAssertEqual(try h.context.fetchCount(FetchDescriptor<Skill>()), 0)
        XCTAssertEqual(h.runtime.library.manifestSaves?.pendingCount, 0)
    }

    private func assertPreviewsWorkDuringSync(
        _ h: CLILibraryFixture, slug: String, link: String
    ) async throws -> (preview: CLIEnvelope, token: String) {
        let preview = try await h.run(["skill", "delete", slug, "--dry-run"])
        XCTAssertTrue(preview.ok)
        let token = try XCTUnwrap(preview.confirmationToken)
        XCTAssertEqual(preview.data?["slug"], .string(slug))
        XCTAssertEqual(preview.data?["deployments"]?.array?.map { $0["path"] }, [.string(link)])

        let confirm = try await h.run(["skill", "delete", slug], exit: 5)
        XCTAssertFalse(confirm.ok)
        XCTAssertEqual(confirm.error?.code, "confirmation_required")
        XCTAssertEqual(confirm.confirmationToken, token)
        XCTAssertEqual(confirm.data, preview.data)
        return (preview, token)
    }

    private func runDeleteWhileLocked(
        _ h: CLILibraryFixture, slug: String, lock: SyncLock
    ) async throws -> CLIEnvelope {
        var releasedByWatchdog = false
        let watchdog = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            releasedByWatchdog = true
            lock.release()
        }
        let reply = try await h.run(["skill", "delete", slug, "--yes"], exit: 1)
        watchdog.cancel()
        XCTAssertFalse(releasedByWatchdog, "Reply must arrive while sync.lock is still held")
        XCTAssertNil(SyncLock.tryAcquire(at: h.paths.syncLockPath), "Reply arrived while sync.lock was still held")
        return reply
    }

    private func assertSyncRunningDeleteRefusal(
        _ reply: CLIEnvelope, plan: CLIValue?, link: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(reply.ok, file: file, line: line)
        XCTAssertEqual(reply.changed, false, file: file, line: line)
        XCTAssertEqual(reply.error?.code, "sync_running", file: file, line: line)
        XCTAssertEqual(reply.error?.message, "Sync is running. Try again when it finishes.", file: file, line: line)
        XCTAssertEqual(reply.error?.hint, "Wait for sync to finish, then retry.", file: file, line: line)
        XCTAssertEqual(reply.error?.retryable, true, file: file, line: line)
        XCTAssertEqual(reply.data?["plan"], plan, file: file, line: line)
        XCTAssertEqual(reply.data?["skillRetained"], .bool(true), file: file, line: line)
        XCTAssertEqual(reply.data?["remainingDeployments"]?.array, [.string(link)], file: file, line: line)
    }

    private func assertBrokenLockDeleteRefusal(
        _ reply: CLIEnvelope, plan: CLIValue?, link: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(reply.ok, file: file, line: line)
        XCTAssertEqual(reply.changed, false, file: file, line: line)
        XCTAssertEqual(reply.error?.code, "deletion_refused", file: file, line: line)
        XCTAssertEqual(reply.error?.retryable, false, file: file, line: line)
        let message = reply.error?.message ?? ""
        XCTAssertTrue(message.hasPrefix("Couldn't open the sync lock: "), message, file: file, line: line)
        XCTAssertFalse(message.contains("Sync is running"), message, file: file, line: line)
        XCTAssertEqual(reply.data?["plan"], plan, file: file, line: line)
        XCTAssertEqual(reply.data?["skillRetained"], .bool(true), file: file, line: line)
        XCTAssertEqual(reply.data?["remainingDeployments"]?.array, [.string(link)], file: file, line: line)
    }
}
