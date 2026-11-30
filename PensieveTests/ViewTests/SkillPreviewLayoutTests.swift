import AppKit
import SwiftUI
import XCTest
@testable import Pensieve

@MainActor
final class SkillPreviewLayoutTests: XCTestCase {
    private typealias HostedFixture = (host: NSHostingView<AnyView>, window: NSWindow)

    func testShortDocumentKeepsHeadingAtColumnLeadingPadding() async throws {
        for scrolls in [false, true] {
            let width: CGFloat = 800
            let host = NSHostingView(rootView: SkillPreviewView(markdownBody: "# Short\nA note.", scrolls: scrolls)
                .frame(width: width, height: 300))
            let window = hostedWindow(for: host, width: width, height: 300)
            defer { window.close() }

            var heading: HostedText?
            await TestWait.until(timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
                                 failureMessage: "Short heading must finish hosted layout") {
                host.layoutSubtreeIfNeeded()
                heading = self.hostedTexts(in: host).first { $0.stringValue == "Short" && $0.frame.width > 0 }
                return heading != nil
            }
            let headingFrame = try XCTUnwrap(heading).frame
            let columnFrame = window.convertToScreen(host.convert(host.bounds, to: nil))
            XCTAssertEqual(headingFrame.minX - columnFrame.minX, 16, accuracy: 1,
                           "First heading must start at the column's 16 pt leading padding; scrolls=\(scrolls)")
        }
    }

    func testRenderedBodyUses13PointText() async throws {
        let fixture = host("Body text.")
        defer { fixture.window.close() }
        let body = try await text("Body text.", in: fixture.host)
        XCTAssertEqual(try fontSize(of: body), 13, accuracy: 0.01, "Rendered body must use the requested 13 pt size")
    }

    func testRenderedHeadingsUseGitHubRatios() async throws {
        let fixture = host("# One\n\n## Two\n\n### Three\n\n#### Four\n\n##### Five\n\n###### Six\n\nBody.")
        defer { fixture.window.close() }
        let ratios: [(String, CGFloat)] = [("One", 2), ("Two", 1.5), ("Three", 1.25),
                                          ("Four", 1), ("Five", 0.875), ("Six", 0.85)]
        let texts = try await settledTexts(["Body."] + ratios.map(\.0), in: fixture.host)
        let bodySize = try fontSize(of: XCTUnwrap(texts["Body."]))
        for (label, ratio) in ratios {
            let heading = try XCTUnwrap(texts[label])
            // MarkdownUI 2.4.1 rounds all fonts to whole points, including em-scaled fonts.
            XCTAssertEqual(try fontSize(of: heading), (bodySize * ratio).rounded(), accuracy: 0.01,
                           "\(label) must retain its Primer heading/body ratio at whole-point precision")
        }
    }

    func testFirstTwoHeadingLevelsIncludeBottomRule() async throws {
        for (prefix, size) in [("#", CGFloat(26)), ("##", CGFloat(19.5))] {
            let measurements = LayoutMeasurements()
            let fixture = measuredHost(VStack {
                measured(SkillPreviewView(markdownBody: "\(prefix) Heading", scrolls: false),
                         as: "heading", into: measurements)
                measured(Text("Heading").font(.system(size: size.rounded(), weight: .semibold))
                    .lineHeight(.multiple(factor: 1.25)), as: "text", into: measurements)
            })
            defer { fixture.window.close() }
            await waitForMeasurements(measurements, in: fixture.host)
            // The heading's intrinsic block includes .3em padding and the scaled 1px rule below its text.
            let belowText = try XCTUnwrap(measurements.heights["heading"]) - 32 -
                XCTUnwrap(measurements.heights["text"])
            XCTAssertEqual(belowText, size * 0.3 + 13.0 / 16, accuracy: 0.01,
                           "\(prefix) must include the bottom rule as well as its CSS padding")
        }
    }

    // Left quarantine on 2026-11-09; reads hosted text views so enhanced AX mode cannot merge markers.
    func testListTextUsesTwoEmIndentAtEveryLevel() async throws { try await assertListTextUsesTwoEmIndentAtEveryLevel() }

    func testConsecutiveParagraphsUseScaledBlockGap() async throws {
        let measurements = LayoutMeasurements()
        let fixture = measuredHost(VStack {
            measured(SkillPreviewView(markdownBody: "Paragraph.\n\nParagraph.", scrolls: false),
                     as: "pair", into: measurements)
            measured(SkillPreviewView(markdownBody: "Paragraph.", scrolls: false),
                     as: "single", into: measurements)
        })
        defer { fixture.window.close() }
        await waitForMeasurements(measurements, in: fixture.host)
        let gap = try XCTUnwrap(measurements.heights["pair"]) -
            2 * XCTUnwrap(measurements.heights["single"]) + 32
        XCTAssertEqual(gap, 12, accuracy: 0.01, "Paragraphs must use the scaled 16px block gap")
    }

    func testFailedImageInListKeepsPlaceholderLayout() async throws { try await assertFailedImageInListKeepsPlaceholderLayout() }

    // Left quarantine on 2026-11-09; reads hosted text views so enhanced AX mode cannot merge markers.
    func testWrappedBulletSitsInsideFirstLine() async throws { try await assertWrappedBulletSitsInsideFirstLine() }

    // Left quarantine on 2026-11-09; reads hosted text views so enhanced AX mode cannot merge markers.
    func testWideNumberedMarkersStayInsideColumn() async throws { try await assertWideNumberedMarkersStayInsideColumn() }

    func testListLayoutUnderEnhancedAccessibility() async throws {
        let key = "accessibilityEnhancedUserInterface"
        let previous = (NSApp.value(forKey: key) as? NSNumber)?.boolValue ?? false
        defer { NSApp.setValue(previous, forKey: key) }
        NSApp.setValue(true, forKey: key)
        let enabled = (NSApp.value(forKey: key) as? NSNumber)?.boolValue ?? false
        XCTAssertTrue(enabled, "Enhanced accessibility mode must be enabled before running list layout assertions")
        guard enabled else { return }
        try await assertListTextUsesTwoEmIndentAtEveryLevel()
        try await assertWideNumberedMarkersStayInsideColumn()
        try await assertWrappedBulletSitsInsideFirstLine()
        try await assertFailedImageInListKeepsPlaceholderLayout()
    }

    private func hostedWindow(for content: NSView, width: CGFloat, height: CGFloat = 700) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentView = content
        window.orderFront(nil)
        return window
    }

    private func host(_ markdown: String, width: CGFloat = 600, locale: Locale = .current) -> HostedFixture {
        let host = NSHostingView(rootView: AnyView(SkillPreviewView(markdownBody: markdown, scrolls: false)
            .environment(\.locale, locale)))
        return (host, hostedWindow(for: host, width: width))
    }

    private func measured<V: View>(_ view: V, as name: String, into measurements: LayoutMeasurements) -> some View {
        view.fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                MainActor.assumeIsolated { measurements.heights[name] = height }
            }
    }

    private func measuredHost<V: View>(_ view: V) -> HostedFixture {
        let host = NSHostingView(rootView: AnyView(view.frame(width: 600)))
        return (host, hostedWindow(for: host, width: 600))
    }

    private func waitForMeasurements(_ measurements: LayoutMeasurements, in host: NSView) async {
        var previous: [String: CGFloat] = [:]
        await TestWait.until(timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
                             failureMessage: "Rendered block measurements must settle",
                             diagnostics: { "heights=\(measurements.heights)" }, {
            host.layoutSubtreeIfNeeded()
            let current = measurements.heights
            defer { previous = current }
            return current.count == 2 && current.values.allSatisfy { $0 > 0 } && previous == current
        })
    }
}

// Shared list assertions and hosted-text readers: how tests reach rendered text and the bullet's pixels.
extension SkillPreviewLayoutTests {
    private func assertListTextUsesTwoEmIndentAtEveryLevel() async throws {
        let fixture = host("Paragraph.\n\n- Bullet\n  - Nested\n\n1. Numbered")
        defer { fixture.window.close() }
        let texts = try await settledTexts(["Paragraph.", "Bullet", "Nested", "1.", "Numbered"], in: fixture.host)
        let leading = try XCTUnwrap(texts["Paragraph."]).frame.minX
        for (label, indent) in [("Bullet", CGFloat(26)), ("Nested", CGFloat(52)), ("Numbered", CGFloat(26))] {
            let item = try XCTUnwrap(texts[label])
            XCTAssertEqual(item.frame.minX - leading, indent, accuracy: 0.5,
                           "\(label) text must begin 2em from its parent block's leading edge")
        }
    }

    private func assertFailedImageInListKeepsPlaceholderLayout() async throws {
        let alt = Array(repeating: "Missing diagram with a long description", count: 8).joined(separator: " ")
        // Compensate for the list indent so both real placeholders receive the same content width.
        let outside = host("![\(alt)](https://preview.example/missing.png)", width: 300)
        let inside = host("- ![\(alt)](https://preview.example/missing.png)", width: 300 + DesignTokens.markdownListIndent)
        defer { outside.window.close(); inside.window.close() }
        let outsideText = try await text(alt, in: outside.host)
        let insideText = try await text(alt, in: inside.host)
        XCTAssertEqual(insideText.frame.height, outsideText.frame.height, accuracy: 0.5,
                       "At equal content width, a list must preserve the placeholder's wrapping and height")
    }

    private func assertWrappedBulletSitsInsideFirstLine() async throws {
        let content = "A list item whose text wraps over multiple lines in a deliberately narrow column."
        let fixture = host("- \(content)", width: 240)
        defer { fixture.window.close() }
        fixture.host.appearance = NSAppearance(named: .aqua)
        let item = try await text(content, in: fixture.host)
        let capture = try await bulletCenter(in: fixture.host, window: fixture.window, item: item)
        let firstLine = capture.firstLine
        let cell = try XCTUnwrap(item.accessibilityCell)
        XCTAssertGreaterThan(firstLine.height, 0, "The rendered first line must expose its vertical bounds")
        XCTAssertGreaterThan(cell.accessibilityRange(forLine: 2).length, 0,
                             "The hosted item must wrap to at least three lines")
        let center = capture.center
        XCTAssertGreaterThanOrEqual(center, firstLine.minY, "The bullet center must be inside the first line")
        XCTAssertLessThanOrEqual(center, firstLine.maxY, "The bullet center must be inside the first line")
    }

    private func assertWideNumberedMarkersStayInsideColumn() async throws {
        for locale in ["en_US", "de_DE", "ar_EG"] {
            let fixture = host("Paragraph.\n\n999. Three digits\n1000. Four digits\n1001. Next",
                               locale: Locale(identifier: locale))
            defer { fixture.window.close() }
            let pairs = [("999.", "Three digits"), ("1000.", "Four digits"), ("1001.", "Next")]
            let texts = try await settledTexts(["Paragraph."] + pairs.flatMap { [$0.0, $0.1] }, in: fixture.host)
            let leading = try XCTUnwrap(texts["Paragraph."]).frame.minX
            for (marker, item) in pairs {
                let markerText = try XCTUnwrap(texts[marker])
                let itemFrame = try XCTUnwrap(texts[item]).frame
                let font = NSFont.monospacedDigitSystemFont(ofSize: try fontSize(of: markerText), weight: .regular)
                let intrinsicWidth = NSAttributedString(string: marker, attributes: [.font: font]).size().width
                // The hosted overlay reports the allocated marker box, even if its glyphs spill outside it.
                // Independent font metrics prove that the full glyph run fits before the text.
                XCTAssertGreaterThanOrEqual(itemFrame.minX - leading + 0.5, intrinsicWidth + 4,
                                            "Wide numbered markers need their full intrinsic width inside the column")
            }
        }
    }

    private struct HostedText {
        let field: NSTextField
        var stringValue: String { field.stringValue }
        var accessibilityCell: NSAccessibilityProtocol? { field.cell as? NSAccessibilityProtocol }
        /// The SelectionOverlay parent's bounds are SwiftUI's text box; the field extends 2 pt wider on each side.
        var frame: CGRect {
            var overlay = field.superview
            while let view = overlay, !String(describing: type(of: view)).contains("SelectionOverlay") {
                overlay = view.superview
            }
            let container = overlay ?? field.superview ?? field
            guard let window = container.window else { return .zero }
            return window.convertToScreen(container.convert(container.bounds, to: nil))
        }
    }

    private func hostedTexts(in root: NSView) -> [HostedText] {
        var pending: [NSView] = [root]
        var result: [HostedText] = []
        while let view = pending.popLast() {
            if let field = view as? NSTextField { result.append(HostedText(field: field)) }
            pending.append(contentsOf: view.subviews)
        }
        return result
    }

    private func fontSize(of text: HostedText) throws -> CGFloat {
        let attributed = text.field.attributedStringValue
        if attributed.length > 0, let font = attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont {
            return font.pointSize
        }
        return try XCTUnwrap(text.field.font).pointSize
    }

    private func text(_ value: String, in host: NSHostingView<AnyView>) async throws -> HostedText {
        let texts = try await settledTexts([value], in: host)
        return try XCTUnwrap(texts[value])
    }

    /// Keep text materialization separate from render acceptance. A full-suite expiry can report
    /// renderReady=true while marker text is missing; preserve both observations on timeout.
    /// Neither predicate reads an expected indent, marker width or bullet position.
    private func settledTexts(_ values: [String], in host: NSHostingView<AnyView>) async throws -> [String: HostedText] {
        var found: [String: HostedText] = [:]
        var renderReady = false
        await TestWait.until(timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
                             failureMessage: "Rendered text \(values) must finish hosted layout",
                             diagnostics: {
            let state = "renderReady=\(renderReady) occlusion=\(host.window?.occlusionState.rawValue ?? 0)"
                + " missing=\(values.filter { found[$0] == nil }) wait=renderedTexts | \(self.hostedLayoutDescription(host))"
            XCTFail(state)
            return state
        }, {
            host._renderForTest(interval: 0)
            let texts = self.hostedTexts(in: host)
            found = [:]
            for value in values {
                guard let match = texts.first(where: { $0.stringValue == value && $0.frame.width > 0 }) else { continue }
                found[value] = match
            }
            renderReady = host._renderAsyncForTest(interval: 0)
            return found.count == values.count && renderReady
        })
        for value in values where found[value] == nil { XCTFail("Rendered text '\(value)' never appeared") }
        return found
    }

    /// What a failed wait saw: each hosted text view with its overlay frame, each accessible text,
    /// the texts SwiftUI rendered, and the window.
    private func hostedLayoutDescription(_ host: NSView) -> String {
        let format: (String, CGRect) -> String = { value, frame in
            "'\(value.prefix(24))'@\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))"
        }
        let views = hostedTexts(in: host).compactMap { $0.stringValue.isEmpty ? nil : format($0.stringValue, $0.frame) }
        let accessible = accessibilityElements(in: host).compactMap { element -> String? in
            guard let value = element.accessibilityValue() as? String, !value.isEmpty else { return nil }
            return format(value, element.accessibilityFrame())
        }
        let rendered = RenderedViewTestSupport.values(in: host).compactMap { $0 as? Text }
            .flatMap(RenderedViewTestSupport.strings).filter { !$0.isEmpty }
        let window = host.window
        return "window visible=\(window?.isVisible ?? false) occlusion=\(window?.occlusionState.rawValue ?? 0)"
            + " | views: \(views.joined(separator: "; ")) | accessible: \(accessible.joined(separator: "; "))"
            + " | rendered: \(rendered.map { $0.prefix(24) })"
    }

    private func accessibilityElements(in root: NSView) -> [NSAccessibilityProtocol] {
        var pending: [Any] = [root] + NSAccessibility.unignoredChildrenForOnlyChild(from: root)
        var visited: Set<ObjectIdentifier> = []
        var result: [NSAccessibilityProtocol] = []
        while let candidate = pending.popLast() {
            guard let object = candidate as? NSObject, visited.insert(ObjectIdentifier(object)).inserted,
                  let element = candidate as? NSAccessibilityProtocol else { continue }
            result.append(element)
            pending.append(contentsOf: element.accessibilityChildren() ?? [])
            if let view = candidate as? NSView { pending.append(contentsOf: view.subviews) }
        }
        return result
    }

    /// Capture only after the host accepts an async render. cacheDisplay can itself lay out the host, so read the
    /// item's frame and first-line bounds after that capture, together on the main actor without another render.
    private func bulletCenter(
        in host: NSHostingView<AnyView>, window: NSWindow, item: HostedText
    ) async throws -> (center: CGFloat, firstLine: CGRect) {
        var capture: (center: CGFloat, firstLine: CGRect)?
        var lastError: Error?
        var renderReady = false
        await TestWait.until(timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
                             failureMessage: "The real bullet must produce visible gutter pixels",
                             diagnostics: {
            let state = "renderReady=\(renderReady) occlusion=\(window.occlusionState.rawValue) missing=[]"
                + " lastCapture=\(lastError.map { String(describing: $0) } ?? "not attempted") wait=bulletCenter"
                + " | \(self.hostedLayoutDescription(host))"
            XCTFail(state)
            return state
        }, {
            host._renderForTest(interval: 0)
            renderReady = host._renderAsyncForTest(interval: 0)
            guard renderReady else { return false }
            do { capture = try self.bulletCenterOnce(in: host, window: window, item: item); return true } catch {
                lastError = error
                return false
            }
        })
        if let capture { return capture }
        throw lastError ?? CocoaError(.coderInvalidValue)
    }

    private struct CaptureNotReady: Error, CustomStringConvertible { let description: String }

    private func bulletCenterOnce(
        in host: NSView, window: NSWindow, item: HostedText
    ) throws -> (center: CGFloat, firstLine: CGRect) {
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let itemFrame = item.frame
        let firstLine = try XCTUnwrap(item.accessibilityCell).accessibilityFrame(for: NSRange(location: 0, length: 1))
        let lineHeight = firstLine.height
        let screen = window.convertToScreen(host.convert(host.bounds, to: nil))
        let scaleX = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / host.bounds.height
        // Only the bullet occupies the gutter before the item's text; bitmap Y increases downward.
        let gutterEdge = (itemFrame.minX - screen.minX - 4) * scaleX
        let scanTop = (screen.maxY - itemFrame.maxY - lineHeight) * scaleY
        let itemBottom = (screen.maxY - itemFrame.minY) * scaleY
        guard [scaleX, scaleY, gutterEdge, scanTop, itemBottom, lineHeight].allSatisfy(\.isFinite),
              scaleX > 0, scaleY > 0, lineHeight > 0 else {
            throw CaptureNotReady(description: "no finite, positive host geometry; item=\(itemFrame) host=\(screen)")
        }
        let gutterEnd = Int(min(CGFloat(bitmap.pixelsWide), max(0, gutterEdge)))
        let top = Int(min(CGFloat(bitmap.pixelsHigh), max(0, scanTop)))
        let bottom = Int(min(CGFloat(bitmap.pixelsHigh), max(0, itemBottom)))
        guard gutterEnd > 0, top < bottom else {
            throw CaptureNotReady(description: "empty gutter or vertical range; item=\(itemFrame) host=\(screen)")
        }
        var rows: [Int] = []
        for y in top..<bottom {
            for x in 0..<gutterEnd {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      color.alphaComponent > 0.5 else { continue }
                if max(color.redComponent, color.greenComponent, color.blueComponent) < 0.5 { rows.append(y); break }
            }
        }
        guard let first = rows.first, let last = rows.last else {
            throw CaptureNotReady(description:
                "no gutter pixels; item=\(itemFrame) host=\(screen) gutterEnd=\(gutterEnd) rows=\(top)..<\(bottom)")
        }
        guard first > top else {
            throw CaptureNotReady(description: "bullet pixels touch the scan's top edge; item=\(itemFrame) host=\(screen)")
        }
        return (screen.maxY - CGFloat(first + last + 1) / (2 * scaleY), firstLine)
    }
}

@MainActor private final class LayoutMeasurements { var heights: [String: CGFloat] = [:] }
