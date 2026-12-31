import Foundation

public enum DiagnosticCategory: String, Codable, CaseIterable, Sendable {
    case cameraConfig
    case cameraSwitch
    case captureError
    case rawSelection
    case burstCapture
    case frameAlignment
    case frameRejection
    case hdrMerge
    case nightProcessing
    case depthCapture
    case matteAvailability
    case skinTexture
    case imageSave
    case metadataPreservation
    case shalielie
    case performance
    case memoryPressure
    case thermalState
}

public enum DiagnosticSeverity: String, Codable, Sendable {
    case debug
    case info
    case warning
    case error
}

public struct DiagnosticEvent: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let category: DiagnosticCategory
    public let severity: DiagnosticSeverity
    public let message: String
    public let details: [String: String]

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: DiagnosticCategory,
        severity: DiagnosticSeverity,
        message: String,
        details: [String: String] = [:]
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.severity = severity
        self.message = message
        self.details = details
    }
}

/// Privacy-safe structured report exported from FinalCam Diagnostics.
/// Strips GPS/location and sensitive photo identifiers by default.
public struct DiagnosticReport: Codable, Sendable {
    public let generatedAt: Date
    public let appName: String
    public let appVersion: String
    public let bundleIdentifier: String
    public let deviceModel: String
    public let osVersion: String
    public let thermalStateLabel: String
    public let capabilityMatrix: HardwareCapabilityMatrix?
    public let events: [DiagnosticEvent]

    public static let sensitiveKeys: Set<String> = [
        "gps", "lat", "lon", "lng", "latitude", "longitude", "location", "altitude", "address", "imagedata", "photobytes"
    ]
    private static let sensitiveSubstrings: [String] = [
        "gps", "latitude", "longitude", "coord", "location", "altitude", "address", "imagedata", "photobytes", "filepath", "bundleurl"
    ]

    private static func isSensitiveKey(_ key: String) -> Bool {
        let low = key.lowercased()
        if sensitiveKeys.contains(low) { return true }
        if sensitiveSubstrings.contains(where: { low.contains($0) }) { return true }
        let tokens = low.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        return tokens.contains("lat") || tokens.contains("lon") || tokens.contains("lng")
    }

    public init(
        generatedAt: Date = Date(),
        appName: String = "FinalCam",
        appVersion: String = "1.0.0",
        bundleIdentifier: String = "com.mindgrind.freshcam",
        deviceModel: String,
        osVersion: String,
        thermalStateLabel: String,
        capabilityMatrix: HardwareCapabilityMatrix?,
        events: [DiagnosticEvent],
        stripLocationAndMedia: Bool = true
    ) {
        self.generatedAt = generatedAt
        self.appName = appName
        self.appVersion = appVersion
        self.bundleIdentifier = bundleIdentifier
        self.deviceModel = deviceModel
        self.osVersion = osVersion
        self.thermalStateLabel = thermalStateLabel
        self.capabilityMatrix = capabilityMatrix
        if stripLocationAndMedia {
            self.events = events.map { event in
                let filtered = event.details.filter { key, _ in
                    !Self.isSensitiveKey(key)
                }
                return DiagnosticEvent(
                    id: event.id,
                    timestamp: event.timestamp,
                    category: event.category,
                    severity: event.severity,
                    message: event.message,
                    details: filtered
                )
            }
        } else {
            self.events = events
        }
    }

    public func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}
