import Foundation
import XCTest
@testable import Pensieve

@MainActor
final class AntigravityCLITests: XCTestCase {
    func testAgyAndAntigravityInAnyCasePreviewTheSameDeployment() async {
        let fixture: CLIDeployFixture
        do {
            fixture = try CLIDeployFixture(installed: [.antigravity])
        } catch {
            XCTFail("Failed to create CLIDeployFixture: \(error)")
            return
        }

        let canonical = await fixture.handler.handle(
            fixture.request(agents: ["antigravity"], dryRun: true),
            context: fixture.context
        )
        let titleCase = await fixture.handler.handle(
            fixture.request(agents: ["Antigravity"], dryRun: true),
            context: fixture.context
        )
        let alias = await fixture.handler.handle(
            fixture.request(agents: ["AGY"], dryRun: true),
            context: fixture.context
        )

        for (label, reply) in [("antigravity", canonical), ("Antigravity", titleCase), ("AGY", alias)] {
            XCTAssertTrue(reply.envelope.ok, "\(label) preview must succeed")
            XCTAssertEqual(reply.exitCode, 0, "\(label) preview exit code must be 0")
            guard case let .object(fields) = reply.envelope.data,
                  case let .array(changes) = fields["changes"] else {
                XCTFail("\(label) preview missing changes array")
                continue
            }
            XCTAssertEqual(changes.count, 1, "\(label) preview must list exactly one change")
            guard case let .object(change) = changes.first else {
                XCTFail("\(label) preview change must be an object")
                continue
            }
            XCTAssertEqual(change["agent"], .string("antigravity"), "\(label) must resolve to antigravity")
        }

        XCTAssertEqual(titleCase.envelope.data, canonical.envelope.data)
        XCTAssertEqual(alias.envelope.data, canonical.envelope.data)

        let gemini = await fixture.handler.handle(
            fixture.request(agents: ["gemini"], dryRun: true),
            context: fixture.context
        )
        XCTAssertFalse(gemini.envelope.ok, "gemini must not resolve to Antigravity")
        XCTAssertEqual(gemini.envelope.error?.code, "agent_not_found")
    }
}
