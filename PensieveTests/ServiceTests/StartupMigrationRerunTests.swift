import SwiftData
import XCTest
@testable import Pensieve

@MainActor
final class StartupMigrationRerunTests: XCTestCase {
    private struct CombinedScenario {
        let fixture: ManifestSaveFixture
        let peerBeta: SkillOverlay
        let localBeta: SkillOverlay
        let remoteIntent: DeployIntentRecord
    }

    func testStartupUpgradeRerunKeepsAnotherMacsSameNamedSkill() async throws {
        let scenario = try await reopenCombinedScenario()
        let h = scenario.fixture
        defer { h.cleanup() }

        let durable = try h.manifest.read(fromRoot: h.root)
        XCTAssertEqual(durable.skills.first { $0.slug == "beta" }, scenario.peerBeta,
                       "Startup's rewrite must keep the other Mac's record for a same-named skill")
        let displayedBeta = try XCTUnwrap(
            try h.manifest.snapshot(from: h.context).skills.first { $0.slug == "beta" }
        )
        XCTAssertEqual(displayedBeta.tags, scenario.localBeta.tags)
        XCTAssertEqual(displayedBeta.scope, scenario.localBeta.scope)
        XCTAssertTrue(ManifestService.sameCreation(displayedBeta, scenario.localBeta))
        XCTAssertTrue(h.saves.hasCollision("beta", context: h.context))
        XCTAssertEqual(try heldSlugs(in: h), ["beta"])
        XCTAssertEqual(durable.skills.first { $0.slug == "alpha" }?.tags, ["alpha-tag"],
                       "Startup's rewrite must still write a retained skill's missing record")
    }

    func testStartupUpgradeRerunKeepsADeletionOwed() async throws {
        let scenario = try await reopenCombinedScenario()
        let h = scenario.fixture
        defer { h.cleanup() }

        let durable = try h.manifest.read(fromRoot: h.root)
        XCTAssertEqual(durable.categories.first { $0.name == "Local" }?.skillSlugs, ["alpha"],
                       "Startup's rewrite must leave an owed category removal on disk")
        XCTAssertEqual(durable.deployIntents, [scenario.remoteIntent],
                       "Startup's rewrite must leave an owed deployment request on disk")
        XCTAssertEqual(durable.categories.first { $0.name == "ZDelete" }?.skillSlugs, ["alpha"],
                       "A category re-added before quitting must stay assigned on disk")
        XCTAssertEqual(durable.skills.first { $0.slug == "alpha" }?.tags, ["alpha-tag"],
                       "Startup's rewrite must write the retained skill's missing record with its tags")

        let displayed = try h.manifest.snapshot(from: h.context)
        XCTAssertEqual(displayed.categories.first { $0.name == "Local" }?.skillSlugs, [])
        XCTAssertEqual(displayed.categories.first { $0.name == "ZDelete" }?.skillSlugs, ["alpha"])
        XCTAssertTrue(displayed.deployIntents.isEmpty)

        XCTAssertEqual(retirementEdits(in: h).count, 1)
        XCTAssertEqual(try retirementSlugs(in: h), ["alpha"])

        // A later ordinary save rereads disk, keeps the deletion owed, and updates the newly written record.
        h.library.updateMetadata(h.alpha, tags: ["alpha-tag", "edited"], scope: .user, context: h.context)
        await h.saves.waitUntilIdle()
        let afterSave = try h.manifest.read(fromRoot: h.root)
        XCTAssertEqual(afterSave.skills.first { $0.slug == "alpha" }?.tags, ["alpha-tag", "edited"])
        XCTAssertEqual(afterSave.categories.first { $0.name == "Local" }?.skillSlugs, ["alpha"])
        XCTAssertEqual(afterSave.deployIntents, [scenario.remoteIntent])
        XCTAssertEqual(retirementEdits(in: h).count, 1)
        XCTAssertEqual(try retirementSlugs(in: h), ["alpha"])
    }

    func testStartupUpgradeRerunFollowsSavedCategoryRenamesAndLocalOnlyRetirements() throws {
        let h = try ManifestSaveFixture()
        defer { h.cleanup() }
        let localID = ProjectIntentHarness.localID
        let remoteID = ProjectIntentHarness.remoteID
        let localIntent = DeployIntentRecord(machineID: localID, skillSlug: "alpha", platformRaw: "codex", projectKey: nil)
        let peerIntent = DeployIntentRecord(machineID: remoteID, skillSlug: "alpha", platformRaw: "claudeCode", projectKey: nil)
        let rowPeerIntent = DeployIntentRecord(machineID: remoteID, skillSlug: "alpha", platformRaw: "codex", projectKey: nil)

        var disk = try h.manifest.snapshot(from: h.context)
        disk.categories = [
            CategoryRecord(name: "SavedName", projectKeys: [], skillSlugs: ["alpha"]),
            CategoryRecord(name: "PendingName", projectKeys: [], skillSlugs: ["alpha"])
        ]
        disk.deployIntents = [localIntent, peerIntent]
        try h.manifest.write(disk, toRoot: h.root)

        h.local.name = "SavedName"
        h.local.skillSlugs = []
        h.doomed.name = "PendingName"
        h.doomed.skillSlugs = []
        h.context.insert(MachineDeployIntent(machineID: remoteID, skillSlug: "alpha", platformRaw: "codex"))
        try h.context.save()

        let state = StoreIngestState.shared(for: h.context.container)
        let renamedID = UUID(), undecidedID = UUID(), localRetireID = UUID()
        state.retainRefused(RefusedManifestProjection(
            fields: [.change(.categorySkill("OldName", "alpha", false))], cachedLocal: nil,
            categoryRenames: [.init(old: "OldName", new: "SavedName", isSaved: true)]), id: renamedID)
        state.retainRefused(RefusedManifestProjection(
            fields: [.change(.categorySkill("Vanished", "alpha", false))], cachedLocal: nil,
            categoryRenames: [.init(old: "Vanished", new: "PendingName", isSaved: false)]), id: undecidedID)
        state.retainRefused(RefusedManifestProjection(
            fields: [.change(.retireLocalSkill("alpha", localID))], cachedLocal: nil), id: localRetireID)
        defer { [renamedID, undecidedID, localRetireID].forEach(state.forgetRefused) }

        let service = StoreMigrationService(fileService: h.files, manifestService: h.manifest, skillStore: h.library.skillStore)
        let result = service.migrateIfNeeded(fromRoot: h.root, context: h.context)
        XCTAssertTrue(result.manifestWritten)
        XCTAssertTrue(result.warnings.isEmpty)

        let written = try h.manifest.read(fromRoot: h.root)
        XCTAssertEqual(written.categories.first { $0.name == "SavedName" }?.skillSlugs, ["alpha"])
        XCTAssertEqual(written.categories.first { $0.name == "PendingName" }?.skillSlugs, [])
        XCTAssertTrue(written.deployIntents.contains(localIntent))
        XCTAssertTrue(written.deployIntents.contains(rowPeerIntent))
        XCTAssertFalse(written.deployIntents.contains(peerIntent))
    }

    func testStartupUpgradeRerunWarnsAndSkipsRewriteWhenReadingDiskFails() throws {
        let h = try ManifestSaveFixture()
        defer { h.cleanup() }
        h.alpha.name = "Alpha Backfilled"
        h.alpha.skillDescription = "Backfilled description"
        try h.files.writeFile(at: h.alpha.canonicalPath(skillsDirectory: h.root + "/skills"), content: "# Body only\n")
        try h.context.save()

        let state = StoreIngestState.shared(for: h.context.container)
        let owedID = UUID()
        state.retainRefused(RefusedManifestProjection(fields: [.change(.retireSkill("alpha"))], cachedLocal: nil), id: owedID)
        defer { state.forgetRefused(owedID) }

        let unreadable = FailingReadManifest(base: h.manifest)
        let before = try h.manifestBytes()
        let service = StoreMigrationService(fileService: h.files, manifestService: unreadable, skillStore: h.library.skillStore)
        let result = service.migrateIfNeeded(fromRoot: h.root, context: h.context)

        XCTAssertFalse(result.manifestWritten)
        XCTAssertTrue(result.warnings.contains { $0.contains("Failed to write the baseline manifest") })
        XCTAssertEqual(unreadable.writeCount, 0)
        XCTAssertEqual(try h.manifestBytes(), before)
        XCTAssertEqual(result.skillsMigrated, 2)
        XCTAssertEqual(h.beta.skillDescription, "description")
        let parsed = SkillParser.parse(try h.files.readFile(at: h.alpha.canonicalPath(skillsDirectory: h.root + "/skills")))
        XCTAssertEqual(parsed.name, "Alpha Backfilled")
        XCTAssertEqual(parsed.description, "Backfilled description")
    }

    private func reopenCombinedScenario() async throws -> CombinedScenario {
        let scenario = try await prepareCombinedScenario()
        let h = scenario.fixture
        let paths = AppRuntimePaths(storeRoot: h.root, appSupportDir: h.root + "/support")
        let reconcile = paths.makeLaunchReconcile()
        try await h.relaunchThroughRuntime(launchReconcile: { context, _ in
            reconcile(context, false)
        })
        return scenario
    }

    private func prepareCombinedScenario() async throws -> CombinedScenario {
        let scenario = try await seedPeerBetaAndAlpha()
        let h = scenario.fixture

        h.recording.failingWrites = 1
        XCTAssertFalse(SkillDeletionFlow.delete(
            skill: h.alpha,
            library: h.library,
            platformVM: h.platform,
            projects: [],
            context: h.context
        ))
        await h.saves.waitUntilIdle()
        XCTAssertEqual(retirementEdits(in: h).count, 1)

        h.categories.setSkill(h.alpha, inCategory: h.doomed, assigned: true, context: h.context)
        await h.saves.waitUntilIdle()

        var beforeReopen = try h.manifest.read(fromRoot: h.root)
        beforeReopen.skills.removeAll { $0.slug == "alpha" }
        try h.manifest.write(beforeReopen, toRoot: h.root)
        XCTAssertFalse(h.files.fileExists(at: h.root + "/manifest/skills/alpha.yaml"))
        XCTAssertEqual(try heldSlugs(in: h), ["beta"])
        XCTAssertEqual(try retirementSlugs(in: h), ["alpha"])

        return scenario
    }

    private func seedPeerBetaAndAlpha() async throws -> CombinedScenario {
        let h = try ManifestSaveFixture(failAlphaDeletion: true, persistent: true)
        h.context.delete(h.beta)
        h.currentBeta = nil
        try h.files.deleteDirectory(at: h.root + "/skills/beta")

        h.alpha.tags = ["alpha-tag"]
        h.local.skillSlugs = ["alpha"]
        h.doomed.skillSlugs = ["alpha"]
        let remoteIntent = DeployIntentRecord(
            machineID: ProjectIntentHarness.remoteID,
            skillSlug: "alpha",
            platformRaw: "codex",
            projectKey: nil
        )
        h.context.insert(MachineDeployIntent(
            machineID: ProjectIntentHarness.remoteID,
            skillSlug: "alpha",
            platformRaw: "codex"
        ))
        try h.context.save()

        let peerBeta = SkillOverlay(
            slug: "beta",
            createdAt: Date(timeIntervalSince1970: 1_600_000_000.321),
            scope: .project,
            tags: ["peer-beta"],
            cursor: nil,
            agents: [],
            origin: .imported(from: "cursor")
        )
        var seeded = try h.manifest.snapshot(from: h.context)
        seeded.skills.append(peerBeta)
        try h.manifest.write(seeded, toRoot: h.root)

        let createdBeta = try XCTUnwrap(h.library.createSkill(
            name: "Beta",
            description: "Local beta",
            body: "local beta body",
            tags: ["local-beta"],
            context: h.context
        ))
        h.currentBeta = createdBeta
        let localBeta = try XCTUnwrap(
            try h.manifest.snapshot(from: h.context).skills.first { $0.slug == "beta" }
        )
        await h.saves.waitUntilIdle()
        XCTAssertTrue(h.saves.hasCollision("beta", context: h.context))
        return CombinedScenario(
            fixture: h,
            peerBeta: peerBeta,
            localBeta: localBeta,
            remoteIntent: remoteIntent
        )
    }

    private func retirementEdits(in h: ManifestSaveFixture) -> [ManifestRefusedEdit] {
        h.saves.refused.filter { $0.retirementRecord() != nil }
    }

    private func recordJSON(in h: ManifestSaveFixture) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: h.files.readData(at: h.recordPath)) as? [String: Any])
    }

    private func heldSlugs(in h: ManifestSaveFixture) throws -> [String] {
        let held = try recordJSON(in: h)["held"] as? [[String: Any]] ?? []
        return held.compactMap { $0["slug"] as? String }.sorted()
    }

    private func retirementSlugs(in h: ManifestSaveFixture) throws -> [String] {
        let retirements = try recordJSON(in: h)["retirements"] as? [[String: Any]] ?? []
        return retirements.compactMap { $0["slug"] as? String }.sorted()
    }
}

private final class FailingReadManifest: ManifestSnapshotting {
    let base: ManifestService
    var writeCount = 0
    init(base: ManifestService) { self.base = base }
    func snapshot(from context: ModelContext) throws -> ManifestSnapshot { try base.snapshot(from: context) }
    func read(fromRoot root: String) throws -> ManifestSnapshot { throw CocoaError(.fileReadNoPermission) }
    func write(_ snapshot: ManifestSnapshot, toRoot root: String) throws {
        writeCount += 1
        try base.write(snapshot, toRoot: root)
    }
    func repair(_ snapshot: ManifestSnapshot, root: String, replacing damage: ManifestDamage) throws -> Bool {
        try base.repair(snapshot, root: root, replacing: damage)
    }
}
