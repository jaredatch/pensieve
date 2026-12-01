import Darwin
import SwiftData
import XCTest
@testable import Pensieve

@MainActor
final class ManifestDeployIntentTests: XCTestCase {
    static let machineA = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    static let machineB = "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB"

    var tempDir: String!
    var service: ManifestService!
    var gitTracePath: String?
    let fileService = FileService()

    override func setUpWithError() throws {
        gitTracePath = nil
        tempDir = TestTemporaryDirectory.path + "PensieveManifestIntent-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        service = ManifestService(fileService: fileService)
    }

    override func tearDownWithError() throws {
        if let tracePath = gitTracePath {
            gitTracePath = nil
            let launches = try ManifestDeployIntentTestSupport.maintenanceLaunches(inTraceAt: tracePath)
            if !launches.isEmpty {
                let quoted = launches.map { "  \"\($0)\"" }.joined(separator: "\n")
                XCTFail("Unexpected git automatic maintenance launch recorded in trace:\n\(quoted)")
            }
        }
        if let tempDir, FileManager.default.fileExists(atPath: tempDir) {
            try ManifestDeployIntentTeardownDiagnostics.removeDirectoryWithDiagnostics(at: tempDir)
        }
    }

    func testIntentRoundTripSnapshotRebuild() throws {
        let source = try makeContext()
        source.insert(MachineDeployIntent(machineID: Self.machineA, skillSlug: "alpha", platformRaw: "codex"))
        source.insert(MachineDeployIntent(machineID: Self.machineA, skillSlug: "alpha", platformRaw: "future.agent"))
        try source.save()
        try service.write(try service.snapshot(from: source), toRoot: tempDir)

        let destination = try makeContext()
        let result = StoreRebuildService(fileService: fileService, manifestService: service)
            .rebuild(fromRoot: tempDir, context: destination)
        let rows = try destination.fetch(FetchDescriptor<MachineDeployIntent>())
        XCTAssertEqual(result.deployIntentsInserted, 2)
        XCTAssertEqual(Set(rows.map(\.key)), [
            Self.machineA + "|alpha|codex",
            Self.machineA + "|alpha|future.agent"
        ])
    }

    func testRetractionDeletesRows() throws {
        try service.write(snapshot([record()]), toRoot: tempDir)
        let context = try makeContext()
        let rebuild = StoreRebuildService(fileService: fileService, manifestService: service)
        _ = rebuild.rebuild(fromRoot: tempDir, context: context)
        try service.write(snapshot([]), toRoot: tempDir)
        let result = rebuild.rebuild(fromRoot: tempDir, context: context)
        XCTAssertEqual(result.deployIntentsRemoved, 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MachineDeployIntent>()), 0)
    }

    func testV4ReaderRefusesV5Tree() throws {
        try service.write(snapshot([record()]), toRoot: tempDir)
        let v4 = ManifestService(fileService: fileService, supportedSchemaVersion: 4)
        XCTAssertThrowsError(try v4.read(fromRoot: tempDir)) { error in
            XCTAssertEqual(error as? ManifestError, .unsupportedSchema(found: 5, supported: 4))
        }
    }

    func testWriteGuardRefusesOlderOverwrite() throws {
        try service.write(snapshot([record()]), toRoot: tempDir)
        let before = try fileService.readFile(at: intentPath())
        let v4 = ManifestService(fileService: fileService, supportedSchemaVersion: 4)
        XCTAssertThrowsError(try v4.write(snapshot([]), toRoot: tempDir))
        XCTAssertEqual(try fileService.readFile(at: intentPath()), before)
    }

    func testEntryParserFailClosed() throws {
        for body in ["- alpha\n", "slug: alpha\n", "slug: 7\nplatforms:\n  - codex\n",
                     "slug: alpha\nplatforms: codex\n", "slug: alpha\nplatforms:\n  - 7\n",
                     "slug: alpha\nplatforms:\n  - codex\nextra: true\n"] {
            try writeRaw(machine: Self.machineA, file: "alpha.yaml", body: body)
            assertCorrupt()
        }
        try resetManifest()
        try fileService.deleteDirectory(at: tempDir + "/manifest/deploys")
        try fileService.writeFile(at: tempDir + "/manifest/deploys", content: "not a directory\n")
        assertCorrupt()
        try resetManifest()
        let outside = tempDir + "/outside-intents"
        try fileService.createDirectory(at: outside)
        try fileService.writeFile(at: outside + "/alpha.yaml", content: validBody())
        try fileService.createSymlink(
            at: tempDir + "/manifest/deploys/" + Self.machineA,
            pointingTo: outside
        )
        assertCorrupt()
    }

    func testExcludedDeployEntriesAreIgnoredButOtherEntriesStayStrict() throws {
        try service.write(snapshot([record()]), toRoot: tempDir)
        let expected = try service.read(fromRoot: tempDir).deployIntents
        for addition in [".DS_Store", Self.machineA + "/.DS_Store", "node_modules/cache",
                         Self.machineA + "/node_modules/cache"] {
            try fileService.writeFile(at: tempDir + "/manifest/deploys/" + addition, content: "ignored\n")
            XCTAssertEqual(try service.read(fromRoot: tempDir).deployIntents, expected, addition)
        }
        for addition in ["not-a-machine", Self.machineA + "/stray.txt"] {
            let path = tempDir + "/manifest/deploys/" + addition
            try fileService.writeFile(at: path, content: "stray\n")
            assertCorrupt()
            try fileService.deleteFile(at: path)
        }
    }

    func testNonCanonicalMachineDirFailsClosed() throws {
        try writeRaw(machine: Self.machineA.lowercased(), file: "alpha.yaml", body: validBody())
        assertCorrupt()
    }

    func testParserCharsetViolationFailsClosed() throws {
        try writeRaw(machine: Self.machineA, file: "alpha.yaml", body: "slug: alpha\nplatforms:\n  - bad|raw\n")
        assertCorrupt()
        try resetManifest()
        try writeRaw(machine: Self.machineA, file: "bad slug.yaml", body: "slug: bad slug\nplatforms:\n  - codex\n")
        assertCorrupt()
    }

    func testParserTraversalSlugFailsClosed() throws {
        for slug in [".hidden", ".."] {
            try resetManifest()
            try writeRaw(machine: Self.machineA, file: slug + ".yaml",
                         body: "slug: \(slug)\nplatforms:\n  - codex\n")
            assertCorrupt()
        }
    }

    func testParserCaseFoldedDuplicateFailsClosed() throws {
        try writeRaw(machine: Self.machineA, file: "Alpha.yaml", body: "slug: Alpha\nplatforms:\n  - codex\n")
        try writeRaw(machine: Self.machineA, file: "alpha.yaml", body: validBody())
        assertCorrupt()
    }

    func testParserFilenameStemMismatchFailsClosed() throws {
        try writeRaw(machine: Self.machineA, file: "other.yaml", body: validBody())
        assertCorrupt()
    }

    func testUnknownPlatformRawRoundTrips() throws {
        let unknown = "agent.future-2"
        try service.write(snapshot([record(platform: unknown)]), toRoot: tempDir)
        XCTAssertEqual(try NativeTestWork.run { [self] in
            try service.read(fromRoot: tempDir)
        }.deployIntents.map(\.platformRaw), [unknown])
    }

    func testKeyCollisionImpossibleForAdmittedComponents() {
        let values = ["alpha", "alpha.beta", "alpha_beta", "alpha-beta"]
        XCTAssertTrue(values.allSatisfy(ManifestService.isAdmittedIntentComponent))
        let keys = Set(values.map { Self.machineA + "|" + $0 + "|codex" })
        XCTAssertEqual(keys.count, values.count)
        XCTAssertFalse(ManifestService.isAdmittedIntentComponent("alpha|beta"))
    }

    func makeContext() throws -> ModelContext {
        ModelContext(try AppRuntime.makeContainer(
            configuration: ModelConfiguration(isStoredInMemoryOnly: true)
        ))
    }

    func snapshot(_ records: [DeployIntentRecord]) -> ManifestSnapshot {
        ManifestSnapshot(schemaVersion: 5, categories: [], projects: [], skills: [],
                         deployIntents: records)
    }

    func record(machine: String = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA",
                slug: String = "alpha", platform: String = "codex", projectKey: String? = nil)
        -> DeployIntentRecord {
        DeployIntentRecord(
            machineID: machine,
            skillSlug: slug,
            platformRaw: platform,
            projectKey: projectKey
        )
    }

    func intentPath(machine: String = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA",
                    slug: String = "alpha") -> String {
        tempDir + "/manifest/deploys/" + machine + "/" + slug + ".yaml"
    }

    func validBody(slug: String = "alpha", platforms: [String] = ["codex"]) -> String {
        ManifestService.serializeDeployIntent(slug: slug, platforms: platforms)
    }

    func resetManifest() throws {
        // Start the next parser case with a fresh fixture; ordinary writes no longer heal damage.
        let path = tempDir + "/manifest"
        if fileService.directoryExists(at: path) { try fileService.deleteDirectory(at: path) }
        try service.write(snapshot([]), toRoot: tempDir)
    }

    func writeRaw(machine: String, file: String, body: String) throws {
        if !fileService.fileExists(at: tempDir + "/manifest/manifest.yaml") { try resetManifest() }
        try fileService.createDirectory(at: tempDir + "/manifest/deploys/" + machine)
        try fileService.writeFile(at: tempDir + "/manifest/deploys/" + machine + "/" + file, content: body)
    }

    func assertCorrupt(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try NativeTestWork.run { [self] in
            try service.read(fromRoot: tempDir)
        }, file: file, line: line) { error in
            guard case ManifestError.corruptManifestFile = error else {
                return XCTFail("expected corrupt manifest, got \(error)", file: file, line: line)
            }
        }
    }
}

enum ManifestDeployIntentTeardownDiagnostics {
    struct TeardownRemovalError: Error, LocalizedError, CustomStringConvertible {
        let report: String
        var description: String { report }
        var errorDescription: String? { report }
    }

    private struct RefusedEntry {
        let path: String
        let kind: String
        let posixCode: Int32
        let posixMessage: String
    }

    static func removeDirectoryWithDiagnostics(at root: String) throws {
        do {
            try FileManager.default.removeItem(atPath: root)
        } catch {
            throw buildRemovalDiagnosticError(root: root, originalError: error)
        }
    }

    private static func buildRemovalDiagnosticError(root: String, originalError: Error) -> TeardownRemovalError {
        let base = normalizedRoot(root)
        let remaining = remainingEntriesDeepestFirst(under: base)
        let secondPass = runEntryByEntrySecondPass(root: base, entries: remaining)
        let shownEntries = Array(remaining.prefix(20))

        var lines = [
            "Failed to remove temporary directory: \(base)",
            "Original error: \(formatErrorChain(originalError))",
            "Remaining entries after refusal (total: \(remaining.count), showing \(shownEntries.count), deepest first):"
        ]
        if shownEntries.isEmpty {
            lines.append("  (none)")
        } else {
            lines.append(contentsOf: shownEntries.map { "  - \($0)" })
            if remaining.count > shownEntries.count {
                lines.append("  ... and \(remaining.count - shownEntries.count) more")
            }
        }
        lines.append("Entry-by-entry removal refusals:")
        if secondPass.refused.isEmpty {
            lines.append("  (none)")
        } else {
            lines.append(contentsOf: secondPass.refused.map {
                "  - \($0.path) [\($0.kind)] POSIX \($0.posixCode) (\($0.posixMessage))"
            })
        }
        if secondPass.clearedFolder {
            lines.append("Second pass cleared the folder.")
        }
        lines.append("Running git processes:")
        switch ManifestDeployIntentTestSupport.runningGitProcesses() {
        case let .success(entries) where entries.isEmpty:
            lines.append("  (none)")
        case let .success(entries):
            lines.append(contentsOf: entries.map {
                "  - pid=\($0.pid) ppid=\($0.ppid) etime=\($0.elapsed) cmd=\($0.command)"
            })
        case let .failure(error):
            lines.append("  (failed to list processes: \(error))")
        }
        return TeardownRemovalError(report: lines.joined(separator: "\n"))
    }

    private static func normalizedRoot(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result
    }

    private static func formatErrorChain(_ error: Error) -> String {
        var parts: [String] = []
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 8 {
            var entry = "\(nsError.domain) code=\(nsError.code)"
            if nsError.domain == NSPOSIXErrorDomain {
                entry += " (POSIX \(nsError.code): \(String(cString: strerror(Int32(nsError.code)))))"
            }
            entry += " \"\(nsError.localizedDescription)\""
            parts.append(entry)
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return parts.joined(separator: " -> underlying: ")
    }

    private static func remainingEntriesDeepestFirst(under base: String) -> [String] {
        guard let enumerator = FileManager.default.enumerator(atPath: base) else { return [] }
        var relativePaths: [String] = []
        while let relative = enumerator.nextObject() as? String { relativePaths.append(relative) }
        relativePaths.sort { lhs, rhs in
            let lhsDepth = lhs.split(separator: "/").count
            let rhsDepth = rhs.split(separator: "/").count
            return lhsDepth != rhsDepth ? lhsDepth > rhsDepth : lhs < rhs
        }
        return relativePaths.map { base + "/" + $0 }
    }

    private static func entryKind(at path: String) -> (kind: String, isDirectory: Bool)? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return ("file", false)
        case S_IFDIR: return ("folder", true)
        case S_IFLNK: return ("link", false)
        case S_IFIFO: return ("fifo", false)
        case S_IFSOCK: return ("socket", false)
        case S_IFCHR: return ("char-device", false)
        case S_IFBLK: return ("block-device", false)
        default: return ("other", false)
        }
    }

    private static func runEntryByEntrySecondPass(
        root base: String,
        entries: [String]
    ) -> (refused: [RefusedEntry], clearedFolder: Bool) {
        var refused: [RefusedEntry] = []
        var dirsWithFailedChild: Set<String> = []

        func recordAncestorsOfFailure(_ path: String) {
            var current = (path as NSString).deletingLastPathComponent
            while current.count >= base.count {
                dirsWithFailedChild.insert(current)
                if current == base { break }
                let parent = (current as NSString).deletingLastPathComponent
                if parent == current { break }
                current = parent
            }
        }

        func tryRemove(_ path: String) {
            guard let (kind, isDirectory) = entryKind(at: path) else {
                let code = errno
                if code == ENOENT { return }
                refused.append(RefusedEntry(
                    path: path, kind: "unknown", posixCode: code, posixMessage: String(cString: strerror(code))
                ))
                recordAncestorsOfFailure(path)
                return
            }
            if (isDirectory ? rmdir(path) : unlink(path)) == 0 { return }
            let code = errno
            if code == ENOENT { return }
            if isDirectory, code == ENOTEMPTY || code == EEXIST, dirsWithFailedChild.contains(path) { return }
            refused.append(RefusedEntry(
                path: path,
                kind: entryKind(at: path)?.kind ?? kind,
                posixCode: code,
                posixMessage: String(cString: strerror(code))
            ))
            recordAncestorsOfFailure(path)
        }

        for entry in entries { tryRemove(entry) }
        tryRemove(base)
        var rootStat = stat()
        return (refused, lstat(base, &rootStat) != 0 && errno == ENOENT)
    }
}
