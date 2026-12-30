import AppKit
import SwiftUI

/// Fixed-order monochrome agent marks at the trailing edge of a Skills row. Solid marks indicate
/// agents the skill is deployed to on any Mac; faint marks sit at a quarter of solid strength so
/// each agent keeps its slot from row to row.
struct SkillRowMarksView: View {
    static let markSize: CGFloat = 12
    static let markSpacing: CGFloat = Spacing.xs
    static let faintOpacity: Double = 0.25

    let marks: ListRowModel.DeploymentMarks
    @Environment(\.backgroundProminence) private var backgroundProminence

    var body: some View {
        HStack(spacing: Self.markSpacing) {
            ForEach(marks.slots) { slot in
                PlatformMark(platform: slot.platform)
                    .frame(width: Self.markSize, height: Self.markSize)
                    .opacity(slot.isDeployed ? 1 : Self.faintOpacity)
            }
        }
        .foregroundStyle(backgroundProminence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(marks.summary)
        .help(marks.summary)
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
