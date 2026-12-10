import XCTest
@testable import Pensieve

final class AgentDetectionServiceTests: XCTestCase {

    /// Host-independent stub: the service's real filesystem/PATH reads are fully replaced,
    /// so results depend only on what this stub is told is present (never on host installs).
    private struct StubProbe: EnvironmentProbe {
        var presentDirectories: Set<String> = []
        var presentFiles: Set<String> = []
        var presentExecutables: Set<String> = []

        func directoryExists(at path: String) -> Bool { presentDirectories.contains(path) }
        func fileExists(at path: String) -> Bool { presentFiles.contains(path) }
        func executableExists(named name: String) -> Bool { presentExecutables.contains(name) }
    }

    /// Named fixture home shared by the probe and the service.
    private let home = TestPaths.homeDirectory

    func testOnlyOpenClawAndHermesPresent() {
        let probe = StubProbe(presentDirectories: [home + "/.openclaw", home + "/.hermes"])
        let service = AgentDetectionService(probe: probe, homeDirectory: TestPaths.homeDirectory,
            applicationsDirectory: home + "/Applications")
        XCTAssertEqual(service.installedPlatforms(), [.openClaw, .hermes])
    }

    func testNonePresentReturnsEmpty() {
        let service = AgentDetectionService(probe: StubProbe(), homeDirectory: TestPaths.homeDirectory,
            applicationsDirectory: home + "/Applications")
        XCTAssertEqual(service.installedPlatforms(), [])
    }

    func testAllPresentReturnsEveryPlatform() {
        let probe = StubProbe(presentDirectories: [
            home + "/.claude", home + "/.grok", home + "/.cursor", home + "/.codex",
            home + "/.openclaw", home + "/.hermes", home + "/.gemini/config"
        ])
        let service = AgentDetectionService(probe: probe, homeDirectory: TestPaths.homeDirectory,
            applicationsDirectory: home + "/Applications")
        XCTAssertEqual(service.installedPlatforms(), PlatformTarget.allCases)
    }

    func testCLIOnlyCounts() {
        // Config dir absent, executable on PATH present → installed.
        let probe = StubProbe(presentExecutables: ["codex"])
        let service = AgentDetectionService(probe: probe, homeDirectory: TestPaths.homeDirectory,
            applicationsDirectory: home + "/Applications")
        XCTAssertTrue(service.isInstalled(.codex))
        XCTAssertEqual(service.installedPlatforms(), [.codex])
    }

    func testGrokDetectedByDirectory() {
        let service = AgentDetectionService(
            probe: StubProbe(presentDirectories: [home + "/.grok"]),
            homeDirectory: TestPaths.homeDirectory, applicationsDirectory: home + "/Applications"
        )
        XCTAssertTrue(service.isInstalled(.grok))
        XCTAssertEqual(service.installedPlatforms(), [.grok])
    }

    func testGrokDetectedByExecutable() {
        let service = AgentDetectionService(
            probe: StubProbe(presentExecutables: ["grok"]),
            homeDirectory: TestPaths.homeDirectory, applicationsDirectory: home + "/Applications"
        )
        XCTAssertTrue(service.isInstalled(.grok))
        XCTAssertEqual(service.installedPlatforms(), [.grok])
    }

    func testGrokAbsentWhenNoSignal() {
        let service = AgentDetectionService(probe: StubProbe(), homeDirectory: TestPaths.homeDirectory,
            applicationsDirectory: home + "/Applications")
        XCTAssertFalse(service.isInstalled(.grok))
    }

    func testCursorDetectedViaAppBundle() {
        let probe = StubProbe(presentDirectories: [home + "/Applications/Cursor.app"])
        let service = AgentDetectionService(probe: probe, homeDirectory: TestPaths.homeDirectory,
            applicationsDirectory: home + "/Applications")
        XCTAssertTrue(service.isInstalled(.cursor))
        XCTAssertEqual(service.installedPlatforms(), [.cursor])
    }

    func testSystemEnvironmentProbeRequiresExecutableBitForCLI() throws {
        let tempDir = TestTemporaryDirectory.path + "PensieveAgentDetectionTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let toolPath = tempDir + "/faketool"
        try "not executable".write(toFile: toolPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: toolPath)

        let probe = SystemEnvironmentProbe(fileService: FileService(), pathEntries: [tempDir])
        XCTAssertFalse(probe.executableExists(named: "faketool"))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolPath)
        XCTAssertTrue(probe.executableExists(named: "faketool"))
    }

    func testAntigravityIsDetectedByItsOwnSignsNotABareGeminiFolder() {
        let apps = home + "/Applications"
        let positiveProbes: [(String, StubProbe)] = [
            ("~/.gemini/config", StubProbe(presentDirectories: [home + "/.gemini/config"])),
            ("~/.gemini/antigravity-cli", StubProbe(presentDirectories: [home + "/.gemini/antigravity-cli"])),
            ("agy on PATH", StubProbe(presentExecutables: ["agy"])),
            ("Antigravity.app", StubProbe(presentDirectories: [apps + "/Antigravity.app"])),
            ("Antigravity IDE.app", StubProbe(presentDirectories: [apps + "/Antigravity IDE.app"]))
        ]
        for (label, probe) in positiveProbes {
            let service = AgentDetectionService(probe: probe, homeDirectory: home, applicationsDirectory: apps)
            XCTAssertTrue(service.isInstalled(.antigravity), "Expected Antigravity detected via \(label)")
            XCTAssertEqual(service.installedPlatforms(), [.antigravity], "Expected only Antigravity for \(label)")
        }

        let negativeProbes: [(String, StubProbe)] = [
            ("empty environment", StubProbe()),
            ("bare ~/.gemini", StubProbe(presentDirectories: [home + "/.gemini"])),
            ("~/.gemini/skills only", StubProbe(presentDirectories: [home + "/.gemini/skills"])),
            ("~/.gemini and ~/.gemini/skills", StubProbe(presentDirectories: [home + "/.gemini", home + "/.gemini/skills"])),
            ("gemini CLI", StubProbe(presentExecutables: ["gemini"]))
        ]
        for (label, probe) in negativeProbes {
            let service = AgentDetectionService(probe: probe, homeDirectory: home, applicationsDirectory: apps)
            XCTAssertFalse(service.isInstalled(.antigravity), "Expected Antigravity not detected for \(label)")
            XCTAssertEqual(service.installedPlatforms(), [], "Expected no platforms for \(label)")
        }
    }
}
