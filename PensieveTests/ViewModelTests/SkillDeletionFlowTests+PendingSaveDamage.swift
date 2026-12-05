import SwiftData
import XCTest
@testable import Pensieve

extension SkillDeletionFlowTests {
    func testDeleteRefusedForAQueuedSaveSaysRepairWhileTheLibraryIsDamaged() async throws {
        let f = try fixture(); try seedAllState(f)
        let renamed = try insertStoredSkill(f, name: "Renamed", slug: "renamed")
        let saved = try insertStoredSkill(f, name: "Saved", slug: "saved")
        let alphaLink = linkSkill(f, f.skill)
        let renamedLink = linkSkill(f, renamed)
        let savedLink = linkSkill(f, saved)
        let before = try f.manifest.snapshot(from: f.context)
        let alphaOverlay = try XCTUnwrap(before.skills.first { $0.slug == f.skill.directoryName })
        let saves = try XCTUnwrap(f.library.manifestSaves)
        f.manifest.damagedRead = true
        let held = try XCTUnwrap(SyncLock.tryAcquire(at: saves.lockPath))
        defer { held.release() }
        saves.submit(.createSkill(alphaOverlay), context: f.context) { _ in }
        saves.submit(.renameSkill("before-rename", renamed.directoryName, details: nil), context: f.context) { _ in }
        held.release()
        await saves.waitUntilIdle()
        XCTAssertTrue(saves.libraryDamaged)
        XCTAssertTrue(saves.pausedForRepair)
        let queuedIDs = saves.items.map(\.id)
        XCTAssertEqual(queuedIDs.count, 2)

        try assertDamagedPendingSaveRefusal(f, skill: f.skill, link: alphaLink, before: before, queuedIDs: queuedIDs)
        f.library.deletionNotice = nil
        try assertDamagedPendingSaveRefusal(f, skill: renamed, link: renamedLink, before: before, queuedIDs: queuedIDs)

        XCTAssertTrue(SkillDeletionFlow.delete(skill: saved, library: f.library, platformVM: f.platform,
            projects: [f.project], context: f.context))
        await saves.waitUntilIdle()
        XCTAssertNil(f.library.deletionNotice)
        XCTAssertEqual(f.store.deleteCalls, ["saved"])
        XCTAssertFalse(f.links.linkedPaths.contains(savedLink))
        XCTAssertTrue(f.links.linkedPaths.contains(alphaLink))
        XCTAssertTrue(f.links.linkedPaths.contains(renamedLink))
        XCTAssertEqual(Set(try f.context.fetch(FetchDescriptor<Skill>()).map(\.directoryName)), ["alpha", "renamed"])
        XCTAssertTrue(saves.libraryDamaged)
        XCTAssertTrue(saves.deletionWaitsForRepair("saved"))
    }

    private func insertStoredSkill(_ f: Fixture, name: String, slug: String) throws -> Skill {
        let skill = Skill(name: name, directoryName: slug)
        f.context.insert(skill)
        try f.context.save()
        f.store.bodies[slug] = "body"
        f.store.entries.insert(slug)
        return skill
    }

    private func linkSkill(_ f: Fixture, _ skill: Skill) -> String {
        let path = f.links.path(skill, .claudeCode, nil)
        f.links.linkedPaths.insert(path)
        return path
    }

    private func assertDamagedPendingSaveRefusal(
        _ f: Fixture, skill: Skill, link: String, before: ManifestSnapshot, queuedIDs: [UUID],
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let expected = "Pensieve is still saving this skill. \(ManifestSaveModel.waitingForRepairMessage) "
            + "Delete the skill again after the repair."
        XCTAssertFalse(SkillDeletionFlow.delete(skill: skill, library: f.library, platformVM: f.platform,
            projects: [f.project], context: f.context), file: file, line: line)
        let message = try XCTUnwrap(f.library.deletionNotice?.message, file: file, line: line)
        XCTAssertEqual(message, expected, file: file, line: line)
        XCTAssertTrue(message.contains(ManifestSaveModel.waitingForRepairMessage), file: file, line: line)
        XCTAssertFalse(message.contains("in a moment"), file: file, line: line)
        XCTAssertTrue(f.links.unlinkCalls.isEmpty, file: file, line: line)
        XCTAssertTrue(f.links.linkedPaths.contains(link), file: file, line: line)
        XCTAssertTrue(f.store.deleteCalls.isEmpty, file: file, line: line)
        XCTAssertEqual(try f.manifest.snapshot(from: f.context), before, file: file, line: line)
        XCTAssertEqual(f.library.manifestSaves?.items.map(\.id), queuedIDs, file: file, line: line)
        XCTAssertEqual(f.counter.value, 0, file: file, line: line)
    }
}
