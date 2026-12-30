import FinalCamCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.dismiss) private var dismiss
    @State private var showHDREnhancedGuide = false
    @State private var hasAppliedChanges = false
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
                    HStack {
                        Toggle("Remember Last Used Bokeh Settings", isOn: $settings.defaults.rememberLastBokehSettings)
                        InfoHelpButton("Remember Last Bokeh", "Automatically reloads your last chosen style, f-stop, focal length, and optical sliders whenever you enable Bokeh on another photo.")
                    }
                    Button("Reset Bokeh to Natural Default") {
                        settings.resetBokehToNaturalDefaults()
                    }
                    .font(.caption)
                }

                Section("HDR Enhanced (12 MP Linear Engine)") {
                    HStack {
                        Toggle("Enable HDR Enhanced", isOn: $settings.defaults.hdrEnhancedEnabled)
                        Button {
                            showHDREnhancedGuide = true
                        } label: {
                            Image(systemName: "info.circle")
                                .foregroundColor(.cyan)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Compare HDR Enhanced methods")
                    }
                    if settings.defaults.hdrEnhancedEnabled {
                        Picker("Method (Ranked #1 Best → #5)", selection: $settings.defaults.defaultHDRMethod) {
                            ForEach(HDRMethod.rankedCases) { m in
                                Text(m.displayName).tag(m)
                            }
                        }
                        Text(settings.defaults.defaultHDRMethod.bestForSummary)
                            .font(.caption2)
                            .foregroundColor(.primary)
                        Text(settings.defaults.defaultHDRMethod.technicalCaveat)
                            .font(.caption2)
                            .foregroundColor(.orange)
                    } else {
                        Text("Off — Photo, 24 MP/48 MP ProRAW, Portrait depth, and standard HDR+/Night work unchanged. Enable for 16-bit linear float Luminance-Only 6-level Laplacian HDR (locked to 12 MP).")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                Section("HDR+, AI HDR & Night Sight") {
                    Toggle("AI HDR (Subject-Priority Exposure)", isOn: $settings.defaults.aiHDREnabled)
                    Text("Exposes faces or the main foreground object cleanly, then drops EV (-2.4 to -3.2) for bright sun/sky or lifts EV (+1.7 to +2.4) for dark backgrounds.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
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
                    HStack {
                        Toggle("Auto-Merge After Capture (Off = Battery Saver)", isOn: $settings.defaults.autoMergeAfterCapture)
                        InfoHelpButton("Auto-Merge After Capture", "When ON, HDR+/Night bursts merge in the background right after shooting. Turn OFF to shoot fast and save battery, then tap Merge Burst Now in the Gallery later.")
                    }
                    Toggle("Manual Per-Frame EV Mode", isOn: $settings.defaults.manualEVMode)
                    Toggle("Mirror Front Camera Selfies", isOn: $settings.defaults.mirrorFrontCamera)
                    HStack {
                        Toggle("Apply Viewfinder Preset to Gallery (Off = Original)", isOn: $settings.defaults.applyViewfinderPresetToGallery)
                        InfoHelpButton("Apply Viewfinder Preset", "When OFF (recommended), Gallery always opens your clean untouched original or merged photo. Turn ON to automatically apply camera FX sliders to newly saved photos.")
                    }
                    Toggle("Live Viewfinder FX Preview (Off = Full Res)", isOn: $settings.defaults.liveViewfinderFX)
                }

                Section("Auto vs Manual Processing") {
                    autoManualSlider("HDR Strength", binding: $settings.defaults.hdrStrength, range: 0...1)
                    autoManualSlider("Skin Smoothing", binding: $settings.defaults.skinSmoothingIntensity, range: 0...1)
                    autoManualSlider("Texture", binding: $settings.defaults.textureIntensity, range: -1...1)
                    autoManualSlider("Grain", binding: $settings.defaults.grainIntensity, range: 0...1)
                    autoManualSlider("Bokeh Intensity", binding: $settings.defaults.bokehIntensity, range: 0...1)
                    autoManualSlider("White Balance (K)", binding: $settings.defaults.whiteBalanceKelvin, range: 2800...7800, format: "%.0f K")
                    Button("Reset Processing Auto/Manual to Factory") {
                        let d = CameraSettingsProfile.factoryDefault
                        settings.defaults.hdrStrength = d.hdrStrength
                        settings.defaults.skinSmoothingIntensity = d.skinSmoothingIntensity
                        settings.defaults.textureIntensity = d.textureIntensity
                        settings.defaults.grainIntensity = d.grainIntensity
                        settings.defaults.bokehIntensity = d.bokehIntensity
                        settings.defaults.whiteBalanceKelvin = d.whiteBalanceKelvin
                        settings.defaults.exposureCompensationEV = d.exposureCompensationEV
                    }
                    .font(.caption)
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
                    HStack {
                        Toggle("Auto-Delete from Vault After Export", isOn: $settings.defaults.autoDeleteAfterExport)
                        InfoHelpButton("Auto-Delete After Export", "Removes the photo from FinalCam's internal Gallery ONLY after it safely saves to Apple Photos (and never deletes unmerged burst frames).")
                    }
                    Text("OFF = Keep all photos in FinalCam Gallery. When ON, deletes from FinalCam ONLY after Apple Photos save succeeds.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    HStack {
                        Toggle("Thermal-Safe Burst Limits", isOn: $settings.defaults.preferThermalSafeBursts)
                        InfoHelpButton("Thermal-Safe Bursts", "Automatically caps burst frame count when the iPhone gets warm so the camera stays responsive and avoids overheating shutdowns.")
                    }
                    HStack {
                        Toggle("Auto-Export Shalielie Styles 3 Copy", isOn: $settings.defaults.enableShalielieCompatibilityExport)
                        InfoHelpButton("Styles 3 Auto-Export", "Creates a compatibility copy with Apple Photos Texture/Grain/Soft Skin controls enabled (powered by Shalielie StylePortCore v0.7.5).")
                    }
                    HStack {
                        Toggle("Allow MediaPipe/Vision People Data", isOn: $settings.defaults.allowExperimentalEstimatedPeopleForShalielie)
                        InfoHelpButton("Find Faces for Soft Skin", "Apple Photos Soft Skin needs face boxes, a skin matte, and a Portrait matte. When missing, MediaPipe generates them on-device so Soft Skin can work.")
                    }
                    HStack {
                        Toggle("Include Gallery Edits in Merged + Styles 3 Export", isOn: $settings.defaults.exportEditedWithMetadata)
                        InfoHelpButton("Include Gallery Edits", "When ON, the 'Save HDR Merged (+ Portrait & Styles 3)' button renders your Tone, Skin, and Bokeh edits before grafting them into the Portrait/Styles 3 container.")
                    }
                    Text("Shalielie/StylePortCore v0.7.5 (MITNC-1.0) patches untouched native HEIC copies only; originals are never overwritten. iPhone 17 Pro Max has fixed physical apertures; f-stop sliders are computational.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Section("Diagnostics & Privacy") {
                    Toggle("Enable Structured Logging", isOn: $settings.defaults.enableDiagnosticsLogging)
                    HStack {
                        Toggle("Strip GPS & Media from Reports", isOn: $settings.defaults.stripLocationFromDiagnosticReports)
                        InfoHelpButton("Privacy Diagnostics", "Removes GPS coordinates and private media paths before you export diagnostic logs for troubleshooting.")
                    }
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
            .onDisappear {
                if !hasAppliedChanges {
                    settings.syncSessionFromDefaults()
                    onApplyToSession()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        hasAppliedChanges = true
                        settings.syncSessionFromDefaults()
                        onApplyToSession()
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showHDREnhancedGuide) {
                NavigationStack {
                    List {
                        Section {
                            Text("HDR Enhanced runs strictly at 12 MP in 16-bit Extended Linear Display P3 (rgba16Float) using a Luminance-Only 6-level Laplacian pyramid for natural color, true blacks, zero halos, and unclipped highlights. 24 MP / 48 MP remain available when HDR Enhanced is OFF.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Section("Ranked by Capability (#1 Best)") {
                            ForEach(HDRMethod.rankedCases) { m in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text("#\(m.capabilityRank)")
                                            .font(.caption2.weight(.black))
                                            .foregroundColor(.black)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(m.capabilityRank == 1 ? Color.yellow : (m.capabilityRank <= 3 ? Color.cyan : Color.gray), in: Capsule())
                                        Text(m.displayName)
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    Text(m.bestForSummary)
                                        .font(.caption2)
                                    Text(m.technicalCaveat)
                                        .font(.caption2)
                                        .foregroundColor(.orange)
                                }
                                .padding(.vertical, 3)
                            }
                        }
                        Section("Why #2 Uses Dual-ProRAW (Not ProRAW + Bayer)") {
                            Text("Per Apple's AVFoundation documentation, isAppleProRAWEnabled toggles which pixel formats appear in availableRawPhotoPixelFormatTypes — ProRAW and Bayer RAW cannot coexist in the same capture state. Switching mid-shot forces a heavy pipeline reconfiguration (~300–800 ms) that causes ghosting. Dual-ProRAW fires 0 EV + -2.5 EV in one 12 MP session with zero reconfig lag.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .navigationTitle("HDR Enhanced Guide")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Close") { showHDREnhancedGuide = false }
                        }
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
