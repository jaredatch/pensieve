import Darwin
import Foundation
import XCTest
@testable import Pensieve

extension AppRuntimePathsTests {
    private struct IsolatedDefaultsSample {
        let defaults: UserDefaults
        let migrated: Bool
        let expectMigrationKeyPresent: Bool
        let frequency: String
        let lastCheckAt: Double
        let uniqueKey: String
        let uniqueValue: String
    }

    func testTestAppsOpenTogetherEachKeepTheirOwnPreferences() throws {
        let firstPaths = try AppRuntimePaths.temporary(named: "DefaultsIsolationFirst")
        let secondPaths = try AppRuntimePaths.temporary(named: "DefaultsIsolationSecond")

        let first = try firstPaths.makeDefaults()
        let second = try secondPaths.makeDefaults()
        let firstAgain = try firstPaths.makeDefaults()

        first.set(true, forKey: AppRuntime.migrationDefaultsKey)
        second.set(false, forKey: AppRuntime.migrationDefaultsKey)
        XCTAssertFalse(firstAgain.bool(forKey: AppRuntime.migrationDefaultsKey))
        XCTAssertNil(firstAgain.object(forKey: AppRuntime.migrationDefaultsKey))
        firstAgain.set(false, forKey: AppRuntime.migrationDefaultsKey)

        let samples = [
            IsolatedDefaultsSample(
                defaults: first, migrated: true, expectMigrationKeyPresent: true,
                frequency: UpdateCheckFrequency.off.rawValue, lastCheckAt: 1_700_000_001.25,
                uniqueKey: "isolated-first-\(UUID().uuidString)", uniqueValue: "alpha"
            ),
            IsolatedDefaultsSample(
                defaults: second, migrated: false, expectMigrationKeyPresent: true,
                frequency: UpdateCheckFrequency.daily.rawValue, lastCheckAt: 1_700_000_002.5,
                uniqueKey: "isolated-second-\(UUID().uuidString)", uniqueValue: "beta"
            ),
            IsolatedDefaultsSample(
                defaults: firstAgain, migrated: false, expectMigrationKeyPresent: true,
                frequency: UpdateCheckFrequency.weekly.rawValue, lastCheckAt: 1_700_000_003.75,
                uniqueKey: "isolated-first-again-\(UUID().uuidString)", uniqueValue: "gamma"
            )
        ]

        for sample in samples {
            sample.defaults.set(sample.frequency, forKey: UpdateCheckSchedule.frequencyKey)
            sample.defaults.set(sample.lastCheckAt, forKey: UpdateCheckSchedule.lastAutoCheckAtKey)
            sample.defaults.set(sample.uniqueValue, forKey: sample.uniqueKey)
        }

        assertSamplesKeepOwnValues(samples)

        let later = try firstPaths.makeDefaults()
        XCTAssertFalse(later.bool(forKey: AppRuntime.migrationDefaultsKey))
        XCTAssertNil(later.object(forKey: AppRuntime.migrationDefaultsKey))
        XCTAssertNil(later.string(forKey: UpdateCheckSchedule.frequencyKey))
        XCTAssertNil(later.object(forKey: UpdateCheckSchedule.lastAutoCheckAtKey))
        for sample in samples {
            XCTAssertNil(later.object(forKey: sample.uniqueKey))
        }

        assertSamplesKeepOwnValues(samples)
    }

    func testWhatATestAppSavesGoesToAThrowawayFileOutsideThePreferencesFolder() async throws {
        let files = FileService()
        let folder = AppRuntimePaths.hermeticDefaultsDirectory
        let temporaryPair = try AppRuntimePaths.temporary(named: "DefaultsNoLitter")
        let relaunchRoot = TestTemporaryDirectory.path + "DefaultsNoLitterRelaunch-\(UUID().uuidString)"
        let relaunchSupport = relaunchRoot + "/support"
        try files.createDirectory(at: relaunchRoot)
        try files.createDirectory(at: relaunchSupport)
        defer { try? files.deleteDirectory(at: relaunchRoot) }
        let relaunchPair = AppRuntimePaths(storeRoot: relaunchRoot, appSupportDir: relaunchSupport)

        let resolvedFolder = canonicalPath(folder, files: files)
        // Only reading the system temp root to verify the app's throwaway defaults folder lives inside it.
        let resolvedSystemTemp = canonicalPath(TestTemporaryDirectory.systemPath, files: files)
        XCTAssertTrue(
            PathSyntax.isWithin(resolvedFolder, root: resolvedSystemTemp, includingRoot: false),
            "expected \(resolvedFolder) to be inside \(resolvedSystemTemp)"
        )
        for library in accountLibraryDirectories() {
            XCTAssertFalse(
                PathSyntax.isWithin(resolvedFolder, root: canonicalPath(library, files: files)),
                "throwaway defaults folder must not live inside \(library)"
            )
        }
        for pair in [temporaryPair, relaunchPair] {
            XCTAssertFalse(PathSyntax.isWithin(resolvedFolder, root: canonicalPath(pair.storeRoot, files: files)))
            XCTAssertFalse(PathSyntax.isWithin(resolvedFolder, root: canonicalPath(pair.appSupportDir, files: files)))
            try await assertSavedValueStaysInThrowawayFolder(for: pair, folder: folder, files: files)
        }
    }

    private func assertSamplesKeepOwnValues(_ samples: [IsolatedDefaultsSample]) {
        for (index, sample) in samples.enumerated() {
            XCTAssertEqual(sample.defaults.bool(forKey: AppRuntime.migrationDefaultsKey), sample.migrated)
            if sample.expectMigrationKeyPresent {
                XCTAssertEqual(
                    sample.defaults.object(forKey: AppRuntime.migrationDefaultsKey) as? Bool,
                    sample.migrated
                )
            }
            XCTAssertEqual(sample.defaults.string(forKey: UpdateCheckSchedule.frequencyKey), sample.frequency)
            XCTAssertEqual(sample.defaults.double(forKey: UpdateCheckSchedule.lastAutoCheckAtKey), sample.lastCheckAt)
            XCTAssertEqual(sample.defaults.string(forKey: sample.uniqueKey), sample.uniqueValue)
            for (otherIndex, other) in samples.enumerated() where otherIndex != index {
                XCTAssertNil(other.defaults.object(forKey: sample.uniqueKey))
            }
        }
    }

    private func assertSavedValueStaysInThrowawayFolder(
        for pair: AppRuntimePaths,
        folder: String,
        files: FileService
    ) async throws {
        let storeBefore = try relativeEntries(under: pair.storeRoot, files: files)
        let supportBefore = try relativeEntries(under: pair.appSupportDir, files: files)

        let defaults = try pair.makeDefaults()
        let key = "nolitter-probe-\(UUID().uuidString)"
        let value = "nolitter-value-\(UUID().uuidString)"
        defaults.set(value, forKey: key)
        _ = defaults.synchronize()

        let oldShared = try XCTUnwrap(UserDefaults(suiteName: "com.jaredatch.pensieve.hermetic"))
        defer {
            if oldShared.object(forKey: key) != nil {
                oldShared.removeObject(forKey: key)
                _ = oldShared.synchronize()
            }
        }
        XCTAssertNil(oldShared.object(forKey: key), "value must not land in the old shared Preferences domain")
        if oldShared.object(forKey: key) != nil { return }

        var matchingPlists: [String] = []
        await TestWait.until(
            timeout: .seconds(TestWait.hostedActionTimeoutSeconds),
            failureMessage: "expected a throwaway plist in \(folder) to hold \(key)"
        ) {
            matchingPlists = self.plistsHolding(value: value, forKey: key, in: folder, files: files)
            return !matchingPlists.isEmpty
        }

        XCTAssertEqual(matchingPlists.count, 1)
        XCTAssertEqual(defaults.string(forKey: key), value)
        XCTAssertNil(oldShared.object(forKey: key))
        XCTAssertEqual(try relativeEntries(under: pair.storeRoot, files: files), storeBefore)
        XCTAssertEqual(try relativeEntries(under: pair.appSupportDir, files: files), supportBefore)
    }

    private func plistsHolding(
        value: String,
        forKey key: String,
        in folder: String,
        files: FileService
    ) -> [String] {
        guard let entries = try? files.listDirectory(at: folder) else { return [] }
        var matches: [String] = []
        for entry in entries where entry.hasSuffix(".plist") {
            let path = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(entry).path
            guard let data = try? files.readData(at: path),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  plist[key] as? String == value else { continue }
            matches.append(entry)
        }
        return matches
    }

    private func accountLibraryDirectories() -> [String] {
        var libraries = [
            URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true).path
        ]
        if let pwDir = getpwuid(getuid())?.pointee.pw_dir {
            libraries.append(
                URL(fileURLWithPath: String(cString: pwDir), isDirectory: true)
                    .appendingPathComponent("Library", isDirectory: true).path
            )
        }
        return libraries
    }

    private func canonicalPath(_ path: String, files: FileService) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL
        if files.directoryExists(at: standardized.path) || files.fileExists(at: standardized.path) {
            return files.realPath(at: standardized.path)
        }
        let parent = standardized.deletingLastPathComponent().path
        let resolvedParent = files.realPath(at: parent)
        return URL(fileURLWithPath: resolvedParent, isDirectory: true)
            .appendingPathComponent(standardized.lastPathComponent).path
    }

    private func relativeEntries(under root: String, files: FileService) throws -> [String] {
        var results: [String] = []
        var pending = [""]
        while let prefix = pending.popLast() {
            let current = prefix.isEmpty
                ? root
                : URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(prefix).path
            for entry in try files.listDirectory(at: current).sorted() {
                let relative = prefix.isEmpty ? entry : "\(prefix)/\(entry)"
                results.append(relative)
                let full = URL(fileURLWithPath: current, isDirectory: true).appendingPathComponent(entry).path
                if files.directoryExists(at: full) {
                    pending.append(relative)
                }
            }
        }
        return results.sorted()
    }
}
