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

    func testTheCodexMarkDrawsAsABrowserDrawsIt() throws {
        let size = 256
        let image = try XCTUnwrap(bundle.image(forResource: "brand-codex"), "brand-codex must be in the app bundle")
        let rendered = try renderBitmap(of: image, size: size)
        let referenceURL = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "brand-codex-reference", withExtension: "mask"),
            "brand-codex-reference.mask must be bundled with PensieveTests"
        )
        let encodedMask = try FileService().readFile(at: referenceURL.path)
        let maskBytes = try XCTUnwrap(Data(base64Encoded: encodedMask, options: .ignoreUnknownCharacters))
        XCTAssertEqual(maskBytes.count, size * (size / 8))

        var referenceInked = 0
        var renderedInked = 0
        var differing = 0
        for y in 0..<size {
            let rowOffset = y * (size / 8)
            for x in 0..<size {
                let refOn = ((maskBytes[rowOffset + (x / 8)] >> (7 - (x % 8))) & 1) == 1
                let renOn = (rendered.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5
                if refOn { referenceInked += 1 }
                if renOn { renderedInked += 1 }
                if refOn != renOn { differing += 1 }
            }
        }
        XCTAssertEqual(referenceInked, 45_762, "Reference fixture must match headless Chrome render")
        XCTAssertLessThanOrEqual(
            differing,
            400,
            "Codex mark differed in \(differing) px (rendered=\(renderedInked), ref=\(referenceInked))"
        )
    }

    private func renderBitmap(of image: NSImage, size: Int) throws -> NSBitmapImageRep {
        let rendered = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rendered.size = NSSize(width: size, height: size)
        let graphicsContext = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rendered))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        image.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rendered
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
