import AVFoundation
import SwiftUI
import UIKit

/// Hardware-backed live camera preview layer supporting tap-to-focus/exposure and pinch-to-zoom.
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let currentZoom: CGFloat
    let onFocus: (CGPoint, CGPoint) -> Void
    let onZoom: (CGFloat) -> Void

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onFocus = onFocus
        view.onZoom = onZoom
        view.installGestures()
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.baseZoom = currentZoom
        uiView.onFocus = onFocus
        uiView.onZoom = onZoom
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        var baseZoom: CGFloat = 1.0
        private var pinchStartZoom: CGFloat = 1.0
        var onFocus: ((CGPoint, CGPoint) -> Void)?
        var onZoom: ((CGFloat) -> Void)?

        func installGestures() {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            addGestureRecognizer(tap)
            addGestureRecognizer(pinch)
        }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            let point = gesture.location(in: self)
            let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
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
