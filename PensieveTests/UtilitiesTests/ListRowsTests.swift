import XCTest
@testable import Pensieve

final class ListRowsTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "America/Chicago")!
        value.locale = Locale(identifier: "en_US")
        return value
    }

    func testSkillRowGlyphDateAndPlaceholders() {
        let skill = Skill(name: "Alpha", directoryName: "alpha")
        skill.installedOrigin = origin()
        skill.createdAt = date(2026, 9, 7, 11, 31)
        skill.updatedAt = date(2026, 9, 8, 10, 0)
        let dates = sampleDates(), deployments = SkillListDeployments(deployIndex: .empty, localAgents: [.claudeCode])

        var row = ListRows.skill(skill, deployments: deployments, sortKey: .created, isConflicted: false, dates: dates)
        XCTAssertNil(row.glyph)
        XCTAssertEqual(row.trailingText, "Yesterday")
        XCTAssertEqual(row.line2, "No description")
        XCTAssertNil(row.line3)
        XCTAssertEqual(row.marks?.summary, "Not deployed to any agent")

        skill.updateAvailable = true
        row = ListRows.skill(skill, deployments: deployments, sortKey: .updated, isConflicted: false, dates: dates)
        XCTAssertEqual(row.glyph, .updateAvailable)
        XCTAssertEqual(row.trailingText, "10:00\u{202F}AM")
    }

    func testSkillRowConflictTakesGlyphSlot() {
        let skill = Skill(name: "Alpha", directoryName: "alpha")
        skill.installedOrigin = origin()
        skill.updateAvailable = true
        let empty = SkillListDeployments(deployIndex: .empty, localAgents: [])
        XCTAssertEqual(ListRows.skill(skill, deployments: empty, sortKey: .name,
                                      isConflicted: true, dates: sampleDates()).glyph, .conflict)
    }

    func testAFailedCheckWithdrawsTheUpdateGlyph() {
        let skill = Skill(name: "Alpha", directoryName: "alpha")
        skill.installedOrigin = origin()
        skill.updateAvailable = true
        skill.checkError = "offline"
        let empty = SkillListDeployments(deployIndex: .empty, localAgents: [])
        XCTAssertNil(ListRows.skill(skill, deployments: empty, sortKey: .name,
                                    isConflicted: false, dates: sampleDates()).glyph)
        skill.checkError = nil
        XCTAssertEqual(ListRows.skill(skill, deployments: empty, sortKey: .name,
                                      isConflicted: false, dates: sampleDates()).glyph, .updateAvailable)
    }

    func testProjectRowAbbreviatesHomeAndCountsSkills() {
        let project = Project(name: "Pensieve", path: "/Users/k/Projects/pensieve")
        project.identityKey = "key"
        project.identityKind = ProjectIdentity.Kind.remote.rawValue
        let index = DeployIndex(records: [
            record(slug: "alpha", key: "key", path: "/a"),
            record(slug: "beta", key: "key", path: "/b")
        ])
        let row = ListRows.project(project, deployIndex: index, homeDirectory: "/Users/k")

        XCTAssertEqual(row.trailingText, "2 skills")
        XCTAssertEqual(row.line2, "~/Projects/pensieve")
        XCTAssertEqual(row.line3, "key")
        XCTAssertTrue(row.line2TruncatesMiddle)
    }

    func testKeylessProjectRowCountsRecordedSkillsByPath() {
        let project = Project(name: "Keyless", path: "/checkout")
        let index = DeployIndex(records: [DeployStateRecord(slug: "alpha", platform: "codex", scope: "project",
            projectIdentityKey: nil, artifactPath: "/checkout/agents/alpha.md", recordedAt: "original")])
        let row = ListRows.project(project, deployIndex: index, homeDirectory: "/Users/k")
        XCTAssertEqual(row.trailingText, "1 skill")
        XCTAssertEqual(row.line2, "/checkout")
    }

    func testProjectRowUnavailableIndexSaysSo() {
        let project = Project(name: "Pensieve", path: "/tmp/pensieve")

        XCTAssertEqual(ListRows.project(project, deployIndex: .unavailable,
                                        homeDirectory: "/Users/k").trailingText,
                       "Deploy state unavailable")
    }

    func testAbbreviatePathRejectsPrefixTrap() {
        XCTAssertEqual(ListRows.abbreviatePath("/Users/kk/y", homeDirectory: "/Users/k"), "/Users/kk/y")
        XCTAssertEqual(ListRows.abbreviatePath("/Volumes/X/y", homeDirectory: "/Users/k"), "/Volumes/X/y")
        XCTAssertEqual(ListRows.abbreviatePath("/Users/k", homeDirectory: "/Users/k"), "~")
        XCTAssertEqual(ListRows.abbreviatePath("/Users/k/a/../b", homeDirectory: "/Users/k"), "~/a/../b")
        XCTAssertEqual(
            ListRows.abbreviatePath("/Users/k/../../Volumes/X", homeDirectory: "/Users/k"),
            "/Users/k/../../Volumes/X"
        )
    }

    func testHomeContainmentIsPureLexicalForPrivateAndTildePaths() {
        let missing = "pensieve-missing-" + UUID().uuidString

        XCTAssertEqual(HomePath.normalizedAbbreviation("/private/tmp", homeDirectory: "/private"), "~/tmp")
        XCTAssertEqual(
            HomePath.normalizedAbbreviation("/private/" + missing, homeDirectory: "/private"),
            "~/" + missing
        )
        XCTAssertEqual(
            HomePath.normalizedAbbreviation("/Users/k//Projects/", homeDirectory: "/Users/k/"),
            "~/Projects"
        )
        XCTAssertNil(
            HomePath.normalizedAbbreviation("~/Projects", homeDirectory: PathConstants.homeDirectory)
        )
    }

    func testCategoryRowNamesCountsAndUnregisteredPlaceholder() {
        let project = Project(name: "Pensieve", path: "/tmp/pensieve")
        project.identityKey = "known"
        let skill = Skill(name: "Alpha", directoryName: "alpha")
        let category = Category(name: "Tools")
        category.projectKeys = ["known"]
        category.skillSlugs = ["alpha"]

        var row = ListRows.category(category, projects: [project], skills: [skill])
        XCTAssertEqual(row.trailingText, "1 project · 1 skill")
        XCTAssertEqual(row.line2, "Pensieve")
        XCTAssertEqual(row.line3, "Alpha")

        category.projectKeys = ["missing"]
        category.skillSlugs = ["remote-slug"]
        row = ListRows.category(category, projects: [project], skills: [skill])
        XCTAssertEqual(row.line2, "Not registered on this Mac")
        XCTAssertEqual(row.line3, "remote-slug")
    }

    func testTagRowHasNoThirdLine() {
        let alpha = Skill(name: "Alpha", tags: ["swift"], directoryName: "alpha")
        let row = ListRows.tag("swift", skills: [alpha])

        XCTAssertEqual(row.trailingText, "1 skill")
        XCTAssertEqual(row.line2, "Alpha")
        XCTAssertNil(row.line3)
    }

    func testMachineRowThisMacAgentsAndDeployCounts() {
        let published = date(2026, 9, 8, 10, 0)
        let dates = ListDates(now: date(2026, 9, 8, 12, 0), calendar: calendar,
                              locale: Locale(identifier: "en_US"))
        var state = machineState(
            publishedAt: published,
            agents: [PlatformTarget.claudeCode.rawValue, "z\u{200B}ed"],
            projects: [MachineStateProject(identityKey: "key", kind: "remote", name: "Project")],
            userDeploys: [MachineStateUserDeploy(slug: "alpha", platform: "codex"),
                          MachineStateUserDeploy(slug: "alpha", platform: "claudeCode")],
            projectDeploys: []
        )
        var row = ListRows.machine(state, isThisMac: true, dates: dates)
        XCTAssertEqual(row.title, "mini (This Mac)")
        XCTAssertEqual(row.line2, "Claude Code, zed")
        XCTAssertEqual(row.line3, "1 skill for every project · 0 for one project")

        state = machineState(
            publishedAt: published,
            projectDeploys: [MachineStateProjectDeploy(slug: "alpha", platform: "codex", projectKey: "a"),
                             MachineStateProjectDeploy(slug: "beta", platform: "codex", projectKey: "b")]
        )
        row = ListRows.machine(state, isThisMac: false, dates: dates)
        XCTAssertEqual(row.line3, "0 skills for every project · 2 for one project")
    }

    func testMachineSearchUsesTheSanitizedPublishedName() {
        let state = MachineState(
            schemaVersion: 1, machineID: "5A9C2E31-8F04-4D2B-9C61-0B7A43F1D002",
            name: "M\u{200B}ac", appVersion: "test", publishedAt: Date(),
            agents: [], projects: [], userDeploys: [], projectDeploys: []
        )

        XCTAssertTrue(ListRows.machineMatchesSearch(state, query: "mac"))
    }

    func testMachineRowSanitizesPublishedNameBeforeAddingThisMacSuffix() {
        let dates = ListDates(now: date(2026, 9, 8, 12, 0), calendar: calendar,
                              locale: Locale(identifier: "en_US"))
        var state = machineState(publishedAt: date(2026, 9, 8, 10, 0))
        state = MachineState(
            schemaVersion: state.schemaVersion, machineID: state.machineID,
            name: "\n\u{200F}" + String(repeating: "M", count: 100), appVersion: state.appVersion,
            publishedAt: state.publishedAt, agents: state.agents, projects: state.projects,
            userDeploys: state.userDeploys, projectDeploys: state.projectDeploys
        )

        let row = ListRows.machine(state, isThisMac: true, dates: dates)

        XCTAssertEqual(row.title.count, 91)
        XCTAssertTrue(row.title.hasSuffix("… (This Mac)"))
        XCTAssertFalse(row.title.contains("\n"))
        XCTAssertFalse(row.title.contains("\u{200F}"))
    }

    func testSubtitleForms() {
        XCTAssertEqual(ListSubtitle.text(total: 0, shown: 0, singular: "skill", plural: "skills"), "No skills")
        XCTAssertEqual(ListSubtitle.text(total: 1, shown: 1, singular: "category", plural: "categories"),
                       "1 category")
        XCTAssertEqual(ListSubtitle.text(total: 4, shown: 2, singular: "skill", plural: "skills"), "2 of 4 skills")
        XCTAssertEqual(ListSubtitle.text(total: 4, shown: 4, singular: "skill", plural: "skills"), "4 skills")
    }

    func testMailStyleDates() {
        let dates = ListDates(now: date(2026, 9, 8, 12, 0), calendar: calendar,
                              locale: Locale(identifier: "en_US"))

        XCTAssertEqual(dates.mailStyle(date(2026, 9, 8, 11, 31)), "11:31\u{202F}AM")
        XCTAssertEqual(dates.mailStyle(date(2026, 9, 7, 16, 0)), "Yesterday")
        XCTAssertEqual(dates.mailStyle(date(2026, 9, 5, 16, 0)), "9/5/26")
    }

    func testLineTitlesPerSection() {
        XCTAssertEqual(ListLineTitles.titles(for: .skills).line2, "Show Deployments")
        XCTAssertEqual(ListLineTitles.titles(for: .skills).line3, "Show Description")
        XCTAssertEqual(ListLineTitles.titles(for: .projects).line3, "Show Identity")
        XCTAssertEqual(ListLineTitles.titles(for: .categories).line3, "Show Skills")
        XCTAssertEqual(ListLineTitles.titles(for: .machines).line3, "Show Deployments")
        XCTAssertEqual(ListLineTitles.titles(for: .tags).line2, "Show Skills")
        XCTAssertNil(ListLineTitles.titles(for: .tags).line3)
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func origin() -> InstalledOrigin {
        InstalledOrigin(repo: "https://github.com/example/skills", path: "alpha", ref: "main",
                        installedCommit: "commit", installedTree: "tree", contentHash: "hash",
                        installedAt: Date(), updatedAt: Date())
    }

    private func record(slug: String, key: String, path: String) -> DeployStateRecord {
        DeployStateRecord(slug: slug, platform: PlatformTarget.claudeCode.rawValue, scope: "project",
                          projectIdentityKey: key, artifactPath: path, recordedAt: "2026-09-07T00:00:00Z")
    }

    private func sampleDates() -> ListDates {
        ListDates(now: date(2026, 9, 8, 12, 0), calendar: calendar, locale: Locale(identifier: "en_US"))
    }

    private func skillRow(_ name: String, slug: String? = nil,
                          deployments: SkillListDeployments, dates: ListDates) -> ListRowModel {
        ListRows.skill(Skill(name: name, directoryName: slug ?? name.lowercased()),
                       deployments: deployments, sortKey: .name, isConflicted: false, dates: dates)
    }

    private func deployRecord(_ slug: String, _ platform: String, scope: String) -> DeployStateRecord {
        DeployStateRecord(slug: slug, platform: platform, scope: scope, projectIdentityKey: nil,
                          artifactPath: "/\(scope)/\(slug)/\(platform)", recordedAt: "2026-09-07T00:00:00Z")
    }

    private func remoteMachine(
        id: String, name: String, agents: [String],
        userDeploys: [(String, String)] = [], projectDeploys: [(String, String)] = []
    ) -> MachineState {
        MachineState(schemaVersion: 1, machineID: id, name: name, appVersion: "1.0",
                     publishedAt: date(2026, 9, 8, 10, 0), agents: agents, projects: [],
                     userDeploys: userDeploys.map { MachineStateUserDeploy(slug: $0.0, platform: $0.1) },
                     projectDeploys: projectDeploys.map {
                         MachineStateProjectDeploy(slug: $0.0, platform: $0.1, projectKey: "k")
                     })
    }

    private func machineState(
        publishedAt: Date, agents: [String] = [], projects: [MachineStateProject] = [],
        userDeploys: [MachineStateUserDeploy] = [], projectDeploys: [MachineStateProjectDeploy] = []
    ) -> MachineState {
        MachineState(schemaVersion: 1, machineID: "machine", name: "mini", appVersion: "1.0",
                     publishedAt: publishedAt, agents: agents, projects: projects,
                     userDeploys: userDeploys, projectDeploys: projectDeploys)
    }
}

extension ListRowsTests {
    func testSkillRowMarksAreSolidForAgentsOnAnyMacAndFaintForTheRest() {
        let dates = sampleDates(), localID = "local-mac-id"
        let index = DeployIndex(records: [
            deployRecord("alpha", PlatformTarget.claudeCode.rawValue, scope: "user"),
            deployRecord("alpha", PlatformTarget.codex.rawValue, scope: "project"),
            deployRecord("alpha", PlatformTarget.openClaw.rawValue, scope: "user"),
            deployRecord("alpha", "future-agent", scope: "user"),
            deployRecord("beta", PlatformTarget.openClaw.rawValue, scope: "user"),
            deployRecord("beta", "future-agent", scope: "user")
        ])
        let ownStale = remoteMachine(
            id: localID, name: "This Stale Mac",
            agents: [PlatformTarget.hermes.rawValue, PlatformTarget.claudeCode.rawValue],
            userDeploys: [("beta", PlatformTarget.claudeCode.rawValue), ("beta", PlatformTarget.hermes.rawValue)]
        )
        let remote = remoteMachine(
            id: "remote-mac-id", name: "studio",
            agents: [PlatformTarget.antigravity.rawValue, PlatformTarget.cursor.rawValue, "unknown-agent"],
            userDeploys: [("gamma", PlatformTarget.antigravity.rawValue), ("beta", "unknown-agent")],
            projectDeploys: [("alpha", PlatformTarget.cursor.rawValue)]
        )
        let deployments = SkillListDeployments(deployIndex: index, localAgents: [.codex, .claudeCode],
                                               machineStates: [ownStale, remote], localMachineID: localID)
        let alpha = skillRow("Alpha", deployments: deployments, dates: dates)
        let beta = skillRow("Beta", deployments: deployments, dates: dates)
        let gamma = skillRow("Gamma", deployments: deployments, dates: dates)
        let expected: [PlatformTarget] = [.claudeCode, .cursor, .codex, .antigravity]
        XCTAssertEqual(alpha.marks?.slots.map(\.platform), expected)
        XCTAssertEqual(beta.marks?.slots.map(\.platform), expected)
        XCTAssertEqual(gamma.marks?.slots.map(\.platform), expected)
        XCTAssertEqual(alpha.marks?.slots.map(\.isDeployed), [true, true, true, false])
        XCTAssertEqual(alpha.marks?.summary, "Deployed to Claude Code, Cursor, and Codex")
        XCTAssertEqual(beta.marks?.slots.map(\.isDeployed), [false, false, false, false])
        XCTAssertEqual(beta.marks?.summary, "Not deployed to any agent")
        XCTAssertEqual(gamma.marks?.slots.map(\.isDeployed), [false, false, false, true])
        XCTAssertEqual(gamma.marks?.summary, "Deployed to Antigravity")
        let noSlots = skillRow("Alpha", deployments: SkillListDeployments(deployIndex: index, localAgents: []),
                               dates: dates)
        XCTAssertEqual(noSlots.marks?.slots, [])
        XCTAssertEqual(noSlots.marks?.summary, "Not deployed to any agent")
    }

    func testSkillRowNamesTheMacsThatHaveItOnlyWhenAnotherMacIsKnown() {
        let dates = sampleDates(), localID = "local-id", claude = PlatformTarget.claudeCode.rawValue
        let index = DeployIndex(records: [deployRecord("alpha", claude, scope: "project")])
        let ownStale = remoteMachine(id: localID, name: "My Stale Local", agents: [claude],
                                     userDeploys: [("alpha", claude), ("stale-only", claude)])
        let studio = remoteMachine(id: "z-studio", name: "studio", agents: [claude], userDeploys: [("alpha", claude)])
        let dirtyMini = remoteMachine(id: "a-mini", name: "\n\u{200B}mini\t", agents: [claude],
                                      userDeploys: [("alpha", claude), ("off-roster", PlatformTarget.openClaw.rawValue)])
        let dupMini = remoteMachine(id: "b-mini", name: "mini", agents: [claude], userDeploys: [("alpha", claude)])
        let blank = remoteMachine(id: "c-blank", name: "  \u{200B}\n", agents: [claude], userDeploys: [("alpha", claude)])
        let multiMac = SkillListDeployments(deployIndex: index, localAgents: [.claudeCode],
                                            machineStates: [ownStale, studio, dirtyMini, dupMini, blank],
                                            localMachineID: localID)
        let alpha = skillRow("Alpha", deployments: multiMac, dates: dates)
        XCTAssertEqual(alpha.line3, "This Mac, Mac, mini, mini, studio")
        XCTAssertEqual(alpha.line3MacNames, ["This Mac", "Mac", "mini", "mini", "studio"])
        for slug in ["stale-only", "off-roster"] {
            let row = skillRow(slug, slug: slug, deployments: multiMac, dates: dates)
            XCTAssertEqual(row.line3, "Not deployed")
            XCTAssertNil(row.line3MacNames)
        }
        for single in [
            SkillListDeployments(deployIndex: index, localAgents: [.claudeCode], machineStates: [],
                                 localMachineID: localID),
            SkillListDeployments(deployIndex: index, localAgents: [.claudeCode], machineStates: [ownStale],
                                 localMachineID: localID),
            SkillListDeployments(deployIndex: index, localAgents: [.claudeCode], machineStates: [studio],
                                 localMachineID: nil)
        ] {
            let row = skillRow("Alpha", deployments: single, dates: dates)
            XCTAssertNil(row.line3)
            XCTAssertNil(row.line3MacNames)
        }
    }

    func testSkillRowShowsTheDateOnlyInADateSortAndNoGitHubMark() {
        let skill = Skill(name: "Alpha", directoryName: "alpha")
        skill.installedOrigin = origin()
        skill.createdAt = date(2026, 9, 7, 11, 31)
        skill.updatedAt = date(2026, 9, 8, 10, 0)
        let dates = sampleDates(), deployments = SkillListDeployments(deployIndex: .empty, localAgents: [.claudeCode])
        let byName = ListRows.skill(skill, deployments: deployments, sortKey: .name, isConflicted: false, dates: dates)
        XCTAssertNil(byName.trailingText)
        XCTAssertNil(byName.glyph)
        let byCreated = ListRows.skill(skill, deployments: deployments, sortKey: .created, isConflicted: false, dates: dates)
        XCTAssertEqual(byCreated.trailingText, "Yesterday")
        XCTAssertNil(byCreated.glyph)
        let byUpdated = ListRows.skill(skill, deployments: deployments, sortKey: .updated, isConflicted: false, dates: dates)
        XCTAssertEqual(byUpdated.trailingText, "10:00\u{202F}AM")
        XCTAssertNil(byUpdated.glyph)
        skill.updateAvailable = true
        let withUpdate = ListRows.skill(skill, deployments: deployments, sortKey: .name, isConflicted: false, dates: dates)
        XCTAssertNil(withUpdate.trailingText)
        XCTAssertEqual(withUpdate.glyph, .updateAvailable)
        XCTAssertEqual(withUpdate.glyph?.accessibilityLabel, "From GitHub; update available")
        XCTAssertEqual(ListRows.skill(skill, deployments: deployments, sortKey: .name,
                                      isConflicted: true, dates: dates).glyph, .conflict)
    }

    func testSkillRowWithUnreadableDeployStateSaysSoUnderTheDescriptionAndDrawsNoMarks() {
        let skill = Skill(name: "Alpha", skillDescription: "Helpful skill", directoryName: "alpha")
        let dates = sampleDates(), claude = PlatformTarget.claudeCode.rawValue
        let remote = remoteMachine(id: "mini-id", name: "mini", agents: [claude], userDeploys: [("alpha", claude)])
        for deployments in [
            SkillListDeployments(deployIndex: .unavailable, localAgents: [.claudeCode, .codex],
                                 machineStates: [remote], localMachineID: "local-id"),
            SkillListDeployments(deployIndex: .unavailable, localAgents: [.claudeCode],
                                 machineStates: [], localMachineID: nil)
        ] {
            let row = ListRows.skill(skill, deployments: deployments, sortKey: .name, isConflicted: false, dates: dates)
            XCTAssertEqual(row.line2, "Helpful skill")
            XCTAssertEqual(row.line3, "Deploy state unavailable")
            XCTAssertNil(row.line3MacNames)
            XCTAssertEqual(row.marks?.slots, [])
            XCTAssertEqual(row.marks?.summary, "Deploy state unavailable")
        }
    }
}
