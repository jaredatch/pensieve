import SwiftData
import XCTest
@testable import Pensieve

private final class MutableMachineStatesStub: MachineStateServicing {
    var states: [MachineState]

    init(states: [MachineState]) {
        self.states = states
    }

    func compose(machineID: String, context: ModelContext, publishedAt: Date) throws -> MachineState {
        states.first ?? MachineState(
            schemaVersion: 1, machineID: machineID, name: "Mac",
            appVersion: "test", publishedAt: publishedAt, agents: [], projects: [],
            userDeploys: [], projectDeploys: []
        )
    }

    func write(_ state: MachineState, toRoot root: String) throws {}
    func readAll(fromRoot root: String) -> [MachineState] { states }
}

private struct SwitchIdentityStub: MachineIdentityProviding {
    let id: String
    func identifier() throws -> String { id }
}

@MainActor
final class AllPlatformsSwitchTests: XCTestCase {
    private let localID = "11111111-1111-4111-8111-111111111111"
    private let remoteID = "22222222-2222-4222-8222-222222222222"

    func testThisMacSwitchKeepsWhatWasOnAndRemovesOnlyWhatItAdded() throws {
        let installed: [PlatformTarget] = [.claudeCode, .codex, .grok]
        let h = try makeHarness(installed: installed)
        defer { h.cleanup() }
        let skill = try insertSkill("alpha", context: h.context)

        h.platformVM.deploy(skill: skill, platform: .claudeCode, target: .userWide, context: h.context)
        _ = try h.model.set(true, skill: skill, platform: .codex, target: .userWide, context: h.context)
        XCTAssertTrue(h.platformVM.isDeployed(skill: skill, platform: .claudeCode, target: .userWide))
        XCTAssertTrue(h.platformVM.isDeployed(skill: skill, platform: .codex, target: .userWide))
        XCTAssertFalse(h.platformVM.isDeployed(skill: skill, platform: .grok, target: .userWide))

        let onResult = try h.model.setAllPlatforms(true, skill: skill, context: h.context)
        XCTAssertFalse(onResult.hasFailures)
        XCTAssertNil(h.model.error)

        let expectedOn = Set([
            MachineDeployIntent.allPlatformsRaw,
            PlatformTarget.claudeCode.rawValue,
            PlatformTarget.codex.rawValue
        ])
        XCTAssertEqual(try intentPlatforms(machineID: localID, slug: "alpha", context: h.context), expectedOn)
        XCTAssertEqual(
            try manifestPlatforms(machineID: localID, slug: "alpha", root: h.root, files: h.manifestFiles),
            expectedOn
        )
        for platform in installed {
            XCTAssertTrue(h.platformVM.isDeployed(skill: skill, platform: platform, target: .userWide))
        }

        let offResult = try h.model.setAllPlatforms(false, skill: skill, context: h.context)
        XCTAssertFalse(offResult.hasFailures)
        XCTAssertNil(h.model.error)

        let expectedOff = Set([PlatformTarget.claudeCode.rawValue, PlatformTarget.codex.rawValue])
        XCTAssertEqual(try intentPlatforms(machineID: localID, slug: "alpha", context: h.context), expectedOff)
        XCTAssertEqual(
            try manifestPlatforms(machineID: localID, slug: "alpha", root: h.root, files: h.manifestFiles),
            expectedOff
        )
        XCTAssertTrue(h.platformVM.isDeployed(skill: skill, platform: .claudeCode, target: .userWide))
        XCTAssertTrue(h.platformVM.isDeployed(skill: skill, platform: .codex, target: .userWide))
        XCTAssertFalse(h.platformVM.isDeployed(skill: skill, platform: .grok, target: .userWide))
    }

    func testOtherMacSwitchPublishesTheRuleAndHoldsOnlyWhatItAdded() throws {
        let initialRemote = remoteState(publishedAt: 10, deployed: [.claudeCode])
        let holds = RemoteRetractionStore()
        holds.observe([initialRemote])
        var reconciles = 0
        let h = try makeHarness(
            installed: [.claudeCode, .codex],
            states: [initialRemote],
            remoteRetractions: holds,
            onReconcile: { reconciles += 1 }
        )
        defer { h.cleanup() }
        let skill = try insertSkill("alpha", context: h.context)

        try h.model.setRemoteAllPlatforms(true, machineID: remoteID, skill: skill, context: h.context)

        try assertStoredPlatforms(
            [MachineDeployIntent.allPlatformsRaw, PlatformTarget.claudeCode.rawValue],
            machineID: remoteID, slug: "alpha", harness: h
        )
        XCTAssertTrue(h.linkService.linkCalls.isEmpty)
        XCTAssertEqual(reconciles, 0)
        XCTAssertTrue(holds.held.isEmpty)

        let bothReported = remoteState(publishedAt: 20, deployed: [.claudeCode, .codex])
        h.stateStub.states = [bothReported]
        holds.observe([bothReported])

        try h.model.setRemoteAllPlatforms(false, machineID: remoteID, skill: skill, context: h.context)

        try assertStoredPlatforms([PlatformTarget.claudeCode.rawValue], machineID: remoteID, slug: "alpha", harness: h)
        XCTAssertEqual(holds.held, [RemoteDeployKey(
            machineID: remoteID, skillSlug: "alpha", platformRaw: PlatformTarget.codex.rawValue, projectKey: nil
        )])
        XCTAssertTrue(h.linkService.linkCalls.isEmpty)
        XCTAssertTrue(h.linkService.unlinkCalls.isEmpty)
    }

    func testRemovingOnePlatformWhileTheRuleIsOnTouchesNothingElse() async throws {
        let h = try makeHarness(installed: [.claudeCode, .codex, .grok])
        defer { h.cleanup() }
        let skill = try insertSkill("alpha", context: h.context)
        _ = try h.model.set(true, skill: skill, platform: .claudeCode, target: .userWide, context: h.context)
        _ = try h.model.set(true, skill: skill, platform: .codex, target: .userWide, context: h.context)
        _ = try h.model.setAllPlatforms(true, skill: skill, context: h.context)

        let grokLink = h.linkService.linkPath(skill: skill, platform: .grok, projectPath: nil)
        try h.linkService.fileService.deleteFile(at: grokLink)
        XCTAssertFalse(h.platformVM.isDeployed(skill: skill, platform: .grok, target: .userWide))
        h.linkService.linkCalls.removeAll()
        h.linkService.unlinkCalls.removeAll()

        let cli = CLIDeployHandler(service: h.model.service, files: h.linkService.fileService)
        let preview = await cli.handle(CLIRequest(
            command: "undeploy", arguments: ["alpha"],
            deployment: CLIDeployOptions(agents: ["claude-code"], global: true, dryRun: true)
        ), context: h.context)
        XCTAssertTrue(preview.envelope.ok)
        let previewChange = try firstChange(in: preview)
        XCTAssertEqual(previewChange["intent"], .bool(true))
        XCTAssertEqual(previewChange["artifact"], .bool(false))
        XCTAssertTrue(h.linkService.linkCalls.isEmpty)
        XCTAssertTrue(h.linkService.unlinkCalls.isEmpty)

        _ = try BulkDeploySheet.perform(
            .remove, forProject: false, platformVM: h.platformVM, intentModel: h.model,
            skills: [skill], platforms: [.codex], target: .userWide,
            machineIDs: [localID], context: h.context
        )
        let cliRemove = await cli.handle(CLIRequest(
            command: "undeploy", arguments: ["alpha"],
            deployment: CLIDeployOptions(agents: ["claude-code"], global: true, dryRun: false)
        ), context: h.context)
        XCTAssertTrue(cliRemove.envelope.ok)

        try assertStoredPlatforms([MachineDeployIntent.allPlatformsRaw], machineID: localID, slug: "alpha", harness: h)
        XCTAssertTrue(h.platformVM.isDeployed(skill: skill, platform: .claudeCode, target: .userWide))
        XCTAssertTrue(h.platformVM.isDeployed(skill: skill, platform: .codex, target: .userWide))
        XCTAssertFalse(h.platformVM.isDeployed(skill: skill, platform: .grok, target: .userWide))
        XCTAssertTrue(h.linkService.linkCalls.isEmpty)
        XCTAssertTrue(h.linkService.unlinkCalls.isEmpty)

        _ = try h.model.setAllPlatforms(false, skill: skill, context: h.context)
        XCTAssertFalse(h.platformVM.isDeployed(skill: skill, platform: .claudeCode, target: .userWide))
        XCTAssertFalse(h.platformVM.isDeployed(skill: skill, platform: .codex, target: .userWide))
        XCTAssertFalse(h.platformVM.isDeployed(skill: skill, platform: .grok, target: .userWide))
        try assertStoredPlatforms([], machineID: localID, slug: "alpha", harness: h)
    }
}

@MainActor
private extension AllPlatformsSwitchTests {
    struct Harness {
        let directory: TestStoreDirectory
        let context: ModelContext
        let model: DeployIntentModel
        let platformVM: PlatformViewModel
        let linkService: DeployRecordingLinkService
        let stateStub: MutableMachineStatesStub
        let root: String
        let manifestFiles: FileService

        func cleanup() {
            guard manifestFiles.directoryExists(at: directory.root) else { return }
            try? manifestFiles.deleteDirectory(at: directory.root)
        }
    }

    func makeHarness(
        installed: [PlatformTarget],
        states: [MachineState] = [],
        remoteRetractions: RemoteRetractionStore = RemoteRetractionStore(),
        onReconcile: @escaping () -> Void = {}
    ) throws -> Harness {
        let context = ModelContext(try AppRuntime.makeContainer(
            configuration: ModelConfiguration(isStoredInMemoryOnly: true)
        ))
        let fileService = DeployRecordingFileService()
        let linkService = DeployRecordingLinkService(fileService: fileService)
        let platformVM = PlatformViewModel(
            fileService: fileService,
            linkService: linkService,
            cursorCompiler: DeployRecordingCursorCompiler(fileService: fileService),
            agentDetection: DeployStubDetection(installed: installed),
            deployStateStore: DeployStateStore.memoryBacked,
            skillsDirectory: TestPaths.skillsDir
        )
        let directory = TestStoreDirectory(named: "AllPlatformsSwitch")
        let root = directory.storeRoot
        let manifestFiles = FileService()
        let manifestService = ManifestService(fileService: manifestFiles)
        let stateStub = MutableMachineStatesStub(states: states)
        let identity = SwitchIdentityStub(id: localID)
        let reconciler = IntentReconciler(platformVM: platformVM, machineIdentity: identity)
        let dependencies = DeployIntentDependencies(
            identity: identity,
            stateService: stateStub,
            root: root,
            manifestService: manifestService,
            writeManifest: { context in
                try manifestService.write(try manifestService.snapshot(from: context), toRoot: root)
            },
            notifier: {},
            reconcile: { context in
                onReconcile()
                return reconciler.reconcile(context: context)
            },
            reconcileSelection: { pairs, context in
                onReconcile()
                return reconciler.reconcileSelection(pairs, context: context)
            },
            lockPath: root + "-sync.lock",
            remoteRetractions: remoteRetractions
        )
        return Harness(
            directory: directory, context: context,
            model: DeployIntentModel(platformVM: platformVM, dependencies: dependencies),
            platformVM: platformVM, linkService: linkService, stateStub: stateStub,
            root: root, manifestFiles: manifestFiles
        )
    }

    func insertSkill(_ slug: String, context: ModelContext) throws -> Skill {
        let skill = Skill(
            name: slug.capitalized, skillDescription: slug + " description", tags: [],
            scope: .user, directoryName: slug, cursorConfig: nil, importedFrom: nil
        )
        context.insert(skill)
        try context.save()
        return skill
    }

    func intentPlatforms(machineID: String, slug: String, context: ModelContext) throws -> Set<String> {
        let rows = try context.fetch(FetchDescriptor<MachineDeployIntent>())
        return Set(rows.compactMap { row in
            row.machineID == machineID && row.skillSlug == slug && row.projectKey == nil ? row.platformRaw : nil
        })
    }

    func manifestPlatforms(
        machineID: String, slug: String, root: String, files: FileService
    ) throws -> Set<String> {
        let snapshot = try ManifestService(fileService: files).read(fromRoot: root)
        return Set(snapshot.deployIntents.compactMap { record in
            record.machineID == machineID && record.skillSlug == slug && record.projectKey == nil
                ? record.platformRaw : nil
        })
    }

    func remoteState(publishedAt: TimeInterval, deployed: [PlatformTarget]) -> MachineState {
        MachineState(
            schemaVersion: 1, machineID: remoteID, name: "Mini", appVersion: "test",
            publishedAt: Date(timeIntervalSince1970: publishedAt),
            agents: [PlatformTarget.claudeCode.rawValue, PlatformTarget.codex.rawValue],
            projects: [],
            userDeploys: deployed.map { MachineStateUserDeploy(slug: "alpha", platform: $0.rawValue) },
            projectDeploys: []
        )
    }

    func assertStoredPlatforms(
        _ expected: Set<String>,
        machineID: String,
        slug: String,
        harness: Harness,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(
            try intentPlatforms(machineID: machineID, slug: slug, context: harness.context),
            expected, file: file, line: line
        )
        XCTAssertEqual(
            try manifestPlatforms(machineID: machineID, slug: slug, root: harness.root, files: harness.manifestFiles),
            expected, file: file, line: line
        )
    }

    func firstChange(in reply: CLIReply) throws -> [String: CLIValue] {
        guard case let .object(data) = reply.envelope.data,
              case let .array(changes) = data["changes"],
              case let .object(first) = changes.first else {
            return try XCTUnwrap(nil, "Expected one CLI change in reply")
        }
        return first
    }
}
