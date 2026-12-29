import SwiftData
import XCTest
@testable import Pensieve

private struct AllPlatformsIdentityStub: MachineIdentityProviding {
    let id: String
    func identifier() throws -> String { id }
}

private struct AllPlatformsSaveError: Error {}

@MainActor
final class AllPlatformsReconcilerTests: XCTestCase {
    private let localID = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    private let remoteID = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"

    func testRuleDeploysToEveryInstalledPlatformOnTheMacItNames() throws {
        let installed: [PlatformTarget] = [.claudeCode, .codex, .cursor]
        let harness = try makeHarness(installed: installed)
        let localSkill = try insertSkill("alpha", context: harness.context)
        let remoteSkill = try insertSkill("remote-only", context: harness.context)
        let projectSkill = try insertSkill("project-rule", context: harness.context)
        let project = Project(name: "Project", path: "/projects/sample")
        project.identityKey = "github.com/owner/project"
        harness.fileService.directories.insert(project.path)
        harness.context.insert(project)

        harness.context.insert(MachineDeployIntent(
            machineID: localID, skillSlug: localSkill.directoryName, platformRaw: "all-platforms"
        ))
        harness.context.insert(MachineDeployIntent(
            machineID: remoteID, skillSlug: remoteSkill.directoryName, platformRaw: "all-platforms"
        ))
        harness.context.insert(MachineDeployIntent(
            machineID: localID, skillSlug: projectSkill.directoryName,
            platformRaw: "all-platforms", projectKey: project.identityKey
        ))
        try harness.context.save()

        let result = harness.reconciler.reconcile(context: harness.context)

        XCTAssertFalse(result.hasFailures)
        for platform in installed {
            XCTAssertTrue(
                harness.platformVM.isRealized(skill: localSkill, platform: platform, target: .userWide),
                "Expected localSkill deployed to \(platform.rawValue)"
            )
            XCTAssertFalse(
                harness.platformVM.isRealized(skill: remoteSkill, platform: platform, target: .userWide),
                "Expected remoteSkill not deployed to \(platform.rawValue)"
            )
            XCTAssertFalse(
                harness.platformVM.isRealized(skill: projectSkill, platform: platform, target: .userWide),
                "Expected project-scoped rule not deployed user-wide to \(platform.rawValue)"
            )
            XCTAssertFalse(
                harness.platformVM.isRealized(skill: projectSkill, platform: platform, target: .project(project)),
                "Expected project-scoped rule not deployed to project on \(platform.rawValue)"
            )
        }
        let assignments = try harness.context.fetch(FetchDescriptor<IntentAssignment>())
        XCTAssertEqual(
            Set(assignments.map(\.key)),
            Set(installed.map { "\(localSkill.id.uuidString)|\($0.rawValue)" })
        )
    }

    func testTurningTheRuleOffKeepsRequestedPlatformsAndRemovesTheRest() throws {
        let installed: [PlatformTarget] = [.claudeCode, .codex, .cursor]
        var failCodexSave = true
        let harness = try makeHarness(installed: installed, persist: { context in
            let records = try context.fetch(FetchDescriptor<DeployRecord>())
            if failCodexSave, records.contains(where: { $0.platform == .codex }) {
                failCodexSave = false
                throw AllPlatformsSaveError()
            }
            try context.save()
        })
        let skill = try insertSkill("alpha", context: harness.context)
        harness.context.insert(MachineDeployIntent(
            machineID: localID, skillSlug: skill.directoryName, platformRaw: PlatformTarget.claudeCode.rawValue
        ))
        let rule = MachineDeployIntent(
            machineID: localID, skillSlug: skill.directoryName, platformRaw: "all-platforms"
        )
        harness.context.insert(rule)
        try harness.context.save()

        let first = harness.reconciler.reconcile(context: harness.context)
        XCTAssertEqual(first.failures.map(\.platform), [.codex])
        XCTAssertTrue(harness.platformVM.isDeployed(skill: skill, platform: .codex, target: .userWide))
        let afterFailure = Set(try harness.context.fetch(FetchDescriptor<IntentAssignment>()).map(\.platformRaw))
        XCTAssertEqual(afterFailure, [PlatformTarget.claudeCode.rawValue, PlatformTarget.cursor.rawValue])

        let recovery = harness.reconciler.reconcile(context: harness.context)
        XCTAssertFalse(recovery.hasFailures)
        let recovered = Set(try harness.context.fetch(FetchDescriptor<IntentAssignment>()).map(\.platformRaw))
        XCTAssertEqual(recovered, Set(installed.map(\.rawValue)))
        for platform in installed {
            XCTAssertTrue(harness.platformVM.isRealized(skill: skill, platform: platform, target: .userWide))
        }

        harness.context.delete(rule)
        try harness.context.save()

        let turnedOff = harness.reconciler.reconcile(context: harness.context)
        XCTAssertFalse(turnedOff.hasFailures)
        XCTAssertTrue(harness.platformVM.isRealized(skill: skill, platform: .claudeCode, target: .userWide))
        XCTAssertFalse(harness.platformVM.isRealized(skill: skill, platform: .codex, target: .userWide))
        XCTAssertFalse(harness.platformVM.isRealized(skill: skill, platform: .cursor, target: .userWide))
        let remaining = try harness.context.fetch(FetchDescriptor<IntentAssignment>())
        XCTAssertEqual(remaining.map(\.platformRaw), [PlatformTarget.claudeCode.rawValue])
    }
}

@MainActor
private extension AllPlatformsReconcilerTests {
    struct Harness {
        let context: ModelContext
        let reconciler: IntentReconciler
        let platformVM: PlatformViewModel
        let fileService: DeployRecordingFileService
    }

    func makeHarness(
        installed: [PlatformTarget],
        persist: @escaping (ModelContext) throws -> Void = { try $0.save() }
    ) throws -> Harness {
        let context = ModelContext(try AppRuntime.makeContainer(
            configuration: ModelConfiguration(isStoredInMemoryOnly: true)
        ))
        let fileService = DeployRecordingFileService()
        let linkService = DeployRecordingLinkService(fileService: fileService)
        let cursorCompiler = DeployRecordingCursorCompiler(fileService: fileService)
        let platformVM = PlatformViewModel(
            fileService: fileService,
            linkService: linkService,
            cursorCompiler: cursorCompiler,
            agentDetection: DeployStubDetection(installed: installed),
            deployStateStore: DeployStateStore.memoryBacked,
            skillsDirectory: TestPaths.skillsDir,
            persist: persist
        )
        return Harness(
            context: context,
            reconciler: IntentReconciler(
                platformVM: platformVM,
                machineIdentity: AllPlatformsIdentityStub(id: localID)
            ),
            platformVM: platformVM,
            fileService: fileService
        )
    }

    func insertSkill(_ slug: String, context: ModelContext) throws -> Skill {
        let skill = Skill(
            name: slug, skillDescription: slug + " description", tags: [], scope: .user,
            directoryName: slug, cursorConfig: nil, importedFrom: nil
        )
        context.insert(skill)
        try context.save()
        return skill
    }
}
