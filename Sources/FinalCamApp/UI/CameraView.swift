import FinalCamCore
import SwiftUI

struct CameraView: View {
    @StateObject private var engine = CameraCaptureEngine()
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var assetManager: PhotoAssetManager
    @EnvironmentObject private var diagnostics: CameraDiagnostics

    @State private var showGallery = false
    @State private var showSettings = false
    @State private var showDiagnostics = false
    @State private var showFXDrawer = false
    @State private var unavailableReason: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                topStatusBar
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .padding(.bottom, 6)

                quickToggleBar
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)

                ZStack {
                    GeometryReader { geo in
                        ZStack {
                            CameraPreviewView(
                                session: engine.session,
                                device: engine.activeCaptureDevice,
                                currentZoom: engine.zoomFactor,
                                liveFXOverlay: settings.sessionLiveFX ? engine.liveFXOverlayImage : nil,
                                onFocus: { devPt, uiPt in
                                    engine.focus(at: devPt, uiPoint: uiPt)
                                },
                                onZoom: { factor in
                                    engine.setZoom(factor)
                                }
                            )

                            // Live aspect-ratio framing guide overlay (Back & Front cameras!)
                            if let ratio = settings.sessionFrontAspectRatio.portraitWidthOverHeight {
                                AspectCropOverlay(containerSize: geo.size, widthOverHeight: ratio)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(Color.white.opacity(0.12), lineWidth: 1)
                    )

                    if let pt = engine.focusIndicatorPoint {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.yellow, lineWidth: 1.5)
                            .frame(width: 68, height: 68)
                            .position(pt)
                            .transition(.scale.combined(with: .opacity))
                    }

                    // Live scene indicators + bottom overlays
                    VStack {
                        HStack(spacing: 6) {
                            if engine.isBacklitDetected && settings.sessionHDRToggle != .off {
                                badge("BACKLIT HDR", color: .orange)
                            }
                            if engine.isLowLightDetected && settings.sessionNightToggle != .off {
                                badge("NIGHT: \(motionLabel)", color: .indigo)
                            }
                            if engine.isThermalConstrained {
                                badge("THERMAL CAP", color: .red)
                            }
                            if engine.isZoomLockedToOneX {
                                badge("1× RAW LOCK", color: .yellow)
                            }
                            if settings.sessionMode == .proRAW && (settings.sessionHDRToggle == .on || settings.sessionNightToggle == .on) {
                                badge("ProRAW 1f (No Bracket)", color: .yellow)
                            }
                            Spacer()
                            if engine.activeDeviceIsVirtual {
                                badge("DEPTH VIRTUAL", color: .cyan)
                            }
                            if settings.sessionLiveFX && engine.liveFXOverlayImage != nil {
                                badge("LIVE FX (APPROX)", color: .green)
                            }
                        }
                        .padding(10)

                        Spacer()

                        if let banner = engine.lastCaptureBanner {
                            Text(banner)
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(.bottom, 8)
                        }

                        if case .processing(let text) = engine.state {
                            HStack(spacing: 8) {
                                ProgressView().tint(.white)
                                Text(text).font(.caption.weight(.semibold)).foregroundColor(.white)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.78), in: Capsule())
                            .padding(.bottom, 10)
                        }

                        if case .unauthorized = engine.state {
                            VStack(spacing: 10) {
                                Image(systemName: "camera.fill").font(.largeTitle).foregroundColor(.white.opacity(0.8))
                                Text("Camera Access Required")
                                    .font(.headline).foregroundColor(.white)
                                Text("Enable Camera permission in iOS Settings to capture RAW bursts and depth maps.")
                                    .font(.footnote).foregroundColor(.white.opacity(0.7))
                                    .multilineTextAlignment(.center)
                            }
                            .padding(24)
                            .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 16))
                            .padding()
                        }

                        if case .failed(let msg) = engine.state {
                            Text(msg)
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.red)
                                .padding(12)
                                .background(Color.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
                                .padding()
                        }

                        if showFXDrawer {
                            viewfinderFXDrawer
                                .padding(.horizontal, 10)
                                .padding(.bottom, 8)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        lensSelectorBar
                            .padding(.bottom, 10)
                    }
                }
                .padding(.horizontal, 8)

                modeStrip
                    .padding(.top, 10)

                shutterRow
                    .padding(.horizontal, 28)
                    .padding(.vertical, 14)
            }
        }
        .onAppear { engine.start() }
        .onDisappear { engine.stop() }
        .sheet(isPresented: $showGallery) {
            GalleryView()
                .environmentObject(assetManager)
                .environmentObject(settings)
                .environmentObject(diagnostics)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(onApplyToSession: {
                settings.syncSessionFromDefaults()
                engine.syncLiveFXParams()
                engine.setWhiteBalance(settings.sessionWhiteBalance)
                engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
            })
            .environmentObject(settings)
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView()
                .environmentObject(diagnostics)
                .environmentObject(settings)
        }
        .alert("Mode Unavailable", isPresented: Binding(get: { unavailableReason != nil }, set: { if !$0 { unavailableReason = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(unavailableReason ?? "")
        }
    }

    private var topStatusBar: some View {
        HStack(spacing: 8) {
            Button {
                let all = FlashPreference.allCases
                if let idx = all.firstIndex(of: settings.sessionFlash) {
                    settings.sessionFlash = all[(idx + 1) % all.count]
                }
            } label: {
                Image(systemName: flashIcon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(settings.sessionFlash == .on ? .yellow : .white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.12), in: Circle())
            }

            // Quick 12MP / 24MP / 48MP Resolution Menu right on the viewfinder!
            Menu {
                ForEach(engine.activeSupportedMPs) { preset in
                    Button {
                        settings.sessionResolution = preset
                        engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: preset)
                    } label: {
                        Label(preset.displayLabel, systemImage: settings.sessionResolution == preset ? "checkmark" : "")
                    }
                }
            } label: {
                Text(resolutionShortLabel)
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundColor(settings.sessionResolution == .mp48 ? .yellow : .white)
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }
            .disabled(isBusy)

            // Quick Aspect Ratio Menu (WORKS ON BOTH BACK AND FRONT CAMERAS!)
            Menu {
                ForEach(FrontAspectRatioChoice.allCases) { ratio in
                    Button {
                        settings.sessionFrontAspectRatio = ratio
                        engine.applyAspectRatio(ratio)
                    } label: {
                        Label(ratio.displayLabel, systemImage: settings.sessionFrontAspectRatio == ratio ? "checkmark" : "")
                    }
                }
            } label: {
                Text(settings.sessionFrontAspectRatio.displayLabel)
                    .font(.caption2.weight(.bold))
                    .foregroundColor(settings.sessionFrontAspectRatio == .ratio4x3 || settings.sessionFrontAspectRatio == .auto ? .white : .cyan)
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }

            Spacer()

            Text(engine.activeDimensionLabel)
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundColor(.white.opacity(0.7))

            Button { showDiagnostics = true } label: {
                Image(systemName: "waveform.path.ecg")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.12), in: Circle())
            }

            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
        }
    }

    /// Independent HDR+, Night, Frame Count, and Viewfinder Auto/FX Drawer toggles usable in ALL modes!
    private var quickToggleBar: some View {
        HStack(spacing: 6) {
            cyclePill(title: "HDR+", value: settings.sessionHDRToggle.displayLabel, activeColor: .orange, isOn: settings.sessionHDRToggle != .off) {
                let all = ComputationalToggle.allCases
                if let i = all.firstIndex(of: settings.sessionHDRToggle) {
                    settings.sessionHDRToggle = all[(i + 1) % all.count]
                }
            }
            cyclePill(title: "Night", value: settings.sessionNightToggle.displayLabel, activeColor: .indigo, isOn: settings.sessionNightToggle != .off) {
                let all = ComputationalToggle.allCases
                if let i = all.firstIndex(of: settings.sessionNightToggle) {
                    settings.sessionNightToggle = all[(i + 1) % all.count]
                }
            }
            cyclePill(title: "Frames", value: settings.sessionFrameCount.displayLabel, activeColor: .cyan, isOn: settings.sessionFrameCount != .auto) {
                let all = FrameCountPreference.allCases
                if let i = all.firstIndex(of: settings.sessionFrameCount) {
                    settings.sessionFrameCount = all[(i + 1) % all.count]
                }
            }
            Spacer()
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showFXDrawer.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "slider.horizontal.3")
                    Text("Auto/FX")
                }
                .font(.caption2.weight(.bold))
                .foregroundColor(showFXDrawer ? .black : .yellow)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(showFXDrawer ? Color.yellow : Color.white.opacity(0.14), in: Capsule())
            }
        }
    }

    private var viewfinderFXDrawer: some View {
        ScrollView {
            VStack(spacing: 8) {
                HStack {
                    Toggle("Live FX Preview", isOn: $settings.sessionLiveFX)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white)
                        .onChange(of: settings.sessionLiveFX) { _, _ in engine.syncLiveFXParams() }
                    Spacer()
                    Picker("EV Mode", selection: $settings.sessionExposureStrategy) {
                        ForEach(ExposureStrategyPreference.allCases) { s in Text(s.displayLabel).tag(s) }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }

                // Exposure EV live slider
                HStack(spacing: 8) {
                    Text("EV").font(.caption2.weight(.bold)).foregroundColor(.yellow).frame(width: 34, alignment: .leading)
                    Slider(value: $settings.sessionExposureEV, in: -2.0...2.0, step: 0.1)
                        .tint(.yellow)
                        .onChange(of: settings.sessionExposureEV) { _, val in
                            engine.setExposureBias(Float(val))
                        }
                    Text(String(format: "%+.1f", settings.sessionExposureEV))
                        .font(.caption2.monospacedDigit()).foregroundColor(.yellow).frame(width: 36, alignment: .trailing)
                }

                autoSliderRow("WB", binding: $settings.sessionWhiteBalance, range: 2800...7800, format: "%.0fK") {
                    engine.setWhiteBalance(settings.sessionWhiteBalance)
                }
                autoSliderRow("Skin", binding: $settings.sessionSkinSmoothing, range: 0...1) {
                    engine.syncLiveFXParams()
                }
                autoSliderRow("Tex", binding: $settings.sessionTexture, range: -1...1) {
                    engine.syncLiveFXParams()
                }
                autoSliderRow("Grain", binding: $settings.sessionGrain, range: 0...1) {
                    engine.syncLiveFXParams()
                }
                autoSliderRow("Blur", binding: $settings.sessionBokehIntensity, range: 0...1) {}

                HStack {
                    Toggle("Auto-Merge (Off = Save Battery)", isOn: $settings.sessionAutoMerge)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white)
                }

                HStack {
                    Toggle("Mirror Front Selfie", isOn: $settings.sessionMirrorFront)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white)
                }

                // Manual Per-Frame EV + Pinned Main Reference Frame Editor
                VStack(spacing: 6) {
                    Toggle("Manual Per-Frame EV + Main Frame Pin", isOn: $settings.sessionManualEVMode)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.cyan)
                    if settings.sessionManualEVMode {
                        HStack {
                            Text("Burst Frames: \(settings.sessionManualEVOffsets.count)")
                                .font(.caption2).foregroundColor(.white.opacity(0.85))
                            Spacer()
                            Button("-") {
                                guard settings.sessionManualEVOffsets.count > 2 else { return }
                                settings.sessionManualEVOffsets.removeLast()
                                if settings.sessionPinnedRefIndex >= settings.sessionManualEVOffsets.count {
                                    settings.sessionPinnedRefIndex = settings.sessionManualEVOffsets.count - 1
                                }
                            }
                            .buttonStyle(.bordered).font(.caption2)
                            Button("+") {
                                guard settings.sessionManualEVOffsets.count < 8 else { return }
                                settings.sessionManualEVOffsets.append(0.0)
                            }
                            .buttonStyle(.bordered).font(.caption2)
                        }
                        ForEach(settings.sessionManualEVOffsets.indices, id: \.self) { idx in
                            let isPinned = settings.sessionPinnedRefIndex == idx
                            HStack(spacing: 6) {
                                Button {
                                    settings.sessionPinnedRefIndex = isPinned ? -1 : idx
                                } label: {
                                    Image(systemName: isPinned ? "star.fill" : "star")
                                        .font(.caption2)
                                        .foregroundColor(isPinned ? .yellow : .gray)
                                }
                                Text("F\(idx + 1)").font(.caption2.monospacedDigit()).foregroundColor(isPinned ? .yellow : .white).frame(width: 24, alignment: .leading)
                                Slider(
                                    value: Binding(
                                        get: { Double(settings.sessionManualEVOffsets[idx]) },
                                        set: { settings.sessionManualEVOffsets[idx] = Float($0) }
                                    ),
                                    in: -3.0...3.0,
                                    step: 0.1
                                )
                                .tint(isPinned ? .yellow : .cyan)
                                Text(String(format: "%+.1f", settings.sessionManualEVOffsets[idx]))
                                    .font(.caption2.monospacedDigit()).foregroundColor(isPinned ? .yellow : .cyan).frame(width: 36, alignment: .trailing)
                            }
                        }
                        Text(settings.sessionPinnedRefIndex < 0 ? "Main frame: Auto sharpest near 0 EV" : "Main frame pinned: F\(settings.sessionPinnedRefIndex + 1)")
                            .font(.system(size: 9)).foregroundColor(.white.opacity(0.7)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
                .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))

                HStack {
                    Text("Photos Export").font(.caption2).foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Picker("Export", selection: $settings.sessionPhotosExportMode) {
                        ForEach(PhotosExportMode.allCases) { m in Text(m.displayLabel).tag(m) }
                    }
                    .pickerStyle(.menu)
                    .tint(.yellow)
                }
            }
            .padding(10)
        }
        .frame(maxHeight: 235)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 1))
    }

    private func autoSliderRow(
        _ label: String,
        binding: Binding<AutoOrManual<Double>>,
        range: ClosedRange<Double>,
        format: String = "%.2f",
        onChanged: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.caption2.weight(.bold)).foregroundColor(.white).frame(width: 34, alignment: .leading)
            Button {
                binding.wrappedValue.isAuto.toggle()
                onChanged()
            } label: {
                Text(binding.wrappedValue.isAuto ? "AUTO" : "MAN")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(binding.wrappedValue.isAuto ? Color.green : Color.yellow, in: Capsule())
            }
            if binding.wrappedValue.isAuto {
                Spacer()
                Text("Scene-auto").font(.caption2).foregroundColor(.green)
            } else {
                Slider(value: binding.manualValue, in: range)
                    .tint(.yellow)
                    .onChange(of: binding.wrappedValue.manualValue) { _, _ in onChanged() }
                Text(String(format: format, binding.wrappedValue.manualValue))
                    .font(.caption2.monospacedDigit()).foregroundColor(.yellow).frame(width: 44, alignment: .trailing)
            }
        }
    }

    private func cyclePill(title: String, value: String, activeColor: Color, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(title).font(.system(size: 10, weight: .semibold))
                Text(value).font(.system(size: 10, weight: .bold))
            }
            .foregroundColor(isOn ? .black : .white.opacity(0.8))
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(isOn ? activeColor : Color.white.opacity(0.14), in: Capsule())
        }
    }

    private var lensSelectorBar: some View {
        HStack(spacing: 8) {
            ForEach([CameraLens.ultraWide, .main, .telephoto], id: \.self) { lens in
                let isSelected = settings.sessionLens == lens
                Button {
                    settings.sessionLens = lens
                    engine.reconfigure(mode: settings.sessionMode, lens: lens, resolution: settings.sessionResolution)
                } label: {
                    Text(lens.displayLabel)
                        .font(.caption.weight(isSelected ? .bold : .medium))
                        .foregroundColor(isSelected ? .yellow : .white)
                        .frame(width: 40, height: 32)
                        .background(isSelected ? Color.black.opacity(0.82) : Color.black.opacity(0.45), in: Circle())
                        .overlay(Circle().stroke(isSelected ? Color.yellow.opacity(0.8) : Color.clear, lineWidth: 1))
                }
            }
        }
        .padding(4)
        .background(.ultraThinMaterial.opacity(0.75), in: Capsule())
        .disabled(isBusy)
    }

    private var modeStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 16) {
                ForEach(CaptureMode.allCases) { mode in
                    let check = engine.capabilityMatrix?.modeAvailability(mode: mode, lens: settings.sessionLens)
                    let available = check?.available ?? true
                    let selected = settings.sessionMode == mode
                    Button {
                        if available {
                            settings.sessionMode = mode
                            engine.reconfigure(mode: mode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                        } else {
                            unavailableReason = check?.reason ?? "\(mode.displayName) is unsupported on this camera."
                        }
                    } label: {
                        Text(mode.displayName.uppercased())
                            .font(.caption.weight(selected ? .bold : .medium))
                            .tracking(0.8)
                            .foregroundColor(selected ? .yellow : (available ? .white.opacity(0.78) : .gray.opacity(0.5)))
                            .padding(.vertical, 4)
                            .overlay(alignment: .bottom) {
                                if selected {
                                    Capsule().fill(Color.yellow).frame(width: 18, height: 2)
                                }
                            }
                    }
                }
            }
            .padding(.horizontal, 20)
        }
        .disabled(isBusy)
    }

    private var shutterRow: some View {
        HStack {
            Button { showGallery = true } label: {
                Group {
                    if let first = assetManager.assets.first,
                       let uiImg = UIImage(contentsOfFile: assetManager.layout(for: first.id).thumbnailURL.path) {
                        Image(uiImage: uiImg)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "photo.on.rectangle")
                            .font(.title3)
                            .foregroundColor(.white.opacity(0.85))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.white.opacity(0.12))
                    }
                }
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.35), lineWidth: 1))
            }

            Spacer()

            Button {
                engine.capturePhoto()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 3.5)
                        .frame(width: 78, height: 78)
                    Circle()
                        .fill(isBusy ? Color.orange : Color.white)
                        .frame(width: 66, height: 66)
                        .scaleEffect(isBusy ? 0.86 : 1.0)
                        .animation(.easeInOut(duration: 0.15), value: isBusy)
                }
            }
            .disabled(isBusy)

            Spacer()

            Button {
                let next: CameraLens = settings.sessionLens.isFront ? .main : .front
                settings.sessionLens = next
                engine.reconfigure(mode: settings.sessionMode, lens: next, resolution: settings.sessionResolution)
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                    .font(.title3)
                    .foregroundColor(.white)
                    .frame(width: 54, height: 54)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
        }
    }

    private var resolutionShortLabel: String {
        switch settings.sessionResolution {
        case .auto: return "AUTO MP"
        case .mp12: return "12MP"
        case .mp24: return "24MP"
        case .mp48: return "48MP"
        }
    }

    private var isBusy: Bool {
        if case .capturing = engine.state { return true }
        if case .processing = engine.state { return true }
        return false
    }

    private var flashIcon: String {
        switch settings.sessionFlash {
        case .off: return "bolt.slash.fill"
        case .auto: return "bolt.badge.a.fill"
        case .on: return "bolt.fill"
        }
    }

    private var motionLabel: String {
        switch engine.currentMotionClass {
        case .staticTripod: return "TRIPOD"
        case .handheldSteady: return "STEADY"
        case .movingSubject: return "MOVING"
        case .fastAction: return "FAST"
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.black)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color, in: Capsule())
    }
}

/// Visualizes the exact capture aspect-ratio crop relative to the active **3:4 portrait sensor frame**
/// (matching `AVCaptureVideoPreviewLayer.videoGravity = .resizeAspect` pixel-for-pixel).
private struct AspectCropOverlay: View {
    let containerSize: CGSize
    let widthOverHeight: Double

    var body: some View {
        let cw = containerSize.width
        let ch = containerSize.height
        if cw > 0 && ch > 0 {
            let sensorRatio = 3.0 / 4.0
            let containerRatio = Double(cw / ch)
            let sensorW: CGFloat = containerRatio > sensorRatio ? ch * CGFloat(sensorRatio) : cw
            let sensorH: CGFloat = containerRatio > sensorRatio ? ch : cw / CGFloat(sensorRatio)
            let sensorX = (cw - sensorW) * 0.5
            let sensorY = (ch - sensorH) * 0.5

            let cropW: CGFloat = sensorRatio > widthOverHeight ? sensorH * CGFloat(widthOverHeight) : sensorW
            let cropH: CGFloat = sensorRatio > widthOverHeight ? sensorH : sensorW / CGFloat(widthOverHeight)
            ZStack {
                Path { path in
                    path.addRect(CGRect(x: sensorX, y: sensorY, width: sensorW, height: sensorH))
                    let inner = CGRect(x: (cw - cropW) * 0.5, y: (ch - cropH) * 0.5, width: cropW, height: cropH)
                    path.addRect(inner)
                }
                .fill(Color.black.opacity(0.58), style: FillStyle(eoFill: true))
                Rectangle()
                    .stroke(Color.white.opacity(0.65), lineWidth: 1)
                    .frame(width: cropW, height: cropH)
            }
        }
    }
}
