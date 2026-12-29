import AppKit
import SwiftData
import SwiftUI
import XCTest
@testable import Pensieve

private struct TabSwitchIdentityStub: MachineIdentityProviding {
    let id: String
    func identifier() throws -> String { id }
}

private struct TabSwitchStateStub: MachineStateServicing {
    let states: [MachineState]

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

@MainActor
final class DeploymentsAllPlatformsTabTests: XCTestCase {
    private let localID = "11111111-1111-4111-8111-111111111111"
    private let miniID = "22222222-2222-4222-8222-222222222222"
    private let studioID = "33333333-3333-4333-8333-333333333333"

    func testFlippingTheRenderedSwitchLocksTheCardAndSurvivesReopeningTheTab() async throws {
        let h = try makeHarness()
        defer { h.cleanup() }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 840),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        defer { window.contentView = nil; window.close() }

        let firstHost = mountTab(harness: h, in: window)
        let labels = ["All platforms, This Mac", "All platforms, Mini", "All platforms, Studio"]
        for label in labels {
            await TestWait.until(
                timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
                failureMessage: "Switch '\(label)' must render"
            ) {
                Self.findSwitch(labelled: label, in: firstHost) != nil
            }
            guard let control = Self.findSwitch(labelled: label, in: firstHost) else { return }
            XCTAssertEqual(control.state, .off, "Expected '\(label)' initially off")
            control.performClick(nil)
            await TestWait.until(
                timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
                failureMessage: "Pressing '\(label)' must flip it on"
            ) {
                Self.findSwitch(labelled: label, in: firstHost)?.state == .on
            }
            guard Self.findSwitch(labelled: label, in: firstHost)?.state == .on else { return }
        }

        let rules = try h.context.fetch(FetchDescriptor<MachineDeployIntent>()).filter(\.isAllPlatformsRule)
        XCTAssertEqual(Set(rules.map(\.machineID)), [localID, miniID, studioID])
        XCTAssertTrue(h.platformVM.isDeployed(skill: h.skill, platform: .claudeCode, target: .userWide))
        XCTAssertTrue(h.platformVM.isDeployed(skill: h.skill, platform: .codex, target: .userWide))

        let rebuiltHost = mountTab(harness: h, in: window)
        try await assertRebuiltTabLocked(labels: labels, in: rebuiltHost)
    }

    private func assertRebuiltTabLocked(labels: [String], in host: NSView) async throws {
        for label in labels {
            await TestWait.until(
                timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
                failureMessage: "Rebuilt switch '\(label)' must render on"
            ) {
                Self.findSwitch(labelled: label, in: host)?.state == .on
            }
            guard let control = Self.findSwitch(labelled: label, in: host) else { return }
            XCTAssertEqual(control.state, .on, "Expected '\(label)' on after reopening")
            XCTAssertTrue(control.isEnabled, "Expected '\(label)' enabled after reopening")
        }

        let platformNames: Set<String> = [
            PlatformTarget.claudeCode.displayName,
            PlatformTarget.codex.displayName
        ]
        let platformSwitches = Self.labelledSwitches(in: host).filter { entry in
            !entry.labels.isDisjoint(with: platformNames)
        }
        XCTAssertEqual(platformSwitches.count, 4, "Expected two platform rows on This Mac and two on Mini")
        for entry in platformSwitches {
            XCTAssertEqual(entry.control.state, .on, "Expected platform switch on while rule is on")
            XCTAssertFalse(entry.control.isEnabled, "Expected platform switch disabled while rule is on")
        }

        let rendered = Self.renderedStrings(in: host).joined(separator: "\n")
        XCTAssertFalse(rendered.contains("Turn on a platform to make this skill available"))
        XCTAssertFalse(rendered.contains("Every project on Mini."))
    }
}

@MainActor
private extension DeploymentsAllPlatformsTabTests {
    struct Harness {
        let directory: TestStoreDirectory
        let container: ModelContainer
        let context: ModelContext
        let skill: Skill
        let platformVM: PlatformViewModel
        let library: SkillLibraryViewModel
        let intentService: DeployMutationService
        let machineStates: [MachineState]
        let manifestFiles: FileService

        func cleanup() {
            library.stopWatching()
            guard manifestFiles.directoryExists(at: directory.root) else { return }
            try? manifestFiles.deleteDirectory(at: directory.root)
        }
    }

    func makeHarness() throws -> Harness {
        let directory = TestStoreDirectory(named: "DeploymentsAllPlatformsTab")
        let manifestFiles = FileService()
        try manifestFiles.createDirectory(at: directory.storeRoot)
        let container = try AppRuntime.makeContainer(
            configuration: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let skill = Skill(
            name: "Alpha", skillDescription: "Alpha description", tags: [],
            scope: .user, directoryName: "alpha", cursorConfig: nil, importedFrom: nil
        )
        context.insert(skill)
        try context.save()

        let fileService = DeployRecordingFileService()
        let platformVM = PlatformViewModel(
            fileService: fileService,
            linkService: DeployRecordingLinkService(fileService: fileService),
            cursorCompiler: DeployRecordingCursorCompiler(fileService: fileService),
            agentDetection: DeployStubDetection(installed: [.claudeCode, .codex]),
            deployStateStore: DeployStateStore.memoryBacked,
            skillsDirectory: TestPaths.skillsDir
        )
        let library = SkillLibraryViewModel(
            skillStore: SkillStore(fileService: fileService, baseDir: directory.storeRoot + "/skills",
                                   storeRoot: directory.storeRoot),
            fileWatchService: FileWatchService(rootDir: directory.storeRoot + "/skills"),
            manifestRoot: directory.storeRoot
        )
        let states = makeRemoteStates()
        let intentService = makeIntentService(
            directory: directory, platformVM: platformVM, states: states, manifestFiles: manifestFiles
        )
        return Harness(
            directory: directory, container: container, context: context, skill: skill,
            platformVM: platformVM, library: library, intentService: intentService,
            machineStates: states, manifestFiles: manifestFiles
        )
    }

    func makeRemoteStates() -> [MachineState] {
        [
            MachineState(
                schemaVersion: 1, machineID: miniID, name: "Mini", appVersion: "test",
                publishedAt: Date(timeIntervalSince1970: 10),
                agents: [PlatformTarget.claudeCode.rawValue, PlatformTarget.codex.rawValue],
                projects: [], userDeploys: [], projectDeploys: []
            ),
            MachineState(
                schemaVersion: 1, machineID: studioID, name: "Studio", appVersion: "test",
                publishedAt: Date(timeIntervalSince1970: 10),
                agents: [], projects: [], userDeploys: [], projectDeploys: []
            )
        ]
    }

    func makeIntentService(
        directory: TestStoreDirectory,
        platformVM: PlatformViewModel,
        states: [MachineState],
        manifestFiles: FileService
    ) -> DeployMutationService {
        let identity = TabSwitchIdentityStub(id: localID)
        let reconciler = IntentReconciler(platformVM: platformVM, machineIdentity: identity)
        let manifestService = ManifestService(fileService: manifestFiles)
        let dependencies = DeployIntentDependencies(
            identity: identity,
            stateService: TabSwitchStateStub(states: states),
            root: directory.storeRoot,
            manifestService: manifestService,
            writeManifest: { context in
                try manifestService.write(try manifestService.snapshot(from: context), toRoot: directory.storeRoot)
            },
            notifier: {},
            reconcile: { reconciler.reconcile(context: $0) },
            reconcileSelection: { reconciler.reconcileSelection($0, context: $1) },
            lockPath: directory.root + "/sync.lock"
        )
        return DeployMutationService(platformVM: platformVM, dependencies: dependencies)
    }

    func mountTab(harness: Harness, in window: NSWindow) -> NSHostingView<AnyView> {
        let snapshot = DetailContentSnapshot.load(
            skill: harness.skill, projects: [], library: harness.library, platformVM: harness.platformVM
        )
        let view = SkillDeploymentsTab(
            skill: harness.skill,
            snapshot: snapshot,
            statusIsCurrent: true,
            projects: [],
            platformVM: harness.platformVM,
            library: harness.library,
            intentService: harness.intentService,
            machineStates: harness.machineStates,
            localMachineID: localID,
            homeDirectory: TestPaths.homeDirectory,
            onAddProject: {}
        )
        .modelContainer(harness.container)
        let host = NSHostingView(rootView: AnyView(view))
        host.frame = window.contentLayoutRect
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        return host
    }

    struct LabelledSwitch {
        let control: NSSwitch
        let labels: Set<String>
    }

    static func allSwitches(in root: NSView) -> [NSSwitch] {
        [root].compactMap { $0 as? NSSwitch } + root.subviews.flatMap(allSwitches)
    }

    static func labelledSwitches(in root: NSView) -> [LabelledSwitch] {
        let attachments: [(frame: CGRect, labels: Set<String>)] = RenderedViewTestSupport
            .layoutValues(in: root)
            .compactMap { item in
                guard String(reflecting: type(of: item.value)).hasSuffix("AccessibilityAttachmentModifier"),
                      let frame = item.frame else { return nil }
                let labels = accessibilityLabels(in: item.value, depth: 10)
                return labels.isEmpty ? nil : (frame, labels)
            }
        return allSwitches(in: root).map { control in
            let rect = control.convert(control.bounds, to: root)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            var matched: Set<String> = []
            if let direct = control.accessibilityLabel(), !direct.isEmpty { matched.insert(direct) }
            for attachment in attachments where attachment.frame.contains(center) {
                matched.formUnion(attachment.labels)
            }
            return LabelledSwitch(control: control, labels: matched)
        }
    }

    static func findSwitch(labelled target: String, in root: NSView) -> NSSwitch? {
        labelledSwitches(in: root).first { $0.labels.contains(target) }?.control
    }

    static func accessibilityLabels(in value: Any, depth: Int) -> Set<String> {
        guard depth > 0 else { return [] }
        if let text = value as? Text {
            return Set(RenderedViewTestSupport.strings(in: text).filter { !$0.isEmpty })
        }
        var results: Set<String> = []
        for child in Mirror(reflecting: value).children {
            results.formUnion(accessibilityLabels(in: child.value, depth: depth - 1))
        }
        return results
    }

    static func renderedStrings(in root: NSView) -> [String] {
        RenderedViewTestSupport.values(in: root).compactMap { $0 as? Text }.flatMap(RenderedViewTestSupport.strings)
    }
}
