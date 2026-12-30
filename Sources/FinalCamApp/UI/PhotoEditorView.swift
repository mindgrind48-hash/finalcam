import FinalCamCore
import SwiftUI
import UIKit

struct PhotoEditorView: View {
    enum EditorTab: String, CaseIterable, Identifiable {
        case tone = "Tone"
        case skin = "Skin & Tex"
        case bokeh = "Bokeh"
        case info = "Data"
        var id: String { rawValue }
    }

    @StateObject private var editor: NonDestructiveEditManager
    @EnvironmentObject private var assetManager: PhotoAssetManager
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: EditorTab = .skin
    @State private var originalImage: UIImage?
    @State private var renderedImage: UIImage?
    @State private var isRendering = false
    @State private var comparingOriginal = false
    @State private var statusMessage: String?
    @State private var lastUsedEstimatedMasks = false
    @State private var lastDepthUsed: DepthSourceType = .none
    @State private var effectiveFocusPoint: NormalizedPoint = .center
    @State private var showExportAlert = false
    @State private var exportAlertTitle = "Saved to Apple Photos"
    @State private var exportAlertMessage = ""
    @State private var allowExperimentalShalieliePeople = true
    @State private var allowExperimentalShalielieConversion = false
    @State private var showDeleteConfirm = false
    @State private var renderTask: Task<Void, Never>?
    @State private var currentLoadedMaxDim: Int = 1200
    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var lastPanOffset: CGSize = .zero

    private let pipeline = ProcessingPipeline()
    private let shalielieBridge = ShalielieBridge()

    init(record: FinalCamAssetRecord) {
        _editor = StateObject(wrappedValue: NonDestructiveEditManager(record: record))
    }

    private var layout: AssetBundleLayout {
        assetManager.layout(for: editor.record.id)
    }

    private var baseURL: URL {
        editor.record.hasProcessedBase ? layout.processedBaseURL : layout.originalImageURL
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Interactive image canvas (tap to set focus point in Bokeh mode; hold Compare button for original)
                GeometryReader { geo in
                    ZStack {
                        Color.black
                        if let display = (comparingOriginal ? originalImage : (renderedImage ?? originalImage)) {
                            let fit = aspectFitRect(imageSize: display.size, in: geo.size)
                            let zoomCanvas = ZStack {
                                Image(uiImage: display)
                                    .resizable()
                                    .allowedDynamicRange(.high)
                                    .scaledToFit()
                                    .frame(width: geo.size.width, height: geo.size.height)

                                if selectedTab == .bokeh && editor.draftRecipe.bokehEnabled && !comparingOriginal {
                                    Circle()
                                        .stroke(Color.yellow, lineWidth: 2)
                                        .frame(width: 44 / max(1.0, zoomScale), height: 44 / max(1.0, zoomScale))
                                        .position(
                                            x: fit.minX + fit.width * effectiveFocusPoint.x,
                                            y: fit.minY + fit.height * effectiveFocusPoint.y
                                        )
                                        .allowsHitTesting(false)
                                }
                            }
                            .scaleEffect(zoomScale)
                            .offset(panOffset)
                            .contentShape(Rectangle())
                            .gesture(
                                SimultaneousGesture(
                                    MagnificationGesture()
                                        .onChanged { value in
                                            let next = min(8.0, max(1.0, lastZoomScale * value))
                                            zoomScale = next
                                            if next <= 1.01 { panOffset = .zero; lastPanOffset = .zero }
                                        }
                                        .onEnded { _ in
                                            lastZoomScale = zoomScale
                                            if zoomScale > 1.5 && currentLoadedMaxDim < 2400 {
                                                renderPreview(maxDim: editor.draftRecipe.hasVisualEdits ? 2400 : 3072)
                                            }
                                        },
                                    DragGesture(minimumDistance: 8)
                                        .onChanged { value in
                                            guard zoomScale > 1.02 else { return }
                                            let maxX = geo.size.width * (zoomScale - 1.0) * 0.5
                                            let maxY = geo.size.height * (zoomScale - 1.0) * 0.5
                                            panOffset = CGSize(
                                                width: min(maxX, max(-maxX, lastPanOffset.width + value.translation.width)),
                                                height: min(maxY, max(-maxY, lastPanOffset.height + value.translation.height))
                                            )
                                        }
                                        .onEnded { _ in
                                            lastPanOffset = panOffset
                                        }
                                )
                            )
                            .onTapGesture(count: 2) {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    if zoomScale > 1.5 {
                                        zoomScale = 1.0; lastZoomScale = 1.0
                                        panOffset = .zero; lastPanOffset = .zero
                                    } else {
                                        zoomScale = 3.0; lastZoomScale = 3.0
                                        if currentLoadedMaxDim < 2400 {
                                            renderPreview(maxDim: editor.draftRecipe.hasVisualEdits ? 2400 : 3072)
                                        }
                                    }
                                }
                            }
                            .onTapGesture(count: 1) { location in
                                guard selectedTab == .bokeh, fit.width > 0, fit.height > 0 else { return }
                                // Map tap through inverse zoom & pan transform into exact photo coordinates!
                                let cx = geo.size.width * 0.5
                                let cy = geo.size.height * 0.5
                                let unpannedX = (location.x - panOffset.width - cx) / max(1.0, zoomScale) + cx
                                let unpannedY = (location.y - panOffset.height - cy) / max(1.0, zoomScale) + cy
                                let nx = (unpannedX - fit.minX) / fit.width
                                let ny = (unpannedY - fit.minY) / fit.height
                                guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return }
                                editor.draftRecipe.focusPoint = NormalizedPoint(x: nx, y: ny)
                                editor.draftRecipe.hasCustomFocusPoint = true
                                effectiveFocusPoint = editor.draftRecipe.focusPoint
                                editor.draftRecipe.bokehEnabled = true
                                renderPreview()
                            }
                            .clipped()

                            zoomCanvas
                        } else {
                            ProgressView().tint(.white)
                        }

                        VStack {
                            HStack {
                                if comparingOriginal || !editor.draftRecipe.hasVisualEdits {
                                    Text(editor.record.hasProcessedBase && !comparingOriginal ? "MERGED ORIGINAL" : "ORIGINAL")
                                        .font(.caption2.weight(.bold))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .background(Color.white, in: Capsule())
                                } else if lastUsedEstimatedMasks {
                                    Text("ESTIMATED MASKS")
                                        .font(.caption2.weight(.bold))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color.orange, in: Capsule())
                                }
                                if editor.record.hasPendingBurstMerge {
                                    Button {
                                        triggerMergeNow()
                                    } label: {
                                        HStack(spacing: 4) {
                                            if assetManager.mergingAssetIDs.contains(editor.record.id) {
                                                ProgressView().tint(.black).scaleEffect(0.7)
                                                Text("MERGING…")
                                            } else {
                                                Image(systemName: "square.stack.3d.up.fill")
                                                Text("MERGE BURST NOW")
                                            }
                                        }
                                        .font(.caption2.weight(.bold))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(Color.green, in: Capsule())
                                    }
                                    .disabled(assetManager.mergingAssetIDs.contains(editor.record.id))
                                }
                                Spacer()
                                if zoomScale > 1.05 {
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            zoomScale = 1.0; lastZoomScale = 1.0
                                            panOffset = .zero; lastPanOffset = .zero
                                        }
                                    } label: {
                                        Text(String(format: "%.1f×", zoomScale))
                                            .font(.caption2.monospacedDigit().weight(.bold))
                                            .foregroundColor(.black)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(Color.yellow, in: Capsule())
                                    }
                                }
                                if isRendering {
                                    ProgressView().tint(.white).scaleEffect(0.85)
                                }
                            }
                            .padding(10)

                            Spacer()

                            if let status = statusMessage {
                                Text(status)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.black.opacity(0.75), in: Capsule())
                                    .padding(.bottom, 8)
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)

                // Tab bar
                Picker("Section", selection: $selectedTab) {
                    ForEach(EditorTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                // Active tool controls
                ScrollView {
                    VStack(spacing: 12) {
                        switch selectedTab {
                        case .tone: toneControls
                        case .skin: skinControls
                        case .bokeh: bokehControls
                        case .info: infoAndExportControls
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .frame(height: 270)
                .background(Color(white: 0.08))

                // Bottom action strip: Undo / Redo / Compare / Reset / Save
                HStack(spacing: 12) {
                    Button {
                        try? editor.undo()
                        renderPreview()
                    } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!editor.canUndo)

                    Button {
                        try? editor.redo()
                        renderPreview()
                    } label: { Image(systemName: "arrow.uturn.forward") }
                    .disabled(!editor.canRedo)

                    Spacer()

                    Text("Hold Compare")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.16), in: Capsule())
                        .onLongPressGesture(minimumDuration: 0, maximumDistance: 40, pressing: { pressing in
                            comparingOriginal = pressing
                        }, perform: {})

                    Spacer()

                    Button("Reset") {
                        try? editor.resetToOriginal()
                        renderPreview()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.orange)

                    Button("Save") {
                        saveEditedRecipe()
                    }
                    .font(.caption.weight(.bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.yellow, in: Capsule())
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.black)
            }
            .background(Color.black)
            .navigationTitle("Edit Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: { Image(systemName: "trash").foregroundColor(.red) }
                }
            }
            .confirmationDialog("Delete this capture and all sidecars?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("Delete Permanently", role: .destructive) {
                    if assetManager.deleteAsset(editor.record.id) {
                        dismiss()
                    } else {
                        statusMessage = "Delete failed — original kept in Vault."
                    }
                }
            }
            .onAppear {
                allowExperimentalShalieliePeople = settings.defaults.allowExperimentalEstimatedPeopleForShalielie
                effectiveFocusPoint = editor.draftRecipe.focusPoint
                loadInitialImages()
            }
            .onChange(of: assetManager.assets) { _, updatedList in
                // Keep editor live-synced when background burst merge completes while viewing the photo!
                if let live = updatedList.first(where: { $0.id == editor.record.id }),
                   (live.hasProcessedBase != editor.record.hasProcessedBase
                    || live.hasPendingBurstMerge != editor.record.hasPendingBurstMerge) {
                    editor.record.metadata = live.metadata
                    editor.record.hasProcessedBase = live.hasProcessedBase
                    editor.record.hasPendingBurstMerge = live.hasPendingBurstMerge
                    loadInitialImages()
                }
            }
            .onDisappear {
                renderTask?.cancel()
            }
            .alert(exportAlertTitle, isPresented: $showExportAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(exportAlertMessage)
            }
        }
    }

    private var toneControls: some View {
        VStack(spacing: 10) {
            Toggle(isOn: $editor.draftRecipe.toneEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable Tone Adjustments").font(.subheadline.weight(.semibold))
                    Text(editor.draftRecipe.toneEnabled ? "Active — adjusts exposure, shadows, highlights & contrast." : "OFF — showing untouched original / merged tones.")
                        .font(.caption2).foregroundColor(editor.draftRecipe.toneEnabled ? .yellow : .gray)
                }
            }
            .onChange(of: editor.draftRecipe.toneEnabled) { _, _ in renderPreview() }

            if editor.draftRecipe.toneEnabled {
                sliderRow("Exposure", value: $editor.draftRecipe.exposureEV, range: -2.0...2.0, format: "%+.2f EV", help: "Makes the whole photo brighter (+) or darker (-).")
                sliderRow("HDR Balance", value: $editor.draftRecipe.hdrBalance, range: 0.0...1.0, help: "Evenly balances bright skies and dark shadows for natural high dynamic range.")
                sliderRow("Highlight Recovery", value: $editor.draftRecipe.highlightRecovery, range: 0.0...1.0, help: "Brings back detail in bright clouds, windows, and harsh sunlight.")
                sliderRow("Shadow Lift", value: $editor.draftRecipe.shadowLift, range: 0.0...1.0, help: "Brightens dark areas and shaded faces while keeping deep blacks rich.")
                sliderRow("Contrast", value: $editor.draftRecipe.contrast, range: -1.0...1.0, help: "Controls punch between dark and bright tones using a smooth perceptual curve.")
                sliderRow("Vibrance", value: $editor.draftRecipe.vibrance, range: -1.0...1.0, help: "Boosts muted colors gently without making skin look orange.")
            }
        }
    }

    private var skinControls: some View {
        VStack(spacing: 10) {
            Toggle(isOn: $editor.draftRecipe.skinTextureEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable Skin & Texture").font(.subheadline.weight(.semibold))
                    Text(editor.draftRecipe.skinTextureEnabled ? "3-band frequency separation (eyes, brows, lashes & hair protected)." : "OFF — showing untouched original / merged skin & texture.")
                        .font(.caption2).foregroundColor(editor.draftRecipe.skinTextureEnabled ? .yellow : .gray)
                }
            }
            .onChange(of: editor.draftRecipe.skinTextureEnabled) { _, _ in renderPreview() }

            if editor.draftRecipe.skinTextureEnabled {
                HStack {
                    Spacer()
                    Button("Apply Natural Portrait Preset") {
                        let preset = EditRecipe.naturalPortrait(seed: editor.draftRecipe.filmGrainSeed, enableBokeh: editor.draftRecipe.bokehEnabled)
                        // Update only Tone + Skin fields while preserving user's Bokeh focus/style/focal length!
                        editor.draftRecipe.toneEnabled = preset.toneEnabled
                        editor.draftRecipe.exposureEV = preset.exposureEV
                        editor.draftRecipe.hdrBalance = preset.hdrBalance
                        editor.draftRecipe.highlightRecovery = preset.highlightRecovery
                        editor.draftRecipe.shadowLift = preset.shadowLift
                        editor.draftRecipe.contrast = preset.contrast
                        editor.draftRecipe.vibrance = preset.vibrance
                        editor.draftRecipe.skinTextureEnabled = preset.skinTextureEnabled
                        editor.draftRecipe.skinSmoothing = preset.skinSmoothing
                        editor.draftRecipe.textureAdjust = preset.textureAdjust
                        editor.draftRecipe.fineDetailPreservation = preset.fineDetailPreservation
                        editor.draftRecipe.skinDetailRecovery = preset.skinDetailRecovery
                        editor.draftRecipe.naturalSkinTone = preset.naturalSkinTone
                        editor.draftRecipe.filmGrainIntensity = preset.filmGrainIntensity
                        renderPreview()
                    }
                    .font(.caption2.weight(.bold))
                    .foregroundColor(.yellow)
                }
                sliderRow("Skin Smoothing", value: $editor.draftRecipe.skinSmoothing, range: 0.0...1.0, help: "Evens skin blotches and blemishes while leaving eyes, brows, lashes, and hair sharp.")
                sliderRow("Texture (-Soft / +Crisp)", value: $editor.draftRecipe.textureAdjust, range: -1.0...1.0, help: "Negative softens detail for a glowing look; positive brings out crisp micro-detail.")
                sliderRow("Fine Detail Preserve", value: $editor.draftRecipe.fineDetailPreservation, range: 0.0...1.0, help: "Protects fine skin pores and eyelashes from smoothing (applies when Skin Smoothing > 0).")
                sliderRow("Skin Detail Recovery", value: $editor.draftRecipe.skinDetailRecovery, range: 0.0...1.0, help: "Independently recovers and sharpens natural skin micro-texture even with smoothing at 0.")
                sliderRow("Natural Skin Tone", value: $editor.draftRecipe.naturalSkinTone, range: 0.0...1.0, help: "Independently calms patchy redness and evens warm skin tone across all skin shades (even with smoothing at 0).")
                sliderRow("Film Grain", value: $editor.draftRecipe.filmGrainIntensity, range: 0.0...1.0, help: "Adds deterministic analog-style luminance grain concentrated in midtones.")
            }
        }
    }

    private var bokehControls: some View {
        VStack(spacing: 10) {
            Toggle(isOn: $editor.draftRecipe.bokehEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Computational Depth-of-Field").font(.subheadline.weight(.semibold))
                    Text("Simulated effect — iPhone 17 Pro Max has fixed physical apertures.")
                        .font(.caption2).foregroundColor(.orange)
                }
            }
            .onChange(of: editor.draftRecipe.bokehEnabled) { _, on in
                if on, settings.defaults.rememberLastBokehSettings, let last = settings.defaults.lastUsedBokehRecipe {
                    editor.draftRecipe.bokehProfile = last.bokehProfile
                    editor.draftRecipe.simulatedApertureFStop = last.simulatedApertureFStop
                    editor.draftRecipe.bokehIntensity = last.bokehIntensity
                    editor.draftRecipe.foregroundBlur = last.foregroundBlur
                    editor.draftRecipe.blurFalloff = last.blurFalloff
                    editor.draftRecipe.depthStrength = last.depthStrength
                    editor.draftRecipe.subjectEdgeRefinement = last.subjectEdgeRefinement
                    editor.draftRecipe.virtualFocalLengthMM = last.virtualFocalLengthMM
                    editor.draftRecipe.focusRange = last.focusRange
                    editor.draftRecipe.highlightBoost = last.highlightBoost
                    editor.draftRecipe.bokehRim = last.bokehRim
                    editor.draftRecipe.bokehSwirl = last.bokehSwirl
                    editor.draftRecipe.catEye = last.catEye
                    editor.draftRecipe.colorFringe = last.colorFringe
                    editor.draftRecipe.flareStrength = last.flareStrength
                    // Always honor 8× (200mm) telephoto compression unless saved recipe was already >= 180mm!
                    if (editor.record.metadata.equivalentFocalLength35mm ?? 0) >= 180.0 && last.virtualFocalLengthMM < 180.0 {
                        editor.draftRecipe.virtualFocalLengthMM = 200.0
                    }
                } else if on {
                    editor.draftRecipe.applyBokehStylePreset(settings.defaults.bokehProfile)
                    // Default 8× (200mm) captures to long-telephoto compression automatically!
                    if (editor.record.metadata.equivalentFocalLength35mm ?? 0) >= 180.0 {
                        editor.draftRecipe.virtualFocalLengthMM = 200.0
                    }
                }
                renderPreview()
            }

            if editor.draftRecipe.bokehEnabled {
                HStack(spacing: 8) {
                    Button("Save Bokeh Default") {
                        settings.saveLastBokehSettings(from: editor.draftRecipe)
                        statusMessage = "Saved current bokeh as default ✓"
                    }
                    .buttonStyle(.bordered).font(.caption2)
                    Button("Reset Style Defaults") {
                        editor.draftRecipe.applyBokehStylePreset(editor.draftRecipe.bokehProfile)
                        if (editor.record.metadata.equivalentFocalLength35mm ?? 0) >= 180.0 {
                            editor.draftRecipe.virtualFocalLengthMM = 200.0
                        }
                        renderPreview()
                    }
                    .buttonStyle(.bordered).tint(.orange).font(.caption2)
                    InfoHelpButton(
                        "Auto Face-Lock Focus",
                        "Before you tap a spot on the photo, FinalCam automatically locks focus onto the largest detected face. Tap anywhere on the photo to refocus manually (even on the background).",
                        size: 11
                    )
                    Spacer()
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(OpticalBokehProfile.allCases) { profile in
                            let selected = editor.draftRecipe.bokehProfile == profile
                            let h = profile.plainEnglishHelp
                            HStack(spacing: 3) {
                                Button {
                                    editor.draftRecipe.applyBokehStylePreset(profile)
                                    renderPreview()
                                } label: {
                                    VStack(spacing: 2) {
                                        Text(profile.displayName).font(.caption2.weight(.bold))
                                        Text(profile.subtitle).font(.system(size: 9))
                                    }
                                    .foregroundColor(selected ? .black : .white)
                                }
                                InfoHelpButton(h.title, h.body, tip: h.tip, tint: selected ? .black.opacity(0.75) : .white.opacity(0.6), size: 10)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(selected ? Color.yellow : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                // Multifocal virtual lens chips (24mm–200mm)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach([24.0, 35.0, 50.0, 85.0, 100.0, 135.0, 200.0], id: \.self) { mm in
                            let active = abs(editor.draftRecipe.virtualFocalLengthMM - mm) < 1.0
                            Button {
                                editor.draftRecipe.virtualFocalLengthMM = mm
                                renderPreview()
                            } label: {
                                Text("\(Int(mm))mm")
                                    .font(.caption2.monospacedDigit().weight(.bold))
                                    .foregroundColor(active ? .black : .white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(active ? Color.mint : Color.white.opacity(0.12), in: Capsule())
                            }
                        }
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(SimulatedAperture.stops, id: \.self) { stop in
                            let active = abs(editor.draftRecipe.simulatedApertureFStop - stop) < 0.05
                            Button {
                                editor.draftRecipe.simulatedApertureFStop = stop
                                renderPreview()
                            } label: {
                                Text(SimulatedAperture.label(for: stop))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundColor(active ? .black : .white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(active ? Color.cyan : Color.white.opacity(0.12), in: Capsule())
                            }
                        }
                    }
                }

                sliderRow("Background Blur", value: $editor.draftRecipe.bokehIntensity, range: 0.0...1.0, help: "Overall strength of the simulated background blur (calibrated so 0.65–0.72 looks like real glass).")
                sliderRow("Foreground Blur", value: $editor.draftRecipe.foregroundBlur, range: 0.0...1.0, help: "How softly objects closer than your focused subject blur out.")
                sliderRow("Blur Falloff", value: $editor.draftRecipe.blurFalloff, range: 0.2...2.0, help: "Controls how smoothly blur ramps up with distance behind the subject (1.0 = natural thin lens).")
                sliderRow("Depth Strength", value: $editor.draftRecipe.depthStrength, range: 0.0...2.0, help: "Multiplies measured distance separation between subject and background.")
                sliderRow("Edge Refinement", value: $editor.draftRecipe.subjectEdgeRefinement, range: 0.0...1.0, help: "Protects hair, shoulders, and glasses around an in-focus subject from bleeding into background blur.")
                sliderRow("Virtual Lens (mm)", value: $editor.draftRecipe.virtualFocalLengthMM, range: 24...200, format: "%.0f", help: "Simulates focal length blur compression from 24 mm wide up to 200 mm telephoto (8× portraits).")
                sliderRow("Focus Range", value: $editor.draftRecipe.focusRange, range: 0...1, help: "Widens the sharp zone around your subject so both nose and ears stay crisp together.")
                sliderRow("Highlight Boost", value: $editor.draftRecipe.highlightBoost, range: 0...8, help: "Makes bright lights (>0.55 luma) glow into vivid shaped bokeh orbs without washing out walls or skin.")
                sliderRow("Bokeh Rim", value: $editor.draftRecipe.bokehRim, range: 0...1, help: "Adds a defined optical ring edge around out-of-focus highlight discs.")
                sliderRow("Swirl", value: $editor.draftRecipe.bokehSwirl, range: 0...1, help: "Tangentially stretches corner highlights around the frame center (vintage swirl effect).")
                sliderRow("Cat-eye", value: $editor.draftRecipe.catEye, range: 0...1, help: "Squeezes outer bokeh circles into almond shapes like wide-aperture classic lenses.")
                sliderRow("Colour Fringe", value: $editor.draftRecipe.colorFringe, range: 0...1, help: "Adds subtle green/purple longitudinal optical fringing to bright highlight edges.")
                sliderRow("Flare (ZEISS Cine-flare)", value: $editor.draftRecipe.flareStrength, range: 0...1, help: "Controls the horizontal blue anamorphic streak strength in ZEISS Cine-flare.")
                HStack(spacing: 5) {
                    Text("Active depth: \(lastDepthUsed.displayLabel)")
                        .font(.caption2)
                        .foregroundColor(lastDepthUsed.isPhysicallyCaptured ? .green : .orange)
                    InfoHelpButton(
                        "Depth Source Provenance",
                        "CAPTURED_STEREO / CAPTURED_TRUEDEPTH come directly from Apple's hardware sensors. ESTIMATED_NEURAL uses on-device Depth Anything V2 Small (e.g., 8× portraits, ProRAW, HDR+, Night, Zero). ESTIMATED_VISION uses a 2-plane person/foreground mask fallback.",
                        size: 11
                    )
                    Spacer()
                }
            }
        }
    }

    private var infoAndExportControls: some View {
        let m = editor.record.metadata
        return VStack(alignment: .leading, spacing: 8) {
            Group {
                infoRow("Mode / Lens", "\(m.mode.displayName) · \(m.lens.displayLabel)")
                infoRow("Resolution", m.pixelDimensions.formatted)
                infoRow("RAW Format", m.rawKind.rawValue)
                infoRow("HDR Gain Map", m.hasHDRGainMap ? "Preserved" : "Absent")
                infoRow("Depth Provenance", m.depthSource.displayLabel)
                infoRow("Portrait Matte", m.hasPortraitEffectsMatte ? "Captured" : "None")
                infoRow("Semantic Mattes", m.capturedSemanticMattes.isEmpty ? "None" : m.capturedSemanticMattes.joined(separator: ", "))
                infoRow("Burst Frames", "\(m.burstFramesMerged)/\(m.burstFramesCaptured) merged (\(m.burstFramesRejected) rejected)")
                if let snr = m.estimatedSNRBoostDB {
                    infoRow("Est. SNR Boost", String(format: "+%.2f dB", snr))
                }
                infoRow("Stages", m.appliedStages.joined(separator: " → "))
                infoRow("Processing", String(format: "%.0f ms", m.processingDurationMS))
            }

            Divider().background(Color.white.opacity(0.2))

            Text("Save to Apple Photos")
                .font(.caption.weight(.bold))
                .foregroundColor(.yellow)

            // 1. Save Real Original (+ Portrait & Styles 3)
            HStack(spacing: 8) {
                Button {
                    saveRealOriginalWithStyles3()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Save Real Original (+ Portrait & Styles 3)")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white)
                        Text("Untouched single shot • Keeps Apple Depth, Portrait blur & Styles 3")
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.75))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.blue.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.blue.opacity(0.7), lineWidth: 1))
                }
                InfoHelpButton(
                    "Save Real Original (+ Portrait & Styles 3)",
                    "Exports your untouched single capture patched with iOS 27 Styles 3 controls so you keep Apple's native Portrait blur, Depth, and Soft Skin/Glow/Grain.",
                    tip: "Does NOT include multi-frame HDR+/Night merge or Gallery edits.",
                    size: 14
                )
            }

            // 2. Save HDR Merged (+ Portrait & Styles 3)
            HStack(spacing: 8) {
                Button {
                    saveMergedWithStyles3()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Save HDR Merged (+ Portrait & Styles 3)")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.black)
                        Text("Best lighting & HDR • Keeps Apple Portrait blur & Styles 3")
                            .font(.system(size: 10))
                            .foregroundColor(.black.opacity(0.75))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.yellow, in: RoundedRectangle(cornerRadius: 10))
                }
                InfoHelpButton(
                    "Save HDR Merged (+ Portrait & Styles 3)",
                    "Takes your HDR+/Night merged image (plus any Gallery edits) and grafts it into the original Portrait/Styles 3 container so Apple Photos gets both merged dynamic range and editable Portrait/Styles 3 controls.",
                    tip: "If the burst is unmerged, tap Merge Burst First — FinalCam will never silently export an unmerged frame.",
                    size: 14
                )
            }

            // 3. Save HDR Merged Only (Clean Photo)
            HStack(spacing: 8) {
                Button {
                    saveMergedCleanOnly()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Save HDR Merged Only (Clean Photo)")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white)
                        Text("Merged photo & edits only • No Portrait or Styles 3 metadata")
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.75))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.25), lineWidth: 1))
                }
                InfoHelpButton(
                    "Save HDR Merged Only (Clean Photo)",
                    "Saves the clean Display P3 merged photo and edits directly to Apple Photos with zero Styles 3 or Portrait metadata.",
                    tip: "Fastest export and 100% identical appearance inside Apple Photos Edit (zero color shift).",
                    size: 14
                )
            }

            HStack(spacing: 8) {
                Button("Texture Only (No Blur)") {
                    exportShalielieCopy(textureOnly: true)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .font(.caption2.weight(.semibold))
                InfoHelpButton("Texture Only", "Strips depth on the Apple Photos export copy only so Soft Skin/Glow/Grain edits cleanly without Portrait blur interference.", size: 12)
                if editor.record.hasOriginalRAW {
                    Button("Save + RAW DNG") {
                        exportToPhotos()
                    }
                    .buttonStyle(.bordered)
                    .font(.caption2.weight(.semibold))
                }
                Spacer()
            }

            Divider().background(Color.white.opacity(0.15))

            HStack {
                Toggle("Allow SDR Wrap for RAW / Cropped / Merged", isOn: $allowExperimentalShalielieConversion)
                    .font(.caption)
                InfoHelpButton("Allow SDR Wrap", "When a photo lacks Apple's native HEIC tile grid, wraps it into an SDR Styles 3 HEIC (drops HDR gain map and depth on the copy).", size: 12)
            }
            HStack {
                Toggle("Find Faces for Soft Skin (MediaPipe)", isOn: $allowExperimentalShalieliePeople)
                    .font(.caption)
                InfoHelpButton("Find Faces (Soft Skin)", "Uses MediaPipe on-device to add missing face boxes, skin matte, and Portrait matte so Apple Photos unlocks Soft Skin.", size: 12)
            }
            HStack {
                Toggle("Include Gallery Edits in Merged + Styles 3", isOn: $settings.defaults.exportEditedWithMetadata)
                    .font(.caption)
                InfoHelpButton("Include Gallery Edits", "Renders Tone, Skin & Bokeh sliders before grafting into the Portrait/Styles 3 container.", size: 12)
            }
            if settings.defaults.exportEditedWithMetadata && editor.draftRecipe.bokehEnabled {
                Text("Tip: Gallery Bokeh is baked into pixels. Turn off Bokeh above if you only want Apple Photos' adjustable blur.")
                    .font(.caption2)
                    .foregroundColor(.yellow)
            }
            if m.depthSource == .none {
                Text("Note: \(m.mode.displayName) on \(m.lens.displayLabel) has no Apple hardware depth/face mattes. FinalCam uses Depth Anything V2 + Vision locally; Styles 3 export uses MediaPipe Find Faces.")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
            if let compat = m.shalielieExportSummary {
                Text("Last Styles 3 export: \(compat)").font(.caption2).foregroundColor(.green)
            }
        }
    }

    private func sliderRow(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, format: String = "%.2f", help: String? = nil) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 4) {
                Text(label).font(.caption).foregroundColor(.white.opacity(0.85))
                if let help {
                    InfoHelpButton(label, help, size: 11)
                }
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.yellow)
            }
            Slider(value: value, in: range) { editing in
                if !editing { renderPreview() }
            }
            .tint(.yellow)
        }
    }

    private func infoRow(_ key: String, _ val: String) -> some View {
        HStack(alignment: .top) {
            Text(key).font(.caption2).foregroundColor(.gray).frame(width: 118, alignment: .leading)
            Text(val).font(.caption2.weight(.medium)).foregroundColor(.white)
            Spacer()
        }
    }

    private func loadInitialImages() {
        let origURL = layout.originalImageURL
        let base = baseURL
        Task.detached(priority: .userInitiated) {
            let origCG = ProcessingPipeline.loadDisplayCGImage(from: origURL, maxDimension: 1400)
            let baseCG = ProcessingPipeline.loadDisplayCGImage(from: base, maxDimension: 1400)
            await MainActor.run {
                self.originalImage = origCG.map { UIImage(cgImage: $0) }
                self.renderedImage = baseCG.map { UIImage(cgImage: $0) }
                self.renderPreview()
            }
        }
    }

    private func aspectFitRect(imageSize: CGSize, in containerSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return CGRect(origin: .zero, size: containerSize)
        }
        let scale = min(containerSize.width / imageSize.width, containerSize.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (containerSize.width - w) * 0.5, y: (containerSize.height - h) * 0.5, width: w, height: h)
    }

    private func renderPreview(maxDim: Int = 1200) {
        renderTask?.cancel()
        let recipe = editor.draftRecipe
        let url = baseURL
        let lay = layout
        let focal = editor.record.metadata.focalLengthMM ?? 24.0
        let depthSrc = editor.record.metadata.depthSource
        currentLoadedMaxDim = maxDim
        isRendering = true

        renderTask = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            guard let cg = ProcessingPipeline.loadDisplayCGImage(from: url, maxDimension: maxDim),
                  !Task.isCancelled else {
                await MainActor.run {
                    if !Task.isCancelled { self.isRendering = false }
                }
                return
            }
            let result = pipeline.render(
                baseCGImage: cg,
                assetLayout: lay,
                recipe: recipe,
                focalLengthMM: focal,
                existingDepthSource: depthSrc
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.renderedImage = UIImage(cgImage: result.image)
                self.lastUsedEstimatedMasks = result.usedEstimatedSegmentation
                self.lastDepthUsed = result.depthSourceUsed
                self.effectiveFocusPoint = result.effectiveFocusPoint
                self.isRendering = false
            }
        }
    }

    private func triggerMergeNow() {
        statusMessage = "Merging saved burst frames…"
        assetManager.mergePendingBurst(assetID: editor.record.id) { result in
            switch result {
            case .success(let updatedMeta):
                editor.record.metadata = updatedMeta
                editor.record.hasProcessedBase = true
                editor.record.hasPendingBurstMerge = false
                statusMessage = "Merged \(updatedMeta.burstFramesMerged)/\(updatedMeta.burstFramesCaptured) frames ✓"
                loadInitialImages()
            case .failure(let err):
                statusMessage = "Merge failed: \(err.localizedDescription)"
            }
        }
    }

    private func saveEditedRecipe() {
        let recipe = editor.draftRecipe
        let url = baseURL
        let lay = layout
        let focal = editor.record.metadata.focalLengthMM ?? 24.0
        let depthSrc = editor.record.metadata.depthSource
        isRendering = true
        statusMessage = "Saving non-destructive recipe…"

        Task.detached(priority: .userInitiated) {
            let baseAux = (try? Data(contentsOf: url)).flatMap { MetadataPreservationManager.inspectAuxiliaryData(in: $0) }
            var previewData: Data?
            if let cg = ProcessingPipeline.loadDisplayCGImage(from: url, maxDimension: 2048) {
                let res = pipeline.render(baseCGImage: cg, assetLayout: lay, recipe: recipe, focalLengthMM: focal, existingDepthSource: depthSrc)
                previewData = MetadataPreservationManager.encodeHEIC(
                    cgImage: res.image,
                    quality: 0.94,
                    baseProperties: baseAux?.properties,
                    auxiliaryItems: MetadataPreservationManager.removingGainMaps(baseAux?.auxiliaryItems ?? []),
                    stripSpatialAux: recipe.hasVisualEdits
                )
            }
            let finalPreviewData = previewData
            await MainActor.run {
                do {
                    try editor.commit(label: selectedTab.rawValue, renderedPreviewData: finalPreviewData)
                    if recipe.bokehEnabled { settings.saveLastBokehSettings(from: recipe) }
                    statusMessage = "Saved (Original preserved)"
                } catch {
                    statusMessage = "Save failed: \(error.localizedDescription)"
                }
                isRendering = false
            }
        }
    }

    /// Button 1: **Save Real Original (+ Portrait & Styles 3)** — untouched original bytes with native Depth/Portrait/Styles 3.
    private func saveRealOriginalWithStyles3() {
        statusMessage = "Saving Real Original (+ Portrait & Styles 3)…"
        let src = layout.originalImageURL
        let dst = layout.photosCompatExportURL
        let allowEst = allowExperimentalShalieliePeople
        let allowConv = allowExperimentalShalielieConversion
        Task {
            do {
                let outcome = try await shalielieBridge.exportCompatibleCopy(
                    from: src,
                    to: dst,
                    allowSDR: true,
                    allowContainerConversion: allowConv,
                    allowExperimentalPeopleEstimation: allowEst
                )
                editor.record.hasShalielieCompatCopy = true
                updateShalielieSummary(outcome)
                try assetManager.updateRecord(editor.record)
                try await assetManager.exportToPhotosLibrary(fileURL: dst)
                exportAlertTitle = "Saved Real Original"
                exportAlertMessage = "Saved untouched original (+ Portrait & Styles 3).\nMode: \(outcome.mode)\(outcome.usedContainerConversion ? " [SDR wrap]" : "")\nSkin matte: \(outcome.hasSkinMatte ? "Yes" : "No") · Portrait matte: \(outcome.hasPortraitMatte ? "Yes" : "No")\n\(outcome.textureSummary)"
                showExportAlert = true
                if settings.defaults.autoDeleteAfterExport && !editor.record.hasPendingBurstMerge {
                    if assetManager.deleteAsset(editor.record.id) {
                        dismiss()
                        return
                    }
                    statusMessage = "Saved to Photos (Vault delete failed — original kept)"
                    return
                }
                statusMessage = "Saved Real Original (+ Portrait & Styles 3) ✓"
            } catch {
                exportAlertTitle = "Save Failed"
                exportAlertMessage = error.localizedDescription
                showExportAlert = true
                statusMessage = error.localizedDescription
            }
        }
    }

    /// Button 2: **Save HDR Merged (+ Portrait & Styles 3)** — grafts merged pixels (+ optional edits) into Anchor container.
    private func saveMergedWithStyles3() {
        if editor.record.hasPendingBurstMerge {
            statusMessage = "Merging burst first…"
            assetManager.mergePendingBurst(assetID: editor.record.id) { res in
                switch res {
                case .success(let updatedMeta):
                    editor.record.metadata = updatedMeta
                    editor.record.hasProcessedBase = true
                    editor.record.hasPendingBurstMerge = false
                    loadInitialImages()
                    saveMergedWithStyles3()
                case .failure(let err):
                    exportAlertTitle = "Merge Burst First"
                    exportAlertMessage = "Could not merge burst before export: \(err.localizedDescription)"
                    showExportAlert = true
                    statusMessage = "Merge failed: \(err.localizedDescription)"
                }
            }
            return
        }
        statusMessage = "Saving HDR Merged (+ Portrait & Styles 3)…"
        let baseSrc = editor.record.hasProcessedBase ? layout.processedBaseURL : layout.originalImageURL
        let dst = layout.photosCompatExportURL
        let allowEst = allowExperimentalShalieliePeople
        let wantEdits = settings.defaults.exportEditedWithMetadata && editor.draftRecipe.hasVisualEdits
        let recipeSnapshot = editor.draftRecipe
        let laySnapshot = layout
        let focal = editor.record.metadata.focalLengthMM ?? 24.0
        let depthSrc = editor.record.metadata.depthSource
        let assetID = editor.record.id

        Task {
            do {
                // Full 48 MP native resolution when unedited; RAM-budgeted high-res cap when rendering edits!
                let exportLongEdge = wantEdits ? HybridHDREngine.safeWorkingLongEdge(requestedMax: 5712) : 8064
                let finalCG = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                    guard let cg = ProcessingPipeline.loadDisplayCGImage(from: baseSrc, maxDimension: exportLongEdge) else { return nil }
                    if wantEdits {
                        return pipeline.render(baseCGImage: cg, assetLayout: laySnapshot, recipe: recipeSnapshot, focalLengthMM: focal, existingDepthSource: depthSrc).image
                    }
                    return cg
                }.value
                var outcome: ShalielieBridge.ExportOutcome
                var fellBack = false
                if let cg = finalCG {
                    do {
                        outcome = try await shalielieBridge.exportMergedWithAnchorCG(
                            anchorURL: layout.originalImageURL,
                            mergedCGImage: cg,
                            to: dst,
                            allowExperimentalPeopleEstimation: allowEst
                        )
                    } catch {
                        fellBack = true
                        CameraDiagnostics.shared.log(
                            category: .shalielie,
                            severity: .warning,
                            message: "Merged+Styles 3 TileSwap unavailable; falling back to SDR wrap: \(error.localizedDescription)"
                        )
                        var tmpURL: URL? = nil
                        var patchURL = baseSrc
                        if let enc = MetadataPreservationManager.encodeHEIC(cgImage: cg, quality: 0.95, stripSpatialAux: true) {
                            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_MergedGraft_\(assetID.uuidString).heic")
                            try enc.write(to: tmp, options: [.atomic])
                            patchURL = tmp
                            tmpURL = tmp
                        }
                        outcome = try await shalielieBridge.exportCompatibleCopy(
                            from: patchURL,
                            to: dst,
                            allowSDR: true,
                            allowContainerConversion: true,
                            allowExperimentalPeopleEstimation: allowEst
                        )
                        if let t = tmpURL { try? FileManager.default.removeItem(at: t) }
                    }
                } else {
                    throw NSError(domain: "FinalCam.Export", code: -1, userInfo: [NSLocalizedDescriptionKey: "Could not decode merged image."])
                }
                editor.record.hasShalielieCompatCopy = true
                updateShalielieSummary(outcome)
                try assetManager.updateRecord(editor.record)
                try await assetManager.exportToPhotosLibrary(fileURL: dst)
                exportAlertTitle = "Saved HDR Merged (+ Portrait & Styles 3)"
                let note = fellBack ? "\nNote: Native HEIC grid unavailable, so an SDR Styles 3 wrap was used (no HDR gain map)." : ""
                exportAlertMessage = "Saved merged\(wantEdits ? " + Gallery edits" : "") to Apple Photos.\nMode: \(outcome.mode)\nSkin matte: \(outcome.hasSkinMatte ? "Yes" : "No") · Portrait matte: \(outcome.hasPortraitMatte ? "Yes" : "No")\(note)\n\(outcome.textureSummary)"
                showExportAlert = true
                if settings.defaults.autoDeleteAfterExport && !editor.record.hasPendingBurstMerge {
                    if assetManager.deleteAsset(editor.record.id) {
                        dismiss()
                        return
                    }
                    statusMessage = "Saved to Photos (Vault delete failed — original kept)"
                    return
                }
                statusMessage = "Saved HDR Merged (+ Portrait & Styles 3) ✓"
            } catch {
                exportAlertTitle = "Save Failed"
                exportAlertMessage = error.localizedDescription
                showExportAlert = true
                statusMessage = error.localizedDescription
            }
        }
    }

    /// Button 3: **Save HDR Merged Only (Clean Photo)** — zero Styles 3 / Portrait metadata, zero color shift.
    private func saveMergedCleanOnly() {
        if editor.record.hasPendingBurstMerge {
            statusMessage = "Merging burst first…"
            assetManager.mergePendingBurst(assetID: editor.record.id) { res in
                switch res {
                case .success(let updatedMeta):
                    editor.record.metadata = updatedMeta
                    editor.record.hasProcessedBase = true
                    editor.record.hasPendingBurstMerge = false
                    loadInitialImages()
                    saveMergedCleanOnly()
                case .failure(let err):
                    exportAlertTitle = "Merge Burst First"
                    exportAlertMessage = "Could not merge burst before export: \(err.localizedDescription)"
                    showExportAlert = true
                    statusMessage = "Merge failed: \(err.localizedDescription)"
                }
            }
            return
        }
        statusMessage = "Saving clean HDR Merged photo…"
        let baseSrc = baseURL
        let lay = layout
        let recipe = editor.draftRecipe
        let focal = editor.record.metadata.focalLengthMM ?? 24.0
        let depthSrc = editor.record.metadata.depthSource
        let assetID = editor.record.id

        Task {
            do {
                let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_Clean_\(assetID.uuidString).heic")
                // Keep full 24/48 MP resolution when unedited; RAM-budgeted high-res cap when edited!
                let exportLongEdge = recipe.hasVisualEdits ? HybridHDREngine.safeWorkingLongEdge(requestedMax: 5712) : 8064
                let wrote = await Task.detached(priority: .userInitiated) { () -> Bool in
                    guard let cg = ProcessingPipeline.loadDisplayCGImage(from: baseSrc, maxDimension: exportLongEdge) else { return false }
                    let finalCG = recipe.hasVisualEdits
                        ? pipeline.render(baseCGImage: cg, assetLayout: lay, recipe: recipe, focalLengthMM: focal, existingDepthSource: depthSrc).image
                        : cg
                    let baseAux = (try? Data(contentsOf: baseSrc)).flatMap { MetadataPreservationManager.inspectAuxiliaryData(in: $0) }
                    guard let data = MetadataPreservationManager.encodeHEIC(
                        cgImage: finalCG,
                        quality: 0.95,
                        baseProperties: baseAux?.properties,
                        auxiliaryItems: MetadataPreservationManager.removingGainMaps(baseAux?.auxiliaryItems ?? []),
                        stripSpatialAux: true
                    ) else { return false }
                    return (try? data.write(to: exportURL, options: [.atomic])) != nil
                }.value
                guard wrote else {
                    throw NSError(domain: "FinalCam.Export", code: -2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode clean Display P3 HEIC."])
                }
                try await assetManager.exportToPhotosLibrary(fileURL: exportURL)
                try? FileManager.default.removeItem(at: exportURL)
                exportAlertTitle = "Saved Clean Photo"
                exportAlertMessage = "Saved clean HDR merged\(recipe.hasVisualEdits ? " + edited" : "") Display P3 HEIC to Apple Photos with zero Portrait or Styles 3 metadata (fastest save, zero color shift)."
                showExportAlert = true
                if settings.defaults.autoDeleteAfterExport && !editor.record.hasPendingBurstMerge {
                    if assetManager.deleteAsset(editor.record.id) {
                        dismiss()
                        return
                    }
                    statusMessage = "Saved to Photos (Vault delete failed — original kept)"
                    return
                }
                statusMessage = "Saved Clean Merged Photo ✓"
            } catch {
                exportAlertTitle = "Save Failed"
                exportAlertMessage = error.localizedDescription
                showExportAlert = true
                statusMessage = error.localizedDescription
            }
        }
    }

    private func updateShalielieSummary(_ outcome: ShalielieBridge.ExportOutcome) {
        let m = editor.record.metadata
        editor.record.metadata = CaptureMetadataRecord(
            assetID: m.assetID, capturedAt: m.capturedAt, mode: m.mode, lens: m.lens,
            deviceModel: m.deviceModel, focalLengthMM: m.focalLengthMM,
            equivalentFocalLength35mm: m.equivalentFocalLength35mm,
            physicalApertureFNumber: m.physicalApertureFNumber,
            exposureTimeSeconds: m.exposureTimeSeconds, iso: m.iso,
            exposureBiasEV: m.exposureBiasEV, focusPosition: m.focusPosition,
            orientation: m.orientation, colorSpaceName: m.colorSpaceName,
            pixelDimensions: m.pixelDimensions, rawKind: m.rawKind,
            hasHDRGainMap: m.hasHDRGainMap, depthSource: m.depthSource,
            hasPortraitEffectsMatte: m.hasPortraitEffectsMatte,
            capturedSemanticMattes: m.capturedSemanticMattes,
            estimatedMasksGenerated: m.estimatedMasksGenerated,
            burstFramesCaptured: m.burstFramesCaptured,
            burstFramesMerged: m.burstFramesMerged,
            burstFramesRejected: m.burstFramesRejected,
            appliedStages: m.appliedStages,
            alignmentMeanResidual: m.alignmentMeanResidual,
            estimatedSNRBoostDB: m.estimatedSNRBoostDB,
            captureDurationMS: m.captureDurationMS,
            processingDurationMS: m.processingDurationMS,
            shalielieExportSummary: "\(outcome.mode)\(outcome.usedContainerConversion ? " [SDR wrap]" : "") · skin:\(outcome.hasSkinMatte) portrait:\(outcome.hasPortraitMatte): \(outcome.textureSummary)"
        )
    }

    private func exportToPhotos() {
        let recipe = editor.draftRecipe
        let hasEdits = recipe.hasVisualEdits
        let base = baseURL
        let lay = layout
        let focal = editor.record.metadata.focalLengthMM ?? 24.0
        let depthSrc = editor.record.metadata.depthSource
        let rawURL = editor.record.hasOriginalRAW ? layout.originalRAWURL : nil
        statusMessage = hasEdits ? "Rendering high-res copy for Photos…" : "Exporting original to Apple Photos…"

        Task {
            do {
                if hasEdits {
                    // Render high-resolution export (capped at 3072 px to avoid jetsam in SkinTextureEngine)
                    // rather than downscaling to the 2048 px gallery preview cache.
                    let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_Export_\(editor.record.id.uuidString).heic")
                    let wroteExport = await Task.detached(priority: .userInitiated) { () -> Bool in
                        let baseAux = (try? Data(contentsOf: base)).flatMap { MetadataPreservationManager.inspectAuxiliaryData(in: $0) }
                        guard let cg = ProcessingPipeline.loadDisplayCGImage(from: base, maxDimension: 3072) else { return false }
                        let res = pipeline.render(baseCGImage: cg, assetLayout: lay, recipe: recipe, focalLengthMM: focal, existingDepthSource: depthSrc)
                        guard let data = MetadataPreservationManager.encodeHEIC(
                            cgImage: res.image,
                            quality: 0.95,
                            baseProperties: baseAux?.properties,
                            auxiliaryItems: MetadataPreservationManager.removingGainMaps(baseAux?.auxiliaryItems ?? []),
                            stripSpatialAux: true
                        ) else { return false }
                        return (try? data.write(to: exportURL, options: [.atomic])) != nil
                    }.value
                    guard wroteExport else {
                        statusMessage = "Export render failed."
                        return
                    }
                    try await assetManager.exportToPhotosLibrary(fileURL: exportURL, rawURL: rawURL)
                    try? FileManager.default.removeItem(at: exportURL)
                } else {
                    try await assetManager.exportToPhotosLibrary(fileURL: base, rawURL: rawURL)
                }
                if settings.defaults.autoDeleteAfterExport && !editor.record.hasPendingBurstMerge {
                    if assetManager.deleteAsset(editor.record.id) {
                        dismiss()
                        return
                    }
                    statusMessage = "Saved to Photos (Vault delete failed — original kept)"
                    return
                }
                statusMessage = editor.record.hasPendingBurstMerge
                    ? "Exported copy to Photos (kept in Vault — burst unmerged)"
                    : "Exported copy to Apple Photos"
            } catch {
                statusMessage = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    private func exportShalielieCopy(textureOnly: Bool = false, fromMergedBase: Bool = false) {
        statusMessage = fromMergedBase
            ? "Preparing Merged + Styles 3 (Exp SDR) copy…"
            : (textureOnly ? "Preparing Texture-Only Styles 3 copy…" : "Preparing Styles 3 (Blur + Texture) copy…")
        let src = fromMergedBase ? layout.processedBaseURL : layout.originalImageURL
        let dst = layout.photosCompatExportURL
        let allowEst = allowExperimentalShalieliePeople
        let allowConv = allowExperimentalShalielieConversion || allowExperimentalShalieliePeople || textureOnly || fromMergedBase
        let assetID = editor.record.id
        Task {
            do {
                let outcome: ShalielieBridge.ExportOutcome
                let wantEditedGraft = settings.defaults.exportEditedWithMetadata && editor.draftRecipe.hasVisualEdits
                var usedEditedPixels = false
                if !textureOnly && (editor.record.hasProcessedBase || wantEditedGraft) {
                    if wantEditedGraft {
                        let baseSrc = editor.record.hasProcessedBase ? layout.processedBaseURL : layout.originalImageURL
                        let recipeSnapshot = editor.draftRecipe
                        let laySnapshot = layout
                        let focal = editor.record.metadata.focalLengthMM ?? 24.0
                        let depthSrc = editor.record.metadata.depthSource
                        let renderedCG = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                            guard let cg = ProcessingPipeline.loadDisplayCGImage(from: baseSrc, maxDimension: 4032) else { return nil }
                            return pipeline.render(baseCGImage: cg, assetLayout: laySnapshot, recipe: recipeSnapshot, focalLengthMM: focal, existingDepthSource: depthSrc).image
                        }.value
                        var graftedOutcome: ShalielieBridge.ExportOutcome? = nil
                        if let editedCG = renderedCG {
                            do {
                                graftedOutcome = try await shalielieBridge.exportMergedWithAnchorCG(
                                    anchorURL: layout.originalImageURL,
                                    mergedCGImage: editedCG,
                                    to: dst,
                                    allowExperimentalPeopleEstimation: allowEst
                                )
                                usedEditedPixels = true
                            } catch {
                                CameraDiagnostics.shared.log(
                                    category: .shalielie,
                                    severity: .warning,
                                    message: "Edited TileSwap failed; trying fallback: \(error.localizedDescription)"
                                )
                            }
                        }
                        if let g = graftedOutcome {
                            outcome = g
                        } else if editor.record.hasProcessedBase {
                            do {
                                outcome = try await shalielieBridge.exportMergedWithAnchorMetadata(
                                    anchorURL: layout.originalImageURL,
                                    mergedURL: layout.processedBaseURL,
                                    to: dst,
                                    allowExperimentalPeopleEstimation: allowEst
                                )
                            } catch {
                                CameraDiagnostics.shared.log(
                                    category: .shalielie,
                                    severity: .warning,
                                    message: "Merged TileSwap failed; falling back to SDR wrap: \(error.localizedDescription)"
                                )
                                var patchURL = baseSrc
                                var tmpEdited: URL? = nil
                                if let editedCG = renderedCG,
                                   let enc = MetadataPreservationManager.encodeHEIC(cgImage: editedCG, quality: 0.95, stripSpatialAux: true) {
                                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_Edited_\(assetID.uuidString).heic")
                                    try enc.write(to: tmp, options: [.atomic])
                                    patchURL = tmp
                                    tmpEdited = tmp
                                    usedEditedPixels = true
                                }
                                outcome = try await shalielieBridge.exportCompatibleCopy(
                                    from: patchURL,
                                    to: dst,
                                    allowSDR: true,
                                    allowContainerConversion: true,
                                    allowExperimentalPeopleEstimation: allowEst
                                )
                                if let tmp = tmpEdited { try? FileManager.default.removeItem(at: tmp) }
                            }
                        } else {
                            // Fall back to RasterImport wrapping the edited pixels if anchor isn't a native HEIC grid.
                            var patchURL = baseSrc
                            var tmpEdited: URL? = nil
                            if let editedCG = renderedCG,
                               let enc = MetadataPreservationManager.encodeHEIC(cgImage: editedCG, quality: 0.95, stripSpatialAux: true) {
                                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_Edited_\(assetID.uuidString).heic")
                                try enc.write(to: tmp, options: [.atomic])
                                patchURL = tmp
                                tmpEdited = tmp
                                usedEditedPixels = true
                            }
                            outcome = try await shalielieBridge.exportCompatibleCopy(
                                from: patchURL,
                                to: dst,
                                allowSDR: true,
                                allowContainerConversion: true,
                                allowExperimentalPeopleEstimation: allowEst
                            )
                            if let tmp = tmpEdited { try? FileManager.default.removeItem(at: tmp) }
                        }
                    } else if editor.record.hasProcessedBase {
                        do {
                            outcome = try await shalielieBridge.exportMergedWithAnchorMetadata(
                                anchorURL: layout.originalImageURL,
                                mergedURL: layout.processedBaseURL,
                                to: dst,
                                allowExperimentalPeopleEstimation: allowEst
                            )
                        } catch {
                            CameraDiagnostics.shared.log(
                                category: .shalielie,
                                severity: .warning,
                                message: "Merged TileSwap failed; falling back to exportCompatibleCopy: \(error.localizedDescription)"
                            )
                            outcome = try await shalielieBridge.exportCompatibleCopy(
                                from: src,
                                to: dst,
                                allowSDR: true,
                                allowContainerConversion: allowConv,
                                allowExperimentalPeopleEstimation: allowEst
                            )
                        }
                    } else {
                        outcome = try await shalielieBridge.exportCompatibleCopy(
                            from: src,
                            to: dst,
                            allowSDR: true,
                            allowContainerConversion: allowConv,
                            allowExperimentalPeopleEstimation: allowEst
                        )
                    }
                } else {
                    var patchURL = src
                    var tempURL: URL? = nil
                    if textureOnly, let rawData = try? Data(contentsOf: src),
                       let stripped = MetadataPreservationManager.stripDepthAuxiliary(from: rawData) {
                        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_TexOnly_\(assetID.uuidString).heic")
                        try stripped.write(to: tmp, options: [.atomic])
                        patchURL = tmp
                        tempURL = tmp
                    }
                    outcome = try await shalielieBridge.exportCompatibleCopy(
                        from: patchURL,
                        to: dst,
                        allowSDR: true,
                        allowContainerConversion: allowConv,
                        allowExperimentalPeopleEstimation: allowEst
                    )
                    if let tmp = tempURL { try? FileManager.default.removeItem(at: tmp) }
                }
                editor.record.hasShalielieCompatCopy = true
                let editedTag = usedEditedPixels ? " [Edited]" : ""
                let m = editor.record.metadata
                editor.record.metadata = CaptureMetadataRecord(
                    assetID: m.assetID,
                    capturedAt: m.capturedAt,
                    mode: m.mode,
                    lens: m.lens,
                    deviceModel: m.deviceModel,
                    focalLengthMM: m.focalLengthMM,
                    equivalentFocalLength35mm: m.equivalentFocalLength35mm,
                    physicalApertureFNumber: m.physicalApertureFNumber,
                    exposureTimeSeconds: m.exposureTimeSeconds,
                    iso: m.iso,
                    exposureBiasEV: m.exposureBiasEV,
                    focusPosition: m.focusPosition,
                    orientation: m.orientation,
                    colorSpaceName: m.colorSpaceName,
                    pixelDimensions: m.pixelDimensions,
                    rawKind: m.rawKind,
                    hasHDRGainMap: m.hasHDRGainMap,
                    depthSource: m.depthSource,
                    hasPortraitEffectsMatte: m.hasPortraitEffectsMatte,
                    capturedSemanticMattes: m.capturedSemanticMattes,
                    estimatedMasksGenerated: m.estimatedMasksGenerated,
                    burstFramesCaptured: m.burstFramesCaptured,
                    burstFramesMerged: m.burstFramesMerged,
                    burstFramesRejected: m.burstFramesRejected,
                    appliedStages: m.appliedStages,
                    alignmentMeanResidual: m.alignmentMeanResidual,
                    estimatedSNRBoostDB: m.estimatedSNRBoostDB,
                    captureDurationMS: m.captureDurationMS,
                    processingDurationMS: m.processingDurationMS,
                    shalielieExportSummary: "\(outcome.mode)\(outcome.usedContainerConversion ? " [SDR wrap]" : "") · skin:\(outcome.hasSkinMatte) portrait:\(outcome.hasPortraitMatte): \(outcome.textureSummary)"
                )
                try assetManager.updateRecord(editor.record)
                try await assetManager.exportToPhotosLibrary(fileURL: dst)
                if settings.defaults.autoDeleteAfterExport && !editor.record.hasPendingBurstMerge {
                    if assetManager.deleteAsset(editor.record.id) {
                        dismiss()
                        return
                    }
                    statusMessage = "Saved to Photos (Vault delete failed — original kept)"
                    return
                }
                statusMessage = outcome.usedContainerConversion
                    ? "Saved Styles 3 copy\(editedTag) (SDR wrapped — no HDR/depth in Photos)\n\(outcome.textureSummary)"
                    : "Saved Styles 3 copy\(editedTag)\n\(outcome.textureSummary)"
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }
}
