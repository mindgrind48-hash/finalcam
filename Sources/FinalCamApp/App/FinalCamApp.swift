import SwiftUI

@main
struct FinalCamApp: App {
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var assetManager = PhotoAssetManager.shared
    @StateObject private var diagnostics = CameraDiagnostics.shared

    var body: some Scene {
        WindowGroup {
            CameraView()
                .environmentObject(settings)
                .environmentObject(assetManager)
                .environmentObject(diagnostics)
                .preferredColorScheme(.dark)
        }
    }
}
