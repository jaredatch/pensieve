import AppKit
import SwiftData
import SwiftUI
import XCTest
@testable import Pensieve

extension SkillRowHostTests {
    struct RenderedTooltip {
        let text: String
        let frame: CGRect
        let coversFullSlot: Bool
    }

    struct RenderedAccessibility {
        let labels: [String]
        let marksStripIgnoresChildren: Bool
        let rowCombinesChildren: Bool
    }

    struct PixelRGBA {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat
    }

    func sevenAgentRowModel(deployed: [PlatformTarget]) -> ListRowModel {
        let skill = Skill(name: "Alpha", skillDescription: "Description line", directoryName: "alpha")
        let records = deployed.map { platform in
            DeployStateRecord(slug: "alpha", platform: platform.rawValue, scope: "user",
                              projectIdentityKey: nil, artifactPath: "/alpha/\(platform.rawValue)",
                              recordedAt: "2026-09-07T00:00:00Z")
        }
        let deployments = SkillListDeployments(deployIndex: DeployIndex(records: records),
                                               localAgents: PlatformTarget.allCases)
        let dates = ListDates(now: Date(timeIntervalSince1970: 1_788_800_000))
        return ListRows.skill(skill, deployments: deployments, sortKey: .name, isConflicted: false, dates: dates)
    }

    func renderedPlatformMarks(in host: NSView) -> [CGRect] {
        RenderedViewTestSupport.layoutValues(in: host).compactMap { entry -> CGRect? in
            guard let image = entry.value as? Image, Self.isPlatformMarkImage(image),
                  let frame = entry.frame else { return nil }
            return frame
        }.sorted { $0.minX < $1.minX }
    }

    func renderedDots(in host: NSView) -> [CGRect] {
        var frames: [CGRect] = []
        for entry in RenderedViewTestSupport.layoutValues(in: host) {
            let typeName = String(reflecting: type(of: entry.value))
            let isCircle = entry.value is Circle || typeName.hasPrefix("SwiftUI._ShapeView<SwiftUI.Circle,")
            guard isCircle, let frame = entry.frame else { continue }
            if !frames.contains(where: { abs($0.midX - frame.midX) < 0.5 && abs($0.midY - frame.midY) < 0.5 }) {
                frames.append(frame)
            }
        }
        return frames.sorted { $0.minX < $1.minX }
    }

    func renderedSlotFrames(in host: NSView) -> [CGRect] {
        let tooltips = renderedTooltips(in: host)
        if tooltips.count == PlatformTarget.allCases.count {
            return tooltips.map(\.frame).sorted { $0.minX < $1.minX }
        }
        return (renderedPlatformMarks(in: host) + renderedDots(in: host)).sorted { $0.minX < $1.minX }
    }

    func renderedTooltips(in host: NSView) -> [RenderedTooltip] {
        let layouts = RenderedViewTestSupport.layoutValues(in: host)
        var result: [RenderedTooltip] = []
        for node in RenderedViewTestSupport.nodes(in: host) {
            let fields = Mirror(reflecting: node)
            guard let props = fields.descendant("data") as? [_ViewDebug.Property: Any],
                  let value = props[.value],
                  let tip = tooltipText(from: value) else { continue }
            guard let frame = layouts.first(where: { tooltipText(from: $0.value) == tip })?.frame else { continue }
            result.append(RenderedTooltip(text: RenderedControlInputs.unescape(tip), frame: frame,
                                          coversFullSlot: subtreeHasFullSlotContentShape(node)))
        }
        return result.sorted { $0.frame.minX < $1.frame.minX }
    }

    func assertAllSevenMarksAndHermesWeight(in host: NSHostingView<AnyView>,
                                            marks: [CGRect], slots: [CGRect]) throws {
        let expectedSizes: [CGFloat] = [14, 13, 14, 12, 12, 12, 12]
        for (mark, expected) in zip(marks, expectedSizes) {
            XCTAssertEqual(mark.width, expected, accuracy: 0.5)
            XCTAssertEqual(mark.height, expected, accuracy: 0.5)
        }
        try assertSlotStripGeometry(slots)
        for (mark, slot) in zip(marks, slots) {
            XCTAssertEqual(mark.midX, slot.midX, accuracy: 0.5)
            XCTAssertEqual(mark.midY, slot.midY, accuracy: 0.5)
        }
        try assertHermesScrollHeavierThanDefault(in: host, hermesFrame: XCTUnwrap(marks.last))
    }

    func assertSlotStripGeometry(_ slots: [CGRect], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(slots.count, 7, "Strip must have seven slots", file: file, line: line)
        for slot in slots {
            XCTAssertEqual(slot.width, 14, accuracy: 0.5, file: file, line: line)
            XCTAssertEqual(slot.height, 14, accuracy: 0.5, file: file, line: line)
        }
        for (left, right) in zip(slots, slots.dropFirst()) {
            XCTAssertEqual(right.minX - left.maxX, 3, accuracy: 0.5, file: file, line: line)
        }
        let first = try XCTUnwrap(slots.first, file: file, line: line)
        let last = try XCTUnwrap(slots.last, file: file, line: line)
        XCTAssertEqual(last.maxX - first.minX, 116, accuracy: 0.5, file: file, line: line)
    }

    func assertSameSlotCenters(_ lhs: [CGRect], _ rhs: [CGRect],
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(lhs.count, rhs.count, file: file, line: line)
        for (a, b) in zip(lhs, rhs) {
            XCTAssertEqual(a.midX, b.midX, accuracy: 0.5, file: file, line: line)
        }
    }

    func assertCenteredDot(_ dot: CGRect, in slot: CGRect,
                           file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(dot.width, 3, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(dot.height, 3, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(dot.midX, slot.midX, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(dot.midY, slot.midY, accuracy: 0.5, file: file, line: line)
    }

    func assertUnfocusedListSelectionDotStrength(appearance: NSAppearance.Name, scheme: ColorScheme) async throws {
        let fixture = try await mountTwoUninstalledSkills(appearance: appearance, scheme: scheme)
        let dots = renderedDots(in: fixture.host)
        XCTAssertEqual(dots.count, 14, "Both skills must draw seven dots each")
        guard dots.count == 14 else { return }

        let rowDots = Dictionary(grouping: dots) { Int(($0.midY / 10).rounded()) }
        let sortedRows = rowDots.values.sorted { ($0.first?.midY ?? 0) < ($1.first?.midY ?? 0) }
        XCTAssertEqual(sortedRows.count, 2, "Expected two rows of dots")
        let selectedRow = sortedRows[0].sorted { $0.minX < $1.minX }
        let unselectedRow = sortedRows[1].sorted { $0.minX < $1.minX }

        let selectedStrength = try averageDotStrength(in: fixture.host, dots: selectedRow,
                                                      appearance: appearance, focused: false)
        let unselectedStrength = try averageDotStrength(in: fixture.host, dots: unselectedRow,
                                                        appearance: appearance, focused: false)
        XCTAssertGreaterThan(
            selectedStrength, unselectedStrength * 1.25,
            "Unfocused selected (\(selectedStrength)) must exceed unselected (\(unselectedStrength)) in \(appearance.rawValue)"
        )
    }

    func assertFocusedSelectionDotStrength(appearance: NSAppearance.Name, scheme: ColorScheme) throws {
        let model = sevenAgentRowModel(deployed: [])
        let focusedView = VStack(spacing: 8) {
            ListRowView(model: model, isSelected: true)
                .background(Color.accentColor)
                .environment(\.backgroundProminence, .increased)
                .foregroundStyle(.primary)
            ListRowView(model: model, isSelected: false)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.backgroundProminence, .standard)
        }
        .environment(\.colorScheme, scheme)
        .frame(width: 300)
        .background(Color(nsColor: .windowBackgroundColor))

        let mounted = mountView(focusedView, width: 300, height: 150, appearance: appearance)
        let dots = renderedDots(in: mounted.host)
        XCTAssertEqual(dots.count, 14)
        let rowDots = Dictionary(grouping: dots) { Int(($0.midY / 10).rounded()) }
        let sortedRows = rowDots.values.sorted { ($0.first?.midY ?? 0) < ($1.first?.midY ?? 0) }
        XCTAssertEqual(sortedRows.count, 2)
        let selectedStrength = try averageDotStrength(in: mounted.host, dots: sortedRows[0],
                                                      appearance: appearance, focused: true)
        let unselectedStrength = try averageDotStrength(in: mounted.host, dots: sortedRows[1],
                                                        appearance: appearance, focused: false)
        XCTAssertGreaterThan(
            selectedStrength, unselectedStrength * 1.25,
            "Focused selected (\(selectedStrength)) must exceed unselected (\(unselectedStrength)) in \(appearance.rawValue)"
        )
    }

    func renderedAccessibility(in host: NSHostingView<AnyView>) -> RenderedAccessibility {
        host.layoutSubtreeIfNeeded()
        var labels: [String] = []
        var marksIgnores = false
        var rowCombines = false
        func walk(_ nodes: [_ViewDebug.Data]) {
            for node in nodes {
                let fields = Mirror(reflecting: node)
                let props = fields.descendant("data") as? [_ViewDebug.Property: Any] ?? [:]
                var stopChildren = false
                if let value = props[.value] {
                    let modifier = Mirror(reflecting: value).descendant("modifier") ?? value
                    let typeName = String(reflecting: type(of: modifier))
                    if typeName.hasSuffix("AccessibilityAttachmentModifier") {
                        labels.append(contentsOf: extractAccessibilityStrings(from: modifier, depth: 10))
                    }
                    if typeName.hasSuffix("AccessibilityContainerModifier"),
                       let behaviorBox = Mirror(reflecting: modifier).descendant("behavior", "modifier") {
                        let boxType = String(reflecting: type(of: behaviorBox))
                        if boxType.contains("AccessibilityChildBehavior.Ignore") {
                            if subtreeContainsMarksStrip(node) { marksIgnores = true }
                            stopChildren = true
                        }
                        if boxType.contains("AccessibilityChildBehavior.Combine"), subtreeContainsMarksStrip(node) {
                            rowCombines = true
                        }
                    }
                }
                if !stopChildren { walk(fields.descendant("childData") as? [_ViewDebug.Data] ?? []) }
            }
        }
        walk(host._viewDebugData())
        return RenderedAccessibility(labels: labels, marksStripIgnoresChildren: marksIgnores,
                                     rowCombinesChildren: rowCombines)
    }
}

private extension SkillRowHostTests {
    func tooltipText(from value: Any) -> String? {
        let modifier = Mirror(reflecting: value).descendant("modifier") ?? value
        guard String(reflecting: type(of: modifier)).hasSuffix(".TooltipModifier"),
              let text = Mirror(reflecting: modifier).descendant("text") as? Text else { return nil }
        return RenderedViewTestSupport.strings(in: text).first
    }

    func subtreeHasFullSlotContentShape(_ node: _ViewDebug.Data) -> Bool {
        let fields = Mirror(reflecting: node)
        if let props = fields.descendant("data") as? [_ViewDebug.Property: Any], let value = props[.value] {
            let typeName = String(reflecting: type(of: value))
            if typeName.contains("ContentShape") || typeName.contains("Rectangle") { return true }
        }
        return (fields.descendant("childData") as? [_ViewDebug.Data] ?? []).contains(where: subtreeHasFullSlotContentShape)
    }

    func assertHermesScrollHeavierThanDefault(in host: NSHostingView<AnyView>, hermesFrame: CGRect) throws {
        let defaultHost = mountView(
            PlatformMark(platform: .hermes).foregroundStyle(.secondary).frame(width: 12, height: 12).padding(4),
            width: 24, height: 24, appearance: .aqua
        )
        let rowBitmap = try renderBitmap(of: host, scale: 4)
        let defaultBitmap = try renderBitmap(of: defaultHost.host, scale: 4)
        let rowInk = alphaInkSum(in: rowBitmap, hostBounds: host.bounds, rect: hermesFrame)
        let defaultInk = alphaInkSum(in: defaultBitmap, hostBounds: defaultHost.host.bounds,
                                     rect: CGRect(x: 4, y: 4, width: 12, height: 12))
        XCTAssertGreaterThan(rowInk, defaultInk * 1.05,
                             "Hermes scroll in Skills row (\(rowInk)) must draw heavier than default weight (\(defaultInk))")
    }

    func mountTwoUninstalledSkills(appearance: NSAppearance.Name, scheme: ColorScheme) async throws -> LibraryFenceFixture {
        let defaults = try isolatedDefaults("sel-\(appearance.rawValue)")
        let fixture = try LibraryFenceFixture(defaults: defaults, detectedAgents: PlatformTarget.allCases)
        addTeardownBlock { @MainActor in await fixture.close() }
        await fixture.runtime.bootstrapTask.value

        let selected = Skill(name: "Alpha Selected", skillDescription: "First", directoryName: "alpha-selected")
        let unselected = Skill(name: "Beta Unselected", skillDescription: "Second", directoryName: "beta-unselected")
        let context = fixture.runtime.container.mainContext
        context.insert(selected)
        context.insert(unselected)
        try context.save()
        fixture.runtime.platformVM.refreshDeployIndex()

        fixture.window.appearance = NSAppearance(named: appearance)
        fixture.host.appearance = NSAppearance(named: appearance)
        fixture.host.rootView = AnyView(
            SkillListView(
                searchText: .constant(""), platformVM: fixture.runtime.platformVM,
                syncModel: fixture.runtime.syncModel, selectedSkills: .constant([selected]),
                library: fixture.runtime.library, filter: .constant(SkillListFilter()),
                machineStates: [], localMachineID: "local-id",
                updateNoticeCount: 0, onOpenUpdates: {}
            )
            .environment(\.colorScheme, scheme)
            .defaultAppStorage(defaults)
            .environment(fixture.runtime)
            .modelContainer(fixture.runtime.container)
        )

        await TestWait.until(
            failureMessage: "Both skills render in SkillListView",
            diagnostics: { "strings=\(self.drawnStrings(in: fixture.host))" },
            {
                let strings = self.drawnStrings(in: fixture.host)
                return strings.contains("Alpha Selected") && strings.contains("Beta Unselected")
            }
        )
        return fixture
    }

    func averageDotStrength(in host: NSView, dots: [CGRect],
                            appearance: NSAppearance.Name, focused: Bool) throws -> CGFloat {
        let bitmap = try renderBitmap(of: host, scale: 2)
        let scaleX = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / host.bounds.height
        let fg = (appearance == .darkAqua || focused)
            ? PixelRGBA(r: 1, g: 1, b: 1, a: 1) : PixelRGBA(r: 0, g: 0, b: 0, a: 1)
        var total: CGFloat = 0
        for dot in dots {
            let dotC = sampleRGBA(in: bitmap, x: Int((dot.midX * scaleX).rounded()),
                                  y: Int((dot.midY * scaleY).rounded()))
            let bgC = sampleRGBA(in: bitmap, x: Int(((dot.midX - 5) * scaleX).rounded()),
                                 y: Int((dot.midY * scaleY).rounded()))
            let dotDist = colorDistance(dotC, bgC)
            let fgDist = max(0.01, colorDistance(fg, bgC))
            total += dotDist / fgDist
        }
        return total / CGFloat(dots.count)
    }

    func colorDistance(_ lhs: PixelRGBA, _ rhs: PixelRGBA) -> CGFloat {
        sqrt(pow(lhs.r - rhs.r, 2) + pow(lhs.g - rhs.g, 2) + pow(lhs.b - rhs.b, 2))
    }

    func renderBitmap(of view: NSView, scale: CGFloat) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int((bounds.width * scale).rounded())),
            pixelsHigh: max(1, Int((bounds.height * scale).rounded())),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = bounds.size
        view.cacheDisplay(in: bounds, to: bitmap)
        return bitmap
    }

    func alphaInkSum(in bitmap: NSBitmapImageRep, hostBounds: CGRect, rect: CGRect) -> CGFloat {
        let scaleX = CGFloat(bitmap.pixelsWide) / hostBounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / hostBounds.height
        let x0 = max(0, Int(floor(rect.minX * scaleX))), x1 = min(bitmap.pixelsWide, Int(ceil(rect.maxX * scaleX)))
        let y0 = max(0, Int(floor(rect.minY * scaleY))), y1 = min(bitmap.pixelsHigh, Int(ceil(rect.maxY * scaleY)))
        var sum: CGFloat = 0
        for y in y0..<y1 {
            for x in x0..<x1 { sum += sampleRGBA(in: bitmap, x: x, y: y).a }
        }
        return sum
    }

    func sampleRGBA(in bitmap: NSBitmapImageRep, x: Int, y: Int) -> PixelRGBA {
        let cx = min(max(0, x), bitmap.pixelsWide - 1), cy = min(max(0, y), bitmap.pixelsHigh - 1)
        guard let c = bitmap.colorAt(x: cx, y: cy)?.usingColorSpace(.deviceRGB) else {
            return PixelRGBA(r: 0, g: 0, b: 0, a: 0)
        }
        return PixelRGBA(r: c.redComponent, g: c.greenComponent, b: c.blueComponent, a: c.alphaComponent)
    }

    func mountView<V: View>(_ view: V, width: CGFloat, height: CGFloat,
                            appearance: NSAppearance.Name) -> (host: NSHostingView<AnyView>, window: NSWindow) {
        let host = NSHostingView(rootView: AnyView(view))
        host.appearance = NSAppearance(named: appearance)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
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

    func extractAccessibilityStrings(from value: Any, depth: Int) -> [String] {
        guard depth > 0 else { return [] }
        if let text = value as? Text {
            return RenderedViewTestSupport.strings(in: text).filter { !$0.isEmpty }
        }
        return Mirror(reflecting: value).children.flatMap { extractAccessibilityStrings(from: $0.value, depth: depth - 1) }
    }

    func subtreeContainsMarksStrip(_ node: _ViewDebug.Data) -> Bool {
        let fields = Mirror(reflecting: node)
        if let props = fields.descendant("data") as? [_ViewDebug.Property: Any], let value = props[.value] {
            let typeName = String(reflecting: type(of: value))
            if typeName.contains("SkillRowMarksView") || typeName.hasSuffix(".TooltipModifier") { return true }
        }
        return (fields.descendant("childData") as? [_ViewDebug.Data] ?? []).contains(where: subtreeContainsMarksStrip)
    }
}
