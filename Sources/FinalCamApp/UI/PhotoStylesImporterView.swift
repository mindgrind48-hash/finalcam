import FinalCamCore
import Photos
import SwiftUI
import UIKit

/// Native Apple Photos -> iOS 27 Styles 3 Importer (matching Shalielie/Palettify's workflow).
/// Reads untouched original HEIC bytes via `PHAssetResourceManager`, patches via `StylePortCore`
/// (with `detectPeople` forwarded so **Soft Skin + Glow + Grain** all work!), and saves a new
/// `_PhotographicStyle.HEIC` preserving creation date, GPS location, favorite flag, and albums.
struct PhotoStylesImporterView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var authStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var photoAssets: [PHAsset] = []
    @State private var selectedAsset: PHAsset?
    @State private var selectedEligibility: String = "—"
    @State private var allowAnyImage = false
    @State private var findFacesSoftSkin = true
    @State private var textureOnlyNoDepth = false
    @State private var isProcessing = false
    @State private var statusMessage: String?
    @State private var lastReportDetails: [String] = []
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var eligibilityTask: Task<Void, Never>?
    @State private var showHelp = false

    private let bridge = ShalielieBridge()
    private let imageManager = PHCachingImageManager()
    private let columns = [GridItem(.flexible(), spacing: 3), GridItem(.flexible(), spacing: 3), GridItem(.flexible(), spacing: 3)]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if authStatus != .authorized && authStatus != .limited {
                    ContentUnavailableView {
                        Label("Photo Library Access Needed", systemImage: "photo.on.rectangle.angled")
                    } description: {
                        Text("Allow access so FinalCam can read the exact original HEIC bytes from your native iPhone photos and save a new Styles 3 copy with Soft Skin, Glow & Grain.")
                    } actions: {
                        Button("Grant Photo Access") {
                            Task {
                                let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                                authStatus = status
                                if status == .authorized || status == .limited {
                                    loadLibraryAssets()
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    VStack(spacing: 8) {
                        Toggle("Find Faces for Soft Skin (MediaPipe)", isOn: $findFacesSoftSkin)
                            .font(.caption.weight(.semibold))
                        Toggle("Any Image (Experimental SDR Convert)", isOn: $allowAnyImage)
                            .font(.caption.weight(.semibold))
                            .onChange(of: allowAnyImage) { _, _ in
                                if let a = selectedAsset { checkEligibility(a) }
                            }
                        Toggle("Texture Only (Strip Depth Copy)", isOn: $textureOnlyNoDepth)
                            .font(.caption.weight(.semibold))
                            .onChange(of: textureOnlyNoDepth) { _, _ in
                                if let a = selectedAsset { checkEligibility(a) }
                            }

                        if let selected = selectedAsset {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Selected: \(selected.pixelWidth)×\(selected.pixelHeight)")
                                        .font(.caption2.weight(.bold)).foregroundColor(.white)
                                    Text("Eligibility: \(selectedEligibility)")
                                        .font(.caption2).foregroundColor(.cyan)
                                }
                                Spacer()
                                Button {
                                    convertSelected(selected)
                                } label: {
                                    if isProcessing {
                                        ProgressView().tint(.black)
                                    } else {
                                        Text("Export Styles 3")
                                            .font(.caption.weight(.bold))
                                    }
                                }
                                .foregroundColor(.black)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Color.yellow, in: Capsule())
                                .disabled(isProcessing)
                            }
                            .padding(.top, 4)
                        }

                        if let msg = statusMessage {
                            Text(msg)
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(msg.lowercased().contains("failed") || msg.lowercased().contains("unavailable") ? .red : .green)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(lastReportDetails, id: \.self) { line in
                            Text(line)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.white.opacity(0.75))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(12)
                    .background(Color(white: 0.1))

                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 3) {
                            ForEach(photoAssets, id: \.localIdentifier) { asset in
                                let isSel = selectedAsset?.localIdentifier == asset.localIdentifier
                                Button {
                                    selectedAsset = asset
                                    checkEligibility(asset)
                                } label: {
                                    GeometryReader { cellGeo in
                                        ZStack(alignment: .topTrailing) {
                                            if let img = thumbnails[asset.localIdentifier] {
                                                Image(uiImage: img)
                                                    .resizable()
                                                    .scaledToFill()
                                                    .frame(width: cellGeo.size.width, height: cellGeo.size.width)
                                                    .clipped()
                                            } else {
                                                Color.gray.opacity(0.25)
                                                    .frame(width: cellGeo.size.width, height: cellGeo.size.width)
                                                    .onAppear { fetchThumb(asset) }
                                            }
                                            if isSel {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .foregroundColor(.yellow)
                                                    .background(Color.black.opacity(0.6), in: Circle())
                                                    .padding(4)
                                            }
                                        }
                                    }
                                    .aspectRatio(1, contentMode: .fit)
                                    .clipped()
                                    .overlay(
                                        Rectangle()
                                            .stroke(isSel ? Color.yellow : Color.clear, lineWidth: 2)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(3)
                    }
                }
            }
            .background(Color.black)
            .navigationTitle("Import to Styles 3")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showHelp = true } label: { Image(systemName: "info.circle").foregroundColor(.cyan) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showHelp) {
                NavigationStack {
                    List {
                        Text("Find Faces for Soft Skin: Uses MediaPipe models inside StylePortCore to add face regions, skin mattes, and Portrait mattes when missing. Note: upstream Shalielie skips mirrored front selfies.")
                            .font(.caption)
                        Text("Any Image (Experimental SDR Convert): Wraps non-native or cropped images into a Styles 3-compatible SDR HEIC (drops original XDR gain map & depth).")
                            .font(.caption)
                        Text("Texture Only: Strips depth on the exported copy only so Photos focuses strictly on Soft Skin, Glow & Grain.")
                            .font(.caption)
                    }
                    .navigationTitle("Styles 3 Importer Help")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showHelp = false } } }
                }
            }
            .onAppear {
                authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                if authStatus == .authorized || authStatus == .limited {
                    loadLibraryAssets()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    let next = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                    if next != authStatus {
                        authStatus = next
                        if next == .authorized || next == .limited {
                            loadLibraryAssets()
                        }
                    }
                }
            }
            .onDisappear {
                eligibilityTask?.cancel()
                thumbnails.removeAll()
            }
        }
    }

    private func loadLibraryAssets() {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.fetchLimit = 180
        let fetched = PHAsset.fetchAssets(with: .image, options: opts)
        var list: [PHAsset] = []
        list.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in list.append(asset) }
        photoAssets = list
        if selectedAsset == nil, let first = list.first {
            selectedAsset = first
            checkEligibility(first)
        }
    }

    private func fetchThumb(_ asset: PHAsset) {
        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .opportunistic
        imageManager.requestImage(
            for: asset,
            targetSize: CGSize(width: 240, height: 240),
            contentMode: .aspectFill,
            options: opts
        ) { img, _ in
            if let img {
                DispatchQueue.main.async {
                    thumbnails[asset.localIdentifier] = img
                }
            }
        }
    }

    private func checkEligibility(_ asset: PHAsset) {
        eligibilityTask?.cancel()
        selectedEligibility = "Checking…"
        let allowAny = allowAnyImage
        let texOnly = textureOnlyNoDepth
        let targetID = asset.localIdentifier
        eligibilityTask = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            guard let res = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }),
                  let data = try? await ShalielieBridge.readResourceData(res, allowNetwork: false) else {
                await MainActor.run {
                    if !Task.isCancelled && selectedAsset?.localIdentifier == targetID {
                        selectedEligibility = "Not local (downloads on export)"
                    }
                }
                return
            }
            guard !Task.isCancelled else { return }
            let e = bridge.checkEligibility(of: data, allowSDR: true, allowAnyImage: allowAny || texOnly)
            let label: String
            switch e {
            case .port: label = texOnly ? "Ready (Texture Only — Depth Stripped)" : "Ready (Full Styles 3 Port)"
            case .addTexture: label = texOnly ? "Ready (Texture Only — Depth Stripped)" : "Ready (Add Soft Skin + Glow/Grain)"
            case .alreadyStyled: label = "Already has Styles 3 Texture"
            case .unsupported: label = "Unsupported (enable Any Image)"
            }
            await MainActor.run {
                if !Task.isCancelled && selectedAsset?.localIdentifier == targetID {
                    selectedEligibility = label
                }
            }
        }
    }

    private func convertSelected(_ asset: PHAsset) {
        isProcessing = true
        statusMessage = "Patching original HEIC via StylePortCore…"
        lastReportDetails = []
        let allowAny = allowAnyImage
        let detect = findFacesSoftSkin
        let texOnly = textureOnlyNoDepth

        Task {
            do {
                let res = try await bridge.importAndPatchPHAsset(
                    asset,
                    allowSDR: true,
                    allowAnyImage: allowAny,
                    detectPeople: detect,
                    textureOnly: texOnly
                )
                statusMessage = "Saved new _PhotographicStyle.HEIC to Apple Photos!"
                var lines = [
                    "mode: \(res.mode) | converted: \(res.usedContainerConversion)",
                    "texture: \(res.textureSummary)",
                    "estimatedPeople: \(res.estimatedPeople) | skinMatte(IIO): \(res.hasSkinMatte) | portraitMatte(IIO): \(res.hasPortraitMatte)"
                ]
                if let skipped = res.findFacesSkipped {
                    lines.append("findFacesSkipped: \(skipped)")
                }
                for w in res.warnings {
                    lines.append("warn: \(w)")
                }
                lastReportDetails = lines
            } catch {
                statusMessage = "Failed: \(error.localizedDescription)"
            }
            isProcessing = false
        }
    }
}
