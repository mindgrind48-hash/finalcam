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
                        HStack {
                            Toggle("Find Faces for Soft Skin (MediaPipe)", isOn: $findFacesSoftSkin)
                                .font(.caption.weight(.semibold))
                            InfoHelpButton("Find Faces for Soft Skin", "Apple Photos only unlocks Soft Skin when a photo contains face boxes, a skin mask, and a Portrait matte. MediaPipe detects and adds them on-device when missing.")
                        }
                        HStack {
                            Toggle("Any Image (Experimental SDR Convert)", isOn: $allowAnyImage)
                                .font(.caption.weight(.semibold))
                                .onChange(of: allowAnyImage) { _, _ in
                                    if let a = selectedAsset { checkEligibility(a) }
                                }
                            InfoHelpButton("Any Image (SDR Wrap)", "Wraps JPEGs, screenshots, cropped photos, or unsupported HEICs into a Styles 3-compatible SDR HEIC. Loses HDR brightness and original depth map.")
                        }
                        HStack {
                            Toggle("Texture Only (Strip Depth Copy)", isOn: $textureOnlyNoDepth)
                                .font(.caption.weight(.semibold))
                            InfoHelpButton("Texture Only", "Strips depth/blur on the exported copy only (original untouched) so Apple Photos prioritizes Texture & Soft Skin controls without blur interference.")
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
                                InfoHelpButton("Export Styles 3", "Saves a brand-new _PhotographicStyle.HEIC copy into Apple Photos keeping your original untouched, preserving date, GPS, favorite flag, and albums.")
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
                                    ZStack(alignment: .topTrailing) {
                                        if let img = thumbnails[asset.localIdentifier] {
                                            Image(uiImage: img)
                                                .resizable()
                                                .scaledToFill()
                                                .aspectRatio(1, contentMode: .fill)
                                                .clipped()
                                        } else {
                                            Color.gray.opacity(0.25)
                                                .aspectRatio(1, contentMode: .fill)
                                                .onAppear { fetchThumb(asset) }
                                        }
                                        if isSel {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundColor(.yellow)
                                                .background(Color.black.opacity(0.6), in: Circle())
                                                .padding(4)
                                        }
                                    }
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                if authStatus == .authorized || authStatus == .limited {
                    loadLibraryAssets()
                }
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
        selectedEligibility = "Checking…"
        let allowAny = allowAnyImage
        Task {
            guard let res = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }),
                  let data = try? await ShalielieBridge.readResourceData(res, allowNetwork: false) else {
                selectedEligibility = "Not local (downloads on export)"
                return
            }
            let e = bridge.checkEligibility(of: data, allowSDR: true, allowAnyImage: allowAny)
            switch e {
            case .port: selectedEligibility = "Ready (Full Styles 3 Port)"
            case .addTexture: selectedEligibility = "Ready (Add Soft Skin + Glow/Grain)"
            case .alreadyStyled: selectedEligibility = "Already has Styles 3 Texture"
            case .unsupported: selectedEligibility = "Unsupported (enable Any Image)"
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
