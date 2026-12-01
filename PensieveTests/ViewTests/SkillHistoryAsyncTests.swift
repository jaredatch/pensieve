// swiftlint:disable file_length
import AppKit
import Observation
import SwiftData
import SwiftUI
import XCTest
@testable import Pensieve

@MainActor
final class SkillHistoryAsyncTests: XCTestCase {
    func testHeldLoadsRenderProgressInSheetAndTab() async throws {
        for sheet in [true, false] {
            let fixture = try fixture()
            let gate = TestWait.Gate(owner: self)
            let entered = expectation(description: "history log held")
            fixture.git.logOperation = { _ in   // held past the progress wait, so a late render can't pass as versions
                XCTAssertFalse(Thread.isMainThread)
                entered.fulfill()
                if !Thread.isMainThread { try? gate.wait(timeout: .seconds(TestWait.heldFixtureTimeoutSeconds)) }
                return [Self.commit("first"), Self.commit("second")]
            }
            fixture.git.documents["first"] = "First body"
            let root: AnyView
            if sheet {
                root = AnyView(SkillHistoryView(skill: fixture.skill, git: fixture.git,
                    store: fixture.store, workingDir: fixture.store.baseDir, library: fixture.library, onDismiss: {}))
            } else {
                root = AnyView(tab(fixture, skill: fixture.skill))
            }
            let host = makeHost(root)
            defer { host.window.close(); gate.open() }
            await fulfillment(of: [entered], timeout: TestWait.firstRenderTimeoutSeconds)
            await TestWait.until(timeout: .seconds(TestWait.firstRenderTimeoutSeconds),
                                 failureMessage: "held History must render its progress indicator", diagnostics: {
                let rendered = RenderedViewTestSupport.values(in: host.view)
                let types = rendered.map { String(reflecting: type(of: $0)) }
                let texts = rendered.compactMap { $0 as? Text }.flatMap(RenderedViewTestSupport.strings)
                return "sheet=\(sheet) visible=\(host.window.isVisible) key=\(host.window.isKeyWindow)"
                    + " occlusion=\(host.window.occlusionState.rawValue) types=\(types) texts=\(texts)"
            }, {
                let rendered = RenderedViewTestSupport.values(in: host.view)
                let progress = rendered.contains { String(reflecting: type(of: $0)).hasPrefix("SwiftUI.ProgressView<") }
                let texts = rendered.compactMap { $0 as? Text }.flatMap(RenderedViewTestSupport.strings)
                return progress && texts.contains("Loading history…")
            })
            XCTAssertFalse(Self.texts(in: host.view).contains(sheet ? "No history" : "No versions saved yet."))
            gate.open()
            await TestWait.until(failureMessage: "released History never rendered its versions") {
                Self.texts(in: host.view).contains(sheet ? "first · Author" : "first")
            }
        }
    }

    func testLaterSkillLoadReplacesHeldEarlierResult() async throws {
        let fixture = try fixture()
        let model = SkillHistoryTabPresentation()
        let second = Skill(name: "Second", directoryName: "second")
        let gate = TestWait.Gate(owner: self)
        defer { gate.open() }
        let entered = expectation(description: "old load held")
        fixture.git.logOperation = { path in
            XCTAssertFalse(Thread.isMainThread)
            if path.contains("example") {
                entered.fulfill()
                if !Thread.isMainThread { try? gate.wait() }
                return [Self.commit("old")]
            }
            return [Self.commit("new")]
        }
        let old = Task { await model.load(skill: fixture.skill, git: fixture.git, workingDir: "/repo") }
        await fulfillment(of: [entered], timeout: TestWait.timeoutSeconds)
        await model.load(skill: second, git: fixture.git, workingDir: "/repo")
        gate.open()
        await old.value
        XCTAssertEqual(model.snapshot.versions.map(\.sha), ["new"])
        XCTAssertFalse(model.isLoading)

        let oldVersion = SkillHistoryVersion(sha: "old", date: .distantPast, author: "Author", subject: "old")
        let newVersion = SkillHistoryVersion(sha: "new", date: .distantPast, author: "Author", subject: "new")
        let reading = expectation(description: "old row read held")
        let readGate = TestWait.Gate(owner: self)
        defer { readGate.open() }
        fixture.git.showOperation = { sha in
            XCTAssertFalse(Thread.isMainThread)
            if sha == "old" {
                reading.fulfill()
                if !Thread.isMainThread { try? readGate.wait() }
            }
            return sha + " body"
        }
        let oldRead = Task { await model.read(oldVersion, skill: second, git: fixture.git,
            workingDir: "/repo", asDiff: false) }
        await fulfillment(of: [reading], timeout: TestWait.timeoutSeconds)
        await model.read(newVersion, skill: second, git: fixture.git, workingDir: "/repo", asDiff: false)
        readGate.open()
        await oldRead.value
        XCTAssertEqual(model.selection?.sha, "new")
        XCTAssertEqual(model.selection?.previewBody, "new body")
    }

    func testHeldDiffAndRestoreKeepMainActorRunningAndRetainRawRestore() async throws {
        let fixture = try fixture()
        let model = SkillHistoryTabPresentation()
        fixture.git.commits = [Self.commit("version")]
        await model.load(skill: fixture.skill, git: fixture.git, workingDir: "/repo")
        let version = try XCTUnwrap(model.snapshot.versions.first)
        let document = "---\nname: Historical\ndescription: Original\n---\nHistorical body\n"
        for restore in [false, true] {
            let gate = TestWait.Gate(owner: self)
            defer { gate.open() }
            let entered = expectation(description: "show held")
            fixture.git.showOperation = { _ in
                XCTAssertFalse(Thread.isMainThread)
                entered.fulfill()
                if !Thread.isMainThread { try? gate.wait() }
                return document
            }
            let action = Task {
                if restore {
                    return await model.restore(version, skill: fixture.skill, git: fixture.git, workingDir: "/repo",
                        store: fixture.store, library: fixture.library, notifier: {}).value
                }
                let diff = await model.read(version, skill: fixture.skill, git: fixture.git, workingDir: "/repo", asDiff: true)
                return diff?.body == "Historical body"
            }
            await fulfillment(of: [entered], timeout: TestWait.timeoutSeconds)
            XCTAssertEqual(restore ? model.restoringVersion : model.readingVersion, "version")
            XCTAssertEqual(try fixture.store.readBody(directoryName: "example"), "Current")
            gate.open()
            let succeeded = await action.value
            XCTAssertTrue(succeeded)
            if restore {
                XCTAssertEqual(fixture.store.bodies["example"], document)
                XCTAssertEqual(fixture.counter.value, 1)
            }
        }
    }

    func testHeldRestoreWritesNothingAfterDeletionEditSelectionOrClose() async throws {
        try await assertLaterReadExplainsRetiredRestore()
        let invalidations = ["delete", "file edit", "draft edit", "edit then undo",
                             "immediate edit", "raw bytes", "selection", "close"]
        for invalidation in invalidations {
            let fixture = try fixture()
            let model = SkillHistoryTabPresentation()
            fixture.git.commits = [Self.commit("version")]
            await model.load(skill: fixture.skill, git: fixture.git, workingDir: "/repo")
            let version = try XCTUnwrap(model.snapshot.versions.first)
            let gate = TestWait.Gate(owner: self)
            defer { gate.open() }
            let entered = expectation(description: invalidation)
            fixture.git.showOperation = { _ in
                entered.fulfill()
                if !Thread.isMainThread { try? gate.wait() }
                return "Restored"
            }
            let restore = model.restore(version, skill: fixture.skill, git: fixture.git, workingDir: "/repo",
                store: fixture.store, library: fixture.library, notifier: {})
            if invalidation == "immediate edit" { fixture.library.noteEditorChanged(fixture.skill, body: "New edit") }
            await fulfillment(of: [entered], timeout: TestWait.timeoutSeconds)
            try await invalidateRestore(invalidation, fixture: fixture, model: model)
            let bodyBeforeRelease = fixture.store.bodies["example"]
            gate.open()
            let restored = await restore.value
            XCTAssertFalse(restored, invalidation)
            let message: String
            switch invalidation {
            case "selection": message = "Nothing was restored. You selected another skill before Restore finished."
            case "close": message = "Nothing was restored. History was closed before Restore finished."
            default: message = SkillHistoryTabPresentation.changedRestoreMessage
            }
            if invalidation == "selection" || invalidation == "close" {
                XCTAssertNil(model.errorMessage, "A departed Restore has no message in another skill's History")
                XCTAssertEqual(fixture.library.error, message, "Leaving History must report outside the departed view")
            } else { XCTAssertEqual(model.errorMessage, message, invalidation) }
            XCTAssertEqual(fixture.store.bodies["example"], bodyBeforeRelease, invalidation)
            XCTAssertEqual(fixture.counter.value, 0, invalidation)
            if invalidation == "selection" || invalidation == "close" {
                fixture.git.showOperation = { _ in "Historical" }
                let reopened = SkillHistoryTabPresentation()
                await reopened.load(skill: fixture.skill, git: fixture.git, workingDir: "/repo")
                let fresh = reopened.restore(version, skill: fixture.skill, git: fixture.git, workingDir: "/repo",
                    store: fixture.store, library: fixture.library, notifier: {})
                XCTAssertNil(fixture.library.error, "A new Restore clears its earlier departure warning")
                let restored = await fresh.value
                XCTAssertTrue(restored, invalidation)
            }
        }
        try await assertMissingSkillRefusesRestoreBeforeReading()
    }

    func testRenderedDiffAndSheetRestoreShowSpinnersAndComplete() async throws {
        for sheet in [false, true] {
            let fixture = try fixture()
            fixture.git.commits = [Self.commit("first"), Self.commit("second")]
            fixture.git.documents = ["first": "First body", "second": "Second body"]
            let initialPreview = sheet ? expectation(description: "sheet's initial preview read") : nil
            if let initialPreview {
                fixture.git.showOperation = { sha in
                    initialPreview.fulfill()
                    return sha + " body"
                }
            }
            let state = HistoryAsyncHostState(skill: fixture.skill)
            let host = makeHost(AnyView(HistoryAsyncHarness(state: state, fixture: fixture, sheet: sheet)))
            defer { host.window.close() }
            if let initialPreview { await fulfillment(of: [initialPreview], timeout: TestWait.firstRenderTimeoutSeconds) }
            await TestWait.until(failureMessage: "History did not render its versions") {
                Self.texts(in: host.view).contains(sheet ? "first · Author" : "second")
            }
            let gate = TestWait.Gate(owner: self)
            defer { gate.open() }
            let entered = expectation(description: "rendered action's show held")
            fixture.git.showOperation = { _ in
                XCTAssertFalse(Thread.isMainThread)
                entered.fulfill()
                if !Thread.isMainThread { try? gate.wait() }
                return "Historical body"
            }
            let title = sheet ? "Restore this version" : "View Diff"
            let pressed = await clickRenderedAction(titled: title, in: host.view, window: host.window) { gate.waiterCount == 1 }
            guard pressed else { return }
            await fulfillment(of: [entered], timeout: TestWait.hostedActionTimeoutSeconds)
            await TestWait.until(failureMessage: "held action's button did not render a spinner") {
                RenderedViewTestSupport.hasButtonProgress(in: host.view)
            }
            gate.open()
            if sheet {
                await TestWait.until(failureMessage: "successful Restore did not close History") {
                    Self.texts(in: host.view).contains("Closed")
                }
                XCTAssertEqual(fixture.store.bodies["example"], "Historical body")
                XCTAssertEqual(fixture.counter.value, 1)
            } else {
                await TestWait.until(failureMessage: "Diff read did not reach the window route") { state.diffOpened }
                XCTAssertNil(host.window.attachedSheet)
            }
        }
    }
}

extension SkillHistoryAsyncTests {
    private func assertMissingSkillRefusesRestoreBeforeReading() async throws {
        let fixture = try fixture()
        let model = SkillHistoryTabPresentation()
        fixture.git.commits = [Self.commit("version")]
        await model.load(skill: fixture.skill, git: fixture.git, workingDir: "/repo")
        let version = try XCTUnwrap(model.snapshot.versions.first)
        let root = TestTemporaryDirectory.path + "MissingHistorySkill-\(UUID().uuidString)"
        let store = SkillStore(fileService: FileService(), baseDir: root + "/skills", storeRoot: root)
        let reads = Counter()
        fixture.git.showOperation = { _ in
            reads.increment()
            return "Restored"
        }
        let restored = await model.restore(version, skill: fixture.skill, git: fixture.git, workingDir: "/repo",
            store: store, library: fixture.library, notifier: fixture.counter.notify).value
        XCTAssertFalse(restored)
        XCTAssertEqual(model.errorMessage, SkillHistoryTabPresentation.unreadableRestoreMessage)
        XCTAssertEqual(reads.value, 0)
        XCTAssertEqual(fixture.counter.value, 0)
    }

    private func invalidateRestore(_ invalidation: String, fixture: LibraryFixtureWithGit,
                                   model: SkillHistoryTabPresentation) async throws {
        switch invalidation {
        case "delete": fixture.context.delete(fixture.skill); try fixture.context.save()
        case "file edit": fixture.store.bodies["example"] = "Edited"
        case "draft edit": fixture.library.noteEditorChanged(fixture.skill, body: "Draft")
        case "edit then undo":
            fixture.library.noteEditorChanged(fixture.skill, body: "Draft")
            fixture.library.noteEditorChanged(fixture.skill, body: "Current")
            fixture.library.discardDraft(fixture.skill)
        case "raw bytes": fixture.store.savedData["example"] = Data("\u{FEFF}Current".utf8)
        case "immediate edit": break
        case "selection":
            await model.load(skill: Skill(name: "Other", directoryName: "other"), git: fixture.git, workingDir: "/repo")
        default: model.close()
        }
    }

    func fixture() throws -> LibraryFixtureWithGit {
        let context = ModelContext(try AppRuntime.makeContainer(configuration: ModelConfiguration(isStoredInMemoryOnly: true)))
        let skill = Skill(name: "Example", directoryName: "example")
        context.insert(skill)
        try context.save()
        let store = MemorySkillStore()
        store.bodies["example"] = "Current"
        let counter = Counter()
        let library = SkillLibraryViewModel(skillStore: store, fileWatchService: RecordingWatcher(),
            manifestRoot: TestPaths.storeRoot, notifier: counter.notify)
        _ = library.editorBody(for: skill)
        return LibraryFixtureWithGit(context: context, skill: skill, store: store, library: library,
            git: SkillHistoryRecordingGit(), counter: counter)
    }

    private func tab(_ fixture: LibraryFixtureWithGit, skill: Skill) -> SkillHistoryTab {
        SkillHistoryTab(skill: skill, currentBody: "Current", library: fixture.library,
            upstreamHistory: historyOwner(read: { _, _, _ in historyResult() }), localRevision: .initial,
            onOpenUpdates: {}, onUpdateCheck: { _ in }, git: fixture.git, store: fixture.store, workingDir: "/repo")
    }

    private func makeHost(_ root: AnyView) -> (view: NSHostingView<AnyView>, window: NSWindow) {
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        return (host, window)
    }

    nonisolated static func commit(_ sha: String) -> GitCommit {
        GitCommit(sha: sha, author: "Author", date: Date(timeIntervalSince1970: 1), subject: sha)
    }

    private enum ActionTargetResolution {
        case found(CGRect)
        case outsideBounds(String)
        case missing(String)
        case ambiguous(String)
    }

    /// Wait for the named History action button to render enabled with unique, valid geometry,
    /// send one mouse down/up pair to its center, and wait for the read to start.
    /// Never sweeps or retries clicks; missing readiness or ambiguous geometry fails without clicking.
    private func clickRenderedAction(
        titled title: String,
        in host: NSHostingView<AnyView>,
        window: NSWindow,
        activated: @escaping @MainActor () -> Bool
    ) async -> Bool {
        var ready = false
        await TestWait.until(
            timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
            failureMessage: "History button '\(title)' did not render enabled",
            diagnostics: { Self.readinessDiagnostics(in: host) },
            {
                window.layoutIfNeeded()
                ready = Self.isActionButtonEnabled(titled: title, in: host)
                return ready
            }
        )
        guard ready else { return false }

        guard await Self.waitForTargetInsideBounds(titled: title, in: host, window: window) else { return false }

        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()

        let frame: CGRect
        switch Self.resolveActionTarget(titled: title, in: host) {
        case .found(let resolved):
            frame = resolved
        case .outsideBounds(let details), .missing(let details), .ambiguous(let details):
            XCTFail("Cannot locate History button '\(title)' without clicking: \(details)")
            return false
        }

        guard Self.isActionButtonEnabled(titled: title, in: host) else {
            XCTFail("History button '\(title)' became disabled before clicking; \(Self.readinessDiagnostics(in: host))")
            return false
        }

        guard let point = Self.sendSingleClick(on: frame, titled: title, in: host, window: window) else {
            return false
        }

        await TestWait.until(
            timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
            failureMessage: "Click on '\(title)' at \(frame) did not start its read",
            diagnostics: {
                "clickedFrame=\(frame) windowPoint=\(point) bounds=\(host.bounds) texts=\(Self.texts(in: host))"
            },
            activated
        )
        return activated()
    }

    private static func waitForTargetInsideBounds(
        titled title: String,
        in host: NSHostingView<AnyView>,
        window: NSWindow
    ) async -> Bool {
        var settled = false
        await TestWait.until(
            timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
            failureMessage: "History button '\(title)' did not settle inside host bounds",
            diagnostics: { layoutDiagnostics(titled: title, in: host) },
            {
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                if case .outsideBounds = resolveActionTarget(titled: title, in: host) { return false }
                settled = true
                return true
            }
        )
        return settled
    }

    private static func sendSingleClick(
        on frame: CGRect,
        titled title: String,
        in host: NSView,
        window: NSWindow
    ) -> NSPoint? {
        let point = host.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        guard let mouseDown = NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ), let mouseUp = NSEvent.mouseEvent(
            with: .leftMouseUp, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ) else {
            XCTFail("Could not construct mouse click events for '\(title)' at \(point) (frame=\(frame))")
            return nil
        }
        window.sendEvent(mouseDown)
        window.sendEvent(mouseUp)
        return point
    }

    private static func isActionButtonEnabled(titled title: String, in host: NSView) -> Bool {
        let matching = RenderedControlInputs.controls(in: host)
            .filter { $0.kind == .button && $0.title == title }
        guard matching.count == 1, matching[0].enabled else { return false }
        let labels = exactTitleLabels(titled: title, in: RenderedViewTestSupport.layoutValues(in: host))
        return labels.isEmpty || labels.allSatisfy { $0.isEnabled == true }
    }

    private static func resolveActionTarget(titled title: String, in host: NSView) -> ActionTargetResolution {
        let values = RenderedViewTestSupport.layoutValues(in: host)
        let bounds = host.bounds
        let labels = exactTitleLabels(titled: title, in: values)
        guard !labels.isEmpty else {
            return .missing("no matching label; \(layoutDiagnostics(titled: title, in: host, values: values))")
        }
        guard labels.count == 1, let label = labels.first else {
            return .ambiguous("\(labels.count) matching labels; \(layoutDiagnostics(titled: title, in: host, values: values))")
        }
        guard let buttonIndex = label.ancestors.lastIndex(where: { $0.type == "SwiftUI.Button" }) else {
            return .missing("label is not inside a Button; \(layoutDiagnostics(titled: title, in: host, values: values))")
        }
        guard label.isEnabled == true else {
            return .missing("label is not enabled; \(layoutDiagnostics(titled: title, in: host, values: values))")
        }
        guard let frame = label.frame, !frame.isNull, !frame.isEmpty else {
            return .missing("empty or missing frame; \(layoutDiagnostics(titled: title, in: host, values: values))")
        }
        let buttonFrame = label.ancestors[buttonIndex].frame
        guard isOwnOrButtonFrame(label, frame: frame, buttonIndex: buttonIndex, buttonFrame: buttonFrame) else {
            return .missing(
                "frame \(frame) inherited from a container; \(layoutDiagnostics(titled: title, in: host, values: values))"
            )
        }
        guard !bounds.isNull, !bounds.isEmpty, bounds.contains(frame), bounds.contains(buttonFrame) else {
            return .outsideBounds("frame=\(frame) buttonFrame=\(buttonFrame) outside bounds=\(bounds)")
        }
        return .found(frame)
    }

    private static func isOwnOrButtonFrame(
        _ label: RenderedViewTestSupport.LayoutValue,
        frame: CGRect,
        buttonIndex: Int,
        buttonFrame: CGRect
    ) -> Bool {
        if label.hasOwnFrame { return true }
        let containerFrame = label.ancestors[..<buttonIndex].last {
            $0.type == "SwiftUI.HStack" || $0.type == "SwiftUI.VStack" || $0.type == "SwiftUI.ZStack"
        }?.frame
        return frame == buttonFrame && buttonFrame != containerFrame
    }

    private static func exactTitleLabels(
        titled title: String,
        in values: [RenderedViewTestSupport.LayoutValue]
    ) -> [RenderedViewTestSupport.LayoutValue] {
        values.filter { value in
            guard let text = value.value as? Text else { return false }
            return RenderedViewTestSupport.strings(in: text) == [title]
        }
    }

    private static func readinessDiagnostics(in host: NSHostingView<AnyView>) -> String {
        let buttons = RenderedControlInputs.controls(in: host)
            .filter { $0.kind == .button }
            .map { "\($0.title)(enabled=\($0.enabled))" }
        return "texts=\(texts(in: host)) buttons=\(buttons)"
    }

    private static func layoutDiagnostics(
        titled title: String,
        in host: NSView,
        values: [RenderedViewTestSupport.LayoutValue]? = nil
    ) -> String {
        let layout = values ?? RenderedViewTestSupport.layoutValues(in: host)
        let matches = exactTitleLabels(titled: title, in: layout).map { value in
            let buttonFrame = value.ancestors.last(where: { $0.type == "SwiftUI.Button" })?.frame
            return "frame=\(String(describing: value.frame)) own=\(value.hasOwnFrame) "
                + "enabled=\(String(describing: value.isEnabled)) button=\(String(describing: buttonFrame))"
        }
        let allTexts = layout.compactMap { $0.value as? Text }.flatMap(RenderedViewTestSupport.strings)
        return "bounds=\(host.bounds) matches=\(matches) texts=\(allTexts)"
    }

    private static func texts(in host: NSHostingView<AnyView>) -> [String] {
        RenderedViewTestSupport.values(in: host).compactMap { $0 as? Text }.flatMap(RenderedViewTestSupport.strings)
    }
}

struct LibraryFixtureWithGit {
    let context: ModelContext
    let skill: Skill
    let store: MemorySkillStore
    let library: SkillLibraryViewModel
    let git: SkillHistoryRecordingGit
    let counter: Counter
}

@MainActor
@Observable
private final class HistoryAsyncHostState {
    var skill: Skill
    var showsHistory = true
    var diffOpened = false
    let presentation = SkillHistoryTabPresentation()
    init(skill: Skill) { self.skill = skill }
}

private struct HistoryAsyncHarness: View {
    @Bindable var state: HistoryAsyncHostState
    let fixture: LibraryFixtureWithGit
    let sheet: Bool

    var body: some View {
        Group {
            if !state.showsHistory {
                Text("Closed")
            } else if sheet {
                SkillHistoryView(skill: state.skill, git: fixture.git, store: fixture.store,
                    workingDir: "/repo", library: fixture.library, onDismiss: { state.showsHistory = false })
            } else {
                SkillHistoryTab(skill: state.skill, currentBody: "Current", library: fixture.library,
                    upstreamHistory: historyOwner(read: { _, _, _ in historyResult() }), localRevision: .initial,
                    onOpenUpdates: {}, onUpdateCheck: { _ in }, git: fixture.git, store: fixture.store,
                    workingDir: "/repo", hostedPresentation: state.presentation,
                    onViewComparison: { _ in state.diffOpened = true })
            }
        }
    }
}
