import AppKit
import CryptoKit
import SwiftUI
import XCTest
@testable import Pensieve

/// The brand tiles (PLAN-34 / 34.1): every platform has one, and every vendored mark is in the app bundle.
final class PlatformBrandTests: XCTestCase {
    private var bundle: Bundle { Bundle(for: PlatformViewModel.self) }
    private var sourceRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testEveryPlatformHasATile() {
        for platform in PlatformTarget.allCases {
            _ = PlatformBrand.tile(for: platform)
        }
        XCTAssertEqual(PlatformBrand.tile(for: .claudeCode).mark, .asset("brand-claudecode"))
        XCTAssertEqual(PlatformBrand.tile(for: .hermes).mark, .symbol("scroll"))
    }

    func testEveryVendoredMarkIsInTheBundle() {
        for platform in PlatformTarget.allCases {
            guard case let .asset(name) = PlatformBrand.tile(for: platform).mark else { continue }
            XCTAssertNotNil(bundle.image(forResource: name), "\(name) is not in the asset catalog")
        }
    }

    func testTheGitBranchIconIsInTheBundle() {
        XCTAssertNotNil(bundle.image(forResource: "git-branch"))
    }

    func testAntigravityTileIsLobeHubsPinnedMarkAndIsCredited() {
        let tile = PlatformBrand.tile(for: .antigravity)
        XCTAssertEqual(
            tile,
            PlatformBrand.Tile(mark: .asset("brand-antigravity"), background: .black, ink: .white),
            "Antigravity tile must use brand-antigravity in white on black"
        )
        XCTAssertNotNil(bundle.image(forResource: "brand-antigravity"), "brand-antigravity must be in the app bundle")

        let expectedDigest = "43f551fd125c17fb54c8c74eb461924fb97f32bb64ac89f73bb73852753a6461"
        let imagesetDir = sourceRoot.appendingPathComponent(
            "Pensieve/Resources/Assets.xcassets/brand-antigravity.imageset"
        )
        let contentsData = try? FileService().readData(at: imagesetDir.appendingPathComponent("Contents.json").path)
        XCTAssertNotNil(contentsData, "brand-antigravity.imageset/Contents.json must exist")
        if let contentsData,
           let json = try? JSONSerialization.jsonObject(with: contentsData) as? [String: Any],
           let images = json["images"] as? [[String: Any]] {
            let filenames = images.compactMap { $0["filename"] as? String }
            XCTAssertEqual(filenames.count, 1, "Contents.json must name exactly one image file")
            if let filename = filenames.first {
                let assetData = try? FileService().readData(at: imagesetDir.appendingPathComponent(filename).path)
                let digest = assetData.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
                XCTAssertEqual(digest, expectedDigest, "Antigravity mark must match LobeHub antigravity.svg 1.107.0")
            }
        } else {
            XCTFail("brand-antigravity.imageset/Contents.json must be valid JSON with an images array")
        }

        let creditsText = bundledCreditsText()
        XCTAssertTrue(creditsText.contains("LobeHub"), "About credits must name LobeHub")
        XCTAssertTrue(
            creditsText.contains("Copyright (c) 2023 LobeHub"),
            "About credits must carry LobeHub's copyright line"
        )
    }

    private func bundledCreditsText() -> String {
        guard let path = Bundle.main.path(forResource: "Credits", ofType: "rtf"),
              let data = try? FileService().readData(at: path),
              let attributed = try? NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
              ) else {
            return ""
        }
        return attributed.string
    }
}
