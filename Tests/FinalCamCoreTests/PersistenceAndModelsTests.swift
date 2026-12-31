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

    func testVerifiedRepairsTopologyPriorityRotationAndGainMapGuard() {
        XCTAssertTrue(HardwareCapabilityMatrix.shouldForcePhysicalTopology(
            effectiveMode: .photo, lens: .main, hdrLabEnabled: false, hdrLabAIRouterEnabled: false,
            hdrLabEngine: .googleHDRPlus, hdrEnhancedEnabled: false, hdrEnhancedMethod: .adaptiveTrueHDR,
            hdrToggle: .on, nightToggle: .off, nightInPortraitEnabled: false, isLowLight: false
        ))
        XCTAssertFalse(HardwareCapabilityMatrix.shouldForcePhysicalTopology(
            effectiveMode: .portrait, lens: .main, hdrLabEnabled: true, hdrLabAIRouterEnabled: true,
            hdrLabEngine: .indigoUltraStack, hdrEnhancedEnabled: true, hdrEnhancedMethod: .multiEVBayerStack,
            hdrToggle: .on, nightToggle: .on, nightInPortraitEnabled: false, isLowLight: true
        ))
        XCTAssertTrue(HardwareCapabilityMatrix.shouldForcePhysicalTopology(
            effectiveMode: .portrait, lens: .main, hdrLabEnabled: false, hdrLabAIRouterEnabled: false,
            hdrLabEngine: .googleHDRPlus, hdrEnhancedEnabled: false, hdrEnhancedMethod: .adaptiveTrueHDR,
            hdrToggle: .off, nightToggle: .off, nightInPortraitEnabled: true, isLowLight: true
        ))

        let tvStep = MotionMeterMath.stepPriorityExposure(
            priority: .shutterPriority, exposureTargetOffsetEV: 1.0,
            currentDurationSeconds: 1.0 / 60.0, currentISO: 400,
            minDurationSeconds: 1.0 / 12000.0, maxDurationSeconds: 1.0, minISO: 32, maxISO: 6400
        )
        XCTAssertNotNil(tvStep)
        XCTAssertLessThan(tvStep!.iso, 400)
        XCTAssertEqual(tvStep!.durationSeconds, 1.0 / 60.0, accuracy: 1e-9)

        let svStep = MotionMeterMath.stepPriorityExposure(
            priority: .isoPriority, exposureTargetOffsetEV: -1.0,
            currentDurationSeconds: 1.0 / 120.0, currentISO: 200,
            minDurationSeconds: 1.0 / 12000.0, maxDurationSeconds: 1.0, minISO: 32, maxISO: 6400
        )
        XCTAssertNotNil(svStep)
        XCTAssertGreaterThan(svStep!.durationSeconds, 1.0 / 120.0)
        XCTAssertEqual(svStep!.iso, 200, accuracy: 1e-6)

        let rot90 = MotionMeterMath.rotateNormalizedRect(
            NormalizedRect(x: 0.05, y: 0.4, width: 0.2, height: 0.2),
            fromAngleDegrees: 90, toAngleDegrees: 180
        )
        XCTAssertEqual(rot90.x, 0.4, accuracy: 1e-6)
        XCTAssertEqual(rot90.y, 0.05, accuracy: 1e-6)

        var rec = EditRecipe.original()
        XCTAssertFalse(rec.invalidatesSourceHDRGainMap)
        rec.toneEnabled = true; rec.exposureEV = 0.7
        XCTAssertFalse(rec.invalidatesSourceHDRGainMap)
        rec.contrast = 0.3
        XCTAssertTrue(rec.invalidatesSourceHDRGainMap)
        rec.contrast = 0.0; rec.bokehEnabled = true
        XCTAssertTrue(rec.invalidatesSourceHDRGainMap)
    }
}
