import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// Hardware-backed live camera preview using `AVCaptureDevice.RotationCoordinator` (iOS 17+)
/// so preview orientation always matches physical capture orientation (never 90° sideways),
/// with optional real-time Core Image FX preview overlay, tap-to-focus, long-press AE/AF Lock,
/// pinch-to-zoom, and hardware remote shutter (`AVCaptureEventInteraction`: Volume, Action,
/// Camera Control & H2 AirPods clicks on iOS 17.2+).
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let device: AVCaptureDevice?
    let isReconfiguring: Bool
    let currentZoom: CGFloat
    let isFrontMirrored: Bool
    let liveFXOverlay: UIImage?
    let onFocus: (CGPoint, CGPoint) -> Void
    let onLockAEAF: (CGPoint, CGPoint) -> Void
    let onZoom: (CGFloat) -> Void
    let onHardwareShutter: () -> Void
    var isHardwareShutterEnabled: Bool = true
    var onPreviewRotationAngle: ((CGFloat) -> Void)? = nil

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        // Use .resizeAspect so the user sees 100% of the captured 4:3 sensor frame (matches saved photo & crop guides!).
        view.previewLayer.videoGravity = .resizeAspect
        view.fxImageView.contentMode = .scaleAspectFit
        view.fxImageView.clipsToBounds = true
        view.fxImageView.isUserInteractionEnabled = false
        view.addSubview(view.fxImageView)
        view.onFocus = onFocus
        view.onLockAEAF = onLockAEAF
        view.onZoom = onZoom
        view.onHardwareShutter = onHardwareShutter
        view.onPreviewRotationAngle = onPreviewRotationAngle
        view.installGestures()
        view.installHardwareCaptureInteraction()
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.baseZoom = currentZoom
        uiView.onFocus = onFocus
        uiView.onLockAEAF = onLockAEAF
        uiView.onZoom = onZoom
        uiView.onHardwareShutter = onHardwareShutter
        uiView.onPreviewRotationAngle = onPreviewRotationAngle
        uiView.updateRotationCoordinator(for: device)
        if let conn = uiView.previewLayer.connection, conn.isVideoMirroringSupported {
            let isFront = (device?.position == .front)
            let wantMirror = isFront && isFrontMirrored
            if conn.automaticallyAdjustsVideoMirroring || conn.isVideoMirrored != wantMirror {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = wantMirror
                CATransaction.commit()
            }
        }
        // Hide transient wrong-angle frames & disable gestures while switching lenses (FC-BUG-0152).
        uiView.isUserInteractionEnabled = !isReconfiguring
        uiView.setTransitionHidden(isReconfiguring)
        uiView.setHardwareShutterEnabled(isHardwareShutterEnabled && !isReconfiguring)
        uiView.fxImageView.image = liveFXOverlay
        uiView.fxImageView.isHidden = isReconfiguring || (liveFXOverlay == nil)
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        let fxImageView = UIImageView()

        var baseZoom: CGFloat = 1.0
        private var pinchStartZoom: CGFloat = 1.0
        private var observedDeviceID: String?
        private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
        private var rotationObservation: NSKeyValueObservation?
        private var previewHiddenForSwitch = false
        private var lastReportedPreviewAngle: CGFloat?
        private var hardwareInteractionRef: AnyObject?
        var onFocus: ((CGPoint, CGPoint) -> Void)?
        var onLockAEAF: ((CGPoint, CGPoint) -> Void)?
        var onZoom: ((CGFloat) -> Void)?
        var onHardwareShutter: (() -> Void)?
        var onPreviewRotationAngle: ((CGFloat) -> Void)?

        override func layoutSubviews() {
            super.layoutSubviews()
            fxImageView.frame = bounds
            applyCurrentPreviewAngle()
        }

        func setTransitionHidden(_ hidden: Bool) {
            guard hidden != previewHiddenForSwitch else { return }
            previewHiddenForSwitch = hidden
            if hidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                previewLayer.opacity = 0.0
                fxImageView.alpha = 0.0
                CATransaction.commit()
            } else {
                applyCurrentPreviewAngle()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                    guard let self, !self.previewHiddenForSwitch else { return }
                    self.applyCurrentPreviewAngle()
                    CATransaction.begin()
                    CATransaction.setAnimationDuration(0.14)
                    self.previewLayer.opacity = 1.0
                    CATransaction.commit()
                    UIView.animate(withDuration: 0.14) {
                        self.fxImageView.alpha = 1.0
                    }
                }
            }
        }

        func updateRotationCoordinator(for device: AVCaptureDevice?) {
            guard let device else {
                observedDeviceID = nil
                rotationObservation = nil
                rotationCoordinator = nil
                applyPortraitFallbackAngle()
                return
            }
            guard observedDeviceID != device.uniqueID else {
                applyCurrentPreviewAngle()
                return
            }
            observedDeviceID = device.uniqueID
            rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
            applyCurrentPreviewAngle()
            rotationObservation = rotationCoordinator?.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in
                    self?.applyCurrentPreviewAngle()
                }
            }
        }

        private func applyCurrentPreviewAngle() {
            guard let conn = previewLayer.connection else { return }
            let targetAngle: CGFloat?
            if let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview,
               conn.isVideoRotationAngleSupported(angle) {
                targetAngle = angle
            } else if conn.isVideoRotationAngleSupported(90) {
                targetAngle = 90
            } else {
                targetAngle = nil
            }
            if let a = targetAngle, abs(conn.videoRotationAngle - a) > 0.5 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                conn.videoRotationAngle = a
                CATransaction.commit()
            }
            if let a = targetAngle, lastReportedPreviewAngle.map({ abs($0 - a) > 0.5 }) ?? true {
                lastReportedPreviewAngle = a
                onPreviewRotationAngle?(a)
            }
        }

        private func applyPortraitFallbackAngle() {
            guard let conn = previewLayer.connection, conn.isVideoRotationAngleSupported(90) else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            conn.videoRotationAngle = 90
            CATransaction.commit()
        }

        func installGestures() {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.55
            tap.require(toFail: longPress)
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            addGestureRecognizer(tap)
            addGestureRecognizer(longPress)
            addGestureRecognizer(pinch)
        }

        func installHardwareCaptureInteraction() {
            if #available(iOS 17.2, *) {
                let interaction = AVCaptureEventInteraction { [weak self] event in
                    if event.phase == .ended {
                        Task { @MainActor [weak self] in
                            self?.onHardwareShutter?()
                        }
                    }
                }
                hardwareInteractionRef = interaction
                addInteraction(interaction)
            }
        }

        func setHardwareShutterEnabled(_ enabled: Bool) {
            if #available(iOS 17.2, *),
               let interaction = hardwareInteractionRef as? AVCaptureEventInteraction {
                interaction.isEnabled = enabled
            }
        }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            let point = gesture.location(in: self)
            let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
            guard devicePoint.x >= 0, devicePoint.x <= 1, devicePoint.y >= 0, devicePoint.y <= 1 else { return }
            onFocus?(devicePoint, point)
        }

        @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began else { return }
            let point = gesture.location(in: self)
            let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
            guard devicePoint.x >= 0, devicePoint.x <= 1, devicePoint.y >= 0, devicePoint.y <= 1 else { return }
            onLockAEAF?(devicePoint, point)
        }

        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began:
                pinchStartZoom = baseZoom
            case .changed:
                onZoom?(pinchStartZoom * gesture.scale)
            default:
                break
            }
        }
    }
}
