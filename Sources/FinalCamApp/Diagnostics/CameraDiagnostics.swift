import Foundation
import FinalCamCore
import OSLog
import UIKit

/// Structured on-device diagnostics logger with privacy-safe JSON export.
/// Never records photo bytes or GPS coordinates in exported reports by default.
@MainActor
public final class CameraDiagnostics: ObservableObject {
    public static let shared = CameraDiagnostics()

    @Published public private(set) var events: [DiagnosticEvent] = []
    @Published public private(set) var lastCapabilityMatrix: HardwareCapabilityMatrix?

    private let maxEvents = 600
    private let logger = Logger(subsystem: "com.mindgrind.freshcam", category: "diagnostics")

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.log(
                    category: .memoryPressure,
                    severity: .warning,
                    message: "iOS reported memory warning; bounded queues should release caches."
                )
            }
        }
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                let label = Self.thermalStateLabel()
                self?.log(
                    category: .thermalState,
                    severity: label == "nominal" ? .info : .warning,
                    message: "Thermal state changed to \(label)."
                )
            }
        }
    }

    public var isLoggingEnabled: Bool = true

    public func log(
        category: DiagnosticCategory,
        severity: DiagnosticSeverity = .info,
        message: String,
        details: [String: String] = [:]
    ) {
        guard isLoggingEnabled || severity == .error else { return }
        let event = DiagnosticEvent(
            category: category,
            severity: severity,
            message: message,
            details: details
        )
        events.append(event)
        if events.count > maxEvents {
            events.removeFirst(events.count - maxEvents)
        }
        switch severity {
        case .debug:
            logger.debug("[\(category.rawValue, privacy: .public)] \(message, privacy: .public)")
        case .info:
            logger.info("[\(category.rawValue, privacy: .public)] \(message, privacy: .public)")
        case .warning:
            logger.warning("[\(category.rawValue, privacy: .public)] \(message, privacy: .public)")
        case .error:
            logger.error("[\(category.rawValue, privacy: .public)] \(message, privacy: .public)")
        }
    }

    public func recordCapabilityMatrix(_ matrix: HardwareCapabilityMatrix) {
        lastCapabilityMatrix = matrix
        log(
            category: .cameraConfig,
            severity: .info,
            message: "Hardware capability matrix refreshed for \(matrix.deviceModelIdentifier).",
            details: [
                "os": matrix.osVersion,
                "physicalLensCount": "\(matrix.physicalCapabilities.count)",
                "hasVirtualDepth": "\(matrix.virtualBackDepthCapability != nil)",
                "hasLiDAR": "\(matrix.hasLiDARSupport)"
            ]
        )
    }

    public func clear() {
        events.removeAll()
    }

    public func exportReportData(stripLocation: Bool = true) throws -> Data {
        let report = DiagnosticReport(
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "com.mindgrind.freshcam",
            deviceModel: Self.hardwareIdentifier(),
            osVersion: UIDevice.current.systemVersion,
            thermalStateLabel: Self.thermalStateLabel(),
            capabilityMatrix: lastCapabilityMatrix,
            events: events,
            stripLocationAndMedia: stripLocation
        )
        return try report.encodedJSON()
    }

    nonisolated public static func currentThermalLevel() -> ThermalLevel {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .fair
        }
    }

    nonisolated public static func thermalStateLabel() -> String {
        currentThermalLevel().rawValue
    }

    nonisolated public static func hardwareIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        return mirror.children.reduce(into: "") { acc, el in
            guard let v = el.value as? Int8, v != 0 else { return }
            acc.append(Character(UnicodeScalar(UInt8(bitPattern: v))))
        }
    }
}
