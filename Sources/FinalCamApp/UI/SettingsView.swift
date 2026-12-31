import FinalCamCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.dismiss) private var dismiss
    @State private var showHDRHelp = false
    @State private var showLabHelp = false
    @State private var initialDefaults: CameraSettingsProfile?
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
                    Toggle("Remember Last Used Bokeh Settings", isOn: $settings.defaults.rememberLastBokehSettings)
                    Button("Reset Bokeh to Natural Default") {
                        settings.resetBokehToNaturalDefaults()
                    }
                    .font(.caption)
                }

                Section("HDR Engine Lab (AI Auto-Route or Manual Engines)") {
                    Toggle("AI Auto-Route HDR (Pre-Shutter Brain)", isOn: Binding(
                        get: { settings.defaults.hdrLabAIRouterEnabled },
                        set: { on in
                            var next = settings.defaults
                            next.hdrLabAIRouterEnabled = on
                            if on { next.hdrLabEnabled = false; next.hdrEnhancedEnabled = false }
                            settings.defaults = next
                        }
                    ))
                    if settings.defaults.hdrLabAIRouterEnabled {
                        Text("AI reads live motion, faces, clipping & heat to route between Smart HDR (moving/hot), ProRAW Rescue (backlit), Indigo 16f (dark shadows), NTIRE 3×2f (night LEDs), and AuraHDR 5f (stationary extreme DR) — all inside one zero-wait safe topology.")
                            .font(.caption2)
                            .foregroundColor(.mint)
                    }
                    Toggle("AI Semantic Finishing (<= 256 px Face + Sky)", isOn: $settings.defaults.hdrLabAIFinishingEnabled)
                    Text("Uses lightweight Vision face/person + sky masks (zero pixel hallucination!) to lift backlit faces and preserve rich skies inside linear Metal.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Toggle("RAW Zero Artificial Sharpening / Low NR", isOn: $settings.defaults.rawZeroArtificialSharpening)
                    Toggle("48 MP → 24 MP Lanczos-2 Supersample", isOn: $settings.defaults.hdrLabSupersample48To24)
                    Toggle("Optical RL Deconvolution (2-iter, σ=0.65)", isOn: $settings.defaults.hdrLabOpticalDeconv)
                    Text("Beats 18 Pro HEIC micro-detail on shared 0.5×/4×/1× optics by eliminating watercolor NR & crunch halos (RAM-guarded at 48 MP).")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Toggle("Enable Manual HDR Engine Lab", isOn: Binding(
                        get: { settings.defaults.hdrLabEnabled },
                        set: { on in
                            var next = settings.defaults
                            next.hdrLabEnabled = on
                            if on { next.hdrLabAIRouterEnabled = false; next.hdrEnhancedEnabled = false }
                            settings.defaults = next
                        }
                    ))
                    if settings.defaults.hdrLabEnabled && !settings.defaults.hdrLabAIRouterEnabled {
                        HStack {
                            Picker("HDR Engine", selection: $settings.defaults.hdrLabEngine) {
                                ForEach(HDREngineProfile.rankedAll) { eng in
                                    Text("\(eng.scoreOutOf100)/100 · \(eng.displayName)").tag(eng)
                                }
                            }
                            Button { showLabHelp = true } label: {
                                Image(systemName: "info.circle").foregroundColor(.cyan)
                            }
                            .buttonStyle(.plain)
                        }
                        HStack(spacing: 8) {
                            Text("\(settings.defaults.hdrLabEngine.scoreOutOf100)/100")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundColor(.black)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.green, in: Capsule())
                            Text(settings.defaults.hdrLabEngine.bestUseCase)
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.primary)
                        }
                        Text(settings.defaults.hdrLabEngine.appleConstraintNote)
                            .font(.caption2)
                            .foregroundColor(.orange)
                        Text(settings.defaults.hdrLabEngine.plainEnglishSummary)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Picker("Tone Mapper (ToneLM)", selection: $settings.defaults.hdrToneMapper) {
                            ForEach(HDRToneMapperChoice.allCases) { tm in
                                Text(tm.displayName).tag(tm)
                            }
                        }
                        if settings.defaults.hdrLabEngine == .appleProRAWPure {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text("ProRAW Local Tone Map").font(.caption)
                                    Spacer()
                                    Text(String(format: "%.2f", settings.defaults.proRAWLocalToneMap))
                                        .font(.caption2.monospacedDigit()).foregroundColor(.yellow)
                                }
                                Slider(value: $settings.defaults.proRAWLocalToneMap, in: 0.0...1.0).tint(.yellow)
                            }
                        }
                    } else if settings.defaults.hdrLabAIRouterEnabled {
                        Text("AI Auto-Route is overriding manual engine pick. Turn AI Auto-Route OFF above to lock a specific engine manually.")
                            .font(.caption2)
                            .foregroundColor(.orange)
                        Picker("Tone Mapper (ToneLM)", selection: $settings.defaults.hdrToneMapper) {
                            ForEach(HDRToneMapperChoice.allCases) { tm in
                                Text(tm.displayName).tag(tm)
                            }
                        }
                        Button { showLabHelp = true } label: {
                            Label("Compare All 12 Engines & Ratings (/100)", systemImage: "info.circle")
                                .font(.caption)
                                .foregroundColor(.cyan)
                        }
                    } else {
                        Text("OFF — uses standard camera / TrueRadiance toggle. Turn ON either AI Auto-Route above or Manual HDR Engine Lab here to compare all 12 engines (Wronski MFSR 1.5×, AuraHDR, Indigo 16f, ProRAW Rescue, Google HDR+, NTIRE 2026, ESD4D, Poisson, Oppo/Xiaomi, Smart HDR).")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Button { showLabHelp = true } label: {
                            Label("Compare All 12 Engines & Ratings (/100)", systemImage: "info.circle")
                                .font(.caption)
                                .foregroundColor(.cyan)
                        }
                    }
                    Toggle("Night Sight in Portrait (AI Depth)", isOn: $settings.defaults.enableNightInPortrait)
                    Text("Apple blocks Night long-exposure brackets on the virtual Portrait lens. When ON in low light, shoots a multi-frame denoised burst on the physical lens and applies Depth Anything V2 ZEISS bokeh.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Section("HDR Enhanced (12 MP · TrueRadiance + XDR Gain Map)") {
                    Toggle("Enable HDR Enhanced (12 MP)", isOn: Binding(
                        get: { settings.defaults.hdrEnhancedEnabled },
                        set: { on in
                            var next = settings.defaults
                            next.hdrEnhancedEnabled = on
                            if on { next.hdrLabAIRouterEnabled = false; next.hdrLabEnabled = false }
                            settings.defaults = next
                        }
                    ))
                    if settings.defaults.hdrEnhancedEnabled {
                        HStack {
                            Picker("HDR Enhanced Method", selection: $settings.defaults.hdrEnhancedMethod) {
                                ForEach(HDRMethod.rankedAll) { method in
                                    Text(method.displayName).tag(method)
                                }
                            }
                            Button {
                                showHDRHelp = true
                            } label: {
                                Image(systemName: "info.circle")
                                    .foregroundColor(.cyan)
                            }
                            .buttonStyle(.plain)
                        }
                        Text(settings.defaults.hdrEnhancedMethod.capabilitySummary)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text("Tone Curve uses the shared Tone Mapper above: \(settings.defaults.hdrToneMapper.displayName).")
                            .font(.caption2)
                            .foregroundColor(.yellow)
                    } else {
                        Text("OFF — uses standard camera capture. Turn ON to enable real multi-EV linear radiance merging + AgX filmic tone + iOS 18+ ISO 21496-1 XDR Gain Maps at 12 MP.")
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
                    Button("Reset Processing Auto/Manual to Factory") {
                        let d = CameraSettingsProfile.factoryDefault
                        var next = settings.defaults
                        next.hdrStrength = d.hdrStrength
                        next.skinSmoothingIntensity = d.skinSmoothingIntensity
                        next.textureIntensity = d.textureIntensity
                        next.grainIntensity = d.grainIntensity
                        next.bokehIntensity = d.bokehIntensity
                        next.whiteBalanceKelvin = d.whiteBalanceKelvin
                        next.exposureCompensationEV = d.exposureCompensationEV
                        settings.defaults = next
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
                    LabeledContent("Immutable Original") {
                        Text("Always On")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.green)
                    }
                    Toggle("Auto-Save Copy to Apple Photos", isOn: $settings.defaults.saveCopyToPhotosLibrary)
                    Toggle("Auto-Delete from Vault After Export", isOn: $settings.defaults.autoDeleteAfterExport)
                        .disabled(!settings.defaults.saveCopyToPhotosLibrary)
                    Text("OFF = Keep all photos in FinalCam Gallery. When ON, deletes from FinalCam ONLY after Apple Photos save succeeds.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Toggle("Thermal-Safe Burst Limits", isOn: $settings.defaults.preferThermalSafeBursts)
                    Toggle("Auto-Export Shalielie Styles 3 Copy", isOn: $settings.defaults.enableShalielieCompatibilityExport)
                    Toggle("Allow MediaPipe/Vision People Data", isOn: $settings.defaults.allowExperimentalEstimatedPeopleForShalielie)
                    Toggle("Include Gallery Edits in Merged + Styles 3 Export", isOn: $settings.defaults.exportEditedWithMetadata)
                    Text("Shalielie/StylePortCore v0.7.5 (MITNC-1.0) patches untouched native HEIC copies only; originals are never overwritten. iPhone 17 Pro Max has fixed physical apertures; f-stop sliders are computational.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Section("Viewfinder Aids & Remote Shutter") {
                    Toggle("Live Corner Histogram", isOn: $settings.defaults.showHistogram)
                    Toggle("Highlight Clipping Zebras (>97%)", isOn: $settings.defaults.showHighlightZebras)
                    Toggle("Focus Peaking (Manual Focus)", isOn: $settings.defaults.showFocusPeaking)
                    Picker("Composition Grid", selection: $settings.defaults.compositionGrid) {
                        ForEach(CompositionGridMode.allCases) { g in Text(g.displayLabel).tag(g) }
                    }
                    Toggle("Center Horizon Level", isOn: $settings.defaults.showHorizonLevel)
                    Toggle("Rotate Icons With Gravity", isOn: $settings.defaults.rotateIconsWithGravity)
                    Picker("Self-Timer", selection: $settings.defaults.selfTimerSeconds) {
                        Text("Off").tag(0)
                        Text("3s").tag(3)
                        Text("10s").tag(10)
                    }
                    Picker("Handheld Long Exposure", selection: $settings.defaults.longExposureMode) {
                        ForEach(LongExposureMode.allCases) { m in Text(m.displayLabel).tag(m) }
                    }
                }

                Section("Diagnostics & Privacy") {
                    Toggle("Save GPS Location in Photo EXIF (Opt-In)", isOn: $settings.defaults.enableGPSTagging)
                        .onChange(of: settings.defaults.enableGPSTagging) { _, on in
                            LocationProvider.shared.setEnabled(on)
                        }
                    Text("When ON, requests When-In-Use location to embed {GPS} coordinates into exported photos for Apple Photos Maps. Diagnostic reports always strip location.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Toggle("Enable Structured Logging", isOn: $settings.defaults.enableDiagnosticsLogging)
                    Toggle("Strip GPS & Media from Reports", isOn: $settings.defaults.stripLocationFromDiagnosticReports)
                }

                Section("Session Actions") {
                    Button("Save Current Session as Defaults") {
                        settings.saveSessionAsDefault()
                        initialDefaults = settings.defaults
                    }
                    Button("Reset Current Session to Defaults") {
                        settings.resetCurrentSessionToDefaults()
                        initialDefaults = settings.defaults
                        onApplyToSession()
                    }
                    Button("Reset All Settings to Factory Defaults", role: .destructive) {
                        settings.resetAllToFactoryDefaults()
                        initialDefaults = settings.defaults
                        onApplyToSession()
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showLabHelp) {
                NavigationStack {
                    List {
                        Section("Quick Winner Guide (When to Beat Apple)") {
                            Text("• Max Real Optical Detail (zero moiré, 27 MP) -> Wronski MFSR 1.5× (96/100)\n• Extreme Sun / Windows / LEDs -> AuraHDR Max Stops (95/100)\n• Cleanest DSLR Shadows & Natural Texture -> Adobe Project Indigo Stack (94/100)\n• Best Everyday High-DR Balance (Fast & Cool) -> ProRAW + -2.5 EV Rescue (92/100)\n• Moving Kids / Pets / 24–48 MP / Native Depth -> Apple Smart HDR (86/100)")
                                .font(.caption)
                        }
                        Section("All 12 Engines Ranked (/100)") {
                            ForEach(HDREngineProfile.rankedAll) { eng in
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text("\(eng.scoreOutOf100)/100")
                                            .font(.caption2.weight(.bold).monospacedDigit())
                                            .foregroundColor(.black)
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(eng.scoreOutOf100 >= 92 ? Color.green : (eng.scoreOutOf100 >= 89 ? Color.yellow : Color.orange), in: Capsule())
                                        Text(eng.categoryGroup).font(.caption2.weight(.semibold)).foregroundColor(.cyan)
                                    }
                                    Text(eng.displayName).font(.subheadline.weight(.bold))
                                    Text("Best for: \(eng.bestUseCase)").font(.caption.weight(.medium))
                                    HStack(spacing: 6) {
                                        ForEach(eng.situationScores, id: \.label) { item in
                                            Text("\(item.label) \(item.score)")
                                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                                .padding(.horizontal, 5).padding(.vertical, 2)
                                                .background(Color.secondary.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                                        }
                                    }
                                    Text(eng.plainEnglishSummary).font(.caption).foregroundColor(.secondary)
                                    Text("iOS Limit: \(eng.appleConstraintNote)").font(.caption2).foregroundColor(.orange)
                                }
                                .padding(.vertical, 4)
                            }
                        }
                        Text("Ratings compare dynamic range stops, shadow cleanliness, highlight roll-off, speed & thermals on iPhone 17 Pro Max. All open-source algorithms are clean-room Swift/Metal implementations of published math (zero GPL code copied). Apple forbids ProRAW inside bracket settings, so ProRAW + -2.5 EV Rescue runs two sequential single-shot DNGs.")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                    .navigationTitle("HDR Engine Lab Guide")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showLabHelp = false } } }
                }
            }
            .sheet(isPresented: $showHDRHelp) {
                NavigationStack {
                    List {
                        ForEach(HDRMethod.rankedAll) { method in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(method.displayName).font(.subheadline.weight(.bold))
                                Text(method.capabilitySummary).font(.caption).foregroundColor(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                        Text("All HDR Enhanced modes lock capture to 12 MP so Bayer RAW, Apple ProRAW, and multi-EV linear radiance merging run safely without memory spikes. On iPhone 17 Pro Max (iOS 18+/27), exported Clean HDR HEICs embed an ISO 21496-1 XDR Gain Map so bright sun & LED detail glow naturally on the OLED screen.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .navigationTitle("HDR Enhanced Guide")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { showHDRHelp = false }
                        }
                    }
                }
            }
            .onAppear {
                initialDefaults = settings.defaults
            }
            .onDisappear {
                if let initial = initialDefaults, settings.defaults != initial {
                    onApplyToSession()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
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
