import AppKit
import SwiftUI
import XCTest
@testable import Pensieve

// The hosted-text readers: how a test reaches rendered text and the bullet's pixels.
extension SkillPreviewLayoutTests {
    struct HostedText {
        let field: NSTextField

        var stringValue: String { field.stringValue }

        /// The SelectionOverlay parent's bounds are SwiftUI's text box; the field itself extends 2 pt wider on each side.
        var frame: CGRect {
            let container = frameView
            guard let window = container.window else { return .zero }
            return window.convertToScreen(container.convert(container.bounds, to: nil))
        }

        var accessibilityCell: NSAccessibilityProtocol? {
            field.cell as? NSAccessibilityProtocol
        }

        private var frameView: NSView {
            var current = field.superview
            while let view = current {
                if String(describing: type(of: view)).contains("SelectionOverlay") {
                    return view
                }
                current = view.superview
            }
            return field.superview ?? field
        }
    }

    func hostedTexts(in root: NSView) -> [HostedText] {
        var pending: [NSView] = [root]
        var result: [HostedText] = []
        while let view = pending.popLast() {
            if let field = view as? NSTextField {
                result.append(HostedText(field: field))
            }
            pending.append(contentsOf: view.subviews)
        }
        return result
    }

    func fontSize(of text: HostedText) throws -> CGFloat {
        let attributed = text.field.attributedStringValue
        if attributed.length > 0,
           let font = attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont {
            return font.pointSize
        }
        return try XCTUnwrap(text.field.font).pointSize
    }

    func text(_ value: String, in host: NSHostingView<AnyView>) async throws -> HostedText {
        let texts = try await settledTexts([value], in: host)
        return try XCTUnwrap(texts[value])
    }

    /// Keep text materialization separate from render acceptance. A full-suite expiry can report
    /// renderReady=true while marker text is missing; preserve both observations on timeout.
    /// Neither predicate reads an expected indent, marker width or bullet position.
    func settledTexts(
        _ values: [String], in host: NSHostingView<AnyView>
    ) async throws -> [String: HostedText] {
        var found: [String: HostedText] = [:]
        var renderReady = false
        await TestWait.until(timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
                             failureMessage: "Rendered text \(values) must finish hosted layout",
                             diagnostics: {
            let state = "renderReady=\(renderReady) occlusion=\(host.window?.occlusionState.rawValue ?? 0)"
                + " missing=\(values.filter { found[$0] == nil }) wait=renderedTexts"
                + " | \(self.hostedLayoutDescription(host))"
            XCTFail(state)
            return state
        }, {
            host._renderForTest(interval: 0)
            let texts = self.hostedTexts(in: host)
            found = [:]
            for value in values {
                guard let match = texts.first(where: {
                    $0.stringValue == value && $0.frame.width > 0
                }) else { continue }
                found[value] = match
            }
            renderReady = host._renderAsyncForTest(interval: 0)
            return found.count == values.count && renderReady
        })
        for value in values where found[value] == nil {
            XCTFail("Rendered text '\(value)' never appeared")
        }
        return found
    }

    /// What a failed wait saw: each hosted text view with its overlay frame, each accessible text,
    /// the texts SwiftUI rendered, and the window.
    func hostedLayoutDescription(_ host: NSView) -> String {
        let views = hostedTexts(in: host).compactMap { text -> String? in
            let value = text.stringValue
            guard !value.isEmpty else { return nil }
            let frame = text.frame
            return "'\(value.prefix(24))'@\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))"
        }
        let accessible = accessibilityElements(in: host).compactMap { element -> String? in
            guard let value = element.accessibilityValue() as? String, !value.isEmpty else { return nil }
            let frame = element.accessibilityFrame()
            return "'\(value.prefix(24))'@\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))"
        }
        let rendered = RenderedViewTestSupport.values(in: host).compactMap { $0 as? Text }
            .flatMap(RenderedViewTestSupport.strings).filter { !$0.isEmpty }
        let window = host.window
        return "window visible=\(window?.isVisible ?? false) occlusion=\(window?.occlusionState.rawValue ?? 0)"
            + " | views: \(views.joined(separator: "; "))"
            + " | accessible: \(accessible.joined(separator: "; "))"
            + " | rendered: \(rendered.map { $0.prefix(24) })"
    }

    private func accessibilityElements(in root: NSView) -> [NSAccessibilityProtocol] {
        var pending: [Any] = [root] + NSAccessibility.unignoredChildrenForOnlyChild(from: root)
        var visited: Set<ObjectIdentifier> = []
        var result: [NSAccessibilityProtocol] = []
        while let candidate = pending.popLast() {
            guard let object = candidate as? NSObject,
                  visited.insert(ObjectIdentifier(object)).inserted,
                  let element = candidate as? NSAccessibilityProtocol else { continue }
            result.append(element)
            pending.append(contentsOf: element.accessibilityChildren() ?? [])
            if let view = candidate as? NSView { pending.append(contentsOf: view.subviews) }
        }
        return result
    }

    /// Capture only after the host accepts an async render. cacheDisplay can itself lay out the host, so read the
    /// item's frame and first-line bounds after that capture, together on the main actor without another render.
    func bulletCenter(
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
            do {
                capture = try self.bulletCenterOnce(in: host, window: window, item: item)
                return true
            } catch {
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
        let cell = try XCTUnwrap(item.accessibilityCell)
        let firstLine = cell.accessibilityFrame(for: NSRange(location: 0, length: 1))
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
        let gutter = 0..<gutterEnd
        var rows: [Int] = []
        for y in top..<bottom {
            for x in gutter {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      color.alphaComponent > 0.5 else { continue }
                if max(color.redComponent, color.greenComponent, color.blueComponent) < 0.5 {
                    rows.append(y)
                    break
                }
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
