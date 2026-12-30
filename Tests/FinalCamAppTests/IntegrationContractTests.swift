import FinalCamCore
import XCTest

final class IntegrationContractTests: XCTestCase {
    func testBundleIdentifierContract() {
        XCTAssertEqual(CaptureMode.allCases.count, 8)
        XCTAssertEqual(OpticalBokehProfile.allCases.count, 8)
        XCTAssertEqual(HDRMethod.allCases.count, 5)
        XCTAssertTrue(SimulatedAperture.stops.contains(1.4))
        XCTAssertTrue(SimulatedAperture.stops.contains(16.0))
    }

    func testAssetBundleLayoutPathsAreIsolated() {
        let id = UUID()
        let base = URL(fileURLWithPath: "/tmp/FinalCamTestVault", isDirectory: true)
        let layout = AssetBundleLayout(assetID: id, assetsContainerURL: base)
        XCTAssertNotEqual(layout.originalImageURL, layout.renderedPreviewURL)
        XCTAssertNotEqual(layout.originalImageURL, layout.photosCompatExportURL)
        XCTAssertNotEqual(layout.originalRAWURL, layout.originalImageURL)
    }
}
