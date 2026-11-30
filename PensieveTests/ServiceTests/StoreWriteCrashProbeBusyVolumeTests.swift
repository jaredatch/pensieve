import Darwin
import XCTest
@testable import Pensieve

final class StoreWriteCrashProbeBusyVolumeTests: XCTestCase {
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
        defer {
            if heldDescriptor >= 0 {
                close(heldDescriptor)
                heldDescriptor = -1
            }
            Self.forceDetachIgnoringStatus(mountFolder)
        }

        try probe.withVolume { volume in
            let heldPath = volume + "/held-open"
            heldDescriptor = Darwin.open(heldPath, O_CREAT | O_RDWR, 0o600)
            XCTAssertGreaterThanOrEqual(heldDescriptor, 0, "Fixture must keep an open descriptor on the volume")
            _ = Darwin.write(heldDescriptor, "busy", 4)
        }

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
        let attachedImages = try Self.attachedImagePaths(tempDirectory: tempDir)
        XCTAssertFalse(
            attachedImages.contains(resolvedImage),
            "Fixture disk image \(resolvedImage) must not remain attached after withVolume returns"
        )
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

    private static func attachedImagePaths(tempDirectory: String) throws -> Set<String> {
        let outputPath = tempDirectory + "/hdiutil-info-\(UUID().uuidString).plist"
        let fileService = FileService()
        try fileService.writeData(at: outputPath, data: Data())
        defer { try? fileService.deleteFile(at: outputPath) }

        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: outputPath))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["info", "-plist"]
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try handle.close()
        XCTAssertEqual(process.terminationStatus, 0, "hdiutil info -plist must succeed")

        let data = try fileService.readData(at: outputPath)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let root = try XCTUnwrap(plist as? [String: Any])
        let images = root["images"] as? [[String: Any]] ?? []
        return Set(images.compactMap { entry -> String? in
            guard let path = entry["image-path"] as? String else { return nil }
            return fileService.realPath(at: path)
        })
    }
}
