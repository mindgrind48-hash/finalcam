import AVFoundation
import Foundation

/// Hardware Camera Control integration (iPhone 16 / 17 Pro Max, iOS 18+):
/// Registers `AVCaptureSystemZoomSlider`, `AVCaptureSystemExposureBiasSlider`,
/// and a custom `AVCaptureSlider` for Manual Focus (`0.0...1.0`) directly onto the session.
/// Safely no-ops on iOS 17.x or devices without Camera Control hardware.
public final class CameraControlBridge: NSObject {
    private let lock = NSLock()
    private var _onZoomChange: ((CGFloat) -> Void)?
    private var _onExposureBiasChange: ((Float) -> Void)?
    private var _onManualFocusChange: ((Float) -> Void)?

    public var onZoomChange: ((CGFloat) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onZoomChange }
        set { lock.lock(); _onZoomChange = newValue; lock.unlock() }
    }
    public var onExposureBiasChange: ((Float) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onExposureBiasChange }
        set { lock.lock(); _onExposureBiasChange = newValue; lock.unlock() }
    }
    public var onManualFocusChange: ((Float) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onManualFocusChange }
        set { lock.lock(); _onManualFocusChange = newValue; lock.unlock() }
    }

    public override init() {
        super.init()
    }

    /// Must be called inside or around `session.beginConfiguration()` / `commitConfiguration()` on `sessionQueue`.
    public func configure(session: AVCaptureSession, device: AVCaptureDevice, queue: DispatchQueue, lockZoom1x: Bool = false) {
        if #available(iOS 18.0, *) {
            guard session.supportsControls else { return }
            for existing in session.controls {
                session.removeControl(existing)
            }

            if !lockZoom1x {
                let zoomSlider = AVCaptureSystemZoomSlider(device: device) { [weak self] factor in
                    self?.onZoomChange?(factor)
                }
                if session.canAddControl(zoomSlider) {
                    session.addControl(zoomSlider)
                }
            }

            let evSlider = AVCaptureSystemExposureBiasSlider(device: device) { [weak self] bias in
                self?.onExposureBiasChange?(bias)
            }
            if session.canAddControl(evSlider) {
                session.addControl(evSlider)
            }

            if device.isLockingFocusWithCustomLensPositionSupported {
                let focusSlider = AVCaptureSlider("Focus", symbolName: "viewfinder", in: 0.0...1.0)
                focusSlider.value = min(1.0, max(0.0, device.lensPosition))
                focusSlider.setActionQueue(queue) { [weak self] value in
                    self?.onManualFocusChange?(value)
                }
                if session.canAddControl(focusSlider) {
                    session.addControl(focusSlider)
                }
            }

            session.setControlsDelegate(self, queue: queue)
        }
    }
}

@available(iOS 18.0, *)
extension CameraControlBridge: AVCaptureSessionControlsDelegate {
    public func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    public func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    public func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    public func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}
