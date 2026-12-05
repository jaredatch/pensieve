import Darwin
import XCTest
@testable import Pensieve

final class StoreWriteCrashProbeBusyVolumeTests: XCTestCase {
    private struct UnreadableToolOutputError: Error {}

    private var tempDir: String!

    override func setUpWithError() throws {
        tempDir = TestTemporaryDirectory.path + "PensieveBusyVolumeTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir, FileManager.default.fileExists(atPath: tempDir) {
            try FileManager.default.removeItem(atPath: tempDir)
        }
    }

    func testVolumeHeldBusyIsStillUnmounted() throws {
        let probe = try StoreWriteCrashProbe(directory: tempDir)
        let mountFolder = probe.library + ".volume"
        let imagePath = probe.library + ".sparseimage"
        var heldDescriptor: Int32 = -1
        var bodyRan = false
        defer {
            if heldDescriptor >= 0 {
                close(heldDescriptor)
                heldDescriptor = -1
            }
            if Self.isMountedOnDifferentDevice(mountFolder: mountFolder, parentFolder: tempDir) {
                Self.forceDetachIgnoringStatus(mountFolder)
            }
        }

        try probe.withVolume { volume in
            bodyRan = true
            try assertMounted(volume: volume, imagePath: imagePath)

            let heldPath = volume + "/held-open"
            heldDescriptor = Darwin.open(heldPath, O_CREAT | O_RDWR, 0o600)
            XCTAssertGreaterThanOrEqual(heldDescriptor, 0, "Fixture must keep an open descriptor on the volume")
            _ = Darwin.write(heldDescriptor, "busy", 4)
        }

        XCTAssertTrue(bodyRan, "withVolume must invoke its body")
        try assertUnmounted(mountFolder: mountFolder, imagePath: imagePath)
    }

    func testVolumeWhoseToolOutputCannotBeReadIsStillMountedAndUnmounted() throws {
        var probe = try StoreWriteCrashProbe(directory: tempDir)
        var readAttempts = 0
        probe.readToolOutput = { _ in
            readAttempts += 1
            throw UnreadableToolOutputError()
        }
        let mountFolder = probe.library + ".volume"
        let imagePath = probe.library + ".sparseimage"
        var bodyRan = false
        defer {
            if Self.isMountedOnDifferentDevice(mountFolder: mountFolder, parentFolder: tempDir) {
                Self.forceDetachIgnoringStatus(mountFolder)
            }
        }

        try probe.withVolume { volume in
            bodyRan = true
            try assertMounted(volume: volume, imagePath: imagePath)
        }

        XCTAssertTrue(bodyRan, "withVolume must invoke its body even when tool output cannot be read")
        XCTAssertGreaterThan(readAttempts, 0, "Expected the replaced tool output reader to be called")
        try assertUnmounted(mountFolder: mountFolder, imagePath: imagePath)
    }

    private func assertMounted(volume: String, imagePath: String) throws {
        var mountStat = stat()
        var parentStat = stat()
        XCTAssertEqual(stat(volume, &mountStat), 0, "Mount folder should be inspectable while mounted")
        XCTAssertEqual(stat(tempDir, &parentStat), 0, "Parent folder should be inspectable while mounted")
        XCTAssertNotEqual(
            mountStat.st_dev,
            parentStat.st_dev,
            "Mount folder should be on a different device from its parent while mounted"
        )

        let resolvedImage = FileService().realPath(at: imagePath)
        let attachedImages = try Self.attachedImagePaths()
        XCTAssertTrue(
            attachedImages.contains(resolvedImage),
            "Fixture disk image \(resolvedImage) must be listed as attached while mounted"
        )
    }

    private func assertUnmounted(mountFolder: String, imagePath: String) throws {
        var mountStat = stat()
        var parentStat = stat()
        XCTAssertEqual(stat(mountFolder, &mountStat), 0, "Mount folder should remain inspectable after unmount")
        XCTAssertEqual(stat(tempDir, &parentStat), 0, "Parent folder should remain inspectable after unmount")
        XCTAssertEqual(
            mountStat.st_dev,
            parentStat.st_dev,
            "Mount folder should return to its parent device after unmount"
        )

        let resolvedImage = FileService().realPath(at: imagePath)
        let attachedImages = try Self.attachedImagePaths()
        XCTAssertFalse(
            attachedImages.contains(resolvedImage),
            "Fixture disk image \(resolvedImage) must not remain attached after withVolume returns"
        )
    }

    private static func isMountedOnDifferentDevice(mountFolder: String, parentFolder: String) -> Bool {
        var mountStat = stat()
        var parentStat = stat()
        guard stat(mountFolder, &mountStat) == 0, stat(parentFolder, &parentStat) == 0 else {
            return false
        }
        return mountStat.st_dev != parentStat.st_dev
    }

    private static func forceDetachIgnoringStatus(_ mountFolder: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["detach", "-force", mountFolder]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    private static func attachedImagePaths() throws -> Set<String> {
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["info", "-plist"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
            throw error
        }
        try? pipe.fileHandleForWriting.close()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        try? pipe.fileHandleForReading.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "hdiutil info -plist must succeed")

        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let root = try XCTUnwrap(plist as? [String: Any], "hdiutil info -plist root must be a dictionary")
        let images = try XCTUnwrap(
            root["images"] as? [[String: Any]],
            "hdiutil info -plist must include an images list"
        )
        let fileService = FileService()
        return Set(images.compactMap { entry -> String? in
            guard let path = entry["image-path"] as? String else { return nil }
            return fileService.realPath(at: path)
        })
    }
}
