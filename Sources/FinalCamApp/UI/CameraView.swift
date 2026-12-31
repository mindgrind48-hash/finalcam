import FinalCamCore
import SwiftUI

/// Remade specifically for **iPhone 17 Pro Max** (`440 × 956 pt`, `@3x`, `62 pt` Dynamic Island top safe area,
/// `34 pt` bottom home indicator -> `440 × 860 pt` usable area).
/// ALL Pro, FX, and Manual-EV controls sit in an **upper collapsible deck ABOVE the live preview**,
/// so the center viewfinder stays **100% unobstructed** while adjusting Shutter Speed, ISO, Focus, WB, or FX!
struct CameraView: View {
    enum UpperDeckTab: String, CaseIterable, Identifiable {
        case hdr = "HDR"
        case pro = "PRO"
        case fx = "FX"
        case ev = "EV"
        var id: String { rawValue }
    }

    @StateObject private var engine = CameraCaptureEngine()
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var assetManager: PhotoAssetManager
    @EnvironmentObject private var diagnostics: CameraDiagnostics
    @Environment(\.scenePhase) private var scenePhase

    @State private var showGallery = false
    @State private var showSettings = false
    @State private var showDiagnostics = false
    @State private var showCameraHelp = false
    @State private var showHDRLabGuide = false
    @State private var activeDeckTab: UpperDeckTab? = nil
    @State private var unavailableReason: String?
    @State private var cachedGalleryThumb: UIImage?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 4) {
                // === UPPER CONTROL ZONE (strictly beneath 62 pt Dynamic Island safe area) ===
                topStatusBar
                    .padding(.horizontal, 12)
                    .padding(.top, 2)

                quickToggleBar
                    .padding(.horizontal, 12)

                if let tab = activeDeckTab {
                    upperControlDeck(for: tab)
                        .padding(.horizontal, 10)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                // === UNOBSTRUCTED LIVE VIEWFINDER (zero overlays blocking the subject!) ===
                ZStack {
                    GeometryReader { geo in
                        ZStack {
                            CameraPreviewView(
                                session: engine.session,
                                device: engine.activeCaptureDevice,
                                isReconfiguring: engine.state == .configuring,
                                currentZoom: engine.zoomFactor,
                                isFrontMirrored: settings.sessionMirrorFront,
                                liveFXOverlay: settings.sessionLiveFX ? engine.liveFXOverlayImage : nil,
                                onFocus: { devPt, uiPt in
                                    engine.focus(at: devPt, uiPoint: uiPt)
                                },
                                onLockAEAF: { devPt, uiPt in
                                    engine.lockAEAF(at: devPt, uiPoint: uiPt)
                                },
                                onZoom: { factor in
                                    engine.setZoom(factor)
                                },
                                onHardwareShutter: {
                                    engine.capturePhoto()
                                },
                                isHardwareShutterEnabled: !showGallery && !showSettings && !showDiagnostics && !showCameraHelp && !showHDRLabGuide && scenePhase == .active,
                                onPreviewRotationAngle: { angle in
                                    engine.updatePreviewRotationAngle(angle)
                                }
                            )

                            if settings.sessionGrid != .off {
                                CompositionGridOverlay(
                                    mode: settings.sessionGrid,
                                    sensorRatio: engine.activeSensorAspectRatio,
                                    cropWidthOverHeight: settings.sessionFrontAspectRatio.portraitWidthOverHeight
                                )
                            }

                            if settings.sessionShowZebras, let zebra = engine.liveZebraImage {
                                Image(uiImage: zebra)
                                    .resizable()
                                    .scaledToFit()
                                    .mask {
                                        if let ratio = settings.sessionFrontAspectRatio.portraitWidthOverHeight, !engine.dynamicAspectRatiosAvailable {
                                            AspectCropInnerMask(containerSize: geo.size, widthOverHeight: ratio, sensorRatio: engine.activeSensorAspectRatio)
                                        } else {
                                            Rectangle()
                                        }
                                    }
                                    .allowsHitTesting(false)
                            }

                            if settings.sessionShowFocusPeaking && engine.isManualFocusActive, let peak = engine.livePeakingImage {
                                Image(uiImage: peak)
                                    .resizable()
                                    .scaledToFit()
                                    .allowsHitTesting(false)
                            }

                            if let ratio = settings.sessionFrontAspectRatio.portraitWidthOverHeight, !engine.dynamicAspectRatiosAvailable {
                                AspectCropOverlay(
                                    containerSize: geo.size,
                                    widthOverHeight: ratio,
                                    sensorRatio: engine.activeSensorAspectRatio
                                )
                                .allowsHitTesting(false)
                            }

                            if settings.sessionShowLevel {
                                HorizonLevelOverlay(rollDegrees: engine.liveRollDegrees)
                            }

                            if settings.sessionShowHistogram && !engine.liveHistogram.isEmpty {
                                VStack {
                                    HStack {
                                        ViewfinderHistogramView(bins: engine.liveHistogram)
                                        Spacer()
                                    }
                                    Spacer()
                                }
                                .padding(10)
                                .allowsHitTesting(false)
                            }

                            if engine.isAEAFLocked {
                                VStack {
                                    Text("AE/AF LOCK")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 3)
                                        .background(Color.yellow, in: Capsule())
                                    Spacer()
                                }
                                .padding(.top, 10)
                                .allowsHitTesting(false)
                            }

                            if engine.selfTimerCountdown > 0 {
                                Text("\(engine.selfTimerCountdown)")
                                    .font(.system(size: 86, weight: .heavy).monospacedDigit())
                                    .foregroundColor(.white)
                                    .shadow(color: .black.opacity(0.85), radius: 12)
                                    .onTapGesture { engine.cancelSelfTimer() }
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color.white.opacity(0.12), lineWidth: 1)
                    )

                    if let pt = engine.focusIndicatorPoint {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.yellow, lineWidth: 1.5)
                            .frame(width: 64, height: 64)
                            .position(pt)
                            .allowsHitTesting(false)
                            .transition(.scale.combined(with: .opacity))
                    }

                    if case .unauthorized = engine.state {
                        VStack(spacing: 10) {
                            Image(systemName: "camera.fill").font(.largeTitle).foregroundColor(.white.opacity(0.8))
                            Text("Camera Access Required").font(.headline).foregroundColor(.white)
                            Text("Enable Camera permission in iOS Settings to capture RAW bursts and depth maps.")
                                .font(.footnote).foregroundColor(.white.opacity(0.7)).multilineTextAlignment(.center)
                        }
                        .padding(22)
                        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 16))
                        .padding()
                    }

                    if case .failed(let msg) = engine.state {
                        Text(msg)
                            .font(.footnote.weight(.medium))
                            .foregroundColor(.red)
                            .padding(12)
                            .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
                            .padding()
                    }
                }
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // === COMPACT STATUS STRIP (below viewfinder — never covers faces!) ===
                statusStripBelowViewfinder
                    .padding(.horizontal, 12)
                    .frame(height: 22)

                // === BOTTOM DOCK (fits cleanly above 34 pt home indicator) ===
                lensSelectorBar
                    .padding(.top, 2)

                modeStrip
                    .padding(.top, 4)

                shutterRow
                    .padding(.horizontal, 28)
                    .padding(.top, 6)
                    .padding(.bottom, 8)
            }
        }
        .onAppear { engine.start() }
        .onDisappear { engine.stop() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                if !anyModalPresented { engine.resumeSession() }
            case .inactive:
                engine.cancelSelfTimer()
            case .background:
                engine.pauseSession()
            @unknown default:
                break
            }
        }
        .onChange(of: anyModalPresented) { _, presented in
            if presented {
                engine.pauseSession()
            } else if scenePhase == .active {
                engine.resumeSession()
            }
        }
        .task(id: "\(assetManager.assets.first?.id.uuidString ?? "none")_\(Int(assetManager.assets.first?.metadata.processingDurationMS ?? 0))") {
            guard let first = assetManager.assets.first else { cachedGalleryThumb = nil; return }
            let path = assetManager.layout(for: first.id).thumbnailURL.path
            let loaded = await Task.detached(priority: .utility) { () -> UIImage? in
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
                return UIImage(data: data)
            }.value
            if !Task.isCancelled { cachedGalleryThumb = loaded }
        }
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
                engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
            })
            .environmentObject(settings)
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView()
                .environmentObject(diagnostics)
                .environmentObject(settings)
        }
        .sheet(isPresented: $showHDRLabGuide) {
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
                    Text("Ratings compare dynamic range stops, shadow cleanliness, highlight roll-off, speed & thermals on iPhone 17 Pro Max. All open-source algorithms are clean-room Swift/Metal implementations of published math (zero GPL code copied).")
                        .font(.caption2).foregroundColor(.secondary)
                }
                .navigationTitle("HDR Engine Lab Guide")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showHDRLabGuide = false } } }
            }
        }
        .sheet(isPresented: $showCameraHelp) {
            NavigationStack {
                List {
                    Section("HDR Controls") {
                        helpRow("Big HDR Button", "Tap HDR above the preview to open every HDR, AI Auto-Route, Engine Lab, HDR Enhanced, HDR+, Night Sight, Burst Frames, and Detail toggle in full-size readable controls.")
                        helpRow("HDR-E (12 MP)", "Turns FinalCam's TrueRadiance HDR Enhanced engine on/off. Merges real multi-exposure frames in linear floating-point space, uses Guided Filter + AgX filmic tone mapping, and embeds an ISO 21496-1 XDR HDR Gain Map.")
                        helpRow("HDR+ / Night", "Standard multi-frame burst capture. Auto-merges in background or later in Gallery when Auto-Merge is off.")
                        helpRow("AI", "Prioritizes detected faces/subjects so your face stays brightly lit while strong highlights drop exposure.")
                    }
                    Section("HDR Engine Lab (Ratings /100)") {
                        helpRow("Wronski MFSR 1.5× · 96/100", "12f -1.7 EV Bayer splatted onto 27 MP RGB with anisotropic kernels (no demosaic!). Beats 18 Pro HEIC micro-detail on steady shots.")
                        helpRow("AuraHDR · 95/100", "5f -3..+2 EV Bayer bracket ([3,2] chunks). Most physical stops for extreme sun, windows & LEDs (steady hold).")
                        helpRow("Adobe Indigo · 94/100", "16f -1.7 EV Bayer stack streamed to disk (<140 MB RAM). Cleanest shadows & natural DSLR detail.")
                        helpRow("ProRAW + -2.5 EV Rescue · 92/100", "Best everyday balance: 2 sequential linear ProRAW DNGs with clipped-only max() rescue (fast & cool).")
                        helpRow("Apple Smart HDR · 86/100", "Fastest & coolest for moving kids/pets, 24/48 MP & native Depth/Styles 3. Tap HDR -> Guide for all 12 engines.")
                    }
                    Section("Camera Control & Viewfinder Aids") {
                        helpRow("Hardware Shutter & Camera Control", "Volume Up/Down, Action button, Camera Control click, and H2 AirPods stem clicks trigger the shutter (iOS 17.2+). On iPhone 16/17 Pro (iOS 18+), slide Camera Control for Zoom, Exposure Bias & Manual Focus. (Lock Screen LockedCameraCapture requires an Apple Developer provisioning profile, unavailable in unsigned sideloaded IPAs.)")
                        helpRow("8× Portrait", "200mm telephoto Portrait framing. Uses Apple depth when supported at that zoom, or Depth Anything V2 neural depth automatically in the editor.")
                        helpRow("AE/AF Lock & Aids", "Long-press viewfinder to lock AE/AF (tap to unlock). Enable live Histogram, Clipping Zebras, Focus Peaking, Grids, Level, Self-Timer, Handheld Long Exposure, and opt-in GPS inside FX or Settings.")
                    }
                }
                .navigationTitle("Camera Help")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showCameraHelp = false } } }
            }
        }
        .alert("Mode Unavailable", isPresented: Binding(get: { unavailableReason != nil }, set: { if !$0 { unavailableReason = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(unavailableReason ?? "")
        }
    }

    // MARK: - Top Header Strip (Always Above Viewfinder)

    private var topStatusBar: some View {
        HStack(spacing: 7) {
            Button {
                let all = FlashPreference.allCases
                if let idx = all.firstIndex(of: settings.sessionFlash) {
                    settings.sessionFlash = all[(idx + 1) % all.count]
                }
            } label: {
                    Image(systemName: flashIcon)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(settings.sessionFlash == .on ? .yellow : .white)
                        .rotationEffect(.degrees(engine.liveIconRotationDegrees))
                        .animation(.easeInOut(duration: 0.2), value: engine.liveIconRotationDegrees)
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.12), in: Circle())
            }
            .disabled(!(engine.activeCaptureDevice?.hasFlash ?? true))
            .opacity((engine.activeCaptureDevice?.hasFlash ?? true) ? 1.0 : 0.35)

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
                    .foregroundColor(resolutionShortLabel == "48MP" ? .yellow : .white)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }
            .disabled(isBusy)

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
                    .foregroundColor(settings.sessionFrontAspectRatio == .auto || settings.sessionFrontAspectRatio == .ratio4x3 || settings.sessionFrontAspectRatio == .ratio3x4 ? .white : .cyan)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }

            Spacer()

            // Live Shutter & ISO telemetry pill (tap to open upper PRO controls!)
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    activeDeckTab = (activeDeckTab == .pro) ? nil : .pro
                }
            } label: {
                HStack(spacing: 4) {
                    Text(formatShutter(engine.isManualExposureActive ? engine.manualShutterSeconds : engine.liveExposureSeconds))
                    Text("·")
                    Text("ISO \(Int((engine.isManualExposureActive ? engine.manualISOValue : engine.liveISO).rounded()))")
                }
                .font(.system(size: 10, weight: .bold).monospacedDigit())
                .foregroundColor(engine.isManualExposureActive ? .yellow : .white.opacity(0.92))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(engine.isManualExposureActive ? Color.yellow.opacity(0.22) : Color.white.opacity(0.12), in: Capsule())
                .overlay(Capsule().stroke(engine.isManualExposureActive ? Color.yellow.opacity(0.8) : Color.clear, lineWidth: 1))
            }

            Button { showCameraHelp = true } label: {
                Image(systemName: "info.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.cyan)
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.12), in: Circle())
            }

            Button { showDiagnostics = true } label: {
                Image(systemName: "waveform.path.ecg")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.12), in: Circle())
            }

            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
        }
    }

    private var quickToggleBar: some View {
        HStack(spacing: 8) {
            let hdrOpen = (activeDeckTab == .hdr)
            let hdrIsActive = isAnyHDROverrideActive
            let hdrAccent = activeHDRAccentColor
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    activeDeckTab = hdrOpen ? nil : .hdr
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: activeHDRIconName)
                        .font(.system(size: 13, weight: .bold))
                    Text("HDR")
                        .font(.system(size: 13, weight: .heavy))
                    Text("·")
                        .font(.system(size: 13, weight: .bold))
                        .opacity(0.6)
                    Text(activeHDRSummaryLabel)
                        .font(.system(size: 12, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    Image(systemName: hdrOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .bold))
                }
                .foregroundColor((hdrOpen || hdrIsActive) ? .black : .white)
                .padding(.horizontal, 13)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(
                    hdrOpen ? hdrAccent : (hdrIsActive ? hdrAccent.opacity(0.92) : Color.white.opacity(0.15)),
                    in: Capsule()
                )
                .overlay(
                    Capsule().stroke(
                        hdrIsActive ? hdrAccent : Color.white.opacity(0.24),
                        lineWidth: hdrOpen ? 2 : 1
                    )
                )
            }

            ForEach([UpperDeckTab.pro, .fx, .ev]) { tab in
                let isOpen = (activeDeckTab == tab)
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        activeDeckTab = isOpen ? nil : tab
                    }
                } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(isOpen ? .black : .yellow)
                        .padding(.horizontal, 13)
                        .frame(height: 36)
                        .background(isOpen ? Color.yellow : Color.white.opacity(0.14), in: Capsule())
                        .overlay(
                            Capsule().stroke(isOpen ? Color.yellow : Color.white.opacity(0.14), lineWidth: 1)
                        )
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    // MARK: - Upper Collapsible Control Deck (Sits ABOVE the Live Preview!)

    private func upperControlDeck(for tab: UpperDeckTab) -> some View {
        ScrollView {
            VStack(spacing: 8) {
                switch tab {
                case .hdr: hdrControlsDeck
                case .pro: proControlsDeck
                case .fx: fxControlsDeck
                case .ev: evControlsDeck
                }
            }
            .padding(10)
        }
        .frame(maxHeight: tab == .hdr ? 310 : (tab == .ev ? 245 : 195))
        .background(Color(white: 0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 1))
    }

    private var hdrControlsDeck: some View {
        VStack(spacing: 10) {
            // Header row with active summary + Guide + Done
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("HDR & Night Controls")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.white)
                    Text("Active: \(activeHDRSummaryLabel)")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(isAnyHDROverrideActive ? activeHDRAccentColor : .white.opacity(0.65))
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    showHDRLabGuide = true
                } label: {
                    Label("Guide", systemImage: "info.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.cyan)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { activeDeckTab = nil }
                } label: {
                    Text("Done")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .background(Color.yellow, in: Capsule())
                }
            }

            // Card 1: AI Auto-Route & Smart Metering
            hdrDeckCard(title: "AI HDR (Auto-Route & Subject Metering)") {
                Toggle("AI Auto-Route HDR", isOn: Binding(
                    get: { settings.sessionHDRLabAIRouter },
                    set: { enabled in
                        settings.sessionHDRLabAIRouter = enabled
                        var next = settings.defaults
                        next.hdrLabAIRouterEnabled = enabled
                        if enabled {
                            settings.sessionHDRLabEnabled = false
                            settings.sessionHDREnhancedEnabled = false
                            next.hdrLabEnabled = false
                            next.hdrEnhancedEnabled = false
                        }
                        settings.defaults = next
                        engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                    }
                ))
                .font(.footnote.weight(.semibold))
                .foregroundColor(.white)
                .tint(.mint)
                .disabled(isBusy)

                if settings.sessionHDRLabAIRouter {
                    Text(engine.aiRoutedReasonText.isEmpty
                         ? "Analyzing scene motion, faces, light & heat to pick the best engine automatically."
                         : engine.aiRoutedReasonText)
                        .font(.caption2)
                        .foregroundColor(.mint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Toggle("AI Face & Sky Masks (≤256 px)", isOn: Binding(
                    get: { settings.sessionHDRLabAIFinishing },
                    set: { enabled in
                        settings.sessionHDRLabAIFinishing = enabled
                        settings.defaults.hdrLabAIFinishingEnabled = enabled
                    }
                ))
                .font(.footnote)
                .foregroundColor(.white.opacity(0.92))
                .tint(.mint)

                Toggle("AI Subject-Priority Metering", isOn: Binding(
                    get: { settings.sessionAIHDR },
                    set: { enabled in
                        settings.sessionAIHDR = enabled
                        settings.defaults.aiHDREnabled = enabled
                    }
                ))
                .font(.footnote)
                .foregroundColor(.white.opacity(0.92))
                .tint(.mint)
            }

            // Card 2: Manual HDR Engine Lab (All 12 Engines)
            hdrDeckCard(title: "HDR Engine Lab (12 Engines · Manual)") {
                Toggle("Enable Manual Engine Lab", isOn: Binding(
                    get: { settings.sessionHDRLabEnabled },
                    set: { enabled in
                        settings.sessionHDRLabEnabled = enabled
                        var next = settings.defaults
                        next.hdrLabEnabled = enabled
                        if enabled {
                            settings.sessionHDRLabAIRouter = false
                            settings.sessionHDREnhancedEnabled = false
                            next.hdrLabAIRouterEnabled = false
                            next.hdrEnhancedEnabled = false
                        }
                        settings.defaults = next
                        engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                    }
                ))
                .font(.footnote.weight(.semibold))
                .foregroundColor(.white)
                .tint(.green)
                .disabled(isBusy)

                if settings.sessionHDRLabEnabled && !settings.sessionHDRLabAIRouter {
                    HStack {
                        Text("Engine")
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.85))
                        Spacer()
                        Picker("Engine", selection: Binding(
                            get: { settings.sessionHDRLabEngine },
                            set: { picked in
                                settings.sessionHDRLabEngine = picked
                                settings.defaults.hdrLabEngine = picked
                                engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                            }
                        )) {
                            ForEach(HDREngineProfile.rankedAll) { eng in
                                Text("\(eng.scoreOutOf100)/100 · \(eng.displayName)").tag(eng)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .tint(.green)
                        .disabled(isBusy)
                    }

                    HStack(spacing: 6) {
                        Text("\(settings.sessionHDRLabEngine.scoreOutOf100)/100")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundColor(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green, in: Capsule())
                        Text(settings.sessionHDRLabEngine.bestUseCase)
                            .font(.caption2)
                            .foregroundColor(.white.opacity(0.82))
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if settings.sessionHDRLabEngine == .appleProRAWPure {
                        HStack(spacing: 6) {
                            Text("Local Tone")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.white.opacity(0.85))
                            Slider(value: Binding(
                                get: { settings.sessionProRAWLocalToneMap },
                                set: { val in
                                    settings.sessionProRAWLocalToneMap = val
                                    settings.defaults.proRAWLocalToneMap = val
                                }
                            ), in: 0.0...1.0)
                            .tint(.yellow)
                            Text(String(format: "%.2f", settings.sessionProRAWLocalToneMap))
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.yellow)
                                .frame(width: 34, alignment: .trailing)
                        }
                    }
                } else if settings.sessionHDRLabAIRouter {
                    Text("AI Auto-Route is overriding manual engine selection. Turn AI Auto-Route off above to lock one engine.")
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack {
                    Text("Tone Mapper")
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Picker("Tone Mapper", selection: Binding(
                        get: { settings.sessionHDRToneMapper },
                        set: { choice in
                            settings.sessionHDRToneMapper = choice
                            settings.defaults.hdrToneMapper = choice
                        }
                    )) {
                        ForEach(HDRToneMapperChoice.allCases) { tm in
                            Text(tm.displayName).tag(tm)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .tint(.yellow)
                }
            }

            // Card 3: HDR Enhanced (TrueRadiance 12 MP)
            hdrDeckCard(title: "HDR Enhanced (12 MP · TrueRadiance)") {
                Toggle("Enable HDR Enhanced", isOn: Binding(
                    get: { settings.sessionHDREnhancedEnabled },
                    set: { enabled in
                        settings.sessionHDREnhancedEnabled = enabled
                        var next = settings.defaults
                        next.hdrEnhancedEnabled = enabled
                        if enabled {
                            settings.sessionHDRLabAIRouter = false
                            settings.sessionHDRLabEnabled = false
                            next.hdrLabAIRouterEnabled = false
                            next.hdrLabEnabled = false
                        }
                        settings.defaults = next
                        engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                    }
                ))
                .font(.footnote.weight(.semibold))
                .foregroundColor(.white)
                .tint(.cyan)
                .disabled(isBusy)

                if settings.sessionHDREnhancedEnabled {
                    HStack {
                        Text("Method")
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.85))
                        Spacer()
                        Picker("Method", selection: Binding(
                            get: { settings.sessionHDREnhancedMethod },
                            set: { method in
                                settings.sessionHDREnhancedMethod = method
                                settings.defaults.hdrEnhancedMethod = method
                                engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                            }
                        )) {
                            ForEach(HDRMethod.rankedAll) { method in
                                Text(method.displayName).tag(method)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .tint(.cyan)
                        .disabled(isBusy)
                    }

                    HStack {
                        Text("Tone Curve")
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.85))
                        Spacer()
                        Picker("Tone Curve", selection: Binding(
                            get: { settings.sessionHDRToneMapper },
                            set: { choice in
                                settings.sessionHDRToneMapper = choice
                                settings.defaults.hdrToneMapper = choice
                            }
                        )) {
                            ForEach(HDRToneMapperChoice.allCases) { tm in
                                Text(tm.displayName).tag(tm)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .tint(.yellow)
                    }
                }
            }

            // Card 4: Classic HDR+, Night Sight & Burst Frames
            hdrDeckCard(title: "Classic HDR+, Night Sight & Frames") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("HDR+").font(.caption.weight(.semibold)).foregroundColor(.orange)
                    Picker("HDR+", selection: Binding(
                        get: { settings.sessionHDRToggle },
                        set: { next in
                            let wasForce = HardwareCapabilityMatrix.shouldForcePhysicalTopology(
                                effectiveMode: settings.sessionMode, lens: settings.sessionLens,
                                hdrLabEnabled: settings.sessionHDRLabEnabled, hdrLabAIRouterEnabled: settings.sessionHDRLabAIRouter,
                                hdrLabEngine: settings.sessionHDRLabEngine, hdrEnhancedEnabled: settings.sessionHDREnhancedEnabled,
                                hdrEnhancedMethod: settings.sessionHDREnhancedMethod, hdrToggle: settings.sessionHDRToggle,
                                nightToggle: settings.sessionNightToggle, nightInPortraitEnabled: settings.sessionNightInPortrait,
                                isLowLight: engine.isLowLightDetected
                            )
                            settings.sessionHDRToggle = next
                            settings.defaults.hdrToggle = next
                            let nowForce = HardwareCapabilityMatrix.shouldForcePhysicalTopology(
                                effectiveMode: settings.sessionMode, lens: settings.sessionLens,
                                hdrLabEnabled: settings.sessionHDRLabEnabled, hdrLabAIRouterEnabled: settings.sessionHDRLabAIRouter,
                                hdrLabEngine: settings.sessionHDRLabEngine, hdrEnhancedEnabled: settings.sessionHDREnhancedEnabled,
                                hdrEnhancedMethod: settings.sessionHDREnhancedMethod, hdrToggle: next,
                                nightToggle: settings.sessionNightToggle, nightInPortraitEnabled: settings.sessionNightInPortrait,
                                isLowLight: engine.isLowLightDetected
                            )
                            if wasForce != nowForce {
                                engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                            }
                            engine.syncLiveFXParams()
                        }
                    )) {
                        ForEach(ComputationalToggle.allCases) { t in Text(t.displayLabel).tag(t) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(isBusy)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Night Sight").font(.caption.weight(.semibold)).foregroundColor(.indigo)
                    Picker("Night Sight", selection: Binding(
                        get: { settings.sessionNightToggle },
                        set: { next in
                            let wasForce = HardwareCapabilityMatrix.shouldForcePhysicalTopology(
                                effectiveMode: settings.sessionMode, lens: settings.sessionLens,
                                hdrLabEnabled: settings.sessionHDRLabEnabled, hdrLabAIRouterEnabled: settings.sessionHDRLabAIRouter,
                                hdrLabEngine: settings.sessionHDRLabEngine, hdrEnhancedEnabled: settings.sessionHDREnhancedEnabled,
                                hdrEnhancedMethod: settings.sessionHDREnhancedMethod, hdrToggle: settings.sessionHDRToggle,
                                nightToggle: settings.sessionNightToggle, nightInPortraitEnabled: settings.sessionNightInPortrait,
                                isLowLight: engine.isLowLightDetected
                            )
                            settings.sessionNightToggle = next
                            settings.defaults.nightToggle = next
                            let nowForce = HardwareCapabilityMatrix.shouldForcePhysicalTopology(
                                effectiveMode: settings.sessionMode, lens: settings.sessionLens,
                                hdrLabEnabled: settings.sessionHDRLabEnabled, hdrLabAIRouterEnabled: settings.sessionHDRLabAIRouter,
                                hdrLabEngine: settings.sessionHDRLabEngine, hdrEnhancedEnabled: settings.sessionHDREnhancedEnabled,
                                hdrEnhancedMethod: settings.sessionHDREnhancedMethod, hdrToggle: settings.sessionHDRToggle,
                                nightToggle: next, nightInPortraitEnabled: settings.sessionNightInPortrait,
                                isLowLight: engine.isLowLightDetected
                            )
                            if wasForce != nowForce {
                                engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                            }
                            engine.syncLiveFXParams()
                        }
                    )) {
                        ForEach(ComputationalToggle.allCases) { t in Text(t.displayLabel).tag(t) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(isBusy)
                }

                Toggle("Night Sight in Portrait (AI Depth)", isOn: Binding(
                    get: { settings.sessionNightInPortrait },
                    set: { enabled in
                        settings.sessionNightInPortrait = enabled
                        settings.defaults.enableNightInPortrait = enabled
                        if settings.sessionMode == .portrait {
                            engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                        }
                    }
                ))
                .font(.footnote)
                .foregroundColor(.white.opacity(0.92))
                .tint(.indigo)
                .disabled(isBusy)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Burst Frames").font(.caption.weight(.semibold)).foregroundColor(.cyan)
                    Picker("Burst Frames", selection: Binding(
                        get: { settings.sessionFrameCount },
                        set: { count in
                            settings.sessionFrameCount = count
                            settings.defaults.frameCountPreference = count
                        }
                    )) {
                        ForEach(FrameCountPreference.allCases) { f in Text(f.displayLabel).tag(f) }
                    }
                    .pickerStyle(.segmented)
                }
            }

            // Card 5: Detail & Optics Tuning (iPhone 18 Pro Detail Upgrades)
            hdrDeckCard(title: "Real Detail & Optics") {
                Toggle("Zero Artificial Sharpening / Low NR", isOn: Binding(
                    get: { settings.sessionRawZeroSharpen },
                    set: { enabled in
                        settings.sessionRawZeroSharpen = enabled
                        settings.defaults.rawZeroArtificialSharpening = enabled
                    }
                ))
                .font(.footnote)
                .foregroundColor(.white.opacity(0.92))
                .tint(.yellow)

                Toggle("48 → 24 MP Lanczos-2 Supersample", isOn: Binding(
                    get: { settings.sessionHDRLabSupersample48To24 },
                    set: { enabled in
                        settings.sessionHDRLabSupersample48To24 = enabled
                        settings.defaults.hdrLabSupersample48To24 = enabled
                    }
                ))
                .font(.footnote)
                .foregroundColor(.white.opacity(0.92))
                .tint(.yellow)

                Toggle("Optical RL Deconvolution (2-iter)", isOn: Binding(
                    get: { settings.sessionHDRLabOpticalDeconv },
                    set: { enabled in
                        settings.sessionHDRLabOpticalDeconv = enabled
                        settings.defaults.hdrLabOpticalDeconv = enabled
                    }
                ))
                .font(.footnote)
                .foregroundColor(.white.opacity(0.92))
                .tint(.yellow)
            }

            // Quick reset button
            if isAnyHDROverrideActive {
                Button {
                    settings.sessionHDRLabAIRouter = false
                    settings.sessionHDRLabEnabled = false
                    settings.sessionHDREnhancedEnabled = false
                    settings.sessionNightInPortrait = false
                    settings.sessionHDRToggle = .off
                    settings.sessionNightToggle = .off
                    var next = settings.defaults
                    next.hdrLabAIRouterEnabled = false
                    next.hdrLabEnabled = false
                    next.hdrEnhancedEnabled = false
                    next.enableNightInPortrait = false
                    next.hdrToggle = .off
                    next.nightToggle = .off
                    settings.defaults = next
                    if settings.sessionMode == .hdrPlus || settings.sessionMode == .nightSight {
                        settings.sessionMode = .photo
                    }
                    engine.syncLiveFXParams()
                    engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                } label: {
                    Label("Turn Off All HDR & Night Overrides", systemImage: "xmark.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .disabled(isBusy)
            }
        }
    }

    private func hdrDeckCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .bold))
                .tracking(0.6)
                .foregroundColor(.white.opacity(0.58))
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var proControlsDeck: some View {
        VStack(spacing: 7) {
            Picker("Priority", selection: Binding(
                get: { settings.sessionExposurePriority },
                set: { prio in
                    settings.sessionExposurePriority = prio
                    settings.defaults.exposurePriorityMode = prio
                    if prio == .auto {
                        engine.setAutoExposure()
                    } else if engine.supportsCustomExposure {
                        engine.setManualExposure(durationSeconds: engine.liveExposureSeconds, iso: engine.liveISO)
                    } else {
                        settings.sessionMode = .pro
                        engine.reconfigure(mode: .pro, lens: settings.sessionLens, resolution: settings.sessionResolution)
                    }
                }
            )) {
                ForEach(ExposurePriorityMode.allCases) { p in Text(p.displayLabel).tag(p) }
            }
            .pickerStyle(.segmented)

            HStack {
                Text("Exposure").font(.caption2.weight(.bold)).foregroundColor(.white)
                Button {
                    if engine.isManualExposureActive {
                        engine.setAutoExposure()
                    } else if engine.supportsCustomExposure {
                        engine.setManualExposure(durationSeconds: engine.liveExposureSeconds, iso: engine.liveISO)
                    } else {
                        settings.sessionMode = .pro
                        engine.reconfigure(mode: .pro, lens: settings.sessionLens, resolution: settings.sessionResolution)
                    }
                } label: {
                    Text(engine.isManualExposureActive ? "MANUAL" : "AUTO AE")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(engine.isManualExposureActive ? Color.yellow : Color.green, in: Capsule())
                }
                Spacer()
                Text("HW: \(formatShutter(engine.maxSupportedExposureSeconds)) · ISO \(Int(engine.maxSupportedISO))")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.white.opacity(0.65))
            }
            if !engine.supportsCustomExposure {
                Text("Custom Shutter/ISO unavailable on this active device/format (see Diagnostics for Front probe).")
                    .font(.system(size: 9))
                    .foregroundColor(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Shutter Speed (logarithmic slider bounded strictly to activeFormat!)
            if engine.supportsCustomExposure {
                let minLog = log2(max(1e-6, engine.minSupportedExposureSeconds))
                let maxLog = log2(max(engine.minSupportedExposureSeconds * 1.1, engine.maxSupportedExposureSeconds))
                HStack(spacing: 6) {
                    Text("SS").font(.caption2.weight(.bold)).foregroundColor(.yellow).frame(width: 28, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { min(maxLog, max(minLog, log2(max(1e-6, engine.isManualExposureActive ? engine.manualShutterSeconds : engine.liveExposureSeconds)))) },
                            set: { engine.setManualExposure(durationSeconds: pow(2.0, $0), iso: engine.isManualExposureActive ? engine.manualISOValue : engine.liveISO) }
                        ),
                        in: minLog...maxLog
                    )
                    .tint(.yellow)
                    Text(formatShutter(engine.isManualExposureActive ? engine.manualShutterSeconds : engine.liveExposureSeconds))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundColor(.yellow)
                        .frame(width: 48, alignment: .trailing)
                }

                // Quick shutter stops filtered dynamically to hardware range
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach([1.0/4000.0, 1.0/1000.0, 1.0/250.0, 1.0/125.0, 1.0/60.0, 1.0/30.0, 1.0/15.0, 1.0/8.0, 1.0/4.0, 1.0/2.0, 1.0].filter {
                            $0 >= engine.minSupportedExposureSeconds * 0.98 && $0 <= engine.maxSupportedExposureSeconds * 1.02
                        }, id: \.self) { sec in
                            let active = engine.isManualExposureActive && abs(engine.manualShutterSeconds - sec) / max(1e-6, sec) < 0.12
                            Button(formatShutter(sec)) {
                                engine.setManualExposure(durationSeconds: sec, iso: engine.isManualExposureActive ? engine.manualISOValue : engine.liveISO)
                            }
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundColor(active ? .black : .white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(active ? Color.yellow : Color.white.opacity(0.12), in: Capsule())
                        }
                    }
                }

                // ISO (logarithmic slider bounded strictly to activeFormat minISO...maxISO!)
                let isoMinLog = log2(max(1.0, Double(engine.minSupportedISO)))
                let isoMaxLog = log2(max(Double(engine.minSupportedISO) + 1.0, Double(engine.maxSupportedISO)))
                HStack(spacing: 6) {
                    Text("ISO").font(.caption2.weight(.bold)).foregroundColor(.cyan).frame(width: 28, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { min(isoMaxLog, max(isoMinLog, log2(max(1.0, Double(engine.isManualExposureActive ? engine.manualISOValue : engine.liveISO))))) },
                            set: { engine.setManualExposure(durationSeconds: engine.isManualExposureActive ? engine.manualShutterSeconds : engine.liveExposureSeconds, iso: Float(pow(2.0, $0))) }
                        ),
                        in: isoMinLog...isoMaxLog
                    )
                    .tint(.cyan)
                    Text("\(Int((engine.isManualExposureActive ? engine.manualISOValue : engine.liveISO).rounded()))")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundColor(.cyan)
                        .frame(width: 48, alignment: .trailing)
                }
            } else {
                Button("Switch to Physical Lens (Pro Mode) to Unlock Shutter & ISO") {
                    settings.sessionMode = .pro
                    engine.reconfigure(mode: .pro, lens: settings.sessionLens, resolution: settings.sessionResolution)
                }
                .font(.caption2.weight(.semibold))
                .foregroundColor(.yellow)
                .padding(.vertical, 4)
            }

            // EV bias (works in Auto AE) + one-tap reset
            HStack(spacing: 6) {
                Text("EV").font(.caption2.weight(.bold)).foregroundColor(.white).frame(width: 28, alignment: .leading)
                Slider(value: $settings.sessionExposureEV, in: -2.0...2.0, step: 0.1)
                    .tint(.yellow)
                    .onChange(of: settings.sessionExposureEV) { _, val in
                        engine.setExposureBias(Float(val))
                    }
                if abs(settings.sessionExposureEV) > 0.05 {
                    Button("0") {
                        settings.sessionExposureEV = 0.0
                        engine.setExposureBias(0.0)
                    }
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.yellow, in: Capsule())
                }
                Text(String(format: "%+.1f", settings.sessionExposureEV))
                    .font(.caption2.monospacedDigit()).foregroundColor(.yellow).frame(width: 38, alignment: .trailing)
            }

            autoSliderRow("WB", binding: $settings.sessionWhiteBalance, range: 2800...7800, format: "%.0fK") {
                engine.setWhiteBalance(settings.sessionWhiteBalance)
            }

            HStack(spacing: 6) {
                Text("FOC").font(.caption2.weight(.bold)).foregroundColor(.white).frame(width: 28, alignment: .leading)
                Button {
                    if engine.isManualFocusActive {
                        engine.setAutoFocus()
                    } else {
                        let currentPos = engine.activeCaptureDevice?.lensPosition ?? 0.5
                        engine.setManualFocus(lensPosition: currentPos)
                    }
                } label: {
                    Text(engine.isManualFocusActive ? "MAN" : "AF")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(engine.isManualFocusActive ? Color.yellow : Color.green, in: Capsule())
                }
                if engine.isManualFocusActive {
                    Slider(
                        value: Binding(get: { Double(engine.manualFocusPosition) }, set: { engine.setManualFocus(lensPosition: Float($0)) }),
                        in: 0.0...1.0
                    )
                    .tint(.yellow)
                    Text(String(format: "%.2f", engine.manualFocusPosition))
                        .font(.caption2.monospacedDigit()).foregroundColor(.yellow).frame(width: 36, alignment: .trailing)
                } else {
                    Spacer()
                    Text("Continuous AF").font(.caption2).foregroundColor(.green)
                }
            }
        }
    }

    private var fxControlsDeck: some View {
        VStack(spacing: 7) {
            HStack {
                Toggle("Live FX (Approx)", isOn: $settings.sessionLiveFX)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.white)
                    .onChange(of: settings.sessionLiveFX) { _, _ in engine.syncLiveFXParams() }
                Spacer()
                Toggle("Auto-Merge", isOn: $settings.sessionAutoMerge)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.white)
            }
            HStack {
                Toggle("Mirror Front", isOn: $settings.sessionMirrorFront)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.white)
                    .onChange(of: settings.sessionMirrorFront) { _, enabled in
                        engine.setLiveMirrorFront(enabled)
                    }
                Spacer()
                Picker("Export", selection: $settings.sessionPhotosExportMode) {
                    ForEach(PhotosExportMode.allCases) { m in Text(m.displayLabel).tag(m) }
                }
                .pickerStyle(.menu)
                .tint(.yellow)
            }
            HStack {
                Toggle("Continuous Torch", isOn: Binding(
                    get: { engine.isTorchActive },
                    set: { on in
                        settings.sessionTorchEnabled = on
                        engine.setTorch(enabled: on, level: settings.sessionTorchLevel)
                    }
                ))
                .font(.caption2.weight(.semibold))
                .foregroundColor(.white)
                .disabled(!engine.hasTorch)
                Spacer()
                if engine.hasTorch {
                    Slider(
                        value: Binding(
                            get: { Double(settings.sessionTorchLevel) },
                            set: { val in
                                settings.sessionTorchLevel = Float(val)
                                if engine.isTorchActive {
                                    engine.setTorch(enabled: true, level: Float(val))
                                }
                            }
                        ),
                        in: 0.05...1.0
                    )
                    .frame(width: 110)
                    .tint(.yellow)
                    Text("\(Int((settings.sessionTorchLevel * 100).rounded()))%")
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundColor(.yellow)
                        .frame(width: 32, alignment: .trailing)
                } else {
                    Text("Rear LED only")
                        .font(.system(size: 9))
                        .foregroundColor(.gray)
                }
            }
            autoSliderRow("Skin", binding: $settings.sessionSkinSmoothing, range: 0...1) { engine.syncLiveFXParams() }
            autoSliderRow("Tex", binding: $settings.sessionTexture, range: -1...1) { engine.syncLiveFXParams() }
            autoSliderRow("Grain", binding: $settings.sessionGrain, range: 0...1) { engine.syncLiveFXParams() }
            autoSliderRow("Blur", binding: $settings.sessionBokehIntensity, range: 0...1) { engine.syncLiveFXParams() }
            Divider().background(Color.white.opacity(0.16))
            HStack {
                Toggle("Histogram", isOn: $settings.sessionShowHistogram).font(.caption2).foregroundColor(.white)
                Toggle("Zebras", isOn: $settings.sessionShowZebras).font(.caption2).foregroundColor(.white)
                Toggle("Level", isOn: $settings.sessionShowLevel).font(.caption2).foregroundColor(.white)
            }
            HStack {
                Toggle("Peaking", isOn: $settings.sessionShowFocusPeaking).font(.caption2).foregroundColor(.white)
                Toggle("GPS", isOn: Binding(
                    get: { settings.sessionEnableGPS },
                    set: { on in
                        settings.sessionEnableGPS = on
                        settings.defaults.enableGPSTagging = on
                        LocationProvider.shared.setEnabled(on)
                    }
                )).font(.caption2).foregroundColor(.white)
            }
            HStack(spacing: 8) {
                Text("Grid").font(.caption2.weight(.semibold)).foregroundColor(.white.opacity(0.8))
                Picker("Grid", selection: $settings.sessionGrid) {
                    ForEach(CompositionGridMode.allCases) { g in Text(g.displayLabel).tag(g) }
                }
                .pickerStyle(.segmented)
            }
            HStack(spacing: 8) {
                Text("Timer").font(.caption2.weight(.semibold)).foregroundColor(.white.opacity(0.8))
                Picker("Timer", selection: $settings.sessionSelfTimerSeconds) {
                    Text("Off").tag(0); Text("3s").tag(3); Text("10s").tag(10)
                }
                .pickerStyle(.segmented)
            }
            HStack(spacing: 8) {
                Text("Long Exp").font(.caption2.weight(.semibold)).foregroundColor(.white.opacity(0.8))
                Picker("Long Exp", selection: $settings.sessionLongExposureMode) {
                    ForEach(LongExposureMode.allCases) { m in Text(m.displayLabel).tag(m) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .tint(.cyan)
                Spacer()
            }
        }
    }

    private var evControlsDeck: some View {
        VStack(spacing: 6) {
            HStack {
                Picker("Strategy", selection: $settings.sessionExposureStrategy) {
                    ForEach(ExposureStrategyPreference.allCases) { s in Text(s.displayLabel).tag(s) }
                }
                .pickerStyle(.segmented)
            }
            if settings.sessionLens.isFront && engine.supportsSmartFramingOnActiveDevice {
                HStack {
                    Toggle("Smart Framing (18MP Center Stage)", isOn: Binding(
                        get: { engine.isSmartFramingEnabled },
                        set: { engine.toggleSmartFraming($0) }
                    ))
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.cyan)
                    if engine.isSmartFramingEnabled && !engine.smartFramingRecommendationTag.isEmpty {
                        Button(engine.smartFramingRecommendationTag) {
                            engine.applyRecommendedSmartFraming()
                        }
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundColor(.black)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.cyan, in: Capsule())
                    }
                }
            }
            Toggle("Manual Per-Frame EV + Main Frame Pin", isOn: $settings.sessionManualEVMode)
                .font(.caption2.weight(.semibold))
                .foregroundColor(.cyan)
            if settings.sessionManualEVMode && settings.sessionMode == .photo && settings.sessionHDRToggle == .off && settings.sessionNightToggle == .off {
                Text("Tip: Turn HDR+ or Night Sight ON (or switch mode) so manual bracket EV offsets run.")
                    .font(.system(size: 9))
                    .foregroundColor(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if settings.sessionManualEVMode {
                HStack {
                    Text("Frames: \(settings.sessionManualEVOffsets.count)").font(.caption2).foregroundColor(.white.opacity(0.85))
                    Spacer()
                    Button("Reset EV") {
                        settings.sessionExposureEV = 0.0
                        engine.setExposureBias(0.0)
                        settings.sessionManualEVOffsets = CameraSettingsProfile.factoryDefault.manualEVOffsets
                        settings.sessionPinnedRefIndex = -1
                    }
                    .buttonStyle(.bordered).tint(.yellow).font(.caption2)
                    Button("-") {
                        guard settings.sessionManualEVOffsets.count > 2 else { return }
                        settings.sessionManualEVOffsets.removeLast()
                        if settings.sessionPinnedRefIndex >= settings.sessionManualEVOffsets.count {
                            settings.sessionPinnedRefIndex = -1
                        }
                    }
                    .buttonStyle(.bordered).font(.caption2)
                    Button("+") {
                        guard settings.sessionManualEVOffsets.count < 8 else { return }
                        settings.sessionManualEVOffsets.append(0.0)
                    }
                    .buttonStyle(.bordered).font(.caption2)
                }
                ForEach(0..<settings.sessionManualEVOffsets.count, id: \.self) { idx in
                    let isPinned = settings.sessionPinnedRefIndex == idx
                    let safeVal = idx < settings.sessionManualEVOffsets.count ? settings.sessionManualEVOffsets[idx] : 0.0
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
                                get: { idx < settings.sessionManualEVOffsets.count ? Double(settings.sessionManualEVOffsets[idx]) : 0.0 },
                                set: { newVal in
                                    guard idx < settings.sessionManualEVOffsets.count else { return }
                                    settings.sessionManualEVOffsets[idx] = Float(newVal)
                                }
                            ),
                            in: -3.0...3.0,
                            step: 0.1
                        )
                        .tint(isPinned ? .yellow : .cyan)
                        Text(String(format: "%+.1f", safeVal))
                            .font(.caption2.monospacedDigit()).foregroundColor(isPinned ? .yellow : .cyan).frame(width: 36, alignment: .trailing)
                    }
                }
                Text(settings.sessionPinnedRefIndex < 0 ? "Main frame: Auto sharpest near 0 EV" : "Main frame pinned: F\(settings.sessionPinnedRefIndex + 1)")
                    .font(.system(size: 9)).foregroundColor(.white.opacity(0.7)).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Below-Viewfinder Status Strip

    private var statusStripBelowViewfinder: some View {
        HStack(spacing: 6) {
            if case .processing(let text) = engine.state {
                ProgressView().scaleEffect(0.65).tint(.yellow)
                Text(text).font(.caption2.weight(.semibold)).foregroundColor(.yellow)
            } else if let banner = engine.lastCaptureBanner {
                Text(banner)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .lineLimit(1)
            } else {
                Text(engine.activeDimensionLabel)
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.55))
            }
            Spacer()
            if engine.isZoomLockedToOneX { badge("1× RAW", color: .yellow) }
            if settings.sessionAIHDR && !engine.aiHDRSummaryTag.isEmpty { badge(engine.aiHDRSummaryTag, color: .mint) }
            if engine.isThermalConstrained { badge("THERMAL", color: .red) }
            if engine.isBacklitDetected && settings.sessionHDRToggle != .off { badge("HDR", color: .orange) }
            if engine.isLowLightDetected && settings.sessionNightToggle != .off { badge("NGT:\(motionLabel)", color: .indigo) }
            if engine.activeDeviceIsVirtual { badge("DEPTH", color: .cyan) }
            if settings.sessionLiveFX && engine.liveFXOverlayImage != nil { badge("FX~", color: .green) }
        }
    }

    // MARK: - Bottom Control Dock

    private var lensSelectorBar: some View {
        HStack(spacing: 8) {
            ForEach([CameraLens.ultraWide, .main, .telephoto], id: \.self) { lens in
                let isSelected = settings.sessionLens == lens && !engine.isPortrait8xActive
                Button {
                    settings.sessionLens = lens
                    if let check = engine.capabilityMatrix?.modeAvailability(mode: settings.sessionMode, lens: lens),
                       !check.available {
                        settings.sessionMode = .photo
                        settings.sessionExposurePriority = .auto
                        unavailableReason = "\(check.reason ?? "Mode unavailable on \(lens.displayLabel)") — switched to Photo."
                    }
                    engine.reconfigure(mode: settings.sessionMode, lens: lens, resolution: settings.sessionResolution)
                } label: {
                    Text(lens.displayLabel)
                        .font(.caption.weight(isSelected ? .bold : .medium))
                        .foregroundColor(isSelected ? .yellow : .white)
                        .frame(width: 40, height: 30)
                        .background(isSelected ? Color.black.opacity(0.85) : Color.white.opacity(0.10), in: Circle())
                        .overlay(Circle().stroke(isSelected ? Color.yellow.opacity(0.85) : Color.clear, lineWidth: 1))
                }
            }
            if settings.sessionMode == .portrait && !settings.sessionLens.isFront {
                let is8x = engine.isPortrait8xActive
                Button {
                    let wasPhysicalNonTele = (!engine.activeDeviceIsVirtual && settings.sessionLens != .telephoto)
                    settings.sessionLens = .telephoto
                    if wasPhysicalNonTele {
                        engine.reconfigure(mode: .portrait, lens: .telephoto, resolution: settings.sessionResolution)
                    }
                    engine.setPortrait8xZoom()
                } label: {
                    Text("8×")
                        .font(.caption.weight(is8x ? .bold : .medium))
                        .foregroundColor(is8x ? .yellow : .white)
                        .frame(width: 40, height: 30)
                        .background(is8x ? Color.black.opacity(0.85) : Color.white.opacity(0.10), in: Circle())
                        .overlay(Circle().stroke(is8x ? Color.yellow.opacity(0.85) : Color.clear, lineWidth: 1))
                }
            }
        }
        .padding(3)
        .background(Color.white.opacity(0.08), in: Capsule())
        .disabled(isBusy)
    }

    private var modeStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 15) {
                ForEach(CaptureMode.allCases) { mode in
                    let check = engine.capabilityMatrix?.modeAvailability(mode: mode, lens: settings.sessionLens)
                    let available = check?.available ?? true
                    let selected = settings.sessionMode == mode
                    Button {
                        if available {
                            let prevMode = settings.sessionMode
                            settings.sessionMode = mode
                            if mode == .pro && activeDeckTab == nil {
                                withAnimation(.easeInOut(duration: 0.18)) { activeDeckTab = .pro }
                            } else if prevMode == .pro && mode != .pro && settings.sessionExposurePriority != .auto {
                                settings.sessionExposurePriority = .auto
                                settings.defaults.exposurePriorityMode = .auto
                            }
                            engine.reconfigure(mode: mode, lens: settings.sessionLens, resolution: settings.sessionResolution)
                        } else {
                            unavailableReason = check?.reason ?? "\(mode.displayName) is unsupported on this camera."
                        }
                    } label: {
                        Text(mode.displayName.uppercased())
                            .font(.caption.weight(selected ? .bold : .medium))
                            .tracking(0.8)
                            .foregroundColor(selected ? .yellow : (available ? .white.opacity(0.78) : .gray.opacity(0.5)))
                            .padding(.vertical, 3)
                            .overlay(alignment: .bottom) {
                                if selected {
                                    Capsule().fill(Color.yellow).frame(width: 18, height: 2)
                                }
                            }
                    }
                }
            }
            .padding(.horizontal, 18)
        }
        .disabled(isBusy)
    }

    private var shutterRow: some View {
        HStack {
            Button { showGallery = true } label: {
                Group {
                    if let uiImg = cachedGalleryThumb {
                        Image(uiImage: uiImg).resizable().scaledToFill()
                    } else {
                        Image(systemName: "photo.on.rectangle")
                            .font(.title3)
                            .foregroundColor(.white.opacity(0.85))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.white.opacity(0.12))
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.35), lineWidth: 1))
            }

            Spacer()

            Button {
                engine.capturePhoto()
            } label: {
                ZStack {
                    Circle().stroke(Color.white, lineWidth: 3.5).frame(width: 74, height: 74)
                    Circle()
                        .fill(isBusy ? Color.orange : Color.white)
                        .frame(width: 62, height: 62)
                        .scaleEffect(isBusy ? 0.86 : 1.0)
                        .animation(.easeInOut(duration: 0.15), value: isBusy)
                }
            }
            .disabled(isBusy)

            Spacer()

            Button {
                let next: CameraLens = settings.sessionLens.isFront ? .main : .front
                settings.sessionLens = next
                settings.sessionExposurePriority = .auto
                if let check = engine.capabilityMatrix?.modeAvailability(mode: settings.sessionMode, lens: next),
                   !check.available {
                    settings.sessionMode = .photo
                    unavailableReason = "\(check.reason ?? "Mode unavailable on \(next.displayLabel)") — switched to Photo."
                }
                engine.reconfigure(mode: settings.sessionMode, lens: next, resolution: settings.sessionResolution)
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                    .font(.title3)
                    .foregroundColor(.white)
                    .rotationEffect(.degrees(engine.liveIconRotationDegrees))
                    .animation(.easeInOut(duration: 0.2), value: engine.liveIconRotationDegrees)
                    .frame(width: 52, height: 52)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
            .disabled(isBusy)
        }
    }

    // MARK: - Helpers

    private func autoSliderRow(
        _ label: String,
        binding: Binding<AutoOrManual<Double>>,
        range: ClosedRange<Double>,
        format: String = "%.2f",
        onChanged: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.caption2.weight(.bold)).foregroundColor(.white).frame(width: 32, alignment: .leading)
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

    private func helpRow(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(detail).font(.caption).foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var anyModalPresented: Bool {
        showGallery || showSettings || showDiagnostics || showCameraHelp || showHDRLabGuide
    }

    private var isAnyHDROverrideActive: Bool {
        settings.sessionHDRLabAIRouter
            || settings.sessionHDRLabEnabled
            || settings.sessionHDREnhancedEnabled
            || settings.sessionNightInPortrait
            || settings.sessionHDRToggle != .off
            || settings.sessionNightToggle != .off
            || settings.sessionMode == .hdrPlus
            || settings.sessionMode == .nightSight
    }

    private var activeHDRSummaryLabel: String {
        if settings.sessionHDRLabAIRouter {
            let short = engine.aiRoutedEngineShort.isEmpty ? "AUTO" : engine.aiRoutedEngineShort
            return "AI → \(short)"
        } else if settings.sessionHDRLabEnabled {
            return settings.sessionHDRLabEngine.shortLabel
        } else if settings.sessionHDREnhancedEnabled {
            return "HDR-E · \(settings.sessionHDREnhancedMethod.shortLabel)"
        } else if settings.sessionHDRToggle != .off && settings.sessionNightToggle != .off {
            return "HDR+ & Night"
        } else if settings.sessionNightToggle != .off {
            return "Night \(settings.sessionNightToggle.displayLabel)"
        } else if settings.sessionHDRToggle != .off {
            return "HDR+ \(settings.sessionHDRToggle.displayLabel)"
        } else {
            return "OFF"
        }
    }

    private var activeHDRAccentColor: Color {
        if settings.sessionHDRLabAIRouter {
            return .mint
        } else if settings.sessionHDRLabEnabled {
            return .green
        } else if settings.sessionHDREnhancedEnabled {
            return .cyan
        } else if settings.sessionNightToggle != .off {
            return .indigo
        } else if settings.sessionHDRToggle != .off {
            return .orange
        } else {
            return .yellow
        }
    }

    private var activeHDRIconName: String {
        if settings.sessionHDRLabAIRouter {
            return "sparkles"
        } else if settings.sessionHDRLabEnabled || settings.sessionHDREnhancedEnabled {
            return "slider.horizontal.3"
        } else if settings.sessionNightToggle != .off {
            return "moon.stars.fill"
        } else if settings.sessionHDRToggle != .off {
            return "sun.max.fill"
        } else {
            return "camera.metering.multispot"
        }
    }

    private func formatShutter(_ sec: Double) -> String {
        guard sec.isFinite && sec > 0 else { return "—" }
        if sec >= 0.8 {
            return String(format: "%.1fs", sec)
        }
        let denom = max(1, Int((1.0 / sec).rounded()))
        return "1/\(denom)"
    }

    private var resolutionShortLabel: String {
        let labLock12 = settings.sessionHDRLabAIRouter || (settings.sessionHDRLabEnabled && settings.sessionHDRLabEngine.requires12MP)
        let enhLock12 = !settings.sessionHDRLabEnabled && !settings.sessionHDRLabAIRouter && settings.sessionHDREnhancedEnabled
        if engine.isZoomLockedToOneX || labLock12 || enhLock12 { return "12MP" }
        let clamped: ResolutionPreset = engine.activeSupportedMPs.contains(settings.sessionResolution)
            ? settings.sessionResolution
            : (engine.activeSupportedMPs.first ?? .mp12)
        switch clamped {
        case .auto: return "AUTO"
        case .mp12: return "12MP"
        case .mp18: return "18MP"
        case .mp24: return "24MP"
        case .mp48: return "48MP"
        }
    }

    private var isBusy: Bool {
        if case .configuring = engine.state { return true }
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
        case .staticTripod: return "TRP"
        case .handheldSteady: return "STD"
        case .movingSubject: return "MOV"
        case .fastAction: return "FST"
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 8, weight: .bold))
            .foregroundColor(.black)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color, in: Capsule())
    }
}

/// Visualizes the exact capture aspect-ratio crop relative to the active sensor frame
/// (matching `AVCaptureVideoPreviewLayer.videoGravity = .resizeAspect` pixel-for-pixel).
private struct AspectCropOverlay: View {
    let containerSize: CGSize
    let widthOverHeight: Double
    let sensorRatio: Double

    var body: some View {
        let cw = containerSize.width
        let ch = containerSize.height
        if cw > 0 && ch > 0 {
            let safeSensor = max(0.3, min(1.85, sensorRatio))
            let containerRatio = Double(cw / ch)
            let sensorW: CGFloat = containerRatio > safeSensor ? ch * CGFloat(safeSensor) : cw
            let sensorH: CGFloat = containerRatio > safeSensor ? ch : cw / CGFloat(safeSensor)
            let sensorX = (cw - sensorW) * 0.5
            let sensorY = (ch - sensorH) * 0.5

            let cropW: CGFloat = safeSensor > widthOverHeight ? sensorH * CGFloat(widthOverHeight) : sensorW
            let cropH: CGFloat = safeSensor > widthOverHeight ? sensorH : sensorW / CGFloat(widthOverHeight)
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

/// Opaque inner crop rectangle mask matching `AspectCropOverlay` (prevents inverted zebra masking).
private struct AspectCropInnerMask: View {
    let containerSize: CGSize
    let widthOverHeight: Double
    let sensorRatio: Double

    var body: some View {
        let cw = containerSize.width
        let ch = containerSize.height
        if cw > 0 && ch > 0 {
            let safeSensor = max(0.3, min(1.85, sensorRatio))
            let containerRatio = Double(cw / ch)
            let sensorW: CGFloat = containerRatio > safeSensor ? ch * CGFloat(safeSensor) : cw
            let sensorH: CGFloat = containerRatio > safeSensor ? ch : cw / CGFloat(safeSensor)
            let cropW: CGFloat = safeSensor > widthOverHeight ? sensorH * CGFloat(widthOverHeight) : sensorW
            let cropH: CGFloat = safeSensor > widthOverHeight ? sensorH : sensorW / CGFloat(widthOverHeight)
            Rectangle()
                .fill(Color.white)
                .frame(width: cropW, height: cropH)
                .position(x: cw * 0.5, y: ch * 0.5)
        }
    }
}
