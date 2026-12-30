import AppKit
import SwiftData
import SwiftUI
import XCTest
@testable import Pensieve

@MainActor
final class SkillRowHostTests: XCTestCase {
    func testNarrowingTheRowEndsTheMacNamesWithACountAndNeverCutsAName() throws {
        let localID = "local-id"
        let index = DeployIndex(records: [
            DeployStateRecord(slug: "alpha", platform: PlatformTarget.claudeCode.rawValue, scope: "user",
                              projectIdentityKey: nil, artifactPath: "/alpha", recordedAt: "2026-09-07T00:00:00Z")
        ])
        let remotes = [
            machine(id: "m1", name: "alpha-mac", slug: "alpha"),
            machine(id: "m2", name: "\u{200B}mini\n", slug: "alpha"),
            machine(id: "m3", name: "studio-box", slug: "alpha")
        ]
        let deployments = SkillListDeployments(
            deployIndex: index,
            localAgents: [.claudeCode],
            machineStates: remotes,
            localMachineID: localID
        )
        let skill = Skill(name: "Alpha", skillDescription: "Short description", directoryName: "alpha")
        let dates = ListDates(now: Date(timeIntervalSince1970: 1_788_800_000))
        let model = ListRows.skill(skill, deployments: deployments, sortKey: .name, isConflicted: false, dates: dates)
        let cleanedNames = try XCTUnwrap(model.line3MacNames)
        XCTAssertEqual(cleanedNames, ["This Mac", "alpha-mac", "mini", "studio-box"])

        let fullLine = cleanedNames.joined(separator: ", ")
        let font = NSFont.preferredFont(forTextStyle: .subheadline)
        let fullTextWidth = ceil((fullLine as NSString).size(withAttributes: [.font: font]).width)
        let horizontalPadding = Spacing.xs * 2
        let exactFitRowWidth = fullTextWidth + horizontalPadding

        let fitting = mountRow(model, width: exactFitRowWidth)
        XCTAssertTrue(drawnStrings(in: fitting.host).contains(fullLine),
                      "At exact fit width \(exactFitRowWidth), all names must draw: \(drawnStrings(in: fitting.host))")

        let oneStepNarrower = mountRow(model, width: exactFitRowWidth - 2)
        let narrowerStrings = drawnStrings(in: oneStepNarrower.host)
        XCTAssertFalse(narrowerStrings.contains(fullLine),
                       "One step narrower must stop drawing all names: \(narrowerStrings)")
        let overflowLine = try XCTUnwrap(narrowerStrings.first { $0.contains(" + ") && $0.hasSuffix(" more") },
                                         "Expected '+ N more' line, got: \(narrowerStrings)")
        let parts = overflowLine.components(separatedBy: " + ")
        XCTAssertEqual(parts.count, 2, "Overflow line should split into names and count: \(overflowLine)")
        let shownNames = parts[0].components(separatedBy: ", ")
        let remaining = try XCTUnwrap(Int(parts[1].replacingOccurrences(of: " more", with: "")))
        XCTAssertEqual(shownNames, Array(cleanedNames.prefix(shownNames.count)),
                       "Only whole cleaned names may appear before '+ N more'")
        XCTAssertEqual(shownNames.count + remaining, cleanedNames.count,
                       "Shown names plus '+ N more' count must equal total Macs")

        let firstWithCount = "\(cleanedNames[0]) + \(cleanedNames.count - 1) more"
        let firstWithCountWidth = ceil((firstWithCount as NSString).size(withAttributes: [.font: font]).width)
        let tooNarrowForFirst = mountRow(model, width: max(40, firstWithCountWidth + horizontalPadding - 4))
        let countOnlyStrings = drawnStrings(in: tooNarrowForFirst.host)
        XCTAssertTrue(countOnlyStrings.contains("\(cleanedNames.count) Macs"),
                      "When even the first name cannot fit beside the count, draw count alone: \(countOnlyStrings)")
    }

    func testNarrowestRowKeepsItsHeightWithEveryMarkAndTheBadgeWhole() throws {
        let now = Date(timeIntervalSince1970: 1_788_800_000), dates = ListDates(now: now)
        let skill = Skill(name: "A Long Skill Name That Gives Way First",
                          skillDescription: "Description line", directoryName: "alpha")
        skill.updatedAt = now.addingTimeInterval(-86_400)
        let index = DeployIndex(records: [
            DeployStateRecord(slug: "alpha", platform: PlatformTarget.claudeCode.rawValue, scope: "user",
                              projectIdentityKey: nil, artifactPath: "/alpha", recordedAt: "2026-09-07T00:00:00Z")
        ])
        let remote = machine(id: "m1", name: "mini", slug: "alpha")
        let allSeven = SkillListDeployments(deployIndex: index, localAgents: PlatformTarget.allCases,
                                            machineStates: [remote], localMachineID: "local-id")
        let singleAgent = SkillListDeployments(deployIndex: index, localAgents: [.claudeCode],
                                               machineStates: [remote], localMachineID: "local-id")
        let crowdedModel = ListRows.skill(skill, deployments: allSeven, sortKey: .updated,
                                          isConflicted: true, dates: dates)
        let simpleModel = ListRows.skill(skill, deployments: singleAgent, sortKey: .name,
                                         isConflicted: false, dates: dates)

        for width in [CGFloat(220), CGFloat(188)] {
            let crowded = mountRow(crowdedModel, width: width)
            let simple = mountRow(simpleModel, width: width)
            XCTAssertEqual(crowded.host.fittingSize.height, simple.host.fittingSize.height, accuracy: 0.5,
                           "Narrow 7-agent conflicted date row at \(width)pt must match simple row height")
            try assertMarksAndConflictBadgeWhole(in: crowded.host, width: width)
        }
    }

    func testEachSavedViewChoiceHidesItsOwnPartOfTheRow() async throws {
        let defaults = try isolatedDefaults("viewChoices")
        let fixture = try await mountSkillList(defaults: defaults, description: "Clear description")
        func renderedMarkCount() -> Int {
            RenderedViewTestSupport.values(in: fixture.host).compactMap { $0 as? Image }
                .filter(Self.isPlatformMarkImage).count
        }
        func renderedStrings() -> [String] { drawnStrings(in: fixture.host) }

        await TestWait.until(
            timeout: .seconds(5),
            failureMessage: "With both View choices on, row shows description and Macs line",
            diagnostics: { "marks=\(renderedMarkCount()) strings=\(renderedStrings())" },
            {
                let strings = renderedStrings()
                return strings.contains("Clear description") && strings.contains("This Mac, mini")
            }
        )
        XCTAssertEqual(renderedMarkCount(), 2, "Both View choices on must show both agent marks")
        let axLabels = accessibilityLabels(in: fixture.host)
        if !axLabels.isEmpty {
            XCTAssertTrue(axLabels.contains { $0.contains("Deployed to Claude Code") },
                          "Spoken sentence must appear in row accessibility text: \(axLabels)")
        }

        defaults.set(false, forKey: ListPreferenceKeys.showsLine2(.skills))
        await TestWait.until(
            timeout: .seconds(5),
            failureMessage: "Turning off Show Deployments hides Macs line",
            diagnostics: { "marks=\(renderedMarkCount()) strings=\(renderedStrings())" },
            { !renderedStrings().contains("This Mac, mini") }
        )
        XCTAssertEqual(renderedMarkCount(), 0, "Turning off Show Deployments must remove the marks")
        XCTAssertTrue(renderedStrings().contains("Clear description"),
                      "Turning off Show Deployments must keep the description")

        defaults.set(true, forKey: ListPreferenceKeys.showsLine2(.skills))
        defaults.set(false, forKey: ListPreferenceKeys.showsLine3(.skills))
        await TestWait.until(
            timeout: .seconds(5),
            failureMessage: "Turning off Show Description hides description",
            diagnostics: { "marks=\(renderedMarkCount()) strings=\(renderedStrings())" },
            { !renderedStrings().contains("Clear description") }
        )
        XCTAssertEqual(renderedMarkCount(), 2, "Turning off Show Description must keep the marks")
        XCTAssertTrue(renderedStrings().contains("This Mac, mini"),
                      "Turning off Show Description must keep the Macs line")
    }
}

private extension SkillRowHostTests {
    func assertMarksAndConflictBadgeWhole(in host: NSHostingView<AnyView>, width: CGFloat) throws {
        let rowBounds = CGRect(origin: .zero, size: CGSize(width: width, height: host.fittingSize.height))
        let layouts = RenderedViewTestSupport.layoutValues(in: host)
        let markFrames = layouts.compactMap { entry -> CGRect? in
            guard let image = entry.value as? Image, Self.isPlatformMarkImage(image),
                  let frame = entry.frame else { return nil }
            return frame
        }
        XCTAssertEqual(markFrames.count, PlatformTarget.allCases.count, "All seven agent marks must be rendered")
        for frame in markFrames {
            XCTAssertEqual(frame.width, SkillRowMarksView.markSize, accuracy: 0.5)
            XCTAssertEqual(frame.height, SkillRowMarksView.markSize, accuracy: 0.5)
            XCTAssertTrue(rowBounds.insetBy(dx: -0.5, dy: -0.5).contains(frame),
                          "Mark frame \(frame) must stay inside row bounds \(rowBounds)")
        }
        let sortedMarks = markFrames.sorted { $0.minX < $1.minX }
        for (left, right) in zip(sortedMarks, sortedMarks.dropFirst()) {
            XCTAssertLessThanOrEqual(left.maxX, right.minX + 0.5, "Marks must not overlap")
        }

        let unconstrained = NSHostingView(rootView: Image(systemName: "exclamationmark.triangle.fill")
            .font(.subheadline))
        let expectedBadgeSize = unconstrained.fittingSize
        let badgeFrame = try XCTUnwrap(layouts.compactMap { entry -> CGRect? in
            guard (entry.value as? Image) == Image(systemName: "exclamationmark.triangle.fill"),
                  let frame = entry.frame else { return nil }
            return frame
        }.first, "Conflict badge must be rendered")
        XCTAssertEqual(badgeFrame.width, expectedBadgeSize.width, accuracy: 1)
        XCTAssertEqual(badgeFrame.height, expectedBadgeSize.height, accuracy: 1)
        XCTAssertTrue(rowBounds.insetBy(dx: -0.5, dy: -0.5).contains(badgeFrame),
                      "Conflict badge \(badgeFrame) must stay inside row bounds \(rowBounds)")
    }

    func mountSkillList(defaults: UserDefaults, description: String) async throws -> LibraryFenceFixture {
        let fixture = try LibraryFenceFixture(defaults: defaults, detectedAgents: [.claudeCode, .codex])
        addTeardownBlock { @MainActor in await fixture.close() }
        await fixture.runtime.bootstrapTask.value
        let skill = Skill(name: "Toggle Skill", skillDescription: description, directoryName: "toggle-skill")
        _ = try fixture.runtime.library.skillStore.createSkill(name: skill.name, description: description, body: "Body")
        let context = fixture.runtime.container.mainContext
        context.insert(skill)
        try context.save()
        try fixture.runtime.platformVM.deployStateStore.upsert(DeployStateRecord(
            slug: skill.directoryName, platform: PlatformTarget.claudeCode.rawValue, scope: "user",
            projectIdentityKey: nil, artifactPath: "/toggle-skill", recordedAt: "2026-09-07T00:00:00Z"
        ))
        fixture.runtime.platformVM.refreshDeployIndex()
        let remote = machine(id: "mini-id", name: "mini", slug: skill.directoryName)
        fixture.host.rootView = AnyView(
            NavigationStack {
                SkillListView(
                    searchText: .constant(""), platformVM: fixture.runtime.platformVM,
                    syncModel: fixture.runtime.syncModel, selectedSkills: .constant([]),
                    library: fixture.runtime.library, filter: .constant(SkillListFilter()),
                    machineStates: [remote], localMachineID: "local-id",
                    updateNoticeCount: 0, onOpenUpdates: {}
                )
            }
            .defaultAppStorage(defaults)
            .environment(fixture.runtime)
            .modelContainer(fixture.runtime.container)
        )
        return fixture
    }

    func mountRow(_ model: ListRowModel, width: CGFloat) -> (host: NSHostingView<AnyView>, window: NSWindow) {
        let host = NSHostingView(rootView: AnyView(
            ListRowView(model: model)
                .frame(width: width, alignment: .leading)
        ))
        let height = max(80, host.fittingSize.height)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentView = host
        window.orderFront(nil)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in
            host.rootView = AnyView(EmptyView())
            window.contentView = nil
            window.close()
        }
        return (host, window)
    }

    static let platformMarkImages: [Image] = PlatformTarget.allCases.map { platform in
        switch PlatformBrand.tile(for: platform).mark {
        case let .asset(name): Image(name).renderingMode(.template).resizable()
        case let .symbol(name): Image(systemName: name).resizable()
        }
    }

    static func isPlatformMarkImage(_ image: Image) -> Bool {
        platformMarkImages.contains(image)
    }

    func drawnStrings(in root: NSView) -> [String] {
        RenderedViewTestSupport.values(in: root)
            .compactMap { $0 as? Text }
            .flatMap(RenderedViewTestSupport.strings)
    }

    func accessibilityLabels(in root: NSView) -> [String] {
        var labels: [String] = []
        func walk(_ element: Any) {
            if let ax = element as? NSAccessibilityProtocol {
                if let label = ax.accessibilityLabel(), !label.isEmpty { labels.append(label) }
                if let title = ax.accessibilityTitle(), !title.isEmpty { labels.append(title) }
                if let value = ax.accessibilityValue() as? String, !value.isEmpty { labels.append(value) }
                if let children = ax.accessibilityChildren() {
                    for child in children { walk(child) }
                }
            }
        }
        walk(root)
        return labels
    }

    func machine(id: String, name: String, slug: String) -> MachineState {
        MachineState(
            schemaVersion: 1,
            machineID: id,
            name: name,
            appVersion: "1.0",
            publishedAt: Date(),
            agents: [PlatformTarget.claudeCode.rawValue],
            projects: [],
            userDeploys: [MachineStateUserDeploy(slug: slug, platform: PlatformTarget.claudeCode.rawValue)],
            projectDeploys: []
        )
    }
}
