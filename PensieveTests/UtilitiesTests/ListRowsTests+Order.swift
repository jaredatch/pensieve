import XCTest
@testable import Pensieve

extension ListRowsTests {
    func testAgentsComeInTheAgreedOrderWithTheirStoredNamesUnchanged() {
        let expectedOrder: [PlatformTarget] = [
            .claudeCode, .codex, .grok, .antigravity, .cursor, .openClaw, .hermes
        ]
        XCTAssertEqual(PlatformTarget.allCases, expectedOrder)
        XCTAssertEqual(
            expectedOrder.map(\.rawValue),
            ["claudeCode", "codex", "grok", "antigravity", "cursor", "openClaw", "hermes"]
        )
        XCTAssertEqual(
            expectedOrder.map(\.displayName),
            ["Claude Code", "Codex", "Grok", "Antigravity", "Cursor", "OpenClaw", "Hermes"]
        )

        let deployments = SkillListDeployments(deployIndex: .empty, localAgents: PlatformTarget.allCases)
        let row = skillRow("Alpha", deployments: deployments, dates: sampleDates())
        XCTAssertEqual(row.marks?.slots.map(\.platform), expectedOrder)
    }
}
