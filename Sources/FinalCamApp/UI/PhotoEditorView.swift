import FinalCamCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PhotoEditorView: View {
    enum EditorTab: String, CaseIterable, Identifiable {
        case tone = "Tone"
        case look = "Look"
        case skin = "Skin"
        case bokeh = "Bokeh"
        case crop = "Crop"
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
    @State private var allowExperimentalShalieliePeople = true
    @State private var allowExperimentalShalielieConversion = false
    @State private var showDeleteConfirm = false
    @State private var showEditorHelp = false
    @State private var showSplitCompare = false
    @State private var splitPosition: CGFloat = 0.5
    @State private var showCubeImporter = false
    @State private var availableLooks: [FilmLookEngine.FilmLookPreset] = FilmLookEngine.listAllPresets()
    @State private var burstThumbnails: [(index: Int, ev: Float, image: UIImage)] = []
    @State private var selectedBurstRefIndex: Int? = nil
    @State private var renderTask: Task<Void, Never>?
    @State private var loadTask: Task<Void, Never>?
    @State private var isExporting = false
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

                                if showSplitCompare && !comparingOriginal, let orig = originalImage {
                                    Image(uiImage: orig)
                                        .resizable()
                                        .allowedDynamicRange(.high)
                                        .scaledToFit()
                                        .frame(width: geo.size.width, height: geo.size.height)
                                        .mask(
                                            HStack(spacing: 0) {
                                                let unpannedSplit = ((geo.size.width * splitPosition) - panOffset.width - geo.size.width * 0.5) / max(1.0, zoomScale) + geo.size.width * 0.5
                                                Rectangle().frame(width: max(0, min(geo.size.width, unpannedSplit)))
                                                Spacer(minLength: 0)
                                            }
                                        )
                                        .allowsHitTesting(false)
                                }

                                if selectedTab == .bokeh && editor.draftRecipe.bokehEnabled && !comparingOriginal {
                                    Circle()
                                        .stroke(Color.yellow, lineWidth: 2)
                                        .frame(width: 44 / max(1.0, zoomScale), height: 44 / max(1.0, zoomScale))
                                        .position(
                                            x: fit.minX + fit.width * editor.draftRecipe.focusPoint.x,
                                            y: fit.minY + fit.height * editor.draftRecipe.focusPoint.y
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
                                            if next <= 1.01 {
                                                panOffset = .zero; lastPanOffset = .zero
                                            } else {
                                                let maxX = geo.size.width * (next - 1.0) * 0.5
                                                let maxY = geo.size.height * (next - 1.0) * 0.5
                                                panOffset = CGSize(
                                                    width: min(maxX, max(-maxX, panOffset.width)),
                                                    height: min(maxY, max(-maxY, panOffset.height))
                                                )
                                            }
                                        }
                                        .onEnded { _ in
                                            lastZoomScale = zoomScale
                                            lastPanOffset = panOffset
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
                                // Gesture is attached BEFORE `.scaleEffect`/`.offset`, so `location` is already unscaled local coords (FC-BUG-0119).
                                let nx = (location.x - fit.minX) / fit.width
                                let ny = (location.y - fit.minY) / fit.height
                                guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return }
                                editor.draftRecipe.focusPoint = NormalizedPoint(x: nx, y: ny)
                                if !editor.draftRecipe.bokehEnabled {
                                    enableBokehWithDefaults()
                                } else {
                                    renderPreview()
                                }
                            }
                            .clipped()

                            zoomCanvas

                            if showSplitCompare && !comparingOriginal && originalImage != nil {
                                ZStack {
                                    Color.clear.frame(width: 40, height: geo.size.height)
                                    Rectangle()
                                        .fill(Color.yellow)
                                        .frame(width: 2, height: geo.size.height)
                                }
                                .contentShape(Rectangle())
                                .position(x: geo.size.width * splitPosition, y: geo.size.height * 0.5)
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { v in
                                            splitPosition = min(0.95, max(0.05, v.location.x / max(1, geo.size.width)))
                                        }
                                )
                            }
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
                        case .look: lookControls
                        case .skin: skinControls
                        case .bokeh: bokehControls
                        case .crop: cropControls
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
                        refreshPreviewAndCache()
                    } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!editor.canUndo || isRendering)

                    Button {
                        try? editor.redo()
                        refreshPreviewAndCache()
                    } label: { Image(systemName: "arrow.uturn.forward") }
                    .disabled(!editor.canRedo || isRendering)

                    Spacer()

                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { showSplitCompare.toggle() }
                    } label: {
                        Image(systemName: "rectangle.split.2x1")
                            .foregroundColor(showSplitCompare ? .yellow : .white)
                    }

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
                        refreshPreviewAndCache()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.orange)
                    .disabled(isRendering)

                    Button("Save") {
                        saveEditedRecipe()
                    }
                    .font(.caption.weight(.bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(isRendering ? Color.yellow.opacity(0.5) : Color.yellow, in: Capsule())
                    .disabled(isRendering)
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
                    Button {
                        showEditorHelp = true
                    } label: { Image(systemName: "info.circle").foregroundColor(.cyan) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: { Image(systemName: "trash").foregroundColor(.red) }
                }
            }
            .confirmationDialog("Delete this capture and all sidecars?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("Delete Permanently", role: .destructive) {
                    assetManager.deleteAsset(editor.record.id)
                    dismiss()
                }
            }
            .sheet(isPresented: $showEditorHelp) {
                NavigationStack {
                    List {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("3 Save Options Explained").font(.subheadline.weight(.bold))
                            Text("1. Save Original + Portrait/Styles 3: Sends the untouched native HEIC with Apple Photos Soft Skin, Glow, Grain & Portrait blur.\n2. Save Merged + Portrait/Styles 3: Grafts your merged HDR (and optional Gallery edits) into the native Portrait & Styles 3 container via Hybrid Tile Swap.\n3. Save Merged Only (Clean XDR HDR): Exports FinalCam's merged photo WITH its ISO 21496-1 XDR HDR Gain Map directly (no Styles 3 patch — full XDR brightness on iPhone 17 Pro Max).").font(.caption).foregroundColor(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Skin & Texture Controls").font(.subheadline.weight(.bold))
                            Text("Skin Smoothing softens blemishes while Fine Detail Preserve protects pores/eyes/hair, Skin Detail Recovery adds back crisp micro-texture, and Natural Skin Tone balances blotchy redness — each works independently even at Smoothing = 0.").font(.caption).foregroundColor(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("ZEISS Bokeh Note").font(.subheadline.weight(.bold))
                            Text("All 8 optical PSF styles simulate classic lens rendering computationally using hardware depth first, or Depth Anything V2 + Vision neural depth automatically when hardware depth is unavailable. iPhone 17 Pro Max has fixed physical apertures.").font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .navigationTitle("Editor Help")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showEditorHelp = false } } }
                }
            }
            .onAppear {
                allowExperimentalShalieliePeople = settings.defaults.allowExperimentalEstimatedPeopleForShalielie
                availableLooks = FilmLookEngine.listAllPresets()
                loadInitialImages()
                loadBurstThumbnailsIfPresent()
            }
            .fileImporter(isPresented: $showCubeImporter, allowedContentTypes: [.data, .plainText, .item], allowsMultipleSelection: false) { res in
                switch res {
                case .success(let urls):
                    guard let first = urls.first else { return }
                    do {
                        let imported = try FilmLookEngine.importCubeFile(from: first)
                        availableLooks = FilmLookEngine.listAllPresets()
                        editor.draftRecipe.filmLookID = imported.id
                        statusMessage = "Imported LUT: \(imported.name) ✓"
                        renderPreview()
                    } catch {
                        statusMessage = "LUT import failed: \(error.localizedDescription)"
                    }
                case .failure(let err):
                    statusMessage = "LUT picker error: \(err.localizedDescription)"
                }
            }
            .onDisappear {
                renderTask?.cancel()
                loadTask?.cancel()
            }
            .onChange(of: assetManager.assets) { _, list in
                guard let live = list.first(where: { $0.id == editor.record.id }) else { return }
                let becameMerged = !editor.record.hasProcessedBase && live.hasProcessedBase
                if becameMerged || live.hasPendingBurstMerge != editor.record.hasPendingBurstMerge || live.metadata.burstFramesMerged != editor.record.metadata.burstFramesMerged {
                    editor.record.metadata = live.metadata
                    editor.record.hasProcessedBase = live.hasProcessedBase
                    editor.record.hasPendingBurstMerge = live.hasPendingBurstMerge
                    if becameMerged { loadInitialImages() }
                }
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

            if editor.record.hasOriginalRAW {
                Toggle(isOn: $editor.draftRecipe.useRAWSource) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Edit Source: Linear RAW DNG").font(.caption.weight(.semibold))
                        Text("Uses CIRAWFilter for true highlight & white-balance recovery from the original DNG.")
                            .font(.caption2).foregroundColor(.cyan)
                    }
                }
                .onChange(of: editor.draftRecipe.useRAWSource) { _, _ in renderPreview() }
            }

            if editor.draftRecipe.toneEnabled {
                sliderRow("Exposure", value: $editor.draftRecipe.exposureEV, range: -2.0...2.0, format: "%+.2f EV")
                sliderRow("Temp Shift", value: $editor.draftRecipe.whiteBalanceShiftK, range: -2000...2000, format: "%+.0f K")
                sliderRow("Tint Shift", value: $editor.draftRecipe.tintShift, range: -50...50, format: "%+.1f")
                sliderRow("HDR Balance", value: $editor.draftRecipe.hdrBalance, range: 0.0...1.0)
                sliderRow("Highlight Recovery", value: $editor.draftRecipe.highlightRecovery, range: 0.0...1.0)
                sliderRow("Shadow Lift", value: $editor.draftRecipe.shadowLift, range: 0.0...1.0)
                sliderRow("Contrast", value: $editor.draftRecipe.contrast, range: -1.0...1.0)
                sliderRow("Vibrance", value: $editor.draftRecipe.vibrance, range: -1.0...1.0)
            }
        }
    }

    private var lookControls: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Film Looks & 3D .cube LUTs").font(.subheadline.weight(.semibold)).foregroundColor(.white)
                Spacer()
                Button {
                    showCubeImporter = true
                } label: {
                    Label("Import .cube", systemImage: "square.and.arrow.down")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.cyan, in: Capsule())
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(availableLooks) { preset in
                        let active = editor.draftRecipe.filmLookID == preset.id
                        Button {
                            editor.draftRecipe.filmLookID = preset.id
                            renderPreview()
                        } label: {
                            VStack(spacing: 2) {
                                Text(preset.name).font(.caption2.weight(.bold))
                                Text(preset.subtitle).font(.system(size: 9))
                            }
                            .foregroundColor(active ? .black : .white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(active ? Color.yellow : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .contextMenu {
                            if preset.isUserCube {
                                Button(role: .destructive) {
                                    FilmLookEngine.deleteUserLUT(id: preset.id)
                                    availableLooks = FilmLookEngine.listAllPresets()
                                    if editor.draftRecipe.filmLookID == preset.id {
                                        editor.draftRecipe.filmLookID = "natural"
                                        renderPreview()
                                    }
                                } label: {
                                    Label("Delete LUT", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            sliderRow("Look Intensity", value: $editor.draftRecipe.filmLookIntensity, range: 0.0...1.0)
            sliderRow("Highlight Halation", value: $editor.draftRecipe.halationIntensity, range: 0.0...1.0)
        }
    }

    private var cropControls: some View {
        VStack(spacing: 10) {
            Text("Crop, Straighten & Perspective").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(["free", "1:1", "4:3", "3:4", "16:9", "9:16"], id: \.self) { ratio in
                        let active = editor.draftRecipe.cropAspectPreset == ratio
                        Button(ratio.uppercased()) {
                            editor.draftRecipe.cropAspectPreset = ratio
                            renderPreview()
                        }
                        .font(.caption.weight(.bold))
                        .foregroundColor(active ? .black : .white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(active ? Color.yellow : Color.white.opacity(0.14), in: Capsule())
                    }
                }
            }
            sliderRow("Straighten", value: $editor.draftRecipe.straightenDegrees, range: -15.0...15.0, format: "%+.1f°")
            Toggle("Auto Vertical Perspective (0.5× Ultrawide)", isOn: $editor.draftRecipe.autoPerspective)
                .font(.caption)
                .onChange(of: editor.draftRecipe.autoPerspective) { _, _ in renderPreview() }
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
                        // Preserve crop, straighten, film look, RAW source, and focus point (FC-BUG-0130).
                        let preset = EditRecipe.naturalPortrait(seed: editor.draftRecipe.filmGrainSeed, enableBokeh: editor.draftRecipe.bokehEnabled)
                        editor.draftRecipe.toneEnabled = preset.toneEnabled
                        editor.draftRecipe.hdrBalance = preset.hdrBalance
                        editor.draftRecipe.highlightRecovery = preset.highlightRecovery
                        editor.draftRecipe.shadowLift = preset.shadowLift
                        editor.draftRecipe.contrast = preset.contrast
                        editor.draftRecipe.vibrance = preset.vibrance
                        editor.draftRecipe.skinTextureEnabled = true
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
                sliderRow("Skin Smoothing", value: $editor.draftRecipe.skinSmoothing, range: 0.0...1.0)
                sliderRow("Texture (-Soft / +Crisp)", value: $editor.draftRecipe.textureAdjust, range: -1.0...1.0)
                sliderRow("Fine Detail Preserve", value: $editor.draftRecipe.fineDetailPreservation, range: 0.0...1.0)
                sliderRow("Skin Detail Recovery", value: $editor.draftRecipe.skinDetailRecovery, range: 0.0...1.0)
                sliderRow("Natural Skin Tone", value: $editor.draftRecipe.naturalSkinTone, range: 0.0...1.0)
                sliderRow("Film Grain", value: $editor.draftRecipe.filmGrainIntensity, range: 0.0...1.0)
            }
        }
    }

    private var bokehControls: some View {
        VStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { editor.draftRecipe.bokehEnabled },
                set: { on in
                    if on {
                        enableBokehWithDefaults()
                    } else {
                        editor.draftRecipe.bokehEnabled = false
                        renderPreview()
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Computational Depth-of-Field").font(.subheadline.weight(.semibold))
                    Text("Simulated effect — iPhone 17 Pro Max has fixed physical apertures.")
                        .font(.caption2).foregroundColor(.orange)
                }
            }

            if editor.draftRecipe.bokehEnabled {
                HStack(spacing: 6) {
                    // Gallery Bokeh framing zoom (1x, 1.4x, 1.8x, 2x) + combined f/ & mm readout (Section C #5).
                    Text(String(format: "f/%.1f · %.0fmm", editor.draftRecipe.simulatedApertureFStop, editor.draftRecipe.virtualFocalLengthMM))
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundColor(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.cyan, in: Capsule())
                    Spacer()
                    ForEach([1.0, 1.4, 1.8, 2.0], id: \.self) { z in
                        let active = abs(Double(zoomScale) - z) < 0.08
                        Button(z == 1.0 ? "1×" : String(format: "%.1f×", z)) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                zoomScale = CGFloat(z)
                                lastZoomScale = CGFloat(z)
                                if z <= 1.01 { panOffset = .zero; lastPanOffset = .zero }
                            }
                            if z > 1.3 && currentLoadedMaxDim < 2400 {
                                renderPreview(maxDim: 2400)
                            }
                        }
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundColor(active ? .black : .white)
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(active ? Color.yellow : Color.white.opacity(0.14), in: Capsule())
                    }
                }
                HStack(spacing: 8) {
                    Button("Save Bokeh Default") {
                        settings.saveLastBokehSettings(from: editor.draftRecipe)
                        statusMessage = "Saved current bokeh as default ✓"
                    }
                    .buttonStyle(.bordered).font(.caption2)
                    Button("Reset Natural") {
                        settings.resetBokehToNaturalDefaults()
                        editor.draftRecipe.applyBokehStyle(.creamyClassic)
                        renderPreview()
                    }
                    .buttonStyle(.bordered).tint(.orange).font(.caption2)
                    Spacer()
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(OpticalBokehProfile.allCases) { profile in
                            let selected = editor.draftRecipe.bokehProfile == profile
                            Button {
                                editor.draftRecipe.applyBokehStyle(profile)
                                renderPreview()
                            } label: {
                                VStack(spacing: 2) {
                                    Text(profile.displayName).font(.caption2.weight(.bold))
                                    Text(profile.subtitle).font(.system(size: 9))
                                }
                                .foregroundColor(selected ? .black : .white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(selected ? Color.yellow : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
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

                sliderRow("Background Blur", value: $editor.draftRecipe.bokehIntensity, range: 0.0...1.0)
                sliderRow("Foreground Blur", value: $editor.draftRecipe.foregroundBlur, range: 0.0...1.0)
                sliderRow("Blur Falloff", value: $editor.draftRecipe.blurFalloff, range: 0.2...2.0)
                sliderRow("Depth Strength", value: $editor.draftRecipe.depthStrength, range: 0.0...2.0)
                sliderRow("Edge Refinement", value: $editor.draftRecipe.subjectEdgeRefinement, range: 0.0...1.0)
                sliderRow("Virtual Lens (mm)", value: $editor.draftRecipe.virtualFocalLengthMM, range: 24...200, format: "%.0f")
                sliderRow("Focus Range", value: $editor.draftRecipe.focusRange, range: 0...1)
                sliderRow("Highlight Boost", value: $editor.draftRecipe.highlightBoost, range: 0...8)
                sliderRow("Bokeh Rim", value: $editor.draftRecipe.bokehRim, range: 0...1)
                sliderRow("Swirl", value: $editor.draftRecipe.bokehSwirl, range: 0...1)
                sliderRow("Cat-eye", value: $editor.draftRecipe.catEye, range: 0...1)
                sliderRow("Colour Fringe", value: $editor.draftRecipe.colorFringe, range: 0...1)
                sliderRow("Flare (Flare style)", value: $editor.draftRecipe.flareStrength, range: 0...1)
                Text("Active depth: \(lastDepthUsed.displayLabel)")
                    .font(.caption2)
                    .foregroundColor(lastDepthUsed.isPhysicallyCaptured ? .green : .orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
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

            if !burstThumbnails.isEmpty {
                Divider().background(Color.white.opacity(0.2))
                Text("Burst Frame Picker (Pick Sharp / Un-Blinked Frame)").font(.caption.weight(.bold)).foregroundColor(.cyan)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(burstThumbnails, id: \.index) { item in
                            let picked = (selectedBurstRefIndex == item.index)
                            Button {
                                selectedBurstRefIndex = item.index
                                updateManifestPinnedIndex(item.index)
                            } label: {
                                VStack(spacing: 2) {
                                    Image(uiImage: item.image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 56, height: 56)
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(picked ? Color.yellow : Color.clear, lineWidth: 2))
                                    Text(String(format: "F%d %+.1f", item.index + 1, item.ev))
                                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                                        .foregroundColor(picked ? .yellow : .white.opacity(0.8))
                                }
                            }
                        }
                    }
                }
                Button("Merge Using Selected Reference Frame") {
                    triggerMergeNow()
                }
                .buttonStyle(.bordered)
                .tint(.green)
                .font(.caption2.weight(.semibold))
            }

            HStack(spacing: 8) {
                Button("Copy Recipe") {
                    if let d = try? JSONEncoder().encode(editor.draftRecipe),
                       let s = String(data: d, encoding: .utf8) {
                        UIPasteboard.general.string = "FINALCAM_RECIPE:" + s
                        statusMessage = "Copied recipe ✓"
                    }
                }
                .buttonStyle(.bordered).font(.caption2)
                Button("Paste Recipe") {
                    if let s = UIPasteboard.general.string, s.hasPrefix("FINALCAM_RECIPE:"),
                       let d = String(s.dropFirst("FINALCAM_RECIPE:".count)).data(using: .utf8),
                       var r = try? JSONDecoder().decode(EditRecipe.self, from: d) {
                        if !editor.record.hasOriginalRAW { r.useRAWSource = false }
                        r.filmGrainSeed = editor.draftRecipe.filmGrainSeed
                        editor.draftRecipe = r
                        renderPreview()
                        statusMessage = "Pasted recipe ✓"
                    }
                }
                .buttonStyle(.bordered).font(.caption2)
            }

            Divider().background(Color.white.opacity(0.2))

            Toggle("Allow SDR Wrap for RAW / Cropped / Merged Photos", isOn: $allowExperimentalShalielieConversion)
                .font(.caption)
            Toggle("Find Faces for Soft Skin (MediaPipe / Vision)", isOn: $allowExperimentalShalieliePeople)
                .font(.caption)
            Toggle("Include Gallery Edits (Tone/Skin/Bokeh) in Merged + Styles 3", isOn: $settings.defaults.exportEditedWithMetadata)
                .font(.caption)
            if settings.defaults.exportEditedWithMetadata && editor.draftRecipe.bokehEnabled {
                Text("Tip: Gallery Bokeh is baked into pixels. Turn off Bokeh above if you only want Apple Photos' adjustable blur.")
                    .font(.caption2)
                    .foregroundColor(.yellow)
            }
            if m.depthSource == .none {
                Text("Note: \(m.mode.displayName) on \(m.lens.displayLabel) has no Apple hardware depth/face mattes (RAW or single-lens API limit). FinalCam uses Vision masks locally; Styles 3 export uses MediaPipe Find Faces.")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }

            VStack(spacing: 8) {
                Button {
                    exportShalielieCopy(textureOnly: false, fromMergedBase: false, forceOriginalAnchor: true)
                } label: {
                    Label("Save Original + Portrait / Styles 3", systemImage: "person.crop.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .font(.caption.weight(.semibold))

                if editor.record.hasProcessedBase {
                    Button {
                        exportShalielieCopy(textureOnly: false, fromMergedBase: true)
                    } label: {
                        Label("Save Merged + Portrait / Styles 3", systemImage: "sparkles.rectangle.stack")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.cyan)
                    .font(.caption.weight(.semibold))
                }

                Button {
                    exportToPhotos()
                } label: {
                    Label(editor.record.hasProcessedBase ? "Save Merged Only (Clean XDR HDR)" : "Save to Photos (Clean)", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .font(.caption.weight(.semibold))

                Button("Export Texture Only (No Depth/Blur)") {
                    exportShalielieCopy(textureOnly: true, fromMergedBase: editor.record.hasProcessedBase)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .font(.caption2.weight(.semibold))
            }
            .disabled(isExporting)
            if let compat = m.shalielieExportSummary {
                Text("Styles 3 export: \(compat)").font(.caption2).foregroundColor(.green)
            }
        }
    }

    private func sliderRow(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, format: String = "%.2f") -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(label).font(.caption).foregroundColor(.white.opacity(0.85))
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

    private func enableBokehWithDefaults() {
        editor.draftRecipe.bokehEnabled = true
        if settings.defaults.rememberLastBokehSettings, let last = settings.defaults.lastUsedBokehRecipe {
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
        } else {
            editor.draftRecipe.applyBokehStyle(settings.defaults.bokehProfile)
        }
        renderPreview()
    }

    private func refreshPreviewAndCache() {
        renderPreview()
        let recipe = editor.draftRecipe
        let url = baseURL
        let lay = layout
        let focal = editor.record.metadata.focalLengthMM ?? 24.0
        let depthSrc = editor.record.metadata.depthSource
        let rawURL = editor.record.hasOriginalRAW ? layout.originalRAWURL : nil
        let snapRecord = editor.record
        Task.detached(priority: .utility) {
            if let data = pipeline.renderForExport(
                baseURL: url, assetLayout: lay, recipe: recipe,
                focalLengthMM: focal, existingDepthSource: depthSrc,
                rawURL: rawURL, maxDimension: 1200
            )?.encodedHEICData {
                await MainActor.run {
                    try? assetManager.updateRecord(snapRecord, renderedPreviewData: data)
                }
            }
        }
    }

    private func loadInitialImages() {
        loadTask?.cancel()
        let origURL = layout.originalImageURL
        let base = baseURL
        loadTask = Task.detached(priority: .userInitiated) {
            let origCG = ProcessingPipeline.loadDisplayCGImage(from: origURL, maxDimension: 1400)
            let baseCG = ProcessingPipeline.loadDisplayCGImage(from: base, maxDimension: 1400)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled else { return }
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
        let rawURL = editor.record.hasOriginalRAW ? layout.originalRAWURL : nil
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
                existingDepthSource: depthSrc,
                rawURL: rawURL,
                maxDimension: maxDim
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.renderedImage = UIImage(cgImage: result.image)
                self.lastUsedEstimatedMasks = result.usedEstimatedSegmentation
                self.lastDepthUsed = result.depthSourceUsed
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
        guard !isRendering else { return }
        let recipe = editor.draftRecipe
        let tabLabel = selectedTab.rawValue
        let url = baseURL
        let lay = layout
        let focal = editor.record.metadata.focalLengthMM ?? 24.0
        let depthSrc = editor.record.metadata.depthSource
        let rawURL = editor.record.hasOriginalRAW ? layout.originalRAWURL : nil
        isRendering = true
        statusMessage = "Saving non-destructive recipe…"

        Task.detached(priority: .userInitiated) {
            let previewData = pipeline.renderForExport(
                baseURL: url,
                assetLayout: lay,
                recipe: recipe,
                focalLengthMM: focal,
                existingDepthSource: depthSrc,
                rawURL: rawURL,
                maxDimension: 2048
            )?.encodedHEICData
            let finalPreviewData = previewData
            await MainActor.run {
                do {
                    try editor.commit(label: tabLabel, renderedPreviewData: finalPreviewData)
                    if recipe.bokehEnabled { settings.saveLastBokehSettings(from: recipe) }
                    statusMessage = "Saved (Original preserved)"
                } catch {
                    statusMessage = "Save failed: \(error.localizedDescription)"
                }
                isRendering = false
            }
        }
    }

    private func exportToPhotos() {
        guard !isExporting else { return }
        isExporting = true
        let recipe = editor.draftRecipe
        let hasEdits = recipe.hasVisualEdits
        let base = baseURL
        let lay = layout
        let focal = editor.record.metadata.focalLengthMM ?? 24.0
        let depthSrc = editor.record.metadata.depthSource
        let capturedAt = editor.record.metadata.capturedAt
        let rawURL = editor.record.hasOriginalRAW ? layout.originalRAWURL : nil
        statusMessage = hasEdits ? "Rendering high-res copy for Photos…" : "Exporting original to Apple Photos…"

        Task {
            defer { isExporting = false }
            do {
                if hasEdits {
                    let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_Export_\(editor.record.id.uuidString).heic")
                    defer { try? FileManager.default.removeItem(at: exportURL) }
                    let wroteExport = await Task.detached(priority: .userInitiated) { () -> Bool in
                        guard let exp = pipeline.renderForExport(
                            baseURL: base,
                            assetLayout: lay,
                            recipe: recipe,
                            focalLengthMM: focal,
                            existingDepthSource: depthSrc,
                            rawURL: rawURL,
                            maxDimension: 3072
                        ), let data = exp.encodedHEICData else { return false }
                        return (try? data.write(to: exportURL, options: [.atomic])) != nil
                    }.value
                    guard wroteExport else {
                        statusMessage = "Export render failed."
                        return
                    }
                    try await assetManager.exportToPhotosLibrary(fileURL: exportURL, rawURL: nil, creationDate: capturedAt)
                } else {
                    try await assetManager.exportToPhotosLibrary(fileURL: base, rawURL: editor.record.hasProcessedBase ? nil : rawURL, creationDate: capturedAt)
                }
                if settings.defaults.autoDeleteAfterExport {
                    assetManager.deleteAsset(editor.record.id)
                    dismiss()
                    return
                }
                statusMessage = "Exported copy to Apple Photos"
            } catch {
                statusMessage = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    private func loadBurstThumbnailsIfPresent() {
        let mURL = layout.burstManifestURL
        let bDir = layout.burstDirectory
        Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: mURL),
                  let manifest = try? JSONDecoder().decode(BurstManifest.self, from: data),
                  manifest.frames.count >= 2 else { return }
            var loaded: [(index: Int, ev: Float, image: UIImage)] = []
            // Show ALL burst frames (including 16f Adobe Project Indigo stacks — FC-BUG-0131).
            for (idx, entry) in manifest.frames.enumerated() {
                let u = bDir.appendingPathComponent(entry.filename)
                if let cg = ProcessingPipeline.loadDisplayCGImage(from: u, maxDimension: 180) {
                    loaded.append((idx, entry.evBias, UIImage(cgImage: cg)))
                }
            }
            let finalLoaded = loaded
            let pin = manifest.pinnedReferenceIndex
            await MainActor.run {
                self.burstThumbnails = finalLoaded
                self.selectedBurstRefIndex = pin
            }
        }
    }

    private func updateManifestPinnedIndex(_ idx: Int) {
        let mURL = layout.burstManifestURL
        guard let data = try? Data(contentsOf: mURL),
              var manifest = try? JSONDecoder().decode(BurstManifest.self, from: data) else { return }
        manifest.pinnedReferenceIndex = idx
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let out = try? enc.encode(manifest) {
            try? out.write(to: mURL, options: [.atomic])
            statusMessage = "Pinned F\(idx + 1) as sharp/un-blink reference"
        }
    }

    private func exportShalielieCopy(textureOnly: Bool = false, fromMergedBase: Bool = false, forceOriginalAnchor: Bool = false) {
        guard !isExporting else { return }
        isExporting = true
        statusMessage = forceOriginalAnchor
            ? "Preparing Original + Portrait / Styles 3…"
            : (fromMergedBase
                ? "Preparing Merged + Portrait / Styles 3…"
                : (textureOnly ? "Preparing Texture-Only Styles 3 copy…" : "Preparing Styles 3 (Blur + Texture) copy…"))
        let src = (fromMergedBase && !forceOriginalAnchor) ? layout.processedBaseURL : layout.originalImageURL
        let dst = layout.photosCompatExportURL
        let allowEst = allowExperimentalShalieliePeople
        let allowConv = allowExperimentalShalielieConversion
        let assetID = editor.record.id
        let capturedAt = editor.record.metadata.capturedAt
        Task {
            defer { isExporting = false }
            do {
                let outcome: ShalielieBridge.ExportOutcome
                let wantEditedGraft = !forceOriginalAnchor && settings.defaults.exportEditedWithMetadata && editor.draftRecipe.hasVisualEdits
                var usedEditedPixels = false
                if !textureOnly && !forceOriginalAnchor && (editor.record.hasProcessedBase || wantEditedGraft) {
                    if wantEditedGraft {
                        let baseSrc = editor.record.hasProcessedBase ? layout.processedBaseURL : layout.originalImageURL
                        let recipeSnapshot = editor.draftRecipe
                        let laySnapshot = layout
                        let focal = editor.record.metadata.focalLengthMM ?? 24.0
                        let depthSrc = editor.record.metadata.depthSource
                        let renderedCG = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                            guard let cg = ProcessingPipeline.loadDisplayCGImage(from: baseSrc, maxDimension: 4032) else { return nil }
                            return pipeline.render(
                                baseCGImage: cg,
                                assetLayout: laySnapshot,
                                recipe: recipeSnapshot,
                                focalLengthMM: focal,
                                existingDepthSource: depthSrc,
                                rawURL: laySnapshot.originalRAWURL,
                                maxDimension: 4032
                            ).image
                        }.value
                        if let editedCG = renderedCG,
                           let grafted = try? await shalielieBridge.exportMergedWithAnchorCG(
                               anchorURL: layout.originalImageURL,
                               mergedCGImage: editedCG,
                               to: dst,
                               allowExperimentalPeopleEstimation: allowEst
                           ) {
                            outcome = grafted
                            usedEditedPixels = true
                        } else if let editedCG = renderedCG {
                            // Never silently drop the user's Gallery edits on aspect mismatch or non-grid anchor;
                            // wrap the edited image directly while preserving original EXIF properties.
                            // Prefer original.heic for base EXIF metadata when wrapping edited pixels (FC-BUG-0128).
                            let baseProps = ((try? Data(contentsOf: layout.originalImageURL)) ?? (try? Data(contentsOf: baseSrc)))
                                .flatMap { MetadataPreservationManager.inspectAuxiliaryData(in: $0)?.properties }
                            guard let enc = MetadataPreservationManager.encodeHEIC(cgImage: editedCG, quality: 0.95, baseProperties: baseProps, stripSpatialAux: true) else {
                                throw ShalielieBridge.BridgeError.decodeValidationFailed
                            }
                            let tmpEdited = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_Edited_\(assetID.uuidString).heic")
                            defer { try? FileManager.default.removeItem(at: tmpEdited) }
                            try enc.write(to: tmpEdited, options: [.atomic])
                            usedEditedPixels = true
                            outcome = try await shalielieBridge.exportCompatibleCopy(
                                from: tmpEdited,
                                to: dst,
                                allowSDR: true,
                                allowContainerConversion: true,
                                allowExperimentalPeopleEstimation: allowEst
                            )
                        } else if editor.record.hasProcessedBase,
                                  let graftedRaw = try? await shalielieBridge.exportMergedWithAnchorMetadata(
                                      anchorURL: layout.originalImageURL,
                                      mergedURL: layout.processedBaseURL,
                                      to: dst,
                                      allowExperimentalPeopleEstimation: allowEst
                                  ) {
                            outcome = graftedRaw
                        } else {
                            outcome = try await shalielieBridge.exportCompatibleCopy(
                                from: baseSrc,
                                to: dst,
                                allowSDR: true,
                                allowContainerConversion: true,
                                allowExperimentalPeopleEstimation: allowEst
                            )
                        }
                    } else if editor.record.hasProcessedBase,
                              let grafted = try? await shalielieBridge.exportMergedWithAnchorMetadata(
                                  anchorURL: layout.originalImageURL,
                                  mergedURL: layout.processedBaseURL,
                                  to: dst,
                                  allowExperimentalPeopleEstimation: allowEst
                              ) {
                        outcome = grafted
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
                    defer { if let tmp = tempURL { try? FileManager.default.removeItem(at: tmp) } }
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
                }
                // Merge export summary onto live asset record so concurrent background merges aren't overwritten (FC-BUG-0126).
                var liveRec = assetManager.assets.first(where: { $0.id == assetID }) ?? editor.record
                liveRec.hasShalielieCompatCopy = true
                let editedTag = usedEditedPixels ? " [Edited]" : ""
                let m = liveRec.metadata
                liveRec.metadata = CaptureMetadataRecord(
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
                    whiteBalanceTempK: m.whiteBalanceTempK,
                    whiteBalanceTint: m.whiteBalanceTint,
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
                editor.record = liveRec
                try assetManager.updateRecord(liveRec)
                try await assetManager.exportToPhotosLibrary(fileURL: dst, creationDate: capturedAt)
                if settings.defaults.autoDeleteAfterExport {
                    assetManager.deleteAsset(editor.record.id)
                    dismiss()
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
