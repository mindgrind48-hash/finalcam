import FinalCamCore
import SwiftUI
import UIKit

struct GalleryView: View {
    @EnvironmentObject private var assetManager: PhotoAssetManager
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var diagnostics: CameraDiagnostics
    @Environment(\.dismiss) private var dismiss

    @State private var selectedRecord: FinalCamAssetRecord?

    private let columns = [
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4)
    ]

    var body: some View {
        NavigationStack {
            Group {
                if assetManager.assets.isEmpty {
                    ContentUnavailableView(
                        "No Captures Yet",
                        systemImage: "camera.aperture",
                        description: Text("Photographs captured with FinalCam are stored locally with their RAW, depth, mattes, and edit history.")
                    )
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 4) {
                            ForEach(assetManager.assets) { record in
                                Button {
                                    selectedRecord = record
                                } label: {
                                    GalleryCell(record: record, layout: assetManager.layout(for: record.id))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(6)
                    }
                }
            }
            .background(Color.black)
            .navigationTitle("FinalCam Vault")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $selectedRecord) { record in
                PhotoEditorView(record: record)
                    .environmentObject(assetManager)
                    .environmentObject(settings)
                    .environmentObject(diagnostics)
            }
        }
    }
}

private struct GalleryCell: View {
    let record: FinalCamAssetRecord
    let layout: AssetBundleLayout

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                if let img = UIImage(contentsOfFile: layout.thumbnailURL.path) {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.width)
                        .clipped()
                } else {
                    Color.gray.opacity(0.25)
                        .frame(width: geo.size.width, height: geo.size.width)
                }

                HStack(spacing: 3) {
                    if record.hasOriginalRAW {
                        tag("RAW", color: .yellow)
                    }
                    if record.metadata.mode == .hdrPlus {
                        tag("HDR+", color: .orange)
                    } else if record.metadata.mode == .nightSight {
                        tag("NGT", color: .indigo)
                    }
                    if record.metadata.depthSource.isPhysicallyCaptured {
                        tag("D", color: .cyan)
                    }
                    if record.editHistory.currentRecipe.hasVisualEdits {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.black)
                            .padding(3)
                            .background(Color.white.opacity(0.9), in: Circle())
                    }
                }
                .padding(5)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 8, weight: .bold))
            .foregroundColor(.black)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(color.opacity(0.92), in: Capsule())
    }
}
