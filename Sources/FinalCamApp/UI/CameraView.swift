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
    @State private var showExposureSlider = false
    @State private var unavailableReason: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                topStatusBar
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .padding(.bottom, 10)

                ZStack {
                    CameraPreviewView(
                        session: engine.session,
                        currentZoom: engine.zoomFactor,
                        onFocus: { devPt, uiPt in
                            engine.focus(at: devPt, uiPoint: uiPt)
                        },
                        onZoom: { factor in
                            engine.setZoom(factor)
                        }
                    )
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

                    // Live scene indicators (backlit / motion / thermal / capture status)
                    VStack {
                        HStack(spacing: 8) {
                            if engine.isBacklitDetected && settings.sessionMode == .hdrPlus {
                                badge("BACKLIT HDR", color: .orange)
                            }
                            if settings.sessionMode == .nightSight {
                                badge("NIGHT: \(motionLabel)", color: .indigo)
                            }
                            if CameraDiagnostics.currentThermalLevel() == .serious || CameraDiagnostics.currentThermalLevel() == .critical {
                                badge("THERMAL CAP", color: .red)
                            }
                            Spacer()
                            if engine.activeDeviceIsVirtual {
                                badge("DEPTH VIRTUAL", color: .cyan)
                            }
                        }
                        .padding(12)

                        Spacer()

                        if let banner = engine.lastCaptureBanner {
                            Text(banner)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(.bottom, 12)
                        }

                        if case .processing(let text) = engine.state {
                            HStack(spacing: 8) {
                                ProgressView().tint(.white)
                                Text(text).font(.caption.weight(.semibold)).foregroundColor(.white)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.75), in: Capsule())
                            .padding(.bottom, 16)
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

                        if settings.sessionLens.isFront {
                            frontAspectStrip
                                .padding(.bottom, 10)
                        }

                        lensSelectorBar
                            .padding(.bottom, 12)
                    }
                }
                .padding(.horizontal, 8)

                if showExposureSlider {
                    HStack(spacing: 10) {
                        Image(systemName: "sun.max.fill").foregroundColor(.yellow).font(.caption)
                        Slider(value: $settings.sessionExposureEV, in: -2.0...2.0, step: 0.1) { _ in
                            engine.setExposureBias(Float(settings.sessionExposureEV))
                        }
                        .tint(.yellow)
                        Text(String(format: "%+.1f EV", settings.sessionExposureEV))
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.yellow)
                            .frame(width: 56, alignment: .trailing)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                }

                modeStrip
                    .padding(.top, 12)

                shutterRow
                    .padding(.horizontal, 28)
                    .padding(.vertical, 16)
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
                engine.reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)
            })
            .environmentObject(settings)
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView()
                .environmentObject(diagnostics)
        }
        .alert("Mode Unavailable", isPresented: Binding(get: { unavailableReason != nil }, set: { if !$0 { unavailableReason = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(unavailableReason ?? "")
        }
    }

    private var topStatusBar: some View {
        HStack(spacing: 10) {
            Button {
                let all = FlashPreference.allCases
                if let idx = all.firstIndex(of: settings.sessionFlash) {
                    settings.sessionFlash = all[(idx + 1) % all.count]
                }
            } label: {
                Image(systemName: flashIcon)
                    .font(.body.weight(.semibold))
                    .foregroundColor(settings.sessionFlash == .on ? .yellow : .white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.12), in: Circle())
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showExposureSlider.toggle() }
            } label: {
                Text(String(format: "%+.1f", settings.sessionExposureEV))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundColor(abs(settings.sessionExposureEV) > 0.05 ? .yellow : .white)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }

            Spacer()

            Text(engine.activeDimensionLabel)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundColor(.white.opacity(0.9))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(Color.white.opacity(0.12), in: Capsule())

            if settings.sessionMode == .proRAW || settings.sessionRawFormat == .appleProRAW {
                badge("ProRAW", color: .yellow)
            } else if settings.sessionMode == .bayerRAW || settings.sessionMode == .processZero || settings.sessionRawFormat == .bayerDNG {
                badge(settings.sessionMode == .processZero ? "ZERO" : "RAW", color: .green)
            } else if settings.sessionMode == .hdrPlus {
                badge("HDR+", color: .orange)
            }

            Button { showDiagnostics = true } label: {
                Image(systemName: "waveform.path.ecg")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.12), in: Circle())
            }

            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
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
                        .background(isSelected ? Color.black.opacity(0.8) : Color.black.opacity(0.45), in: Circle())
                        .overlay(Circle().stroke(isSelected ? Color.yellow.opacity(0.8) : Color.clear, lineWidth: 1))
                }
            }
        }
        .padding(4)
        .background(.ultraThinMaterial.opacity(0.75), in: Capsule())
    }

    private var frontAspectStrip: some View {
        HStack(spacing: 6) {
            ForEach(FrontAspectRatioChoice.allCases) { ratio in
                let active = settings.sessionFrontAspectRatio == ratio
                Button {
                    settings.sessionFrontAspectRatio = ratio
                    engine.applyFrontAspectRatio(ratio)
                } label: {
                    Text(ratio.displayLabel)
                        .font(.caption2.weight(active ? .bold : .regular))
                        .foregroundColor(active ? .black : .white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(active ? Color.yellow : Color.black.opacity(0.55), in: Capsule())
                }
            }
        }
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
    }

    private var shutterRow: some View {
        HStack {
            // Gallery preview button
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

            // Main shutter button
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

            // Flip Front/Back camera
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
