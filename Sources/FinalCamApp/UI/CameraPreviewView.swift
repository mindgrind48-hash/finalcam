import AVFoundation
import SwiftUI
import UIKit

/// Hardware-backed live camera preview using `AVCaptureDevice.RotationCoordinator` (iOS 17+)
/// so preview orientation always matches physical capture orientation (never 90° sideways),
/// with optional real-time Core Image FX preview overlay, tap-to-focus, and pinch-to-zoom.
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let device: AVCaptureDevice?
    let isReconfiguring: Bool
    let currentZoom: CGFloat
    let isFrontMirrored: Bool
    let liveFXOverlay: UIImage?
    let onFocus: (CGPoint, CGPoint) -> Void
    let onZoom: (CGFloat) -> Void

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
        view.onZoom = onZoom
        view.installGestures()
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.baseZoom = currentZoom
        uiView.onFocus = onFocus
        uiView.onZoom = onZoom
        uiView.updateRotationCoordinator(for: device)
        if let conn = uiView.previewLayer.connection, conn.isVideoMirroringSupported {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            conn.automaticallyAdjustsVideoMirroring = false
            let isFront = (device?.position == .front)
            conn.isVideoMirrored = isFront && isFrontMirrored
            CATransaction.commit()
        }
        // Hide the transient wrong-angle frame while switching lenses (prevents 90°/180° flash!).
        uiView.setTransitionHidden(isReconfiguring)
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
        var onFocus: ((CGPoint, CGPoint) -> Void)?
        var onZoom: ((CGFloat) -> Void)?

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
                CATransaction.commit()
            } else {
                // Ensure the new lens angle is snapped non-animated before fading smoothly back in!
                applyCurrentPreviewAngle()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                    guard let self, !self.previewHiddenForSwitch else { return }
                    self.applyCurrentPreviewAngle()
                    CATransaction.begin()
                    CATransaction.setAnimationDuration(0.14)
                    self.previewLayer.opacity = 1.0
                    CATransaction.commit()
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
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview,
               conn.isVideoRotationAngleSupported(angle) {
                conn.videoRotationAngle = angle
            } else if conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }
            CATransaction.commit()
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
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            addGestureRecognizer(tap)
            addGestureRecognizer(pinch)
        }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            let point = gesture.location(in: self)
            let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
            // Ignore taps on the black `.resizeAspect` letterbox bars outside normalized 0...1 sensor bounds.
            guard devicePoint.x >= 0, devicePoint.x <= 1, devicePoint.y >= 0, devicePoint.y <= 1 else { return }
            onFocus?(devicePoint, point)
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
