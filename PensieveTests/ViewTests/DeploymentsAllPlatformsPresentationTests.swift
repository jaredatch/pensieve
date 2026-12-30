import XCTest
@testable import Pensieve

final class DeploymentsAllPlatformsPresentationTests: XCTestCase {
    private let localID = "11111111-1111-4111-8111-111111111111"
    private let miniID = "22222222-2222-4222-8222-222222222222"
    private let projectKey = "github.com/example/project"

    func testRuleShowsEveryPlatformOnAndLockedThenEarlierChoicesReturn() {
        assertLocalCardRuleBehavior()
        assertRemoteCardRuleBehavior()
        XCTAssertEqual(DeploymentsPresentation.allPlatformsLabel, "All platforms")
        XCTAssertEqual(DeploymentsPresentation.remoteSyncNote, "Changes apply the next time it syncs.")
    }

    func testSyncNoteShowsOnlyWhileAnotherMacHasChangesToPickUp() {
        let bothReported = makeRemoteState(
            agents: ["claudeCode", "codex"],
            userDeploys: [.claudeCode, .codex],
            projects: [MachineStateProject(identityKey: projectKey, kind: "git-remote", name: "Project")]
        )
        let requestedOnly: Set<DeploymentsPresentation.IntentFact> = [
            .init(machineID: miniID, platform: .claudeCode, projectKey: nil)
        ]

        XCTAssertNil(remoteContent(states: [bothReported], intents: requestedOnly, allPlatforms: [miniID])
            .machines[0].syncNote)

        let holds = RemoteRetractionStore()
        holds.observe([bothReported])
        holds.recordRetraction(RemoteDeployKey(
            machineID: miniID, skillSlug: "alpha", platformRaw: PlatformTarget.codex.rawValue, projectKey: nil
        ))

        for _ in 0..<2 {
            let ruleOff = remoteContent(states: [bothReported], intents: requestedOnly, holds: holds.held)
            XCTAssertEqual(ruleOff.machines[0].syncNote, DeploymentsPresentation.remoteSyncNote)
            XCTAssertTrue(ruleOff.machines[0].rows[0].isOn)
            XCTAssertFalse(ruleOff.machines[0].rows[1].isOn)
        }

        let afterRemoval = makeRemoteState(agents: ["claudeCode", "codex"], userDeploys: [.claudeCode])
        holds.observe([afterRemoval])
        XCTAssertNil(remoteContent(states: [afterRemoval], intents: requestedOnly, holds: holds.held)
            .machines[0].syncNote)

        assertRuleOnAndProjectSyncNoteCases(requestedOnly: requestedOnly)
    }

    private func assertLocalCardRuleBehavior() {
        let installed: [PlatformTarget] = [.claudeCode, .codex, .cursor]
        let localStatus: [PlatformTarget: Bool] = [.claudeCode: true, .codex: false, .cursor: false]

        let localOn = DeploymentsPresentation.macSection(
            installed: installed, status: localStatus, statusIsCurrent: true, allPlatforms: true
        )
        XCTAssertTrue(localOn.allPlatformsOn)
        XCTAssertTrue(localOn.allPlatformsEnabled)
        for row in localOn.rows { assertRow(row, on: true, enabled: false, note: nil) }

        let localStale = DeploymentsPresentation.macSection(
            installed: installed, status: localStatus, statusIsCurrent: false, allPlatforms: true
        )
        XCTAssertFalse(localStale.allPlatformsEnabled)

        let localOff = DeploymentsPresentation.macSection(
            installed: installed, status: localStatus, statusIsCurrent: true, allPlatforms: false
        )
        XCTAssertFalse(localOff.allPlatformsOn)
        XCTAssertEqual(localOff.rows.map(\.isOn), [true, false, false])
        XCTAssertTrue(localOff.rows.allSatisfy(\.isEnabled))
    }

    private func assertRemoteCardRuleBehavior() {
        let intentRows = [
            MachineDeployIntent(machineID: miniID, skillSlug: "alpha", platformRaw: MachineDeployIntent.allPlatformsRaw),
            MachineDeployIntent(
                machineID: localID, skillSlug: "alpha",
                platformRaw: MachineDeployIntent.allPlatformsRaw, projectKey: projectKey
            ),
            MachineDeployIntent(machineID: miniID, skillSlug: "alpha", platformRaw: PlatformTarget.claudeCode.rawValue)
        ]
        XCTAssertEqual(DeploymentsPresentation.allPlatformsMachines(intentRows, skillSlug: "alpha"), [miniID])

        let remote = makeRemoteState(
            agents: ["claudeCode", "codex", "cursor"],
            userDeploys: [.codex],
            projects: [MachineStateProject(identityKey: projectKey, kind: "git-remote", name: "Project")]
        )
        let intents: Set<DeploymentsPresentation.IntentFact> = [
            .init(machineID: miniID, platform: .claudeCode, projectKey: nil)
        ]

        let remoteOn = remoteContent(states: [remote], intents: intents, allPlatforms: [miniID])
        XCTAssertTrue(remoteOn.machines[0].allPlatformsOn)
        for row in remoteOn.machines[0].rows { assertRow(row, on: true, enabled: false, note: nil) }
        for row in remoteOn.projects[0].platforms {
            XCTAssertTrue(row.inherited)
            assertRow(row, on: true, enabled: false, note: "On for every project on Mini")
        }

        let remoteOff = remoteContent(states: [remote], intents: intents)
        XCTAssertFalse(remoteOff.machines[0].allPlatformsOn)
        XCTAssertEqual(remoteOff.machines[0].rows.map(\.platform), [.claudeCode, .codex, .cursor])
        assertRow(remoteOff.machines[0].rows[0], on: true, enabled: true, note: nil)
        assertRow(remoteOff.machines[0].rows[1], on: true, enabled: false, note: "Turned on from Mini")
        assertRow(remoteOff.machines[0].rows[2], on: false, enabled: true, note: nil)
    }

    private func assertRuleOnAndProjectSyncNoteCases(
        requestedOnly: Set<DeploymentsPresentation.IntentFact>
    ) {
        let emptyRemote = makeRemoteState(agents: [], userDeploys: [])
        XCTAssertNil(remoteContent(states: [emptyRemote], allPlatforms: [miniID]).machines[0].syncNote)

        let missingOne = makeRemoteState(agents: ["claudeCode", "codex"], userDeploys: [.claudeCode])
        XCTAssertEqual(
            remoteContent(states: [missingOne], intents: requestedOnly, allPlatforms: [miniID]).machines[0].syncNote,
            DeploymentsPresentation.remoteSyncNote
        )

        let projectRemote = makeRemoteState(
            agents: ["codex"], userDeploys: [],
            projects: [MachineStateProject(identityKey: projectKey, kind: "git-remote", name: "Project")]
        )
        XCTAssertEqual(
            remoteContent(
                states: [projectRemote],
                intents: [.init(machineID: miniID, platform: .codex, projectKey: projectKey)]
            ).machines[0].syncNote,
            DeploymentsPresentation.remoteSyncNote
        )

        let localSection = DeploymentsPresentation.macSection(
            installed: [.claudeCode, .codex], status: [.claudeCode: true], allPlatforms: true
        )
        XCTAssertFalse(
            Mirror(reflecting: localSection).children.contains { $0.label == "syncNote" },
            "This Mac must never carry a sync note"
        )
    }

    private func remoteContent(
        states: [MachineState],
        intents: Set<DeploymentsPresentation.IntentFact> = [],
        allPlatforms: Set<String> = [],
        holds: Set<RemoteDeployKey> = []
    ) -> DeploymentsPresentation.RemoteContent {
        DeploymentsPresentation.remoteContent(
            skillSlug: "alpha", machineStates: states, localMachineID: localID,
            intents: intents, allPlatformsMachines: allPlatforms, heldRetractions: holds
        )
    }

    private func makeRemoteState(
        agents: [String],
        userDeploys: [PlatformTarget],
        projects: [MachineStateProject] = []
    ) -> MachineState {
        MachineState(
            schemaVersion: 1, machineID: miniID, name: "Mini", appVersion: "test",
            publishedAt: Date(timeIntervalSince1970: 10),
            agents: agents, projects: projects,
            userDeploys: userDeploys.map { MachineStateUserDeploy(slug: "alpha", platform: $0.rawValue) },
            projectDeploys: []
        )
    }

    private func assertRow(
        _ row: DeploymentsPresentation.PlatformRow,
        on: Bool,
        enabled: Bool,
        note: String?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(row.isOn, on, file: file, line: line)
        XCTAssertEqual(row.isEnabled, enabled, file: file, line: line)
        XCTAssertEqual(row.note, note, file: file, line: line)
    }
}
