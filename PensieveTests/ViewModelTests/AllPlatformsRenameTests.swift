import SwiftData
import XCTest
@testable import Pensieve

@MainActor
final class AllPlatformsRenameTests: XCTestCase {
    func testTurningTheRuleOffAfterARenameRemovesWhatItAdded() async throws {
        try await assertRenamedSkillRemovesRuleOnlyPlatformsWhenRuleGoesOff()
        try await assertUndoneRenameRemovesRuleOnlyPlatformsWhenRuleGoesOff()
    }

    private func assertRenamedSkillRemovesRuleOnlyPlatformsWhenRuleGoesOff() async throws {
        let f = try makeRenameFixture()
        defer { f.cleanup() }
        let reconciler = IntentReconciler(
            platformVM: f.platform,
            machineIdentity: MachineIdentity(fileService: f.files, appSupportDir: f.supportDir)
        )
        f.context.insert(MachineDeployIntent(
            machineID: f.localID, skillSlug: f.skill.directoryName, platformRaw: PlatformTarget.claudeCode.rawValue
        ))
        f.context.insert(MachineDeployIntent(
            machineID: f.localID, skillSlug: f.skill.directoryName, platformRaw: "all-platforms"
        ))
        try f.context.save()

        let initial = reconciler.reconcile(context: f.context)
        XCTAssertFalse(initial.hasFailures)
        for platform in f.installed {
            XCTAssertTrue(f.platform.isDeployed(skill: f.skill, platform: platform, target: .userWide))
        }

        XCTAssertTrue(
            SkillRenameFlow.rename(
                skill: f.skill, to: "Beta", library: f.library, platformVM: f.platform,
                projects: [], context: f.context
            ),
            f.library.error ?? ""
        )
        XCTAssertEqual(f.skill.directoryName, "beta")
        for platform in f.installed {
            XCTAssertTrue(
                f.platform.isDeployed(skill: f.skill, platform: platform, target: .userWide),
                "Renamed skill should remain deployed on \(platform.rawValue)"
            )
        }

        try deleteRuleRow(machineID: f.localID, skillSlug: "beta", context: f.context)
        let turnedOff = reconciler.reconcile(context: f.context)
        XCTAssertFalse(turnedOff.hasFailures)
        XCTAssertTrue(f.platform.isDeployed(skill: f.skill, platform: .claudeCode, target: .userWide))
        XCTAssertFalse(f.platform.isDeployed(skill: f.skill, platform: .codex, target: .userWide))
        XCTAssertFalse(f.platform.isDeployed(skill: f.skill, platform: .cursor, target: .userWide))
        await f.library.manifestSaves?.waitUntilIdle()
    }

    private func assertUndoneRenameRemovesRuleOnlyPlatformsWhenRuleGoesOff() async throws {
        let h = try SkillRenameTakeoverFixture(record: false, leftovers: false)
        defer { h.cleanup() }
        let installed: [PlatformTarget] = [.claudeCode, .cursor]
        let reconciler = IntentReconciler(
            platformVM: h.platform,
            machineIdentity: MachineIdentity(
                fileService: h.files, appSupportDir: h.platform.deployStateStore.appSupportDir
            )
        )
        h.context.insert(MachineDeployIntent(
            machineID: h.local, skillSlug: h.skill.directoryName, platformRaw: PlatformTarget.claudeCode.rawValue
        ))
        h.context.insert(MachineDeployIntent(
            machineID: h.local, skillSlug: h.skill.directoryName, platformRaw: "all-platforms"
        ))
        try h.context.save()
        try h.manifest.write(try h.manifest.snapshot(from: h.context), toRoot: h.root)

        let initial = reconciler.reconcile(context: h.context)
        XCTAssertFalse(initial.hasFailures)
        for platform in installed {
            XCTAssertTrue(h.platform.isDeployed(skill: h.skill, platform: platform, target: .userWide))
        }

        XCTAssertTrue(h.rename())
        let held = try XCTUnwrap(SyncLock.tryAcquire(at: h.lockPath))
        defer { held.release() }
        try h.arrivePeer()
        held.release()
        await h.saves.waitUntilIdle()

        XCTAssertEqual(h.skill.directoryName, "alpha")
        for platform in installed {
            XCTAssertTrue(
                h.platform.isDeployed(skill: h.skill, platform: platform, target: .userWide),
                "Undone rename should keep skill deployed on \(platform.rawValue)"
            )
        }

        try deleteRuleRow(machineID: h.local, skillSlug: "alpha", context: h.context)
        let turnedOff = reconciler.reconcile(context: h.context)
        XCTAssertFalse(turnedOff.hasFailures)
        XCTAssertTrue(h.platform.isDeployed(skill: h.skill, platform: .claudeCode, target: .userWide))
        XCTAssertFalse(h.platform.isDeployed(skill: h.skill, platform: .cursor, target: .userWide))
    }

    private func deleteRuleRow(machineID: String, skillSlug: String, context: ModelContext) throws {
        let rows = try context.fetch(FetchDescriptor<MachineDeployIntent>())
        for row in rows where row.machineID == machineID
            && row.skillSlug == skillSlug && row.projectKey == nil && row.platformRaw == "all-platforms" {
            context.delete(row)
        }
        try context.save()
    }
}

@MainActor
private extension AllPlatformsRenameTests {
    struct RenameFixture {
        let directory: TestStoreDirectory
        let files: FileService
        let context: ModelContext
        let skill: Skill
        let library: SkillLibraryViewModel
        let platform: PlatformViewModel
        let localID: String
        let supportDir: String
        let installed: [PlatformTarget]

        func cleanup() {
            library.stopWatching()
            try? files.deleteDirectory(at: directory.root)
        }
    }

    func makeRenameFixture() throws -> RenameFixture {
        let directory = TestStoreDirectory(named: "all-platforms-rename")
        let files = FileService()
        let root = directory.storeRoot
        let support = directory.root + "/support"
        let skillsDir = root + "/skills"
        try files.createDirectory(at: root)
        try files.createDirectory(at: support)
        let context = ModelContext(try AppRuntime.makeContainer(
            configuration: ModelConfiguration(isStoredInMemoryOnly: true)
        ))
        let store = SkillStore(fileService: files, baseDir: skillsDir, storeRoot: root)
        _ = try store.createSkill(name: "alpha", description: "Alpha job", body: "Alpha body.")
        let skill = Skill(name: "alpha", skillDescription: "Alpha job", directoryName: "alpha")
        context.insert(skill)
        try context.save()
        let localID = try MachineIdentity(fileService: files, appSupportDir: support).identifier()
        let manifest = ManifestService(fileService: files)
        try manifest.write(try manifest.snapshot(from: context), toRoot: root)
        let saves = ManifestSaveModel(
            manifest: manifest, root: root, lockPath: support + "/sync.lock", files: files
        )
        let library = SkillLibraryViewModel(
            skillStore: store, fileService: files, fileWatchService: RecordingWatcher(),
            manifestRoot: root, notifier: SyncStateNotifier.suppressed, manifestSaves: saves
        )
        let installed: [PlatformTarget] = [.claudeCode, .codex, .cursor]
        let paths = DeployPaths(
            skillsDirectory: skillsDir,
            userSkillsDirectories: [
                .claudeCode: directory.root + "/claude",
                .codex: directory.root + "/codex"
            ],
            cursorUserRulesDirectory: directory.root + "/cursor"
        )
        let platform = PlatformViewModel(
            fileService: files,
            linkService: LinkService(fileService: files, paths: paths),
            cursorCompiler: CursorCompiler(
                fileService: files, skillStore: store, userRulesDirectory: paths.cursorUserRulesDirectory
            ),
            agentDetection: DeletionTestDetection(installed: installed),
            deployStateStore: DeployStateStore(fileService: files, appSupportDir: support),
            skillsDirectory: skillsDir
        )
        return RenameFixture(
            directory: directory, files: files, context: context, skill: skill,
            library: library, platform: platform, localID: localID,
            supportDir: support, installed: installed
        )
    }
}
