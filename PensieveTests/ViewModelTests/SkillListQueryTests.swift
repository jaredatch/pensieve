import XCTest
@testable import Pensieve

final class SkillListQueryTests: XCTestCase {
    func testNameSortIsLocalizedCaseInsensitiveAndReversible() {
        let skills = [skill("skill-creator"), skill("Humanizer"), skill("basecamp")]
        let ascending = SkillListQuery.sorted(skills, by: .name, direction: .ascending)
        let descending = SkillListQuery.sorted(skills, by: .name, direction: .descending)

        XCTAssertEqual(ascending.map(\.name), ["basecamp", "Humanizer", "skill-creator"])
        XCTAssertEqual(descending.map(\.name), Array(ascending.map(\.name).reversed()))
    }

    func testDateSortsUseCreatedAndUpdated() {
        let alpha = skill("Alpha"), beta = skill("Beta")
        alpha.createdAt = Date(timeIntervalSince1970: 20)
        beta.createdAt = Date(timeIntervalSince1970: 10)
        alpha.updatedAt = Date(timeIntervalSince1970: 10)
        beta.updatedAt = Date(timeIntervalSince1970: 20)

        XCTAssertEqual(SkillListQuery.sorted([alpha, beta], by: .created, direction: .ascending).map(\.name),
                       ["Beta", "Alpha"])
        XCTAssertEqual(SkillListQuery.sorted([alpha, beta], by: .updated, direction: .descending).map(\.name),
                       ["Beta", "Alpha"])
    }

    func testDeployFilterUsesIndexAndIsIgnoredWhenUnavailable() {
        let alpha = skill("Alpha"), beta = skill("Beta"), gamma = skill("Gamma")
        let skills = [alpha, beta, gamma]
        let index = DeployIndex(records: [
            record(slug: alpha.directoryName, scope: "user", key: nil),
            record(slug: beta.directoryName, scope: "project", key: "project")
        ])

        let deployments = SkillListDeployments(deployIndex: index, localAgents: [.claudeCode])
        let unavailable = SkillListDeployments(deployIndex: .unavailable, localAgents: [.claudeCode])

        XCTAssertEqual(apply(skills, filter: SkillListFilter(deploy: .deployed), deployments: deployments).map(\.name),
                       ["Alpha", "Beta"])
        XCTAssertEqual(apply(skills, filter: SkillListFilter(deploy: .notDeployed), deployments: deployments).map(\.name),
                       ["Gamma"])
        XCTAssertEqual(apply(skills, filter: SkillListFilter(deploy: .deployed), deployments: unavailable).count, 3)
    }

    func testDeployFilterCountsASkillLiveOnlyOnAnotherMacAndSaysSo() {
        let localOnly = skill("LocalOnly"), remoteOnly = skill("RemoteOnly"), nowhere = skill("Nowhere")
        let offRosterLocal = skill("OffRosterLocal"), offRosterRemote = skill("OffRosterRemote")
        let ownStaleOnly = skill("OwnStaleOnly")
        let all = [localOnly, remoteOnly, offRosterLocal, offRosterRemote, ownStaleOnly, nowhere]
        let index = DeployIndex(records: [
            record(slug: localOnly.directoryName, scope: "user", key: nil),
            DeployStateRecord(slug: offRosterLocal.directoryName, platform: PlatformTarget.hermes.rawValue,
                              scope: "user", projectIdentityKey: nil, artifactPath: "/off",
                              recordedAt: "2026-09-07T00:00:00Z")
        ])
        let localID = "local-id"
        let ownStale = remoteMachine(id: localID, agents: [.claudeCode],
                                     userDeploys: [(ownStaleOnly.directoryName, .claudeCode)])
        let remoteWith = remoteMachine(id: "mini-id", agents: [.codex],
                                       userDeploys: [(remoteOnly.directoryName, .codex)],
                                       projectDeploys: [(offRosterRemote.directoryName, .hermes)])
        let multi = SkillListDeployments(deployIndex: index, localAgents: [.claudeCode],
                                         machineStates: [ownStale, remoteWith], localMachineID: localID)

        XCTAssertEqual(multi.filterGroupTitle, "Deployed on Any Mac")
        XCTAssertEqual(apply(all, filter: SkillListFilter(deploy: .deployed), deployments: multi).map(\.name),
                       ["LocalOnly", "RemoteOnly"])
        XCTAssertEqual(apply(all, filter: SkillListFilter(deploy: .notDeployed), deployments: multi).map(\.name),
                       ["Nowhere", "OffRosterLocal", "OffRosterRemote", "OwnStaleOnly"])

        let remoteEmpty = remoteMachine(id: "mini-id", agents: [.codex])
        let afterRemoval = SkillListDeployments(deployIndex: index, localAgents: [.claudeCode],
                                                machineStates: [ownStale, remoteEmpty], localMachineID: localID)
        XCTAssertEqual(apply(all, filter: SkillListFilter(deploy: .deployed), deployments: afterRemoval).map(\.name),
                       ["LocalOnly"])
        XCTAssertTrue(apply(all, filter: SkillListFilter(deploy: .notDeployed), deployments: afterRemoval)
            .map(\.name).contains("RemoteOnly"))

        let single = SkillListDeployments(deployIndex: index, localAgents: [.claudeCode],
                                          machineStates: [ownStale], localMachineID: localID)
        XCTAssertEqual(single.filterGroupTitle, "Deployed on This Mac")
        XCTAssertEqual(apply([localOnly, offRosterLocal], filter: SkillListFilter(deploy: .deployed),
                             deployments: single).map(\.name), ["LocalOnly"])
        XCTAssertEqual(apply([localOnly, offRosterLocal], filter: SkillListFilter(deploy: .notDeployed),
                             deployments: single).map(\.name), ["OffRosterLocal"])
        XCTAssertEqual(SkillListDeployments(deployIndex: index, localAgents: [.claudeCode],
                                            machineStates: [remoteWith], localMachineID: nil).filterGroupTitle,
                       "Deployed on This Mac")
        let unavailableMulti = SkillListDeployments(deployIndex: .unavailable, localAgents: [.claudeCode],
                                                    machineStates: [remoteWith], localMachineID: localID)
        XCTAssertEqual(apply(all, filter: SkillListFilter(deploy: .deployed), deployments: unavailableMulti).count,
                       all.count)
    }

    func testSourceFilter() {
        let linked = skill("Linked"), local = skill("Local")
        linked.installedOrigin = InstalledOrigin(
            repo: "https://github.com/example/skills", path: "skills/linked", ref: "main",
            installedCommit: "commit", installedTree: "tree", contentHash: "hash",
            installedAt: Date(), updatedAt: Date()
        )

        XCTAssertEqual(apply([linked, local], filter: SkillListFilter(source: .gitHub)).map(\.name), ["Linked"])
        XCTAssertEqual(apply([linked, local], filter: SkillListFilter(source: .local)).map(\.name), ["Local"])
    }

    func testEmptyInstalledOriginCountsAsLocal() {
        let skill = skill("Damaged")
        skill.installedOrigin = .empty

        XCTAssertEqual(apply([skill], filter: SkillListFilter(source: .local)).map(\.name), ["Damaged"])
        XCTAssertTrue(apply([skill], filter: SkillListFilter(source: .gitHub)).isEmpty)
    }

    func testTagsFilterIsAnyOf() {
        let alpha = skill("Alpha", tags: ["swift"])
        let beta = skill("Beta", tags: ["docs"])
        let gamma = skill("Gamma", tags: ["other"])

        let result = apply([alpha, beta, gamma], filter: SkillListFilter(tags: ["swift", "docs"]))
        XCTAssertEqual(result.map(\.name), ["Alpha", "Beta"])
    }

    func testCategoryFilterResolvesSlugsAndGroupsAnd() {
        let alpha = skill("Alpha", tags: ["swift"]), beta = skill("Beta", tags: ["docs"])
        let category = Pensieve.Category(name: "One")
        category.skillSlugs = [alpha.directoryName]

        var filter = SkillListFilter(categoryIDs: [category.id])
        XCTAssertEqual(apply([alpha, beta], filter: filter, categories: [category]).map(\.name), ["Alpha"])
        filter.tags = ["docs"]
        XCTAssertTrue(apply([alpha, beta], filter: filter, categories: [category]).isEmpty)
    }

    func testSearchMatchesNameDescriptionTagsTrimmedCaseInsensitive() {
        let name = skill("Needle Name")
        let description = skill("Description", description: "Has NEEDLE text")
        let tag = skill("Tag", tags: ["NeedleTag"])
        let other = skill("Other")
        let spec = SkillListSpec(search: "  needle ")

        XCTAssertEqual(SkillListQuery.apply([name, description, tag, other], spec: spec,
                                            deployments: SkillListDeployments(deployIndex: .empty, localAgents: []),
                                            categories: []).map(\.name),
                       ["Description", "Needle Name", "Tag"])
    }

    func testFilterIsActive() {
        XCTAssertFalse(SkillListFilter().isActive)
        XCTAssertTrue(SkillListFilter(deploy: .deployed).isActive)
        XCTAssertTrue(SkillListFilter(source: .gitHub).isActive)
        XCTAssertTrue(SkillListFilter(tags: ["swift"]).isActive)
        XCTAssertTrue(SkillListFilter(categoryIDs: [UUID()]).isActive)
    }

    func testStaleTagAndCategorySelectionsAreIgnored() {
        let alpha = skill("Alpha", tags: ["swift"]), beta = skill("Beta")
        let stale = SkillListFilter(tags: ["missing"], categoryIDs: [UUID()])
        XCTAssertEqual(apply([alpha, beta], filter: stale).count, 2)

        let mixed = SkillListFilter(tags: ["missing", "swift"])
        XCTAssertEqual(apply([alpha, beta], filter: mixed).map(\.name), ["Alpha"])
    }

    func testPrunedDropsUnknownTagsAndCategories() {
        let liveID = UUID(), staleID = UUID()
        let filter = SkillListFilter(deploy: .deployed, source: .gitHub,
                                     tags: ["live", "stale"], categoryIDs: [liveID, staleID])
        let pruned = filter.pruned(liveTags: ["live"], liveCategoryIDs: [liveID])

        XCTAssertEqual(pruned.deploy, .deployed)
        XCTAssertEqual(pruned.source, .gitHub)
        XCTAssertEqual(pruned.tags, ["live"])
        XCTAssertEqual(pruned.categoryIDs, [liveID])
        XCTAssertFalse(SkillListFilter(tags: ["stale"]).pruned(liveTags: [], liveCategoryIDs: []).isActive)
    }

    private func skill(_ name: String, description: String = "", tags: [String] = []) -> Skill {
        Skill(name: name, skillDescription: description, tags: tags, directoryName: name.lowercased())
    }

    private func apply(_ skills: [Skill], filter: SkillListFilter,
                       deployments: SkillListDeployments = SkillListDeployments(deployIndex: .empty, localAgents: []),
                       categories: [Pensieve.Category] = []) -> [Skill] {
        SkillListQuery.apply(skills, spec: SkillListSpec(filter: filter),
                             deployments: deployments, categories: categories)
    }

    private func remoteMachine(
        id: String, agents: [PlatformTarget],
        userDeploys: [(String, PlatformTarget)] = [],
        projectDeploys: [(String, PlatformTarget)] = []
    ) -> MachineState {
        MachineState(
            schemaVersion: 1, machineID: id, name: id, appVersion: "1.0", publishedAt: Date(),
            agents: agents.map(\.rawValue), projects: [],
            userDeploys: userDeploys.map { MachineStateUserDeploy(slug: $0.0, platform: $0.1.rawValue) },
            projectDeploys: projectDeploys.map {
                MachineStateProjectDeploy(slug: $0.0, platform: $0.1.rawValue, projectKey: "k")
            }
        )
    }

    private func record(slug: String, scope: String, key: String?) -> DeployStateRecord {
        DeployStateRecord(slug: slug, platform: PlatformTarget.claudeCode.rawValue, scope: scope,
                          projectIdentityKey: key, artifactPath: "/\(slug)", recordedAt: "2026-09-07T00:00:00Z")
    }
}
