import XCTest
@testable import FinalCamCore

final class PersistenceAndModelsTests: XCTestCase {
    func testCapabilityRulesEnforceProRAWBracketExclusionAndBurstCap() {
        XCTAssertFalse(HardwareCapabilityMatrix.canBracketCapture(rawKind: .appleProRAW, maxBracketedCount: 4))
        XCTAssertTrue(HardwareCapabilityMatrix.canBracketCapture(rawKind: .bayer, maxBracketedCount: 4))
        XCTAssertFalse(HardwareCapabilityMatrix.canBracketCapture(rawKind: .bayer, maxBracketedCount: 1))

        let dims = [
            PhotoDimension(width: 4032, height: 3024),
            PhotoDimension(width: 5712, height: 4284),
            PhotoDimension(width: 8064, height: 6048)
        ]
        XCTAssertEqual(HardwareCapabilityMatrix.resolveDimension(preset: .mp48, supported: dims, requireBayerSafeCap: false)?.width, 8064)
        XCTAssertEqual(HardwareCapabilityMatrix.resolveDimension(preset: .mp48, supported: dims, requireBayerSafeCap: true)?.width, 4032)
        XCTAssertEqual(HardwareCapabilityMatrix.resolveDimension(preset: .auto, supported: dims, requireBayerSafeCap: false)?.width, 5712)
    }

    func testEditHistoryUndoRedoAndResetAlwaysPreserveOriginal() throws {
        let orig = EditRecipe.original(seed: 77)
        var stack = EditHistoryStack(originalRecipe: orig)

        var step1 = orig
        step1.skinSmoothing = 0.45
        stack.commit(label: "Skin", recipe: step1)
        XCTAssertTrue(stack.canUndo)
        XCTAssertEqual(stack.currentRecipe.skinSmoothing, 0.45, accuracy: 1e-6)

        var step2 = step1
        step2.bokehEnabled = true
        step2.simulatedApertureFStop = 1.4
        stack.commit(label: "Bokeh", recipe: step2)
        XCTAssertTrue(stack.currentRecipe.bokehEnabled)

        _ = stack.undo()
        XCTAssertFalse(stack.currentRecipe.bokehEnabled)
        XCTAssertTrue(stack.canRedo)

        _ = stack.redo()
        XCTAssertTrue(stack.currentRecipe.bokehEnabled)

        let reset = stack.resetToOriginal()
        XCTAssertFalse(reset.hasVisualEdits)
        XCTAssertEqual(reset.filmGrainSeed, 77)

        // Codable persistence round-trip
        let data = try JSONEncoder().encode(stack)
        let decoded = try JSONDecoder().decode(EditHistoryStack.self, from: data)
        XCTAssertEqual(decoded, stack)
    }

    func testAutoOrManualSemanticsAndSettingsRoundTrip() throws {
        let profile = CameraSettingsProfile.factoryDefault
        XCTAssertTrue(profile.hdrStrength.isAuto)
        XCTAssertEqual(profile.hdrStrength.resolved { 0.88 }, 0.88, accuracy: 1e-6)

        let manual = AutoOrManual.manual(0.25)
        XCTAssertEqual(manual.resolved { 0.88 }, 0.25, accuracy: 1e-6)

        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(CameraSettingsProfile.self, from: data)
        XCTAssertEqual(decoded, profile)
    }

    func testDiagnosticReportStripsLocationAndMediaByDefault() throws {
        let event = DiagnosticEvent(
            category: .imageSave,
            severity: .info,
            message: "Saved photo",
            details: ["dimensions": "4032x3024", "latitude": "28.6139", "gps": "secret", "longitude": "77.2090"]
        )
        let report = DiagnosticReport(
            deviceModel: "iPhone18,2",
            osVersion: "27.0",
            thermalStateLabel: "nominal",
            capabilityMatrix: nil,
            events: [event],
            stripLocationAndMedia: true
        )
        let keys = Set(report.events[0].details.keys)
        XCTAssertTrue(keys.contains("dimensions"))
        XCTAssertFalse(keys.contains("latitude"))
        XCTAssertFalse(keys.contains("longitude"))
        XCTAssertFalse(keys.contains("gps"))

        let json = try report.encodedJSON()
        XCTAssertGreaterThan(json.count, 50)
    }

    func testHDREnhancedMethodsRankingAndLegacyMigration() throws {
        XCTAssertEqual(HDRMethod.allCases.count, 5)
        XCTAssertEqual(HDRMethod.rankedCases.map(\.capabilityRank), [1, 2, 3, 4, 5])
        let defaults = CameraSettingsProfile.factoryDefault
        XCTAssertFalse(defaults.hdrEnhancedEnabled)
        XCTAssertEqual(defaults.defaultHDRMethod, .maxHybrid)
        let migrated = try JSONDecoder().decode(CameraSettingsProfile.self, from: "{\"version\":3}".data(using: .utf8)!)
        XCTAssertFalse(migrated.hdrEnhancedEnabled)
        XCTAssertEqual(migrated.defaultHDRMethod, .maxHybrid)
        XCTAssertEqual(CaptureMode.resolveEffectiveTopology(mode: .photo, rawPref: .off, hdrToggle: .auto, nightToggle: .auto, hdrEnhancedEnabled: false, hdrMethod: .maxHybrid).effectiveMode, .photo)
        XCTAssertFalse(CaptureMode.resolveEffectiveTopology(mode: .photo, rawPref: .off, hdrToggle: .off, nightToggle: .off, hdrEnhancedEnabled: true, hdrMethod: .legacyMertens).hdrEnhancedActive)
        XCTAssertEqual(CaptureMode.resolveEffectiveTopology(mode: .portrait, rawPref: .off, hdrToggle: .auto, nightToggle: .auto, hdrEnhancedEnabled: true, hdrMethod: .maxHybrid).effectiveMode, .portrait)
    }

    func testRun26AuditGuardsAndClassicHDREnhanced() throws {
        let valid = DepthSidecarHeader(width: 4, height: 4, isDisparity: false, source: .capturedStereoDisparity, minValue: 0.5, maxValue: 5.0)
        XCTAssertEqual(valid.validatedByteCount(availableBytes: 64), 64)
        XCTAssertNil(valid.validatedByteCount(availableBytes: 63))
        XCTAssertNil(valid.validatedByteCount(availableBytes: 1_000_000))
        XCTAssertNil(DepthSidecarHeader(width: -1, height: 4, isDisparity: false, source: .none, minValue: 0, maxValue: 1).validatedByteCount(availableBytes: 64))
        XCTAssertNil(DepthSidecarHeader(width: Int.max, height: 2, isDisparity: false, source: .none, minValue: 0, maxValue: 1).validatedByteCount(availableBytes: 64))

        XCTAssertFalse(BurstManifest.isSafeFrameFilename("../original.heic"))
        XCTAssertFalse(BurstManifest.isSafeFrameFilename("a/b.dng"))
        XCTAssertFalse(BurstManifest.isSafeFrameFilename("a\\b.dng"))
        XCTAssertTrue(BurstManifest.isSafeFrameFilename("frame_00.dng"))

        var unlocked = false
        let failedLock: Int? = DeviceLockHelper.withLock(
            lock: { throw NSError(domain: "Lock", code: -1) },
            unlock: { unlocked = true }
        ) { 1 }
        XCTAssertNil(failedLock)
        XCTAssertFalse(unlocked)

        XCTAssertTrue(CaptureMode.wantsClassicHDREnhanced(mode: .photo, rawPref: .off, hdrEnhancedEnabled: true, hdrMethod: .legacyMertens))
        XCTAssertFalse(CaptureMode.wantsClassicHDREnhanced(mode: .photo, rawPref: .appleProRAW, hdrEnhancedEnabled: true, hdrMethod: .legacyMertens))
    }
}
