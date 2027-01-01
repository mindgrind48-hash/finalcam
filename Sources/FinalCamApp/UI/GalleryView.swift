import FinalCamCore
import SwiftUI
import UIKit

struct GalleryView: View {
    @EnvironmentObject private var assetManager: PhotoAssetManager
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var diagnostics: CameraDiagnostics
    @Environment(\.dismiss) private var dismiss

    @State private var selectedRecord: FinalCamAssetRecord?
    @State private var showStylesImporter = false
    @State private var copiedRecipe: EditRecipe? = nil
    @State private var galleryToast: String? = nil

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
                                    GalleryCell(
                                        record: record,
                                        layout: assetManager.layout(for: record.id),
                                        isMerging: assetManager.mergingAssetIDs.contains(record.id)
                                    )
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        copiedRecipe = record.editHistory.currentRecipe
                                        galleryToast = "Copied edit recipe ✓"
                                    } label: {
                                        Label("Copy Edit Recipe", systemImage: "doc.on.doc")
                                    }
                                    if let clip = copiedRecipe {
                                        Button {
                                            applyRecipe(clip, to: record)
                                        } label: {
                                            Label("Paste Edit Recipe", systemImage: "doc.on.clipboard")
                                        }
                                    }
                                    Button(role: .destructive) {
                                        assetManager.deleteAsset(record.id)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(6)
                    }
                    .overlay(alignment: .bottom) {
                        if let toast = galleryToast {
                            Text(toast)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.yellow, in: Capsule())
                                .padding(.bottom, 12)
                                .task(id: toast) {
                                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                                    if !Task.isCancelled && galleryToast == toast { galleryToast = nil }
                                }
                        }
                    }
                }
            }
            .background(Color.black)
            .navigationTitle("FinalCam Vault")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showStylesImporter = true
                    } label: {
                        Label("Import Styles 3", systemImage: "sparkles.rectangle.stack")
                            .font(.caption.weight(.semibold))
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showStylesImporter) {
                PhotoStylesImporterView()
            }
            .sheet(item: $selectedRecord) { record in
                PhotoEditorView(record: record)
                    .environmentObject(assetManager)
                    .environmentObject(settings)
                    .environmentObject(diagnostics)
            }
        }
    }

    private func applyRecipe(_ clip: EditRecipe, to target: FinalCamAssetRecord) {
        var updated = target
        var r = clip
        if !target.hasOriginalRAW { r.useRAWSource = false }
        r.filmGrainSeed = target.editHistory.currentRecipe.filmGrainSeed
        updated.editHistory.commit(label: "Pasted Recipe", recipe: r)
        try? assetManager.updateRecord(updated)
        galleryToast = "Pasted recipe — re-rendering thumb…"
        let bundle = assetManager.layout(for: target.id)
        let focalMM = target.metadata.equivalentFocalLength35mm ?? target.metadata.focalLengthMM ?? 24.0
        let depthSrc = target.metadata.depthSource
        let baseURL = (target.hasProcessedBase && FileManager.default.fileExists(atPath: bundle.processedBaseURL.path)) ? bundle.processedBaseURL : bundle.originalImageURL
        let rawURL: URL? = target.hasOriginalRAW ? bundle.originalRAWURL : nil
        Task {
            let renderedData = await Task.detached(priority: .utility) { () -> Data? in
                let pipe = ProcessingPipeline()
                return pipe.renderForExport(
                    baseURL: baseURL, assetLayout: bundle, recipe: r,
                    focalLengthMM: focalMM, existingDepthSource: depthSrc,
                    rawURL: rawURL, maxDimension: 1200
                )?.encodedHEICData
            }.value
            if let d = renderedData {
                try? assetManager.updateRecord(updated, renderedPreviewData: d)
            }
            galleryToast = "Pasted edit recipe ✓"
        }
    }
}

private struct GalleryCell: View {
    let record: FinalCamAssetRecord
    let layout: AssetBundleLayout
    let isMerging: Bool
    @State private var thumb: UIImage?

    private var thumbKey: String {
        "\(record.id.uuidString)_\(record.hasProcessedBase)_\(record.metadata.burstFramesMerged)_\(Int(record.metadata.processingDurationMS))_\(record.editHistory.currentRecipe.updatedAt.timeIntervalSince1970)"
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                if let img = thumb {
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
                    if isMerging {
                        tag("MERGING", color: .green)
                    } else if record.hasPendingBurstMerge {
                        tag("UNMERGED", color: .orange)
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
        .task(id: thumbKey) {
            let path = layout.thumbnailURL.path
            let loaded = await Task.detached(priority: .utility) { () -> UIImage? in
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
                return UIImage(data: data)
            }.value
            if !Task.isCancelled {
                thumb = loaded
            }
        }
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
