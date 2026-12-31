import FinalCamCore
import SwiftUI
import UIKit

struct DiagnosticsView: View {
    @EnvironmentObject private var diagnostics: CameraDiagnostics
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.dismiss) private var dismiss
    @State private var shareURL: URL?
    @State private var exportError: String?

    var body: some View {
        NavigationStack {
            List {
                Section("Device Summary") {
                    row("Hardware Model", CameraDiagnostics.hardwareIdentifier())
                    row("iOS Version", UIDevice.current.systemVersion)
                    row("Thermal State", CameraDiagnostics.thermalStateLabel())
                    row("Bundle ID", Bundle.main.bundleIdentifier ?? "com.mindgrind.freshcam")
                }

                if let matrix = diagnostics.lastCapabilityMatrix {
                    Section("Runtime Capability Matrix") {
                        row("LiDAR ARKit Depth", matrix.hasLiDARSupport ? "Supported" : "Unavailable")
                        if let v = matrix.virtualBackDepthCapability {
                            row("Virtual Back Depth", "Depth:\(v.supportsDepth ? "Yes" : "No") Matte:\(v.supportsPortraitEffectsMatte ? "Yes" : "No")")
                        }
                        ForEach(CameraLens.allCases) { lens in
                            if let cap = matrix.physicalCapabilities[lens] {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(lens.displayLabel) — \(cap.deviceName)")
                                        .font(.caption.weight(.bold))
                                    Text("Max: \(cap.maxPhotoDimension?.formatted ?? "—") · Bayer:\(cap.supportsBayerRAW ? "Yes" : "No") · ProRAW:\(cap.supportsAppleProRAW ? "Yes" : "No") · Depth:\(cap.supportsDepth ? "Yes" : "No") · Bracket:\(cap.maxBracketedPhotoCount)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(.secondary)
                                    if !cap.supportedDynamicAspectRatios.isEmpty {
                                        Text("Dynamic Aspect Ratios: \(cap.supportedDynamicAspectRatios.joined(separator: ", ")) · SmartFraming: \(cap.supportsSmartFraming ? "Yes" : "No")")
                                            .font(.caption2)
                                            .foregroundColor(.cyan)
                                    }
                                }
                            }
                        }
                    }
                }

                Section("Structured Event Log (\(diagnostics.events.count))") {
                    ForEach(diagnostics.events.reversed()) { ev in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(ev.category.rawValue)
                                    .font(.caption2.weight(.bold))
                                    .foregroundColor(color(for: ev.severity))
                                Spacer()
                                Text(ev.timestamp, style: .time)
                                    .font(.system(size: 10))
                                    .foregroundColor(.secondary)
                            }
                            Text(ev.message).font(.caption2)
                            if !ev.details.isEmpty {
                                Text(ev.details.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: " · "))
                                    .font(.system(size: 10).monospaced())
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }

                if let err = exportError {
                    Section { Text(err).foregroundColor(.red).font(.caption) }
                }
            }
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Clear") { diagnostics.clear() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            exportReport()
                        } label: { Image(systemName: "square.and.arrow.up") }
                        Button("Done") { dismiss() }
                    }
                }
            }
            .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 {
                if let u = shareURL { try? FileManager.default.removeItem(at: u) }
                shareURL = nil
            } })) {
                if let url = shareURL {
                    ActivityShareSheet(items: [url])
                }
            }
        }
    }

    private func row(_ key: String, _ val: String) -> some View {
        HStack {
            Text(key).font(.caption)
            Spacer()
            Text(val).font(.caption.monospacedDigit()).foregroundColor(.secondary)
        }
    }

    private func color(for severity: DiagnosticSeverity) -> Color {
        switch severity {
        case .debug: return .gray
        case .info: return .cyan
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func exportReport() {
        do {
            let data = try diagnostics.exportReportData(stripLocation: settings.defaults.stripLocationFromDiagnosticReports)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_Diagnostics.json")
            try data.write(to: url, options: [.atomic])
            shareURL = url
        } catch {
            exportError = error.localizedDescription
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
