import AppKit
import SwiftData
import SwiftUI
import XCTest
@testable import Pensieve

extension SkillRowHostTests {
    func testAnAgentTheSkillIsNotOnDrawsADotInItsSlot() throws {
        let allOn = mountRow(sevenAgentRowModel(deployed: PlatformTarget.allCases), width: 320)
        allOn.window.appearance = NSAppearance(named: .aqua)
        allOn.host.appearance = NSAppearance(named: .aqua)
        let oneOn = mountRow(sevenAgentRowModel(deployed: [.codex]), width: 320)
        let noneOn = mountRow(sevenAgentRowModel(deployed: []), width: 320)

        let allMarks = renderedPlatformMarks(in: allOn.host)
        let allSlots = renderedSlotFrames(in: allOn.host)
        XCTAssertEqual(allMarks.count, 7, "Skill on all seven agents must draw seven marks")
        XCTAssertEqual(renderedDots(in: allOn.host).count, 0, "Skill on all seven agents must draw no dots")
        try assertAllSevenMarksAndHermesWeight(in: allOn.host, marks: allMarks, slots: allSlots)

        let oneMarks = renderedPlatformMarks(in: oneOn.host)
        let oneDots = renderedDots(in: oneOn.host)
        let oneSlots = renderedSlotFrames(in: oneOn.host)
        XCTAssertEqual(oneMarks.count, 1, "Skill on one agent must draw one mark")
        XCTAssertEqual(oneDots.count, 6, "Skill on one agent must draw six dots")
        try assertSlotStripGeometry(oneSlots)
        assertSameSlotCenters(oneSlots, allSlots)
        XCTAssertEqual(oneMarks[0].width, 13, accuracy: 0.5)
        XCTAssertEqual(oneMarks[0].midX, oneSlots[1].midX, accuracy: 0.5)
        XCTAssertEqual(oneMarks[0].midY, oneSlots[1].midY, accuracy: 0.5)
        for (dot, slot) in zip(oneDots, [oneSlots[0]] + Array(oneSlots.dropFirst(2))) {
            assertCenteredDot(dot, in: slot)
        }

        let noneDots = renderedDots(in: noneOn.host)
        let noneSlots = renderedSlotFrames(in: noneOn.host)
        XCTAssertEqual(renderedPlatformMarks(in: noneOn.host).count, 0, "Skill on no agents must draw no marks")
        XCTAssertEqual(noneDots.count, 7, "Skill on no agents must draw seven dots")
        try assertSlotStripGeometry(noneSlots)
        assertSameSlotCenters(noneSlots, allSlots)
        for (dot, slot) in zip(noneDots, noneSlots) {
            assertCenteredDot(dot, in: slot)
        }
    }

    func testPointingAnywhereInASlotGivesThatAgentsTip() throws {
        let model = sevenAgentRowModel(deployed: [.claudeCode, .grok, .hermes])
        let mounted = mountRow(model, width: 320)
        let summary = try XCTUnwrap(model.marks?.summary)
        let slots = renderedSlotFrames(in: mounted.host)
        try assertSlotStripGeometry(slots)

        let tips = renderedTooltips(in: mounted.host)
        XCTAssertEqual(tips.count, 7, "Each of the seven slots must carry its own tip; got \(tips.map(\.text))")
        XCTAssertFalse(tips.contains { $0.text == summary }, "No tip may carry the whole-strip summary sentence")

        let expectedTips = [
            "Claude Code", "Not on Codex", "Grok", "Not on Antigravity",
            "Not on Cursor", "Not on OpenClaw", "Hermes"
        ]
        for ((tip, expected), slot) in zip(zip(tips, expectedTips), slots) {
            XCTAssertEqual(tip.text, expected)
            XCTAssertEqual(tip.frame.width, 14, accuracy: 0.5, "Tip area must cover the full 14 pt slot width")
            XCTAssertEqual(tip.frame.height, 14, accuracy: 0.5, "Tip area must cover the full 14 pt slot height")
            XCTAssertEqual(tip.frame.midX, slot.midX, accuracy: 0.5)
            XCTAssertEqual(tip.frame.midY, slot.midY, accuracy: 0.5)
            XCTAssertTrue(tip.coversFullSlot, "Slot '\(expected)' must expand its hit area over the whole 14 pt slot")
        }

        let offHermes = mountRow(sevenAgentRowModel(deployed: [.claudeCode]), width: 320)
        XCTAssertEqual(renderedTooltips(in: offHermes.host).last?.text, "Not on Hermes")

        let axInfo = renderedAccessibility(in: mounted.host)
        XCTAssertFalse(axInfo.labels.isEmpty, "Mounted row accessibility attachments must be readable")
        XCTAssertEqual(axInfo.labels.filter { $0 == summary }.count, 1,
                       "Row accessibility must carry the summary once: \(axInfo.labels)")
        XCTAssertTrue(axInfo.marksStripIgnoresChildren,
                      "Marks strip must ignore child elements so VoiceOver does not get seven stops")
        XCTAssertTrue(axInfo.rowCombinesChildren,
                      "Row must combine its children into one accessibility element")
        XCTAssertFalse(axInfo.labels.contains { $0.contains("Not on ") },
                       "VoiceOver must not expose per-slot undeployed tips: \(axInfo.labels)")
        for target in PlatformTarget.allCases {
            XCTAssertFalse(axInfo.labels.contains(target.displayName),
                           "VoiceOver must not expose individual slot elements: \(axInfo.labels)")
        }
    }

    func testASelectedRowKeepsItsDotsStrongWithAndWithoutFocus() async throws {
        for (appearance, scheme) in [(NSAppearance.Name.aqua, ColorScheme.light), (.darkAqua, .dark)] {
            try await assertUnfocusedListSelectionDotStrength(appearance: appearance, scheme: scheme)
            try assertFocusedSelectionDotStrength(appearance: appearance, scheme: scheme)
        }
    }
}
