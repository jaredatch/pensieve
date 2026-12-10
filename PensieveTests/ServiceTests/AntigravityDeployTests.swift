import Foundation
import SwiftData
import XCTest
@testable import Pensieve

@MainActor
final class AntigravityDeployTests: XCTestCase {
    private var fileService: FileService!
    private var tempDir: String!

    override func setUpWithError() throws {
        fileService = FileService()
        tempDir = TestTemporaryDirectory.path + "PensieveAntigravityDeployTests-\(UUID().uuidString)"
        try fileService.createDirectory(at: tempDir)
    }

    override func tearDownWithError() throws {
        if let tempDir, fileService.directoryExists(at: tempDir) {
            try fileService.deleteDirectory(at: tempDir)
        }
    }

    func testWholeMacDeployLinksIntoTheStoreAndRemoves() {
        let skill = Skill(name: "Antigravity Lifecycle", directoryName: "antigravity-lifecycle")
        let tempHome = tempDir + "/home"
        let skillsDir = tempDir + "/pensieve/skills"
        let physicalTarget = skillsDir + "/" + skill.directoryName
        let antigravityRoot = PathConstants.agentSkillsDirectory(.antigravity, home: tempHome)
        let physicalLink = antigravityRoot + "/" + skill.directoryName

        do {
            try fileService.writeFile(at: physicalTarget + "/SKILL.md", content: "# Antigravity Skill\n")
        } catch {
            XCTFail("Failed to seed store skill: \(error)")
            return
        }

        let paths = DeployPaths(
            skillsDirectory: skillsDir,
            userSkillsDirectories: [.antigravity: antigravityRoot],
            cursorUserRulesDirectory: tempHome + "/.cursor/rules"
        )
        let service = LinkService(fileService: fileService, paths: paths)

        do {
            try service.link(skill: skill, platform: .antigravity, projectPath: nil)
        } catch {
            XCTFail("Whole-Mac deploy to Antigravity should succeed: \(error)")
            return
        }

        XCTAssertTrue(fileService.isSymlink(at: physicalLink))
        XCTAssertEqual(try? fileService.symlinkTarget(at: physicalLink), physicalTarget)
        XCTAssertTrue(service.isLinked(skill: skill, platform: .antigravity, projectPath: nil))

        do {
            try service.unlink(skill: skill, platform: .antigravity, projectPath: nil)
        } catch {
            XCTFail("Whole-Mac removal from Antigravity should succeed: \(error)")
            return
        }

        XCTAssertFalse(fileService.isSymlink(at: physicalLink))
        XCTAssertFalse(fileService.fileExists(at: physicalLink))
        XCTAssertFalse(service.isLinked(skill: skill, platform: .antigravity, projectPath: nil))
    }

    func testANameAlreadyTakenIsLeftAloneReportedAndRetried() {
        for occupant in AntigravityOccupiedFixture.Occupant.allCases {
            guard let fixture = AntigravityOccupiedFixture.make(
                root: tempDir + "/occupied-" + occupant.rawValue,
                occupant: occupant,
                fileService: fileService
            ) else {
                continue
            }
            verifyOccupiedLifecycle(fixture)
        }
    }

    func testProjectDeployIsRefusedAndTheWholeMacLinkSurvives() async {
        let fixture: CLIDeployFixture
        do {
            fixture = try CLIDeployFixture(installed: [.antigravity])
        } catch {
            XCTFail("Failed to build CLIDeployFixture: \(error)")
            return
        }

        let globalDeploy = await fixture.handler.handle(
            fixture.request(agents: ["antigravity"]),
            context: fixture.context
        )
        XCTAssertTrue(globalDeploy.envelope.ok, "Whole-Mac deploy should succeed")
        XCTAssertTrue(fixture.platform.isDeployed(skill: fixture.skill, platform: .antigravity, target: .userWide))

        let wholeMacLink = fixture.platform.linkService.linkPath(
            skill: fixture.skill, platform: .antigravity, projectPath: nil
        )
        let storeSkillDir = fixture.root + "/skills/" + fixture.skill.directoryName
        let originalBytes = try? fixture.directory.files.readData(at: storeSkillDir + "/SKILL.md")
        XCTAssertNotNil(originalBytes)

        await assertProjectDeployAndRemovalRefused(fixture)

        XCTAssertTrue(fixture.directory.files.isSymlink(at: wholeMacLink))
        XCTAssertEqual(try? fixture.directory.files.symlinkTarget(at: wholeMacLink), storeSkillDir)
        XCTAssertTrue(fixture.platform.isDeployed(skill: fixture.skill, platform: .antigravity, target: .userWide))
        XCTAssertEqual(try? fixture.directory.files.readData(at: storeSkillDir + "/SKILL.md"), originalBytes)

        XCTAssertFalse(PlatformTarget.antigravity.supportsProjectScope)
        XCTAssertNil(DeployPaths.projectArtifactPath(
            directoryName: fixture.skill.directoryName, platform: .antigravity, projectPath: fixture.project.path
        ))
        XCTAssertFalse(fixture.platform.deployablePlatforms(forProject: true).contains(.antigravity))
        XCTAssertTrue(fixture.platform.deployablePlatforms(forProject: false).contains(.antigravity))
    }

    private func verifyOccupiedLifecycle(_ fixture: AntigravityOccupiedFixture) {
        let tag = fixture.occupant.rawValue
        let enableResult: BatchResult
        do {
            enableResult = try fixture.service.set(
                true, skill: fixture.skill, platform: .antigravity, target: .userWide, context: fixture.context
            )
        } catch {
            XCTFail("DeployMutationService.set(true) threw for \(tag): \(error)")
            return
        }

        fixture.assertForeignEntryIntact("after enable")
        XCTAssertEqual(enableResult.failureCount, 1, "\(tag): expected one failure")
        XCTAssertEqual(enableResult.failures.first?.platform, .antigravity, "\(tag): failure must be for Antigravity")
        XCTAssertTrue(
            enableResult.failures.first?.error?.contains("already exists") == true,
            "\(tag): expected already-exists error, got \(String(describing: enableResult.failures.first?.error))"
        )
        XCTAssertFalse(fixture.platformVM.isDeployed(skill: fixture.skill, platform: .antigravity, target: .userWide))

        let savedAfterEnable = (try? fixture.context.fetch(FetchDescriptor<MachineDeployIntent>())) ?? []
        XCTAssertEqual(savedAfterEnable.count, 1, "\(tag): request must stay saved")
        XCTAssertEqual(savedAfterEnable.first?.skillSlug, fixture.skill.directoryName)
        XCTAssertEqual(savedAfterEnable.first?.platformRaw, PlatformTarget.antigravity.rawValue)
        XCTAssertNil(savedAfterEnable.first?.projectKey)

        do {
            _ = try fixture.service.set(
                false, skill: fixture.skill, platform: .antigravity, target: .userWide, context: fixture.context
            )
        } catch {
            XCTFail("DeployMutationService.set(false) threw for \(tag): \(error)")
            return
        }
        fixture.assertForeignEntryIntact("after disable")
        XCTAssertTrue(((try? fixture.context.fetch(FetchDescriptor<MachineDeployIntent>())) ?? []).isEmpty)

        verifyRetryAfterEntryMovedAway(fixture)
    }

    private func verifyRetryAfterEntryMovedAway(_ fixture: AntigravityOccupiedFixture) {
        let tag = fixture.occupant.rawValue
        do {
            let retrySetup = try fixture.service.set(
                true, skill: fixture.skill, platform: .antigravity, target: .userWide, context: fixture.context
            )
            XCTAssertEqual(retrySetup.failureCount, 1, "\(tag): re-enable while occupied still reports failure")
        } catch {
            XCTFail("Re-enable threw for \(tag): \(error)")
            return
        }
        fixture.assertForeignEntryIntact("before move")

        do {
            try fixture.removeForeignEntry()
        } catch {
            XCTFail("Failed to move foreign entry away for \(tag): \(error)")
            return
        }

        let retryResult = fixture.reconciler.reconcile(context: fixture.context)
        XCTAssertEqual(retryResult.failureCount, 0, "\(tag): retry reconciliation should succeed")
        XCTAssertTrue(fileService.isSymlink(at: fixture.entryPath), "\(tag): retry must create symlink")
        XCTAssertEqual(try? fileService.symlinkTarget(at: fixture.entryPath), fixture.storeSkillDir)
        XCTAssertTrue(fixture.platformVM.isDeployed(skill: fixture.skill, platform: .antigravity, target: .userWide))
    }

    private func assertProjectDeployAndRemovalRefused(_ fixture: CLIDeployFixture) async {
        let cliRefusal = await fixture.handler.handle(
            fixture.request(agents: ["antigravity"], project: "App"),
            context: fixture.context
        )
        XCTAssertFalse(cliRefusal.envelope.ok)
        XCTAssertEqual(cliRefusal.envelope.error?.code, "project_scope_unsupported")
        let projectIntents = ((try? fixture.context.fetch(FetchDescriptor<MachineDeployIntent>())) ?? [])
            .filter { $0.projectKey != nil }
        XCTAssertTrue(projectIntents.isEmpty, "Refused project deploy must save no project request")
        XCTAssertEqual(try? fixture.directory.files.listDirectory(at: fixture.project.path), [])

        do {
            try fixture.platform.linkService.link(
                skill: fixture.skill, platform: .antigravity, projectPath: fixture.project.path
            )
            XCTFail("LinkService.link must refuse project-scoped deploy for Antigravity")
        } catch LinkError.projectScopeUnsupported(let platform) {
            XCTAssertEqual(platform, .antigravity)
        } catch {
            XCTFail("Expected LinkError.projectScopeUnsupported(.antigravity), got \(error)")
        }
        XCTAssertEqual(try? fixture.directory.files.listDirectory(at: fixture.project.path), [])

        do {
            let removed = try fixture.platform.linkService.unlink(
                skill: fixture.skill, platform: .antigravity, projectPath: fixture.project.path
            )
            XCTAssertFalse(removed, "Project-scoped removal for Antigravity must do nothing")
        } catch {
            XCTFail("Project-scoped removal should not throw: \(error)")
        }
    }
}

@MainActor
private struct AntigravityOccupiedFixture {
    enum Occupant: String, CaseIterable {
        case realFolder
        case foreignLink
    }

    let occupant: Occupant
    let fileService: FileService
    let context: ModelContext
    let skill: Skill
    let platformVM: PlatformViewModel
    let reconciler: IntentReconciler
    let service: DeployMutationService
    let entryPath: String
    let storeSkillDir: String
    let foreignTarget: String
    let foreignBytes: Data

    static func make(root: String, occupant: Occupant, fileService: FileService) -> Self? {
        let tempHome = root + "/home"
        let storeRoot = root + "/store"
        let skillsDir = storeRoot + "/skills"
        let store = SkillStore(fileService: fileService, baseDir: skillsDir, storeRoot: storeRoot)
        let manifest = ManifestService(fileService: fileService)

        do {
            let slug = try store.createSkill(name: "Taken Skill", description: "Taken", body: "# Store Body\n")
            let container = try AppRuntime.makeContainer(
                configuration: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            let context = ModelContext(container)
            let skill = Skill(name: "Taken Skill", skillDescription: "Taken", directoryName: slug)
            context.insert(skill)
            try context.save()
            try manifest.write(try manifest.snapshot(from: context), toRoot: storeRoot)

            let antigravityRoot = PathConstants.agentSkillsDirectory(.antigravity, home: tempHome)
            let entryPath = antigravityRoot + "/" + slug
            let foreignTarget = root + "/other-tool/skills/" + slug
            let foreignBytes = Data("# Other Tool Skill (\(occupant.rawValue))\nKeep intact.\n".utf8)
            try plantOccupant(occupant, at: entryPath, target: foreignTarget, bytes: foreignBytes, files: fileService)

            let stack = makeDeployStack(
                root: root, antigravityRoot: antigravityRoot,
                store: store, manifest: manifest, fileService: fileService
            )
            return Self(
                occupant: occupant, fileService: fileService, context: context, skill: skill,
                platformVM: stack.platformVM, reconciler: stack.reconciler, service: stack.service,
                entryPath: entryPath, storeSkillDir: skillsDir + "/" + slug,
                foreignTarget: foreignTarget, foreignBytes: foreignBytes
            )
        } catch {
            XCTFail("Fixture setup failed for \(occupant): \(error)")
            return nil
        }
    }

    private struct DeployStack {
        let platformVM: PlatformViewModel
        let reconciler: IntentReconciler
        let service: DeployMutationService
    }

    private static func makeDeployStack(
        root: String, antigravityRoot: String,
        store: SkillStore, manifest: ManifestService, fileService: FileService
    ) -> DeployStack {
        let storeRoot = root + "/store"
        let skillsDir = storeRoot + "/skills"
        let deployPaths = DeployPaths(
            skillsDirectory: skillsDir,
            userSkillsDirectories: [.antigravity: antigravityRoot],
            cursorUserRulesDirectory: root + "/home/.cursor/rules"
        )
        let platformVM = PlatformViewModel(
            fileService: fileService,
            linkService: LinkService(fileService: fileService, paths: deployPaths),
            cursorCompiler: CursorCompiler(
                fileService: fileService, skillStore: store,
                userRulesDirectory: deployPaths.cursorUserRulesDirectory
            ),
            agentDetection: DeployStubDetection(installed: [.antigravity]),
            deployStateStore: DeployStateStore(fileService: fileService, appSupportDir: root + "/support"),
            skillsDirectory: skillsDir
        )
        let identity = DeployIntentIdentityStub(id: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")
        let reconciler = IntentReconciler(platformVM: platformVM, machineIdentity: identity)
        let service = DeployMutationService(
            platformVM: platformVM,
            dependencies: DeployIntentDependencies(
                identity: identity,
                stateService: DeployIntentStateStub(states: []),
                root: storeRoot,
                manifestService: manifest,
                writeManifest: { ctx in
                    try manifest.write(try manifest.snapshot(from: ctx), toRoot: storeRoot)
                },
                notifier: {},
                reconcile: { ctx in reconciler.reconcile(context: ctx) },
                reconcileSelection: { pairs, ctx in reconciler.reconcileSelection(pairs, context: ctx) },
                lockPath: root + "/sync.lock"
            )
        )
        return DeployStack(platformVM: platformVM, reconciler: reconciler, service: service)
    }

    private static func plantOccupant(
        _ occupant: Occupant, at entryPath: String, target: String, bytes: Data, files: FileService
    ) throws {
        switch occupant {
        case .realFolder:
            try files.writeData(at: entryPath + "/SKILL.md", data: bytes)
        case .foreignLink:
            try files.writeData(at: target + "/SKILL.md", data: bytes)
            try files.createSymlink(at: entryPath, pointingTo: target)
        }
    }

    func assertForeignEntryIntact(_ stage: String) {
        let tag = occupant.rawValue
        switch occupant {
        case .realFolder:
            XCTAssertFalse(fileService.isSymlink(at: entryPath), "\(tag) \(stage): must remain a real folder")
            XCTAssertTrue(fileService.directoryExists(at: entryPath), "\(tag) \(stage): folder must exist")
            XCTAssertEqual(try? fileService.readData(at: entryPath + "/SKILL.md"), foreignBytes)
        case .foreignLink:
            XCTAssertTrue(fileService.isSymlink(at: entryPath), "\(tag) \(stage): must remain a symlink")
            XCTAssertEqual(try? fileService.symlinkTarget(at: entryPath), foreignTarget)
            XCTAssertEqual(try? fileService.readData(at: foreignTarget + "/SKILL.md"), foreignBytes)
        }
    }

    func removeForeignEntry() throws {
        switch occupant {
        case .realFolder:
            try fileService.deleteDirectory(at: entryPath)
        case .foreignLink:
            try fileService.deleteFile(at: entryPath)
        }
    }
}
