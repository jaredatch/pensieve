import Foundation
import XCTest
@testable import Pensieve

final class AntigravityImportTests: XCTestCase {
    private var fileService: FileService!
    private var tempDir: String!

    override func setUpWithError() throws {
        fileService = FileService()
        tempDir = TestTemporaryDirectory.path + "PensieveAntigravityImportTests-\(UUID().uuidString)"
        try fileService.createDirectory(at: tempDir)
    }

    override func tearDownWithError() throws {
        if let tempDir, fileService.directoryExists(at: tempDir) {
            try fileService.deleteDirectory(at: tempDir)
        }
    }

    func testTheWizardFindsOnlyOtherToolsSkillsInAntigravitysOwnFolder() {
        let tempHome = tempDir + "/home"
        let storeRoot = tempDir + "/.pensieve"
        let antigravityDir = PathConstants.agentSkillsDirectory(.antigravity, home: tempHome)
        let expectedPath = antigravityDir + "/third-party-skill/SKILL.md"

        guard seedRealHomeLayout(tempHome: tempHome, storeRoot: storeRoot, antigravityDir: antigravityDir) else {
            return
        }

        let scanner = ImportScanner(
            fileService: fileService,
            claudeSkillsDir: PathConstants.agentSkillsDirectory(.claudeCode, home: tempHome),
            grokSkillsDir: PathConstants.agentSkillsDirectory(.grok, home: tempHome),
            cursorRulesDir: PathConstants.agentSkillsDirectory(.cursor, home: tempHome),
            codexSkillsDir: PathConstants.agentSkillsDirectory(.codex, home: tempHome),
            antigravitySkillsDir: antigravityDir,
            storeRoot: storeRoot
        )

        let discovered = scanner.scan()
        XCTAssertEqual(discovered.count, 1, "Expected only the other tool's skill in Antigravity's folder")
        XCTAssertEqual(discovered.first?.name, "Third Party Skill")
        XCTAssertEqual(discovered.first?.sourcePlatform, "antigravity")
        XCTAssertEqual(discovered.first?.sourcePath, expectedPath)

        let resultsView = ImportResultsView(
            importVM: ImportViewModel(
                scanner: scanner,
                skillStore: SkillStore(fileService: fileService, baseDir: storeRoot + "/skills", storeRoot: storeRoot),
                lockPath: tempDir + "/import.lock",
                manifestRoot: storeRoot
            ),
            onImport: {}
        )
        XCTAssertEqual(resultsView.platformDisplayName("antigravity"), "Antigravity")

        verifyFactoryWiring()
    }

    private func seedRealHomeLayout(tempHome: String, storeRoot: String, antigravityDir: String) -> Bool {
        let ignoredSkills: [(String, String)] = [
            (tempHome + "/.gemini/antigravity-cli/skills/cli-skill/SKILL.md", "CLI Only"),
            (tempHome + "/.gemini/skills/gemini-skill/SKILL.md", "Gemini Only"),
            (tempHome + "/.agents/skills/agents-skill/SKILL.md", "Agents Only")
        ]
        do {
            for (path, title) in ignoredSkills {
                try fileService.writeFile(at: path, content: "---\nname: \(title)\n---\nIgnored skill body.\n")
            }
            try fileService.writeFile(
                at: antigravityDir + "/third-party-skill/SKILL.md",
                content: "---\nname: Third Party Skill\ndescription: Left by another tool\n---\nKeep me.\n"
            )
            let storeSkill = storeRoot + "/skills/pensieve-deployed"
            try fileService.writeFile(
                at: storeSkill + "/SKILL.md",
                content: "---\nname: Pensieve Deployed\n---\nAlready in store.\n"
            )
            try fileService.createSymlink(at: antigravityDir + "/pensieve-deployed", pointingTo: storeSkill)
            return true
        } catch {
            XCTFail("Failed to seed import layout: \(error)")
            return false
        }
    }

    private func verifyFactoryWiring() {
        let runtimePaths = AppRuntimePaths(
            storeRoot: tempDir + "/factory-store",
            appSupportDir: tempDir + "/factory-support"
        )
        guard let factoryAntigravityDir = runtimePaths.deployPaths.userSkillsRoot(for: .antigravity) else {
            XCTFail("Factory deployPaths must provide an Antigravity user skills root")
            return
        }
        let factorySkillPath = factoryAntigravityDir + "/factory-skill/SKILL.md"
        do {
            try fileService.writeFile(
                at: factorySkillPath,
                content: "---\nname: Factory Skill\ndescription: Wired via factory\n---\nFactory body.\n"
            )
        } catch {
            XCTFail("Failed to seed factory skill: \(error)")
            return
        }

        let factoryDiscovered = runtimePaths.makeImportScanner(fileService: fileService).scan()
        XCTAssertEqual(factoryDiscovered.count, 1)
        XCTAssertEqual(factoryDiscovered.first?.name, "Factory Skill")
        XCTAssertEqual(factoryDiscovered.first?.sourcePlatform, "antigravity")
        XCTAssertEqual(factoryDiscovered.first?.sourcePath, factorySkillPath)
    }
}
