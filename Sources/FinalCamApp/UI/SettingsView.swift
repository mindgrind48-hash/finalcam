import FinalCamCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.dismiss) private var dismiss
    let onApplyToSession: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Capture Defaults") {
                    Picker("Default Mode", selection: $settings.defaults.defaultMode) {
                        ForEach(CaptureMode.allCases) { m in Text(m.displayName).tag(m) }
                    }
                    Picker("Default Lens", selection: $settings.defaults.defaultLens) {
                        ForEach(CameraLens.allCases) { l in Text(l.displayLabel).tag(l) }
                    }
                    Picker("Resolution", selection: $settings.defaults.resolution) {
                        ForEach(ResolutionPreset.allCases) { r in Text(r.displayLabel).tag(r) }
                    }
                    Picker("Aspect Ratio (Back & Front)", selection: $settings.defaults.frontAspectRatio) {
                        ForEach(FrontAspectRatioChoice.allCases) { a in Text(a.displayLabel).tag(a) }
                    }
                    Picker("RAW Format", selection: $settings.defaults.rawFormat) {
                        ForEach(RawCaptureFormatPreference.allCases) { f in Text(f.displayName).tag(f) }
                    }
                    Picker("Bokeh Profile", selection: $settings.defaults.bokehProfile) {
                        ForEach(OpticalBokehProfile.allCases) { p in Text(p.displayName).tag(p) }
                    }
                }

                Section("HDR+ & Night Sight Multi-Frame") {
                    Picker("Fresh Launch HDR+ Mode", selection: $settings.defaults.hdrToggle) {
                        ForEach(ComputationalToggle.allCases) { t in Text(t.displayLabel).tag(t) }
                    }
                    Picker("Fresh Launch Night Mode", selection: $settings.defaults.nightToggle) {
                        ForEach(ComputationalToggle.allCases) { t in Text(t.displayLabel).tag(t) }
                    }
                    Picker("Burst Frame Count", selection: $settings.defaults.frameCountPreference) {
                        ForEach(FrameCountPreference.allCases) { f in Text(f.displayLabel).tag(f) }
                    }
                    Picker("Exposure Strategy", selection: $settings.defaults.exposureStrategy) {
                        ForEach(ExposureStrategyPreference.allCases) { e in Text(e.displayLabel).tag(e) }
                    }
                    Picker("Night Behavior", selection: $settings.defaults.nightBehavior) {
                        ForEach(NightCaptureBehavior.allCases) { n in Text(n.displayName).tag(n) }
                    }
                    Toggle("Auto-Merge After Capture (Off = Battery Saver)", isOn: $settings.defaults.autoMergeAfterCapture)
                    Toggle("Manual Per-Frame EV Mode", isOn: $settings.defaults.manualEVMode)
                    Toggle("Mirror Front Camera Selfies", isOn: $settings.defaults.mirrorFrontCamera)
                    Toggle("Apply Viewfinder Preset to Gallery (Off = Original)", isOn: $settings.defaults.applyViewfinderPresetToGallery)
                    Toggle("Live Viewfinder FX Preview (Off = Full Res)", isOn: $settings.defaults.liveViewfinderFX)
                }

                Section("Auto vs Manual Processing") {
                    autoManualSlider("HDR Strength", binding: $settings.defaults.hdrStrength, range: 0...1)
                    autoManualSlider("Skin Smoothing", binding: $settings.defaults.skinSmoothingIntensity, range: 0...1)
                    autoManualSlider("Texture", binding: $settings.defaults.textureIntensity, range: -1...1)
                    autoManualSlider("Grain", binding: $settings.defaults.grainIntensity, range: 0...1)
                    autoManualSlider("Bokeh Intensity", binding: $settings.defaults.bokehIntensity, range: 0...1)
                    autoManualSlider("White Balance (K)", binding: $settings.defaults.whiteBalanceKelvin, range: 2800...7800, format: "%.0f K")
                }

                Section("Apple Photos Export & Preservation") {
                    Picker("Photos Export Format", selection: $settings.defaults.photosExportMode) {
                        ForEach(PhotosExportMode.allCases) { m in Text(m.displayLabel).tag(m) }
                    }
                    Text(settings.defaults.photosExportMode.subtitle)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Toggle("Always Keep Immutable Original", isOn: $settings.defaults.alwaysKeepOriginalCopy)
                    Toggle("Auto-Save Copy to Apple Photos", isOn: $settings.defaults.saveCopyToPhotosLibrary)
                    Toggle("Thermal-Safe Burst Limits", isOn: $settings.defaults.preferThermalSafeBursts)
                    Toggle("Auto-Export Shalielie Styles 3 Copy", isOn: $settings.defaults.enableShalielieCompatibilityExport)
                    Toggle("Allow Experimental Vision People Data", isOn: $settings.defaults.allowExperimentalEstimatedPeopleForShalielie)
                    Text("Shalielie/StylePortCore v0.7.5 (MITNC-1.0) patches untouched native HEIC copies only; originals are never overwritten. iPhone 17 Pro Max has fixed physical apertures; f-stop sliders are computational.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Section("Diagnostics & Privacy") {
                    Toggle("Enable Structured Logging", isOn: $settings.defaults.enableDiagnosticsLogging)
                    Toggle("Strip GPS & Media from Reports", isOn: $settings.defaults.stripLocationFromDiagnosticReports)
                }

                Section("Session Actions") {
                    Button("Save Current Session as Defaults") {
                        settings.saveSessionAsDefault()
                    }
                    Button("Reset Current Session to Defaults") {
                        settings.resetCurrentSessionToDefaults()
                        onApplyToSession()
                    }
                    Button("Reset All Settings to Factory Defaults", role: .destructive) {
                        settings.resetAllToFactoryDefaults()
                        onApplyToSession()
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: settings.defaults) { _, _ in
                settings.syncSessionFromDefaults()
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        settings.syncSessionFromDefaults()
                        onApplyToSession()
                        dismiss()
                    }
                }
            }
        }
    }

    private func autoManualSlider(_ title: String, binding: Binding<AutoOrManual<Double>>, range: ClosedRange<Double>, format: String = "%.2f") -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Toggle("Auto", isOn: binding.isAuto)
                    .labelsHidden()
                Text(binding.wrappedValue.isAuto ? "Auto" : String(format: format, binding.wrappedValue.manualValue))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(binding.wrappedValue.isAuto ? .green : .yellow)
                    .frame(width: 58, alignment: .trailing)
            }
            if !binding.wrappedValue.isAuto {
                Slider(value: binding.manualValue, in: range).tint(.yellow)
            }
        }
    }
}
