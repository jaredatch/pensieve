import Foundation
import SwiftData
import XCTest
@testable import Pensieve

private final class MutableAgentDetection: AgentDetectionServiceProtocol {
    var installed: [PlatformTarget]

    init(installed: [PlatformTarget]) {
        self.installed = installed
    }

    func isInstalled(_ platform: PlatformTarget) -> Bool {
        installed.contains(platform)
    }

    func installedPlatforms() -> [PlatformTarget] {
        installed
    }
}

private struct NewPlatformIdentityStub: MachineIdentityProviding {
    let id: String
    func identifier() throws -> String { id }
}

@MainActor
final class AllPlatformsNewPlatformTests: XCTestCase {
    private let localID = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"

    func testPlatformInstalledWhileRunningGetsTheSkillAtTheNextSync() throws {
        let h = try makeHarness(initial: [.claudeCode])
        defer { h.cleanup() }

        h.convergence.runAfterLaunchIngest()
        XCTAssertEqual(h.platformVM.installedPlatforms(), [.claudeCode])
        XCTAssertTrue(h.platformVM.isDeployed(skill: h.skill, platform: .claudeCode, target: .userWide))
        XCTAssertFalse(h.platformVM.isDeployed(skill: h.skill, platform: .codex, target: .userWide))

        h.detection.installed = [.claudeCode, .codex]
        let refreshBefore = h.platformVM.refreshCounter

        h.convergence.run(after: .conflicted(["skills/alpha/SKILL.md"]))
        XCTAssertEqual(h.platformVM.installedPlatforms(), [.claudeCode])
        XCTAssertFalse(h.platformVM.isDeployed(skill: h.skill, platform: .codex, target: .userWide))

        h.convergence.run(after: .synced(pushed: false, warnings: [], completedAt: Date(), headAdvanced: false))

        XCTAssertEqual(h.platformVM.installedPlatforms(), [.claudeCode, .codex])
        XCTAssertTrue(h.platformVM.isDeployed(skill: h.skill, platform: .claudeCode, target: .userWide))
        XCTAssertTrue(h.platformVM.isDeployed(skill: h.skill, platform: .codex, target: .userWide))
        XCTAssertGreaterThan(h.platformVM.refreshCounter, refreshBefore)

        let verifyContext = ModelContext(h.container)
        let assignments = try verifyContext.fetch(FetchDescriptor<IntentAssignment>())
        XCTAssertEqual(
            Set(assignments.map(\.platformRaw)),
            [PlatformTarget.claudeCode.rawValue, PlatformTarget.codex.rawValue]
        )
    }
}

@MainActor
private extension AllPlatformsNewPlatformTests {
    struct Harness {
        let directory: TestStoreDirectory
        let files: FileService
        let container: ModelContainer
        let skill: Skill
        let detection: MutableAgentDetection
        let platformVM: PlatformViewModel
        let convergence: PostSyncConvergence

        func cleanup() {
            try? files.deleteDirectory(at: directory.root)
        }
    }

    func makeHarness(initial: [PlatformTarget]) throws -> Harness {
        let directory = TestStoreDirectory(named: "all-platforms-new-platform")
        let files = FileService()
        try files.createDirectory(at: directory.storeRoot)
        try files.createDirectory(at: directory.root + "/support")

        let paths = AppRuntimePaths(storeRoot: directory.storeRoot, appSupportDir: directory.root + "/support")
        let container = try AppRuntime.makeContainer(
            configuration: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let store = SkillStore(fileService: files, baseDir: paths.skillsDir, storeRoot: paths.storeRoot)
        _ = try store.createSkill(name: "alpha", description: "Alpha job", body: "Alpha body.")
        let skill = Skill(name: "alpha", skillDescription: "Alpha job", directoryName: "alpha")
        context.insert(skill)
        context.insert(MachineDeployIntent(
            machineID: localID, skillSlug: skill.directoryName, platformRaw: "all-platforms"
        ))
        try context.save()

        let detection = MutableAgentDetection(installed: initial)
        let deployPaths = DeployPaths(
            skillsDirectory: paths.skillsDir,
            userSkillsDirectories: [
                .claudeCode: directory.root + "/claude",
                .codex: directory.root + "/codex"
            ],
            cursorUserRulesDirectory: directory.root + "/cursor"
        )
        let platformVM = PlatformViewModel(
            fileService: files,
            linkService: LinkService(fileService: files, paths: deployPaths),
            cursorCompiler: CursorCompiler(
                fileService: files, skillStore: store, userRulesDirectory: deployPaths.cursorUserRulesDirectory
            ),
            agentDetection: detection,
            deployStateStore: DeployStateStore(fileService: files, appSupportDir: paths.appSupportDir),
            skillsDirectory: paths.skillsDir
        )
        let reconciler = IntentReconciler(
            platformVM: platformVM,
            machineIdentity: NewPlatformIdentityStub(id: localID)
        )
        let convergence = paths.makeConvergence(
            container: container,
            platformVM: platformVM,
            intentReconciler: reconciler
        )
        return Harness(
            directory: directory, files: files, container: container, skill: skill,
            detection: detection, platformVM: platformVM, convergence: convergence
        )
    }
}
