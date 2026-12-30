import AppKit
import SwiftUI

/// Fixed-order monochrome agent marks at the trailing edge of a Skills row. Deployed agents draw
/// their optically balanced mark; undeployed agents draw a quiet centered dot so each agent keeps
/// its slot from row to row.
struct SkillRowMarksView: View {
    static let slotSize: CGFloat = 14
    static let slotSpacing: CGFloat = 3
    static let dotSize: CGFloat = 3

    let marks: ListRowModel.DeploymentMarks
    var isSelected = false
    @Environment(\.backgroundProminence) private var backgroundProminence

    var body: some View {
        HStack(spacing: Self.slotSpacing) {
            ForEach(marks.slots) { slot in
                slotView(for: slot)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(marks.summary)
    }

    private func slotView(for slot: ListRowModel.MarkSlot) -> some View {
        ZStack {
            if slot.isDeployed {
                let size = Self.markSize(for: slot.platform)
                PlatformMark(platform: slot.platform, symbolWeight: slot.platform == .hermes ? .medium : nil)
                    .foregroundStyle(markStyle)
                    .frame(width: size, height: size)
            } else {
                Circle()
                    .fill(dotStyle)
                    .frame(width: Self.dotSize, height: Self.dotSize)
            }
        }
        .frame(width: Self.slotSize, height: Self.slotSize)
        .contentShape(Rectangle())
        .help(slot.tip)
    }

    private var markStyle: AnyShapeStyle {
        backgroundProminence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)
    }

    private var dotStyle: AnyShapeStyle {
        isSelected ? DesignTokens.skillRowSelectedDot : AnyShapeStyle(DesignTokens.skillRowDot)
    }

    static func markSize(for platform: PlatformTarget) -> CGFloat {
        switch platform {
        case .claudeCode: 14
        case .codex: 13
        case .grok: 14
        case .antigravity: 12
        case .cursor: 12
        case .openClaw: 12
        case .hermes: 12
        }
    }
}

/// The Macs line on a multi-Mac Skills row. Draws whole cleaned Mac names separated by ", "; when
/// they exceed the available width, ends after the last whole name that fits with "+ N more", or
/// falls back to the Mac count alone ("3 Macs") when even the first name cannot fit beside it.
struct SkillRowMacsLine: View {
    let macNames: [String]
    @State private var availableWidth: CGFloat?

    var body: some View {
        Text(verbatim: Self.fittedText(for: macNames, availableWidth: availableWidth))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                availableWidth = newWidth
            }
    }

    static func fittedText(for macNames: [String], availableWidth: CGFloat?) -> String {
        guard !macNames.isEmpty else { return "" }
        let full = macNames.joined(separator: ", ")
        guard let availableWidth, availableWidth > 0 else { return full }
        let font = NSFont.preferredFont(forTextStyle: .subheadline)
        func fits(_ candidate: String) -> Bool {
            ceil((candidate as NSString).size(withAttributes: [.font: font]).width) <= availableWidth
        }
        if fits(full) { return full }
        if macNames.count > 1 {
            for visibleCount in stride(from: macNames.count - 1, through: 1, by: -1) {
                let remaining = macNames.count - visibleCount
                let prefix = macNames.prefix(visibleCount).joined(separator: ", ")
                let candidate = "\(prefix) + \(remaining) more"
                if fits(candidate) { return candidate }
            }
        }
        return ListRows.counted(macNames.count, "Mac")
    }
}
