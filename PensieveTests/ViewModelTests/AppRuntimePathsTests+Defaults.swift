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
}
