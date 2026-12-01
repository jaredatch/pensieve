import AppKit
import SwiftUI
import XCTest

extension SkillHistoryAsyncTests {
    private enum ActionTargetResolution {
        case found(CGRect)
        case outsideBounds(String)
        case missing(String)
        case ambiguous(String)
    }

    /// Wait for the named History action button to render enabled with unique, valid geometry,
    /// send one mouse down/up pair to its center, and wait for the read to start.
    /// Never sweeps or retries clicks; missing readiness or ambiguous geometry fails without clicking.
    func clickRenderedAction(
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
}
