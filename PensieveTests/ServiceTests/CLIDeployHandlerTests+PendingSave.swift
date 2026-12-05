import Foundation
import SwiftData
import XCTest
@testable import Pensieve

extension CLIDeployHandlerTests {
    func testDeployRefusedWhileARenameSavesSaysRetry() async throws {
        try await assertDeployRefusedWhileRenameGoesThrough()
        try await assertDeployRefusedWhileRenameMovesBack()
        try await assertUnrelatedDeployFailureStaysNonRetryable()
    }

    private func assertDeployRefusedWhileRenameGoesThrough() async throws {
        let h = try makeRenameFixture()
        let service = h.waitingWriteDeployments()
        let handler = CLIDeployHandler(service: service, files: h.files)
        let parent = (h.root as NSString).deletingLastPathComponent
        let deployed = await handler.handle(renameRequest("deploy", slug: "alpha", root: h.root), context: h.context)
        XCTAssertEqual(deployed.exitCode, 0)
        XCTAssertTrue(deployed.envelope.ok)
        XCTAssertEqual(try h.files.symlinkTarget(at: parent + "/agent/alpha"), h.store.baseDir + "/alpha")

        XCTAssertTrue(h.rename())
        try h.arrivePeer()
        try h.refreshWaitingWriteWindow()

        let bytes = try ManifestSaveFixture.manifestBytes(root: h.root, files: h.files)
        let intents = try h.manifest.snapshot(from: h.context).deployIntents
        let artifacts = try h.waitingWriteArtifacts()
        let commands: [(String, Bool)] = [("deploy", false), ("undeploy", false), ("deploy", true), ("undeploy", true)]
        for (command, dryRun) in commands {
            let reply = await handler.handle(renameRequest(command, slug: "zulu", dryRun: dryRun, root: h.root),
                context: h.context)
            assertPendingRenameRefusal(reply)
            XCTAssertEqual(try ManifestSaveFixture.manifestBytes(root: h.root, files: h.files), bytes)
            XCTAssertEqual(try h.manifest.snapshot(from: h.context).deployIntents, intents)
            XCTAssertEqual(try h.waitingWriteArtifacts(), artifacts)
            XCTAssertEqual(h.saves.pendingCount, 1)
        }

        var pulled = try h.manifest.read(fromRoot: h.root)
        pulled.skills.removeAll { $0.slug == "zulu" }
        for index in pulled.categories.indices { pulled.categories[index].skillSlugs.removeAll { $0 == "zulu" } }
        pulled.deployIntents.removeAll { $0.skillSlug == "zulu" }
        try h.manifest.write(pulled, toRoot: h.root)
        try h.moveHead()
        await h.saves.waitUntilIdle()
        XCTAssertNil(h.library.error)
        XCTAssertEqual(h.skill.directoryName, "zulu")

        let undeployed = await handler.handle(renameRequest("undeploy", slug: "zulu", root: h.root), context: h.context)
        XCTAssertEqual(undeployed.exitCode, 0)
        XCTAssertTrue(undeployed.envelope.ok)
        XCTAssertEqual(undeployed.envelope.changed, true)
        XCTAssertFalse(try h.files.entryExistsWithoutFollowingLinks(at: parent + "/agent/zulu"))
    }

    private func assertDeployRefusedWhileRenameMovesBack() async throws {
        let h = try makeRenameFixture()
        let service = h.waitingWriteDeployments()
        let handler = CLIDeployHandler(service: service, files: h.files)
        let parent = (h.root as NSString).deletingLastPathComponent
        let deployed = await handler.handle(renameRequest("deploy", slug: "alpha", root: h.root), context: h.context)
        XCTAssertEqual(deployed.exitCode, 0)
        XCTAssertTrue(deployed.envelope.ok)

        XCTAssertTrue(h.rename())
        try h.arrivePeer()
        let refused = await handler.handle(renameRequest("undeploy", slug: "zulu", root: h.root), context: h.context)
        assertPendingRenameRefusal(refused)

        await h.saves.waitUntilIdle()
        XCTAssertEqual(h.library.error, h.takenMessage())
        XCTAssertEqual(h.skill.directoryName, "alpha")

        let missing = await handler.handle(renameRequest("undeploy", slug: "zulu", root: h.root), context: h.context)
        XCTAssertEqual(missing.exitCode, 4)
        XCTAssertEqual(missing.envelope.error?.code, "skill_not_found")
        XCTAssertEqual(missing.envelope.error?.retryable, false)

        let undeployed = await handler.handle(renameRequest("undeploy", slug: "alpha", root: h.root), context: h.context)
        XCTAssertEqual(undeployed.exitCode, 0)
        XCTAssertTrue(undeployed.envelope.ok)
        XCTAssertEqual(undeployed.envelope.changed, true)
        XCTAssertFalse(try h.files.entryExistsWithoutFollowingLinks(at: parent + "/agent/alpha"))
    }

    private func assertUnrelatedDeployFailureStaysNonRetryable() async throws {
        let h = try CLIDeployFixture(save: { _ in throw DeployStubFailure() })
        let reply = await h.handler.handle(h.request(), context: h.context)
        XCTAssertEqual(reply.exitCode, 1)
        XCTAssertEqual(reply.envelope.error?.code, "deploy_failed")
        XCTAssertEqual(reply.envelope.error?.hint, "Open Pensieve to check the deployment.")
        XCTAssertEqual(reply.envelope.error?.retryable, false)
    }

    private func makeRenameFixture() throws -> SkillRenameTakeoverFixture {
        let h = try SkillRenameTakeoverFixture(record: false, leftovers: false)
        addTeardownBlock { @MainActor in
            await h.saves.waitUntilIdle()
            h.cleanup()
        }
        return h
    }

    private func renameRequest(_ command: String, slug: String, dryRun: Bool = false, root: String) -> CLIRequest {
        CLIRequest(command: command, arguments: [slug], deployment: CLIDeployOptions(
            agents: ["claude"], global: true, project: nil, machines: [], dryRun: dryRun, workingDirectory: root))
    }

    private func assertPendingRenameRefusal(_ reply: CLIReply, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(reply.exitCode, 1, file: file, line: line)
        XCTAssertFalse(reply.envelope.ok, file: file, line: line)
        XCTAssertEqual(reply.envelope.error?.code, "deploy_failed", file: file, line: line)
        XCTAssertEqual(reply.envelope.error?.message,
            "Pensieve is still saving the rename of “Zulu”. Try again in a moment.", file: file, line: line)
        XCTAssertEqual(reply.envelope.error?.hint, "Wait a moment, then run this command again.", file: file, line: line)
        XCTAssertEqual(reply.envelope.error?.retryable, true, file: file, line: line)
    }
}
