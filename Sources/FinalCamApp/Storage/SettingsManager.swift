import Foundation
import FinalCamCore

/// Persists global default settings separately from temporary camera-session overrides
/// and per-photo editing recipes. Survives app restarts cleanly via atomic JSON storage.
@MainActor
public final class SettingsManager: ObservableObject {
    public static let shared = SettingsManager()

    @Published public var defaults: CameraSettingsProfile {
        didSet { saveDefaults() }
    }

    /// Temporary session overrides reset when returning to defaults or relaunching.
    @Published public var sessionMode: CaptureMode
    @Published public var sessionLens: CameraLens
    @Published public var sessionResolution: ResolutionPreset
    @Published public var sessionRawFormat: RawCaptureFormatPreference
    @Published public var sessionFlash: FlashPreference
    @Published public var sessionExposureEV: Double
    @Published public var sessionWhiteBalance: AutoOrManual<Double>
    @Published public var sessionFrontAspectRatio: FrontAspectRatioChoice

    private let fileURL: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("FinalCam", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("settings_defaults.json")

        let loaded = Self.load(from: fileURL) ?? .factoryDefault
        self.defaults = loaded
        self.sessionMode = loaded.defaultMode
        self.sessionLens = loaded.defaultLens
        self.sessionResolution = loaded.resolution
        self.sessionRawFormat = loaded.rawFormat
        self.sessionFlash = loaded.flash
        self.sessionExposureEV = loaded.exposureCompensationEV
        self.sessionWhiteBalance = loaded.whiteBalanceKelvin
        self.sessionFrontAspectRatio = loaded.frontAspectRatio
    }

    public func saveSessionAsDefault() {
        var next = defaults
        next.defaultMode = sessionMode
        next.defaultLens = sessionLens
        next.resolution = sessionResolution
        next.rawFormat = sessionRawFormat
        next.flash = sessionFlash
        next.exposureCompensationEV = sessionExposureEV
        next.whiteBalanceKelvin = sessionWhiteBalance
        next.frontAspectRatio = sessionFrontAspectRatio
        defaults = next
        CameraDiagnostics.shared.log(
            category: .cameraConfig,
            message: "Saved current session configuration as global defaults."
        )
    }

    public func resetCurrentSessionToDefaults() {
        sessionMode = defaults.defaultMode
        sessionLens = defaults.defaultLens
        sessionResolution = defaults.resolution
        sessionRawFormat = defaults.rawFormat
        sessionFlash = defaults.flash
        sessionExposureEV = defaults.exposureCompensationEV
        sessionWhiteBalance = defaults.whiteBalanceKelvin
        sessionFrontAspectRatio = defaults.frontAspectRatio
    }

    public func resetAllToFactoryDefaults() {
        defaults = .factoryDefault
        resetCurrentSessionToDefaults()
        CameraDiagnostics.shared.log(
            category: .cameraConfig,
            message: "Reset all FinalCam settings to factory defaults."
        )
    }

    private func saveDefaults() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(defaults)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            CameraDiagnostics.shared.log(
                category: .cameraConfig,
                severity: .error,
                message: "Failed to persist default settings: \(error.localizedDescription)"
            )
        }
    }

    private static func load(from url: URL) -> CameraSettingsProfile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CameraSettingsProfile.self, from: data)
    }
}
