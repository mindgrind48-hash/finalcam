import CoreLocation
import Foundation
import ImageIO

/// Opt-in GPS geotagging helper (strictly OFF by default).
/// Only requests when-in-use permission when the user enables GPS EXIF tagging in Settings.
/// Diagnostic reports always strip location metadata regardless of this toggle.
public final class LocationProvider: NSObject, CLLocationManagerDelegate, @unchecked Sendable {
    public static let shared = LocationProvider()

    private let lock = NSLock()
    private let manager = CLLocationManager()
    private var latestLocation: CLLocation?
    private var isEnabled = false

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 10
    }

    public func setEnabled(_ enabled: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.isEnabled = enabled
            if !enabled { self.latestLocation = nil }
            self.lock.unlock()
            if enabled {
                let status = self.manager.authorizationStatus
                if status == .notDetermined {
                    self.manager.requestWhenInUseAuthorization()
                } else if status == .authorizedWhenInUse || status == .authorizedAlways {
                    self.manager.startUpdatingLocation()
                }
            } else {
                self.manager.stopUpdatingLocation()
            }
        }
    }

    public var currentLocation: CLLocation? {
        lock.lock()
        defer { lock.unlock() }
        guard isEnabled, let loc = latestLocation else { return nil }
        guard loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 100.0,
              abs(loc.timestamp.timeIntervalSinceNow) <= 300.0 else { return nil }
        return loc
    }

    /// Formats a `CLLocation` into a standard ImageIO `{GPS}` EXIF dictionary (omits altitude if vertical accuracy invalid).
    public static func gpsEXIFDictionary(for location: CLLocation) -> [CFString: Any] {
        let lat = location.coordinate.latitude
        let lon = location.coordinate.longitude
        let dfDate = DateFormatter()
        dfDate.locale = Locale(identifier: "en_US_POSIX")
        dfDate.calendar = Calendar(identifier: .gregorian)
        dfDate.timeZone = TimeZone(secondsFromGMT: 0)
        dfDate.dateFormat = "yyyy:MM:dd"
        let dfTime = DateFormatter()
        dfTime.locale = Locale(identifier: "en_US_POSIX")
        dfTime.calendar = Calendar(identifier: .gregorian)
        dfTime.timeZone = TimeZone(secondsFromGMT: 0)
        dfTime.dateFormat = "HH:mm:ss.SS"
        var dict: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: abs(lat),
            kCGImagePropertyGPSLatitudeRef: lat >= 0 ? "N" : "S",
            kCGImagePropertyGPSLongitude: abs(lon),
            kCGImagePropertyGPSLongitudeRef: lon >= 0 ? "E" : "W",
            kCGImagePropertyGPSDateStamp: dfDate.string(from: location.timestamp),
            kCGImagePropertyGPSTimeStamp: dfTime.string(from: location.timestamp)
        ]
        if location.verticalAccuracy >= 0 {
            let alt = location.altitude
            dict[kCGImagePropertyGPSAltitude] = abs(alt)
            dict[kCGImagePropertyGPSAltitudeRef] = alt >= 0 ? 0 : 1
        }
        return dict
    }

    /// Injects `{GPS}` into encoded HEIC bytes ONLY when user opted in and a fix is available.
    /// Uses `CGImageDestinationAddImageFromSource` alone so ImageIO inherits existing auxiliary data without duplicating streams.
    public static func embeddingGPS(into heicData: Data, location: CLLocation?) -> Data {
        guard let loc = location,
              let src = CGImageSourceCreateWithData(heicData as CFData, nil),
              let destData = CFDataCreateMutable(nil, 0),
              let uti = CGImageSourceGetType(src),
              let dest = CGImageDestinationCreateWithData(destData, uti, 1, nil) else {
            return heicData
        }
        let gpsOverride: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: gpsEXIFDictionary(for: loc)
        ]
        CGImageDestinationAddImageFromSource(dest, src, 0, gpsOverride as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return heicData
        }
        return (destData as Data)
    }

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        lock.lock()
        let on = isEnabled
        lock.unlock()
        guard on else { return }
        if manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last,
              last.horizontalAccuracy >= 0,
              last.horizontalAccuracy <= 100.0,
              abs(last.timestamp.timeIntervalSinceNow) <= 300.0 else { return }
        lock.lock()
        latestLocation = last
        lock.unlock()
    }
}
